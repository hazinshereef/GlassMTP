package app.glassmtp.link;

import java.io.File;
import java.io.FileInputStream;
import java.nio.charset.StandardCharsets;
import java.security.KeyStore;
import java.util.Arrays;
import java.util.HexFormat;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;
import javax.net.ssl.KeyManagerFactory;
import javax.net.ssl.SSLContext;

/** The phone app's server on a Mac, for GlassMTP's tests: folder, keystore, one-time code. Prints its port. */
final class TestPhone {
    public static void main(String[] args) throws Exception {
        KeyStore store = KeyStore.getInstance("PKCS12");
        char[] password = "glassmtp".toCharArray();
        try (FileInputStream file = new FileInputStream(args[1])) { store.load(file, password); }
        KeyManagerFactory keys = KeyManagerFactory.getInstance("PKIX");
        keys.init(store, password);
        SSLContext tls = SSLContext.getInstance("TLS");
        tls.init(keys.getKeyManagers(), null, null);
        String code = args[2];
        Map<String, byte[]> macs = new ConcurrentHashMap<>();
        byte[] certificate = store.getCertificate(store.aliases().nextElement()).getEncoded();
        Responder.Host host = new Responder.Host() {
            public String name() { return "Test phone"; }
            public String maker() { return "Test"; }
            public String model() { return "JVM"; }
            public String version() { return "16"; }
            public int battery() { return 77; }
            public byte[] thumbnail(File file) { return file.getName().endsWith(".jpg") ? new byte[] {1, 2, 3} : null; }
            public void busy(int seconds) {}
            public void changed(File file) {}
        };
        Server server = new Server(tls, certificate, 0, mac ->
            Arrays.equals(mac, new byte[16]) ? code.getBytes(StandardCharsets.US_ASCII) : macs.get(HexFormat.of().formatHex(mac)), (channel, id, socket, in, out) -> {
            if (channel == Server.PAIR) {
                // Stands in for the user, who doesn't know this one.
                Pairing.serve(in, out, (mac, name, secret) -> !name.equals("Stranger") && macs.put(HexFormat.of().formatHex(mac), secret) == null);
                return;
            }
            if (channel == Server.FILES) {
                new Responder(List.of(new Responder.Root("Internal storage", new File(args[0]))), host, in, out).serve();
                return;
            }
            out.write("{\"type\":\"hello\",\"files\":true,\"notifications\":true,\"messages\":true,\"editMessages\":true,\"editContacts\":true,\"sims\":true}\n".getBytes(StandardCharsets.UTF_8));
            out.write("{\"type\":\"notification\",\"id\":\"a\",\"app\":\"Chat\",\"title\":\"Sam\",\"text\":\"Hi é\",\"time\":1780000000000,\"canReply\":true,\"canDismiss\":true,\"actions\":[\"Mute\"]}\n".getBytes(StandardCharsets.UTF_8));
            out.write("{\"type\":\"contacts\",\"list\":[{\"id\":1,\"name\":\"Zoë\",\"phones\":[{\"label\":\"Mobile\",\"value\":\"+1 555 0100\"}],\"emails\":[]},{\"id\":2,\"name\":\"adam b\",\"phones\":[],\"emails\":[{\"label\":\"Home\",\"value\":\"a@b.example\"}]}]}\n".getBytes(StandardCharsets.UTF_8));
            out.write("{\"type\":\"conversations\",\"list\":[{\"thread\":7,\"address\":\"+123\",\"name\":\"Zo\u00eb\",\"text\":\"Hi\",\"time\":1780000000000,\"unread\":2,\"sim\":5}]}\n".getBytes(StandardCharsets.UTF_8));
            out.write("{\"type\":\"sims\",\"list\":[{\"id\":5,\"slot\":2,\"name\":\"Work\",\"carrier\":\"B\",\"hasService\":true,\"level\":3,\"network\":\"4G\",\"roaming\":false,\"isDefault\":false},{\"id\":3,\"slot\":1,\"name\":\"\",\"carrier\":\"A\",\"hasService\":false,\"level\":0,\"network\":\"\",\"roaming\":false,\"isDefault\":true}]}\n".getBytes(StandardCharsets.UTF_8));
            out.write("{\"type\":\"ready\"}\n".getBytes(StandardCharsets.UTF_8));
            out.flush();
            // Answers each request by naming it, so the tests can see it arrived.
            for (String line; (line = Server.line(in)) != null; ) {
                String text = line.replace("\\", "\\\\").replace("\"", "\\\"");
                out.write(("{\"type\":\"error\",\"text\":\"" + text + "\"}\n").getBytes(StandardCharsets.UTF_8));
                out.flush();
            }
        }, address -> true);
        System.out.println(server.port());
        System.out.flush();
        // Ends with the test that started it.
        new Thread(server::run).start();
        while (System.in.read() >= 0) { }
        System.exit(0);
    }
}
