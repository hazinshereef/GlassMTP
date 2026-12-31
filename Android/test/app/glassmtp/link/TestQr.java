package app.glassmtp.link;

import java.nio.file.Files;
import java.nio.file.Path;

/** Reads the code from raw greyscale pictures: width, height, then files. Prints one line for each. */
final class TestQr {
    public static void main(String[] args) throws Exception {
        int width = Integer.parseInt(args[0]), height = Integer.parseInt(args[1]);
        for (int i = 2; i < args.length; i++) System.out.println(Pairing.fromQr(Qr.read(Files.readAllBytes(Path.of(args[i])), width, width, height)));
    }
}
