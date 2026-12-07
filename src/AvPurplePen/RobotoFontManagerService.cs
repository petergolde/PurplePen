// RobotoFontManagerService.cs
//
// Default implementation of IRobotoFontManager for Avalonia.
// Checks for the Roboto fonts using SkiaSharp's system font manager. Installing them
// is not yet supported.

using PurplePen;
using SkiaSharp;
using System;
using System.Threading.Tasks;

namespace AvPurplePen
{
    /// <summary>
    /// Default implementation of IRobotoFontManager. Checks whether the Roboto
    /// fonts are installed; reports that they cannot be installed.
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
        /// True if this platform supports installing the Roboto fonts. Always false for now.
        /// </summary>
        public bool CanInstallRobotoFonts => false;

        /// <summary>
        /// Installs the Roboto fonts on this system. Not yet implemented.
        /// </summary>
        /// <returns>Never returns; always throws.</returns>
        /// <exception cref="NotImplementedException">Always thrown.</exception>
        public Task<bool> InstallRobotoFonts()
        {
            throw new NotImplementedException();
        }
    }
}
