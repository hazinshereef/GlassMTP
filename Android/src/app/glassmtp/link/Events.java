package app.glassmtp.link;

import android.content.Context;
import android.os.Environment;
import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.IOException;
import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.util.Set;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import org.json.JSONException;
import org.json.JSONObject;

/** Notifications and messages, as one JSON object per line in both directions. */
final class Events {
    private static final Set<Events> connected = ConcurrentHashMap.newKeySet();

    private final Context context;
    private final Socket socket;
    private final DataOutputStream out;
    private final ExecutorService sender = Executors.newSingleThreadExecutor();

    private Events(Context context, Socket socket, DataOutputStream out) {
        this.context = context;
        this.socket = socket;
        this.out = out;
    }

    static JSONObject make(String type, Object... pairs) {
        try {
            JSONObject event = new JSONObject().put("type", type);
            for (int i = 0; i < pairs.length; i += 2) event.put((String) pairs[i], pairs[i + 1]);
            return event;
        } catch (JSONException e) { throw new IllegalArgumentException(e); }
    }

    static void sendToAll(JSONObject event) { for (Events mac : connected) mac.send(event); }
    static boolean hasMac() { return !connected.isEmpty(); }

    static JSONObject hello(Context context) {
        return make("hello", "files", Environment.isExternalStorageManager(), "notifications", Notifications.isAllowed(context),
            "messages", Messages.isAllowed(context), "contacts", Contacts.isAllowed(context),
            "editMessages", Messages.canEdit(context), "editContacts", Contacts.canEdit(context), "sims", Sims.isAllowed(context),
            "wifiDebugging", Debugging.isAllowed(context));
    }

    private void send(JSONObject event) {
        byte[] line = (event + "\n").getBytes(StandardCharsets.UTF_8);
        try {
            sender.execute(() -> {
                try {
                    out.write(line);
                    out.flush();
                } catch (IOException e) {
                    try { socket.close(); } catch (IOException ignored) { /* already closed */ }
                }
            });
        } catch (java.util.concurrent.RejectedExecutionException e) { /* the Mac has just left */ }
    }

    static void serve(Context context, Socket socket, DataInputStream in, DataOutputStream out) throws IOException {
        Events mac = new Events(context, socket, out);
        try {
            mac.send(hello(context));
            connected.add(mac);
            Sims sims = LinkService.sims();
            if (sims != null) mac.send(sims.current());
            for (JSONObject notification : Notifications.current()) mac.send(notification);
            mac.send(make("ready"));
            for (String line; (line = Server.line(in)) != null; ) {
                try { mac.answer(new JSONObject(line)); }
                catch (JSONException e) { throw new IOException(e); }
                catch (RuntimeException e) {
                    // For example, a permission that was just taken away.
                    mac.send(make("error", "text", "Your phone couldn't do that."));
                }
            }
        } finally {
            connected.remove(mac);
            mac.sender.shutdownNow();
            if (!hasMac()) Debugging.set(context, false);
        }
    }

    private void answer(JSONObject request) throws JSONException {
        switch (request.getString("type")) {
            case "ping": send(make("pong")); break;
            case "hello": send(hello(context)); break;
            case "wifiDebugging": Debugging.set(context, request.getBoolean("isOn")); break;
            case "dismiss": Notifications.dismiss(request.getString("id")); break;
            case "dismissAll": Notifications.dismissAll(); break;
            case "snooze": Notifications.snooze(request.getString("id"), request.getLong("minutes")); break;
            case "press":
                if (!Notifications.press(request.getString("id"), request.getString("action")))
                    send(make("error", "text", "That didn't work. The notification has changed or is no longer on your phone."));
                break;
            case "reply":
                if (!Notifications.reply(context, request.getString("id"), request.getString("text")))
                    send(make("error", "text", "Your reply wasn't sent. The notification is no longer on your phone."));
                break;
            case "contacts": send(Contacts.all(context)); break;
            case "conversations": send(Messages.conversations(context)); break;
            case "messages": send(Messages.thread(context, request.getLong("thread"), request.getInt("limit"))); break;
            case "read": {
                long thread = request.getLong("thread");
                if (!Messages.markRead(context, thread)) send(make("readFailed", "thread", thread));
                break;
            }
            case "deleteMessages":
                if (!Messages.delete(context, request.getLong("thread"), request.getLong("message")))
                    send(make("error", "text", "Your phone didn't delete that."));
                break;
            case "saveContact": case "deleteContact": {
                String problem = request.getString("type").equals("saveContact") ? Contacts.save(context, request) : Contacts.delete(context, request);
                if (problem != null) send(make("error", "text", problem));
                // Also after a problem, because the Mac may have an old list.
                send(Contacts.all(context));
                break;
            }
            case "send":
                if (!Messages.send(context, request.getString("to"), request.getString("text"), request.optInt("sim", -1)))
                    send(make("error", "text", "Your message wasn't sent. The SIM you chose isn't on in your phone."));
                break;
            default: break;
        }
    }
}
