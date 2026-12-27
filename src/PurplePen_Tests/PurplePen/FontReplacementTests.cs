#if TEST
using System;
using System.IO;

using Microsoft.VisualStudio.TestTools.UnitTesting;
using PurplePen.Graphics2D;

namespace PurplePen.Tests
{
    // Tests for using the metrically compatible fonts Arimo and Tinos in place of Arial and Times New Roman, when
    // those aren't available or don't have the right metrics (FontDesc.InitializeFonts, FontDesc.HasArialMetrics,
    // and FontDesc.HasTimesNewRomanMetrics).
    [TestClass]
    public class FontReplacementTests
    {
        // Returns the path of a font file in the "fonts" directory next to PurplePenCore.
        //   fileName - the font file name, e.g. "Arimo-Regular.ttf".
        private static string FontFilePath(string fileName)
        {
            string directory = Path.GetDirectoryName(typeof(FontDesc).Assembly.Location);
            return Path.Combine(directory, "fonts", fileName);
        }

        // Returns the advance width of "Purple Pen!" in the given font, at an em height of 100.
        //   familyName - the font family to measure with.
        private static float MeasureWidth(string familyName)
        {
            using (ITextFaceMetrics metrics = Services.TextMetricsProvider.GetTextFaceMetrics(familyName, 100F, TextEffects.Regular)) {
                return metrics.GetTextWidth("Purple Pen!");
            }
        }

        // "Arial" must have Arial's metrics after InitializeFonts, either because the real Arial is installed
        // or because Arimo was registered in its place.
        [TestMethod]
        public void ArialHasArialMetrics()
        {
            Assert.IsTrue(FontDesc.HasArialMetrics("Arial"));
        }

        // Arimo, the font substituted for Arial, has Arial's metrics.
        [TestMethod]
        public void ArimoHasArialMetrics()
        {
            Services.FontLoader.AddFontFile("Arimo Test Family", TextEffects.Regular, FontFilePath("Arimo-Regular.ttf"));
            Assert.IsTrue(FontDesc.HasArialMetrics("Arimo Test Family"));
        }

        // "Times New Roman" must have Times New Roman's metrics after InitializeFonts, either because the real font
        // is installed or because Tinos was registered in its place.
        [TestMethod]
        public void TimesNewRomanHasTimesNewRomanMetrics()
        {
            Assert.IsTrue(FontDesc.HasTimesNewRomanMetrics("Times New Roman"));
        }

        // Tinos, the font substituted for Times New Roman, has Times New Roman's metrics.
        [TestMethod]
        public void TinosHasTimesNewRomanMetrics()
        {
            Services.FontLoader.AddFontFile("Tinos Test Family", TextEffects.Regular, FontFilePath("Tinos-Regular.ttf"));
            Assert.IsTrue(FontDesc.HasTimesNewRomanMetrics("Tinos Test Family"));
        }

        // Fonts with different metrics are detected as not matching.
        [TestMethod]
        public void OtherFontsDoNotMatch()
        {
            Assert.IsFalse(FontDesc.HasArialMetrics("Roboto"));
            Assert.IsFalse(FontDesc.HasArialMetrics("Times New Roman"));
            Assert.IsFalse(FontDesc.HasTimesNewRomanMetrics("Roboto"));
            Assert.IsFalse(FontDesc.HasTimesNewRomanMetrics("Arial"));
        }

        // A font that isn't installed at all is detected as not matching.
        [TestMethod]
        public void MissingFontDoesNotMatch()
        {
            Assert.IsFalse(FontDesc.HasArialMetrics("No Such Font Family 9F3A"));
            Assert.IsFalse(FontDesc.HasTimesNewRomanMetrics("No Such Font Family 9F3A"));
        }

        // All the replacement font files, in all four styles, are deployed next to the application.
        [TestMethod]
        public void ReplacementFontFilesDeployed()
        {
            foreach (string family in new string[] { "Arimo", "Tinos" }) {
                foreach (string style in new string[] { "Regular", "Bold", "Italic", "BoldItalic" }) {
                    string path = FontFilePath(family + "-" + style + ".ttf");
                    Assert.IsTrue(File.Exists(path), "Missing font file " + path);
                }
            }
        }

        // Registering a font for a family name that was already looked up (and resolved to some other font)
        // takes effect: the earlier resolution must not stay cached. InitializeFonts relies on this, since it
        // measures "Arial" before registering Arimo under that name.
        [TestMethod]
        public void AddFontFileReplacesCachedResolution()
        {
            const string familyName = "Cache Test Family 7C21";

            // Not installed, so this resolves to the default font (Arial).
            float widthBefore = MeasureWidth(familyName);
            float arialWidth = MeasureWidth("Arial");
            Assert.AreEqual(arialWidth, widthBefore, 0.01F);

            Services.FontLoader.AddFontFile(familyName, TextEffects.Regular, FontFilePath("Roboto-Regular.ttf"));

            float widthAfter = MeasureWidth(familyName);
            float robotoWidth = MeasureWidth("Roboto");
            Assert.AreEqual(robotoWidth, widthAfter, 0.01F);
            Assert.AreNotEqual(widthBefore, widthAfter, 1F);
        }
    }
}
#endif
