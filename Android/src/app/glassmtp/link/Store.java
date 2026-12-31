package app.glassmtp.link;

import android.content.Context;
import android.content.SharedPreferences;
import android.os.SystemClock;
import java.nio.charset.StandardCharsets;
import java.util.Arrays;
import java.util.HexFormat;
import java.util.Map;
import java.util.TreeMap;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.TimeoutException;

/** The linked Macs, in this app's private storage, and the one-time code, only in memory. */
final class Store {
    private static final long CODE_LIFE = 5 * 60_000;
    private static String code;
    private static long codeEnds;
    private static boolean isScanned;

    private static SharedPreferences macs(Context context) { return context.getSharedPreferences("macs", Context.MODE_PRIVATE); }

    static synchronized String newCode() {
        code = Pairing.newCode();
        codeEnds = SystemClock.elapsedRealtime() + CODE_LIFE;
        isScanned = false;
        return code;
    }
    /** Lets the Mac that showed this QR code link. False if the text is something else. */
    static synchronized boolean accept(String text) {
        String scanned = Pairing.fromQr(text);
        if (scanned == null) return false;
        code = scanned;
        codeEnds = SystemClock.elapsedRealtime() + 60_000;
        isScanned = true;
        return true;
    }
    static synchronized boolean isScanned() { return isScanned; }
    /** Null once used or after five minutes. */
    static synchronized String code() {
        if (SystemClock.elapsedRealtime() > codeEnds) code = null;
        return code;
    }

    static byte[] secret(Context context, byte[] id) {
        if (Arrays.equals(id, new byte[16])) {
            String current = code();
            return current == null ? null : current.getBytes(StandardCharsets.US_ASCII);
        }
        String saved = macs(context).getString(HexFormat.of().formatHex(id), null);
        return saved == null ? null : HexFormat.of().parseHex(saved.substring(0, 64));
    }

    /** A Mac that knew the code, waiting for the user to confirm it. */
    static final class Request {
        final String name;
        final CompletableFuture<Boolean> answer = new CompletableFuture<>();
        Request(String name) { this.name = name; }
    }
    private static volatile Request request;
    static Request request() { return request; }

    /** Waits for the user. The code is used up either way. */
    static boolean link(Context context, byte[] id, String name, byte[] secret) {
        Request mine = new Request(name);
        synchronized (Store.class) {
            // One question at a time, so that a yes always goes to the Mac on the screen.
            if (code() == null || request != null) return false;
            code = null;
            request = mine;
        }
        try {
            if (!mine.answer.get(60, TimeUnit.SECONDS)) return false;
            add(context, id, name, secret);
            return true;
        } catch (InterruptedException | ExecutionException | TimeoutException e) { return false; }
        finally { request = null; }
    }

    private static synchronized void add(Context context, byte[] id, String name, byte[] secret) {
        macs(context).edit().putString(HexFormat.of().formatHex(id), HexFormat.of().formatHex(secret) + name).commit();
    }
    static void remove(Context context, String id) { macs(context).edit().remove(id).commit(); }

    /** Names by id. */
    static Map<String, String> all(Context context) {
        Map<String, String> names = new TreeMap<>();
        macs(context).getAll().forEach((id, value) -> names.put(id, ((String) value).substring(64)));
        return names;
    }

    /** Whether there is anyone to listen for. */
    static boolean isNeeded(Context context) { return isOn(context) && (code() != null || request != null || !macs(context).getAll().isEmpty()); }
    static boolean isOn(Context context) { return context.getSharedPreferences("settings", Context.MODE_PRIVATE).getBoolean("on", true); }
    static void setOn(Context context, boolean on) {
        context.getSharedPreferences("settings", Context.MODE_PRIVATE).edit().putBoolean("on", on).commit();
    }
}
