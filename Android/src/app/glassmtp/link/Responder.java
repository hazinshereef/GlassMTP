package app.glassmtp.link;

import java.io.ByteArrayOutputStream;
import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.RandomAccessFile;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.text.ParseException;
import java.text.SimpleDateFormat;
import java.util.Date;
import java.util.HashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;

/**
 * Answers the file commands (MTP) that GlassMTP also uses over the cable. Plain Java, so the tests can run it on a Mac.
 *
 * What the Mac sends is split like USB transfers: a length and that many bytes, where a transfer ends with one that isn't
 * a multiple of 512. A length of -1 cancels the transfer.
 */
final class Responder {
    interface Host {
        String name();
        String maker();
        String model();
        String version();
        int battery();
        /** A small JPEG, or null. */
        byte[] thumbnail(File file);
        /** Something is being done, or may follow within this time. Replaces the time given before. */
        void busy(int seconds);
        /** The file was added, removed or renamed. */
        void changed(File file);
    }

    static final class Root {
        final String name;
        final File folder;
        Root(String name, File folder) { this.name = name; this.folder = folder; }
    }

    private static final int OK = 0x2001, FAILED = 0x2002, UNSUPPORTED = 0x2005, BAD_STORAGE = 0x2008, BAD_HANDLE = 0x2009,
        FULL = 0x200C, READ_ONLY = 0x200E, NO_THUMBNAIL = 0x2010, CANCELLED = 0x201F;
    private static final int FOLDER = 0x3001, FILE = 0x3000, ALL = -1, PACKET = 512, MAX_FRAME = 4 << 20;

    private final List<Root> roots;
    private final Host host;
    private final DataInputStream in;
    private final DataOutputStream out;
    private final Map<Integer, File> files = new HashMap<>();
    private final Map<File, Integer> handles = new HashMap<>();
    private final SimpleDateFormat dates = new SimpleDateFormat("yyyyMMdd'T'HHmmss", Locale.US);
    private int nextHandle = 1;
    private int transaction;
    // The file announced by SendObjectInfo, waiting for its contents.
    private File incoming;
    private long incomingDate;

    Responder(List<Root> roots, Host host, DataInputStream in, DataOutputStream out) {
        this.roots = roots;
        this.host = host;
        this.in = in;
        this.out = out;
    }

    void serve() throws IOException {
        while (true) {
            byte[] frame = frame();
            if (frame == null || frame.length == 0) continue;
            ByteBuffer command = little(frame);
            if (frame.length < 12 || command.getInt() != frame.length || command.getShort() != 1) throw new IOException("bad command");
            int op = command.getShort() & 0xFFFF;
            transaction = command.getInt();
            int[] params = new int[5];
            for (int i = 0; i < 5 && command.remaining() >= 4; i++) params[i] = command.getInt();
            answer(op, params);
            out.flush();
            // An idle Mac still asks now and then, which shouldn't keep the phone awake.
            host.busy(2);
        }
    }

    // Answers

    private void answer(int op, int[] p) throws IOException {
        Data data = new Data();
        switch (op) {
            case 0x1001:
                data.u16(100).u32(6).u16(100).text("microsoft.com: 1.0; android.com: 1.0;").u16(0);
                data.list(0x1001, 0x1002, 0x1003, 0x1004, 0x1005, 0x1007, 0x1008, 0x100A, 0x100B, 0x100C, 0x100D, 0x1015, 0x95C1, 0x9803, 0x9804, 0x9805);
                data.list().list(0x5001, 0xD402).list().list();
                data.text(host.maker()).text(host.model()).text(host.version()).text("");
                send(op, data);
                break;
            case 0x1002: case 0x1003: reply(OK); break;
            case 0x1004:
                data.u32(roots.size());
                for (int i = 0; i < roots.size(); i++) data.u32(storage(i));
                send(op, data);
                break;
            case 0x1005: {
                Root root = root(p[0]);
                if (root == null) { reply(BAD_STORAGE); break; }
                data.u16(3).u16(2).u16(0).u64(root.folder.getTotalSpace()).u64(root.folder.getUsableSpace()).u32(-1).text(root.name).text("");
                send(op, data);
                break;
            }
            case 0x1007: {
                File folder = folder(p[0], p[2]);
                if (folder == null) { reply(BAD_HANDLE); break; }
                File[] children = children(folder);
                data.u32(children.length);
                for (File child : children) data.u32(handle(child));
                send(op, data);
                break;
            }
            case 0x1008: {
                File file = existing(p[0]);
                if (file == null) { reply(BAD_HANDLE); break; }
                long size = file.isDirectory() ? 0 : file.length();
                data.u32(storage(rootOf(file))).u16(file.isDirectory() ? FOLDER : FILE).u16(0).u32((int) Math.min(size, 0xFFFF_FFFFL));
                data.zeros(26).u32(parent(file)).zeros(10);
                data.text(file.getName()).text("").text(dates.format(new Date(file.lastModified()))).text("");
                send(op, data);
                break;
            }
            case 0x100A: {
                File file = existing(p[0]);
                byte[] image = file == null || file.isDirectory() ? null : host.thumbnail(file);
                if (image == null) { reply(NO_THUMBNAIL); break; }
                data.bytes(image);
                send(op, data);
                break;
            }
            case 0x100B: {
                File file = existing(p[0]);
                if (file == null || isRoot(file)) { reply(BAD_HANDLE); break; }
                boolean gone = delete(file);
                if (gone) forget(file);
                host.changed(file);
                reply(gone ? OK : READ_ONLY);
                break;
            }
            case 0x100C: announce(p); break;
            case 0x100D: receive(); break;
            case 0x1015:
                if (p[0] == 0x5001) data.u8(host.battery());
                else if (p[0] == 0xD402) data.text(host.name());
                else { reply(UNSUPPORTED); break; }
                send(op, data);
                break;
            case 0x95C1: read(op, p); break;
            case 0x9803: {
                File file = existing(p[0]);
                if (file == null || p[1] != 0xDC04) { reply(BAD_HANDLE); break; }
                send(op, data.u64(file.length()));
                break;
            }
            case 0x9804: rename(p); break;
            case 0x9805: {
                File folder = existing(p[0]);
                if (folder == null || p[2] != ALL) { reply(folder == null ? BAD_HANDLE : UNSUPPORTED); break; }
                File[] children = children(folder);
                data.u32(children.length * 4);
                for (File file : children) {
                    int handle = handle(file);
                    boolean isFolder = file.isDirectory();
                    data.u32(handle).u16(0xDC02).u16(4).u16(isFolder ? FOLDER : FILE);
                    data.u32(handle).u16(0xDC04).u16(8).u64(isFolder ? 0 : file.length());
                    data.u32(handle).u16(0xDC07).u16(0xFFFF).text(file.getName());
                    data.u32(handle).u16(0xDC09).u16(0xFFFF).text(dates.format(new Date(file.lastModified())));
                }
                send(op, data);
                break;
            }
            default: reply(UNSUPPORTED);
        }
    }

    private void read(int op, int[] p) throws IOException {
        File file = existing(p[0]);
        if (file == null || file.isDirectory()) { reply(BAD_HANDLE); return; }
        long offset = (p[1] & 0xFFFF_FFFFL) | ((long) p[2] << 32);
        try (RandomAccessFile input = new RandomAccessFile(file, "r")) {
            long left = Math.max(0, Math.min(Math.min(p[3] & 0xFFFF_FFFFL, 16 << 20), offset < 0 ? 0 : input.length() - offset));
            if (left > 0) input.seek(offset);
            header(12 + (int) left, 2, op);
            byte[] buffer = new byte[1 << 16];
            while (left > 0) {
                // A file that shrinks here ends the connection, because the Mac was promised more.
                int count = input.read(buffer, 0, (int) Math.min(buffer.length, left));
                if (count < 0) throw new IOException("file changed");
                out.write(buffer, 0, count);
                left -= count;
            }
        } catch (java.io.FileNotFoundException e) { reply(READ_ONLY); return; }
        reply(OK);
    }

    private void announce(int[] p) throws IOException {
        ByteBuffer info = little(payload());
        incoming = null;
        if (info.remaining() < 53) { reply(FAILED); return; }
        info.getInt();
        int format = info.getShort() & 0xFFFF;
        info.getShort();
        long size = info.getInt() & 0xFFFF_FFFFL;
        info.position(info.position() + 40);
        String name = text(info);
        text(info);
        String date = text(info);
        File folder = folder(p[0], p[1]);
        if (folder == null) { reply(BAD_HANDLE); return; }
        if (!isSafe(name)) { reply(FAILED); return; }
        File file = new File(folder, name);
        if (file.exists()) { reply(FAILED); return; }
        if (format == FOLDER) {
            if (!file.mkdir()) { reply(READ_ONLY); return; }
            host.changed(file);
        } else {
            if (size > folder.getUsableSpace()) { reply(FULL); return; }
            incoming = file;
            try { incomingDate = dates.parse(date).getTime(); } catch (ParseException e) { incomingDate = 0; }
        }
        reply(OK, p[0], p[1], handle(file));
    }

    private void receive() throws IOException {
        File file = incoming;
        incoming = null;
        boolean done = false, cancelled = false, failed = file == null;
        FileOutputStream output = null;
        try {
            if (!failed) try { output = new FileOutputStream(file); } catch (IOException e) { failed = true; }
            long left = -1;
            for (boolean first = true; ; first = false) {
                byte[] piece = frame();
                if (piece == null) { cancelled = true; break; }
                int skip = 0;
                if (first) {
                    if (piece.length < 12) throw new IOException("bad data");
                    left = little(piece).getInt() & 0xFFFF_FFFFL;
                    left = left == 0xFFFF_FFFFL ? -1 : left - 12;
                    skip = 12;
                }
                // After a failure, the rest is still read so that the next command starts in the right place.
                if (!failed) try { output.write(piece, skip, piece.length - skip); } catch (IOException e) { failed = true; }
                if (left >= 0) left -= piece.length - skip;
                if (piece.length % PACKET != 0 || piece.length == 0) break;
            }
            if (left > 0) failed = true;
            if (output != null) try { output.close(); } catch (IOException e) { failed = true; }
            done = !failed && !cancelled;
        } finally {
            // Also when the connection drops: never leave half a file behind.
            if (!done && file != null) {
                if (output != null) try { output.close(); } catch (IOException e) { /* being deleted */ }
                file.delete();
            }
        }
        if (done) {
            if (incomingDate > 0) file.setLastModified(incomingDate);
            host.changed(file);
        }
        reply(cancelled ? CANCELLED : done ? OK : FULL);
    }

    private void rename(int[] p) throws IOException {
        String name = text(little(payload()));
        File file = existing(p[0]);
        if (file == null || isRoot(file)) { reply(BAD_HANDLE); return; }
        File target = new File(file.getParentFile(), name);
        // Changing only capitals finds the file itself on a phone's storage.
        if (p[1] != 0xDC07 || !isSafe(name) || (target.exists() && !name.equalsIgnoreCase(file.getName()))) { reply(FAILED); return; }
        if (!file.renameTo(target)) { reply(READ_ONLY); return; }
        String old = file.getPath() + "/";
        for (Map.Entry<Integer, File> entry : files.entrySet()) {
            String path = entry.getValue().getPath();
            if (entry.getValue().equals(file)) entry.setValue(target);
            else if (path.startsWith(old)) entry.setValue(new File(target, path.substring(old.length())));
        }
        handles.clear();
        for (Map.Entry<Integer, File> entry : files.entrySet()) handles.put(entry.getValue(), entry.getKey());
        host.changed(file);
        host.changed(target);
        reply(OK);
    }

    // Files

    private static int storage(int index) { return (index + 1) << 16 | 1; }
    private Root root(int storage) {
        int index = (storage >>> 16) - 1;
        return index >= 0 && index < roots.size() ? roots.get(index) : null;
    }
    private boolean isRoot(File file) {
        for (Root root : roots) if (root.folder.equals(file)) return true;
        return false;
    }
    private int rootOf(File file) {
        for (int i = 0; i < roots.size(); i++) if (file.getPath().startsWith(roots.get(i).folder.getPath() + "/")) return i;
        return 0;
    }
    private File existing(int handle) {
        File file = files.get(handle);
        return file != null && file.exists() ? file : null;
    }
    private File folder(int storage, int handle) {
        if (handle == ALL || handle == 0) {
            Root root = root(storage);
            return root == null ? null : root.folder;
        }
        File file = existing(handle);
        return file != null && file.isDirectory() ? file : null;
    }
    private int parent(File file) {
        File folder = file.getParentFile();
        return folder == null || isRoot(folder) ? 0 : handle(folder);
    }
    private int handle(File file) {
        Integer known = handles.get(file);
        if (known != null) return known;
        files.put(nextHandle, file);
        handles.put(file, nextHandle);
        return nextHandle++;
    }
    /** Empty for a folder Android keeps private. Links are left out, so nothing outside the storage can be reached. */
    private static File[] children(File folder) {
        File[] all = folder.listFiles(file -> !Files.isSymbolicLink(file.toPath()));
        return all == null ? new File[0] : all;
    }
    private static boolean delete(File file) {
        if (file.isDirectory() && !Files.isSymbolicLink(file.toPath())) {
            File[] all = file.listFiles();
            if (all != null) for (File child : all) if (!delete(child)) return false;
        }
        return file.delete();
    }
    private void forget(File gone) {
        String inside = gone.getPath() + "/";
        handles.keySet().removeIf(file -> file.equals(gone) || file.getPath().startsWith(inside));
        files.values().removeIf(file -> file.equals(gone) || file.getPath().startsWith(inside));
    }
    private static boolean isSafe(String name) {
        return !name.isEmpty() && !name.equals(".") && !name.equals("..") && name.indexOf('/') < 0 && name.indexOf('\0') < 0;
    }

    // Messages

    private static ByteBuffer little(byte[] bytes) { return ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN); }

    /** Null means cancel. */
    private byte[] frame() throws IOException {
        int length = Integer.reverseBytes(in.readInt());
        if (length == -1) return null;
        if (length < 0 || length > MAX_FRAME) throw new IOException("bad frame");
        byte[] bytes = new byte[length];
        in.readFully(bytes);
        host.busy(10);
        return bytes;
    }

    /** The data that goes with a command, for commands where it is small. */
    private byte[] payload() throws IOException {
        ByteArrayOutputStream all = new ByteArrayOutputStream();
        while (true) {
            byte[] piece = frame();
            if (piece == null || all.size() > 1 << 16) throw new IOException("bad data");
            all.write(piece);
            if (piece.length % PACKET != 0 || piece.length == 0) break;
        }
        if (all.size() < 12) throw new IOException("bad data");
        return java.util.Arrays.copyOfRange(all.toByteArray(), 12, all.size());
    }

    private static String text(ByteBuffer from) throws IOException {
        if (!from.hasRemaining()) return "";
        int bytes = (from.get() & 0xFF) * 2;
        if (bytes > from.remaining()) throw new IOException("bad text");
        byte[] units = new byte[bytes];
        from.get(units);
        String text = new String(units, StandardCharsets.UTF_16LE);
        return text.endsWith("\0") ? text.substring(0, text.length() - 1) : text;
    }

    private void header(int length, int type, int code) throws IOException {
        out.write(new Data().u32(length).u16(type).u16(code).u32(transaction).toByteArray());
    }
    private void send(int op, Data data) throws IOException {
        header(12 + data.size(), 2, op);
        data.writeTo(out);
        reply(OK);
    }
    private void reply(int code, int... params) throws IOException {
        header(12 + params.length * 4, 3, code);
        Data data = new Data();
        for (int param : params) data.u32(param);
        data.writeTo(out);
    }

    private static final class Data extends ByteArrayOutputStream {
        Data u8(int value) { write(value); return this; }
        Data u16(int value) { return u8(value).u8(value >> 8); }
        Data u32(int value) { return u16(value).u16(value >> 16); }
        Data u64(long value) { return u32((int) value).u32((int) (value >> 32)); }
        Data zeros(int count) { for (int i = 0; i < count; i++) write(0); return this; }
        Data bytes(byte[] value) { write(value, 0, value.length); return this; }
        Data list(int... values) {
            u32(values.length);
            for (int value : values) u16(value);
            return this;
        }
        /** At most 254 characters, the longest MTP can carry. */
        Data text(String value) {
            if (value.isEmpty()) return u8(0);
            String cut = value.length() > 254 ? value.substring(0, 254) : value;
            return u8(cut.length() + 1).bytes(cut.getBytes(StandardCharsets.UTF_16LE)).u16(0);
        }
    }
}
