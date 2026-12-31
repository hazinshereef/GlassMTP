package app.glassmtp.link;

import com.google.zxing.Binarizer;
import com.google.zxing.BinaryBitmap;
import com.google.zxing.DecodeHintType;
import com.google.zxing.PlanarYUVLuminanceSource;
import com.google.zxing.ReaderException;
import com.google.zxing.common.GlobalHistogramBinarizer;
import com.google.zxing.common.HybridBinarizer;
import com.google.zxing.qrcode.QRCodeReader;
import java.util.Map;

/** Finds a QR code in a greyscale picture. */
final class Qr {
    /** Null if there is none. */
    static String read(byte[] grey, int rowLength, int width, int height) {
        String text = look(grey, rowLength, width, height);
        if (text != null) return text;
        // Averaging blocks of pixels evens out the grain of a dark or blurry picture.
        for (int size = 2; size <= 3 && text == null; size++) {
            int w = width / size, h = height / size;
            byte[] small = new byte[w * h];
            for (int y = 0; y < h; y++) for (int x = 0; x < w; x++) {
                int sum = 0;
                for (int dy = 0; dy < size; dy++) for (int dx = 0; dx < size; dx++) sum += grey[(y * size + dy) * rowLength + x * size + dx] & 0xFF;
                small[y * w + x] = (byte) (sum / (size * size));
            }
            text = look(small, w, w, h);
        }
        return text;
    }

    private static String look(byte[] grey, int rowLength, int width, int height) {
        PlanarYUVLuminanceSource picture = new PlanarYUVLuminanceSource(grey, rowLength, height, 0, 0, width, height, false);
        // The first copes with uneven light, the second with blur.
        for (Binarizer binarizer : new Binarizer[] {new HybridBinarizer(picture), new GlobalHistogramBinarizer(picture)}) {
            try { return new QRCodeReader().decode(new BinaryBitmap(binarizer), Map.of(DecodeHintType.TRY_HARDER, true)).getText(); }
            catch (ReaderException e) { /* try the next way */ }
        }
        return null;
    }
}
