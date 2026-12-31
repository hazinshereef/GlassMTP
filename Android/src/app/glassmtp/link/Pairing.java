package app.glassmtp.link;

import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.IOException;
import java.security.SecureRandom;

/** Gives a Mac that knew the one-time code a secret of its own. */
final class Pairing {
    /** Letters and digits that are hard to mix up. 16 of them are 80 bits, too many to guess. */
    private static final String LETTERS = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789";

    /** Asks whether to link this Mac, and keeps its secret if so. */
    interface Save { boolean mac(byte[] id, String name, byte[] secret); }

    static String newCode() {
        SecureRandom random = new SecureRandom();
        StringBuilder code = new StringBuilder();
        for (int i = 0; i < 16; i++) code.append(LETTERS.charAt(random.nextInt(LETTERS.length())));
        return code.toString();
    }

    /** The one-time code in the Mac's QR code, or null for any other text. */
    static String fromQr(String text) {
        return text != null && text.matches("GLASSMTP1:[A-Z2-9]{26}") ? text.substring(10) : null;
    }

    static void serve(DataInputStream in, DataOutputStream out, Save save) throws IOException {
        byte[] id = new byte[16], secret = new byte[32];
        in.readFully(id);
        String name = in.readUTF();
        if (java.util.Arrays.equals(id, new byte[16])) return;
        new SecureRandom().nextBytes(secret);
        // The name comes from the other side, so it may contain anything.
        name = name.replaceAll("[\\p{C}\\s]+", " ").trim();
        if (!save.mac(id, name.substring(0, Math.min(name.length(), 60)), secret)) return;
        out.write(secret);
        out.flush();
    }
}
