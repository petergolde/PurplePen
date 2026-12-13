// RobotoFontManagerService.cs
//
// Default implementation of IRobotoFontManager for Avalonia.
// Checks for the Roboto fonts using SkiaSharp's system font manager. On Windows, installs
// them by running the "Roboto Font Installer.exe" program shipped next to the executable.
// On macOS, installs them by copying the Roboto*.ttf files from the application's "fonts"
// directory into the user's font folder (~/Library/Fonts).

using PurplePen;
using SkiaSharp;
using System;
using System.Diagnostics;
using System.IO;
using System.Threading.Tasks;

namespace AvPurplePen
{
    /// <summary>
    /// Default implementation of IRobotoFontManager. Checks whether the Roboto
    /// fonts are installed; on Windows, can install them using the bundled installer,
    /// and on macOS by copying the bundled font files into the user's font folder.
    /// </summary>
    public class RobotoFontManagerService : IRobotoFontManager
    {
        /// <summary>
        /// True if the regular and bold styles of both Roboto and Roboto Condensed are
        /// installed on this system. Roboto Condensed may be installed either as its own
        /// "Roboto Condensed" family, or as condensed-width (width 3) faces of the "Roboto"
        /// family, as variable-font installs often do. Checked afresh on each call.
        /// </summary>
        public bool RobotoFontsAreInstalled
        {
            get {
                // Create a new font manager rather than using SKFontManager.Default, which is
                // shared and caches the system font list, so it might not see fonts installed
                // since it was created.
                using (SKFontManager fontManager = SKFontManager.CreateDefault()) {
                    foreach (SKFontStyleWeight weight in new[] { SKFontStyleWeight.Normal, SKFontStyleWeight.Bold }) {
                        // Roboto, normal width.
                        if (!IsFontInstalled(fontManager, "Roboto", weight, SKFontStyleWidth.Normal)) {
                            return false;
                        }

                        // Roboto Condensed, as its own family or as condensed Roboto.
                        if (!IsFontInstalled(fontManager, "Roboto Condensed", weight, null) &&
                            !IsFontInstalled(fontManager, "Roboto", weight, SKFontStyleWidth.Condensed))
                        {
                            return false;
                        }
                    }
                }

                return true;
            }
        }

        /// <summary>
        /// Checks whether a particular font family, weight and width is installed.
        /// </summary>
        /// <param name="fontManager">The font manager to query.</param>
        /// <param name="familyName">The font family name, e.g. "Roboto".</param>
        /// <param name="weight">The weight to look for; only regular vs. bold is distinguished.</param>
        /// <param name="width">The width the found face must have, or null to accept any width
        /// (in which case a normal width is requested).</param>
        /// <returns>True if the family is installed with the requested weight and width.</returns>
        private static bool IsFontInstalled(SKFontManager fontManager, string familyName, SKFontStyleWeight weight, SKFontStyleWidth? width)
        {
            SKFontStyleWidth requestedWidth = width ?? SKFontStyleWidth.Normal;

            using (SKFontStyle style = new SKFontStyle(weight, requestedWidth, SKFontStyleSlant.Upright))
            using (SKTypeface? typeface = fontManager.MatchFamily(familyName, style)) {
                if (typeface == null) {
                    return false;
                }

                // Some platforms return a fallback typeface of a different family instead of null,
                // return the nearest available width, or synthesize bold from the regular face, so
                // check the family, width and weight of the typeface actually found.
                if (!string.Equals(typeface.FamilyName, familyName, StringComparison.OrdinalIgnoreCase)) {
                    return false;
                }

                if (width.HasValue && typeface.FontWidth != (int)width.Value) {
                    return false;
                }

                bool wantBold = (int)weight >= (int)SKFontStyleWeight.SemiBold;
                bool isBold = typeface.FontWeight >= (int)SKFontStyleWeight.SemiBold;
                return wantBold == isBold;
            }
        }

        /// <summary>
        /// File name of the Roboto font installer, which Windows builds place in the
        /// same directory as the main executable.
        /// </summary>
        private const string FontInstallerFileName = "Roboto Font Installer.exe";

        /// <summary>
        /// Full path of the Roboto font installer in the application directory.
        /// </summary>
        private static string FontInstallerPath => Path.Combine(AppContext.BaseDirectory, FontInstallerFileName);

        /// <summary>
        /// Name of the directory, in the application directory, that holds the bundled font files.
        /// </summary>
        private const string FontsDirectoryName = "fonts";

        /// <summary>
        /// File name pattern of the bundled Roboto font files to install on macOS.
        /// </summary>
        private const string RobotoFontFilePattern = "Roboto*.ttf";

        /// <summary>
        /// Full path of the directory of bundled fonts in the application directory.
        /// </summary>
        private static string FontsDirectoryPath => Path.Combine(AppContext.BaseDirectory, FontsDirectoryName);

        /// <summary>
        /// True if this platform supports installing the Roboto fonts: on Windows, if the
        /// Roboto font installer is present in the application directory; on macOS, if
        /// the application's fonts directory contains Roboto font files.
        /// </summary>
        public bool CanInstallRobotoFonts
        {
            get {
                if (OperatingSystem.IsWindows()) {
                    return File.Exists(FontInstallerPath);
                }
                else if (OperatingSystem.IsMacOS()) {
                    return GetBundledRobotoFontFiles().Length > 0;
                }
                else {
                    return false;
                }
            }
        }

        /// <summary>
        /// Installs the Roboto fonts in the way appropriate to this platform.
        /// Only call if CanInstallRobotoFonts is true.
        /// </summary>
        /// <returns>A task whose result is true if the fonts were installed; false if they could
        /// not be, or the user cancelled the installation.</returns>
        public Task<bool> InstallRobotoFonts()
        {
            if (!CanInstallRobotoFonts) {
                return Task.FromResult(false);
            }

            if (OperatingSystem.IsMacOS()) {
                return Task.FromResult(InstallRobotoFontsMac());
            }
            else {
                return InstallRobotoFontsWindows();
            }
        }

        /// <summary>
        /// Gets the full paths of the bundled Roboto font files in the application's fonts directory.
        /// </summary>
        /// <returns>The font file paths; empty if there are none or the directory does not exist.</returns>
        private static string[] GetBundledRobotoFontFiles()
        {
            try {
                if (!Directory.Exists(FontsDirectoryPath)) {
                    return Array.Empty<string>();
                }

                return Directory.GetFiles(FontsDirectoryPath, RobotoFontFilePattern);
            }
            catch (Exception) {
                return Array.Empty<string>();
            }
        }

        /// <summary>
        /// Installs the Roboto fonts on macOS by copying the bundled Roboto*.ttf files into the
        /// user's font folder (~/Library/Fonts), which macOS watches and makes available to all
        /// applications for that user without administrator rights. Existing files of the same
        /// name are replaced.
        /// </summary>
        /// <returns>True if every font file was copied; false if any copy failed.</returns>
        private static bool InstallRobotoFontsMac()
        {
            try {
                string userFontsDirectory = Path.Combine(
                    Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "Library", "Fonts");
                Directory.CreateDirectory(userFontsDirectory);

                string[] fontFiles = GetBundledRobotoFontFiles();
                if (fontFiles.Length == 0) {
                    return false;
                }

                foreach (string fontFile in fontFiles) {
                    string destination = Path.Combine(userFontsDirectory, Path.GetFileName(fontFile));
                    File.Copy(fontFile, destination, true);
                }

                return true;
            }
            catch (Exception) {
                return false;
            }
        }

        /// <summary>
        /// Installs the Roboto fonts on Windows by running the Roboto font installer and waiting for it to exit.
        /// The installer is copied to a temporary directory and run from there, because it fails
        /// when run from the app directory of the Windows Store version.
        /// </summary>
        /// <returns>A task whose result is true if the installer ran and completed the installation;
        /// false if it could not be run, the user cancelled it, or it failed.</returns>
        private static async Task<bool> InstallRobotoFontsWindows()
        {
            string tempDirectory = Path.Combine(Path.GetTempPath(), Path.GetRandomFileName());
            try {
                Directory.CreateDirectory(tempDirectory);
                string pathnameInTempDirectory = Path.Combine(tempDirectory, FontInstallerFileName);
                File.Copy(FontInstallerPath, pathnameInTempDirectory, true);

                using (Process process = new Process()) {
                    process.StartInfo.FileName = pathnameInTempDirectory;
                    process.StartInfo.Arguments = "";
                    process.StartInfo.UseShellExecute = false;
                    process.Start();
                    await process.WaitForExitAsync();

                    // The installer is an Inno Setup installer, which exits with 0 only if the
                    // installation completed. Non-zero means the user cancelled (2, 5), setup
                    // failed (1, 3, 4, 6, 7), or a restart is needed before installing (8).
                    return process.ExitCode == 0;
                }
            }
            catch (Exception) {
                return false;
            }
            finally {
                try {
                    Directory.Delete(tempDirectory, true);
                }
                catch (Exception) {
                    // Couldn't clean up the temporary copy; not worth reporting.
                }
            }
        }
    }
}
