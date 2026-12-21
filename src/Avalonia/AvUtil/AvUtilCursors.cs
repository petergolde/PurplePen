using Avalonia;
using Avalonia.Input;
using Avalonia.Media.Imaging;
using Avalonia.Platform;
using System;
using System.IO;

namespace AvUtil
{
    // Custom cursors drawn from images embedded as Avalonia resources in the AvUtil assembly.
    // Each cursor is created on first use (creating a Cursor needs the platform to be initialized)
    // and then reused, so we don't keep creating new Cursor objects.
    public static class AvUtilCursors
    {
        private static Cursor? dragHand;

        // A closed hand, shown while dragging to pan a view. The hotspot is the center of the image.
        public static Cursor DragHand => dragHand ??= CreateCenteredCursor("DragHand32x32");

        // Create a cursor from the PNG resource Assets/Cursors/{cursorName}.png in this assembly,
        // with its hotspot in the center of the image.
        //   cursorName: the file name of the PNG resource, without its extension.
        private static Cursor CreateCenteredCursor(string cursorName)
        {
            Uri uri = new Uri($"avares://AvUtil/Assets/Cursors/{cursorName}.png");
            using Stream stream = AssetLoader.Open(uri);
            Bitmap cursorBitmap = new Bitmap(stream);
            PixelPoint hotspot = new PixelPoint(cursorBitmap.PixelSize.Width / 2, cursorBitmap.PixelSize.Height / 2);
            return new Cursor(cursorBitmap, hotspot);
        }
    }
}
