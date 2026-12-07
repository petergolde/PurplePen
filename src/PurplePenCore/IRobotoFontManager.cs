// IRobotoFontManager.cs
//
// Abstraction for checking whether the Roboto fonts are installed on the system,
// and installing them if possible.
// Lives in PurplePenCore so it can be accessed via Services.RobotoFontManager.
// The implementation lives in the View layer (AvPurplePen) because installing
// fonts is platform-specific.

using System.Threading.Tasks;

namespace PurplePen
{
    /// <summary>
    /// Service for checking for, and installing, the Roboto fonts.
    /// </summary>
    public interface IRobotoFontManager
    {
        /// <summary>
        /// True if the Roboto fonts are installed on this system.
        /// </summary>
        bool RobotoFontsAreInstalled { get; }

        /// <summary>
        /// True if this platform supports installing the Roboto fonts via InstallRobotoFonts.
        /// </summary>
        bool CanInstallRobotoFonts { get; }

        /// <summary>
        /// Installs the Roboto fonts on this system. Only call if CanInstallRobotoFonts is true.
        /// </summary>
        /// <returns>A task whose result is true if the fonts were installed successfully, false otherwise.</returns>
        Task<bool> InstallRobotoFonts();
    }
}
