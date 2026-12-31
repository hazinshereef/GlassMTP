package app.glassmtp.link;

import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.IOException;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.Socket;
import java.security.GeneralSecurityException;
import java.security.MessageDigest;
import java.security.SecureRandom;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.util.concurrent.Executors;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.Semaphore;
import java.util.concurrent.TimeUnit;
import java.util.function.Predicate;
import javax.crypto.Mac;
import javax.crypto.spec.SecretKeySpec;
import javax.net.ssl.SSLContext;
import javax.net.ssl.SSLServerSocket;
import javax.net.ssl.SSLSocket;

/**
 * Accepts encrypted connections from linked Macs. Plain Java, so the tests can run it on a Mac.
 *
 * The certificate is self-signed, so TLS alone doesn't prove who is there. Both sides then prove they know the shared
 * secret, over this exact certificate, so nobody in between can pass the proof along. A new Mac uses an id of zeros and the
 * one-time code from the phone's screen as the secret, and can then only ask for a secret of its own.
 */
final class Server {
    static final int PORT = 47800;
    static final byte FILES = 1, EVENTS = 2, PAIR = 3;
    private static final byte[] HELLO = {'G', 'M', 'T', 'P', '1', '\n'};

    interface Keys { /** The secret shared with this Mac, or null. An id of zeros asks for the one-time code. */ byte[] forMac(byte[] id); }
    interface Handler { void serve(byte channel, byte[] id, Socket socket, DataInputStream in, DataOutputStream out) throws IOException; }

    private final SSLServerSocket socket;
    private final byte[] fingerprint;
    private final Keys keys;
    private final Handler handler;
    private static final int MOST_LOGINS = 32, MOST_LOGINS_EACH = 4, LOGIN_SECONDS = 10;
    private final Predicate<InetAddress> isShared;
    private final Semaphore slots = new Semaphore(16);
    /** Connections that haven't proved who they are yet, oldest first. They never take a place from a linked Mac. */
    private final List<Socket> logins = new ArrayList<>();
    /** Closing may wait for the other side, so it never happens on the thread that accepts connections. */
    private final ScheduledExecutorService closer = Executors.newSingleThreadScheduledExecutor(work -> {
        Thread thread = new Thread(work, "closer");
        thread.setDaemon(true);
        return thread;
    });
    private final java.util.Set<Socket> open = java.util.concurrent.ConcurrentHashMap.newKeySet();

    /** `isShared` tells whether to answer on this address of the phone. */
    Server(SSLContext tls, byte[] certificate, int port, Keys keys, Handler handler, Predicate<InetAddress> isShared) throws IOException, GeneralSecurityException {
        this.keys = keys;
        this.handler = handler;
        this.isShared = isShared;
        fingerprint = MessageDigest.getInstance("SHA-256").digest(certificate);
        socket = (SSLServerSocket) tls.getServerSocketFactory().createServerSocket();
        socket.setReuseAddress(true);
        socket.setEnabledProtocols(new String[] {"TLSv1.3"});
        socket.bind(new InetSocketAddress(port));
    }

    int port() { return socket.getLocalPort(); }

    /** Runs until closed. */
    void run() {
        while (!socket.isClosed()) {
            Socket client;
            try { client = socket.accept(); } catch (IOException e) {
                if (socket.isClosed()) return;
                try { Thread.sleep(200); } catch (InterruptedException interrupted) { return; }
                continue;
            }
            if (!isNearby(client.getInetAddress()) || !isShared.test(client.getLocalAddress())) { close(client); continue; }
            open.add(client);
            admit(client);
            Thread thread = new Thread(() -> {
                try { talk((SSLSocket) client); } catch (IOException | GeneralSecurityException | RuntimeException e) {
                    // The other side left, or isn't a linked Mac.
                } finally {
                    close(client);
                    open.remove(client);
                    finishLogin(client);
                }
            }, "link");
            thread.start();
        }
    }

    /** A flood of strangers pushes out its own oldest connection, and never stops a Mac from connecting. */
    private void admit(Socket client) {
        synchronized (logins) {
            List<Socket> same = logins.stream().filter(other -> client.getInetAddress().equals(other.getInetAddress())).toList();
            Socket oldest = same.size() >= MOST_LOGINS_EACH ? same.get(0) : logins.size() >= MOST_LOGINS ? logins.get(0) : null;
            if (oldest != null) {
                logins.remove(oldest);
                closer.execute(() -> close(oldest));
            }
            logins.add(client);
        }
        closer.schedule(() -> { if (finishLogin(client)) close(client); }, LOGIN_SECONDS, TimeUnit.SECONDS);
    }
    /** False if it was already over. */
    private boolean finishLogin(Socket client) { synchronized (logins) { return logins.remove(client); } }

    /** Only the local network, never the internet. */
    static boolean isNearby(InetAddress address) {
        return address.isSiteLocalAddress() || address.isLinkLocalAddress() || address.isLoopbackAddress()
            || (address.getAddress().length == 16 && (address.getAddress()[0] & 0xFE) == 0xFC);
    }

    /** Drops every connection, for example after a Mac was unlinked. */
    void disconnectAll() { open.forEach(Server::close); }

    void close() {
        try { socket.close(); } catch (IOException e) { /* already closed */ }
        disconnectAll();
        closer.shutdown();
    }

    /** One line, or null at the end. Nothing a Mac asks for comes near a megabyte. */
    static String line(java.io.InputStream in) throws IOException {
        java.io.ByteArrayOutputStream line = new java.io.ByteArrayOutputStream();
        for (int next; (next = in.read()) != '\n'; line.write(next)) {
            if (next < 0) return null;
            if (line.size() == 1 << 20) throw new IOException("line too long");
        }
        return line.toString(java.nio.charset.StandardCharsets.UTF_8);
    }

    private static void close(Socket socket) {
        try { socket.close(); } catch (IOException e) { /* already closed */ }
    }

    private void talk(SSLSocket client) throws IOException, GeneralSecurityException {
        client.setSoTimeout(10_000);
        client.setTcpNoDelay(true);
        client.startHandshake();
        DataInputStream in = new DataInputStream(new java.io.BufferedInputStream(client.getInputStream(), 1 << 16));
        DataOutputStream out = new DataOutputStream(new java.io.BufferedOutputStream(client.getOutputStream(), 1 << 16));
        byte[] hello = new byte[HELLO.length], id = new byte[16], theirs = new byte[32], ours = new byte[32];
        in.readFully(hello);
        if (!MessageDigest.isEqual(hello, HELLO)) return;
        in.readFully(id);
        in.readFully(theirs);
        byte[] key = keys.forMac(id);
        out.write(key == null ? 0 : 1);
        if (key == null) { out.flush(); return; }
        new SecureRandom().nextBytes(ours);
        out.write(ours);
        out.write(proof(key, "phone", (byte) 0, id, theirs, ours));
        out.flush();

        byte channel = in.readByte();
        byte[] proof = new byte[32];
        in.readFully(proof);
        if (!MessageDigest.isEqual(proof, proof(key, "mac", channel, id, theirs, ours))) return;
        if (Arrays.equals(id, new byte[16]) != (channel == PAIR)) return;
        if (!finishLogin(client) || !slots.tryAcquire()) return;
        try {
            out.write(1);
            out.flush();
            client.setSoTimeout(180_000);
            handler.serve(channel, id, client, in, out);
        } finally { slots.release(); }
    }

    private byte[] proof(byte[] key, String side, byte channel, byte[] id, byte[] theirs, byte[] ours) throws GeneralSecurityException {
        Mac mac = Mac.getInstance("HmacSHA256");
        mac.init(new SecretKeySpec(key, "HmacSHA256"));
        mac.update(side.getBytes(java.nio.charset.StandardCharsets.US_ASCII));
        mac.update(channel);
        mac.update(fingerprint);
        mac.update(id);
        mac.update(theirs);
        return mac.doFinal(ours);
    }
}
