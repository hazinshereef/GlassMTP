package app.glassmtp.link;

import android.Manifest;
import android.app.AppOpsManager;
import android.app.PendingIntent;
import android.content.ContentUris;
import android.content.ContentValues;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.database.Cursor;
import android.net.Uri;
import android.os.Process;
import android.provider.ContactsContract.PhoneLookup;
import android.provider.Telephony.Sms;
import android.telephony.SmsManager;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.concurrent.atomic.AtomicInteger;
import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

/** Text messages (SMS). Picture messages and RCS chats are not in the part of the phone that apps can read. */
final class Messages {
    static final String[] PERMISSIONS = {Manifest.permission.READ_SMS, Manifest.permission.SEND_SMS, Manifest.permission.READ_CONTACTS};
    private static final int MOST_CONVERSATIONS = 2000, MOST_MESSAGES = 2000;
    private static final AtomicInteger sends = new AtomicInteger();

    static boolean isAllowed(Context context) {
        for (String permission : PERMISSIONS)
            if (context.checkSelfPermission(permission) != PackageManager.PERMISSION_GRANTED) return false;
        return true;
    }

    /**
     * Android only lets the phone's own messages app change messages. Someone with a cable can allow this app too:
     * adb shell appops set app.glassmtp.link WRITE_SMS allow
     */
    static boolean canEdit(Context context) {
        return isAllowed(context) && context.getSystemService(AppOpsManager.class)
            .unsafeCheckOpNoThrow("android:write_sms", Process.myUid(), context.getPackageName()) == AppOpsManager.MODE_ALLOWED;
    }

    /** False if the phone offers no way to do it. */
    static boolean markRead(Context context, long thread) {
        if (!isAllowed(context)) return false;
        String unread = Sms.THREAD_ID + " = ? AND " + Sms.READ + " = 0 AND " + Sms.TYPE + " = " + Sms.MESSAGE_TYPE_INBOX;
        String[] which = {String.valueOf(thread)};
        String address = "";
        ArrayList<String> texts = new ArrayList<>();
        ArrayList<Long> ids = new ArrayList<>();
        try (Cursor row = context.getContentResolver().query(Sms.CONTENT_URI, new String[] {Sms.ADDRESS, Sms.BODY, Sms._ID}, unread, which, null)) {
            while (row != null && row.moveToNext()) {
                if (!row.isNull(0)) address = row.getString(0);
                if (!row.isNull(1)) texts.add(row.getString(1));
                ids.add(row.getLong(2));
            }
            if (row == null || row.getCount() == 0) return true;
        }
        // The messages app hears about it this way, and clears its notification.
        boolean asked = Notifications.markRead(context, Sms.getDefaultSmsPackage(context), name(context, address), address, texts);
        if (!canEdit(context)) return asked;
        ContentValues read = new ContentValues();
        read.put(Sms.READ, 1);
        read.put(Sms.SEEN, 1);
        // One by one: Samsung Messages ignores a change whose address doesn't name a message.
        int changed = 0;
        for (long id : ids) changed += context.getContentResolver().update(ContentUris.withAppendedId(Sms.CONTENT_URI, id), read, null, null);
        return changed > 0 || asked;
    }

    /** Deletes one message, or with id 0 the whole conversation. False if nothing was deleted. */
    static boolean delete(Context context, long thread, long id) {
        if (!canEdit(context)) return false;
        String[] which = {String.valueOf(thread)};
        ArrayList<Long> ids = new ArrayList<>();
        if (id != 0) ids.add(id);
        else try (Cursor row = context.getContentResolver().query(Sms.CONTENT_URI, new String[] {Sms._ID}, Sms.THREAD_ID + " = ?", which, null)) {
            while (row != null && row.moveToNext()) ids.add(row.getLong(0));
        }
        int deleted = 0;
        for (long one : ids) deleted += context.getContentResolver()
            .delete(ContentUris.withAppendedId(Sms.CONTENT_URI, one), Sms.THREAD_ID + " = ?", which); // One by one, as in markRead.
        return deleted > 0;
    }

    /** Newest first. */
    static JSONObject conversations(Context context) throws JSONException {
        Map<Long, JSONObject> found = new LinkedHashMap<>();
        Map<String, String> names = new HashMap<>();
        if (isAllowed(context)) try (Cursor row = context.getContentResolver().query(Sms.CONTENT_URI,
            new String[] {Sms.THREAD_ID, Sms.ADDRESS, Sms.BODY, Sms.DATE, Sms.TYPE, Sms.READ, Sms.SUBSCRIPTION_ID},
            Sms.TYPE + " != " + Sms.MESSAGE_TYPE_DRAFT, null, Sms.DATE + " DESC")) {
            while (row != null && row.moveToNext()) {
                long thread = row.getLong(0);
                boolean unread = row.getInt(4) == Sms.MESSAGE_TYPE_INBOX && row.getInt(5) == 0;
                JSONObject known = found.get(thread);
                if (known != null) {
                    if (unread) known.put("unread", known.getInt("unread") + 1);
                } else if (found.size() < MOST_CONVERSATIONS) {
                    String address = row.isNull(1) ? "" : row.getString(1);
                    found.put(thread, new JSONObject().put("thread", thread).put("address", address)
                        .put("name", names.computeIfAbsent(address, number -> name(context, number)))
                        .put("text", row.isNull(2) ? "" : row.getString(2)).put("time", row.getLong(3)).put("unread", unread ? 1 : 0)
                        .put("sim", row.isNull(6) ? -1 : row.getInt(6)));
                }
            }
        }
        return Events.make("conversations", "list", new JSONArray(found.values()));
    }

    private static String name(Context context, String number) {
        if (number.isEmpty()) return "";
        Uri uri = Uri.withAppendedPath(PhoneLookup.CONTENT_FILTER_URI, Uri.encode(number));
        try (Cursor row = context.getContentResolver().query(uri, new String[] {PhoneLookup.DISPLAY_NAME}, null, null, null)) {
            return row != null && row.moveToFirst() && !row.isNull(0) ? row.getString(0) : number;
        } catch (IllegalArgumentException e) { return number; }
    }

    /** The newest messages of one conversation, oldest first. */
    static JSONObject thread(Context context, long thread, int limit) throws JSONException {
        ArrayList<JSONObject> found = new ArrayList<>();
        int most = Math.max(1, Math.min(limit, MOST_MESSAGES));
        boolean more = false;
        if (isAllowed(context)) try (Cursor row = context.getContentResolver().query(Sms.CONTENT_URI,
            new String[] {Sms._ID, Sms.BODY, Sms.DATE, Sms.TYPE},
            Sms.THREAD_ID + " = ? AND " + Sms.TYPE + " != " + Sms.MESSAGE_TYPE_DRAFT, new String[] {String.valueOf(thread)},
            Sms.DATE + " DESC")) {
            while (row != null && row.moveToNext()) {
                if (found.size() == most) { more = most < MOST_MESSAGES; break; }
                int type = row.getInt(3);
                found.add(0, new JSONObject().put("id", row.getLong(0)).put("text", row.isNull(1) ? "" : row.getString(1))
                    .put("time", row.getLong(2)).put("mine", type != Sms.MESSAGE_TYPE_INBOX).put("failed", type == Sms.MESSAGE_TYPE_FAILED));
            }
        }
        return Events.make("messages", "thread", thread, "list", new JSONArray(found), "more", more);
    }

    /** Android saves the message in its conversation by itself. Without a SIM (-1), the phone's usual one. False if that SIM isn't on. */
    static boolean send(Context context, String to, String text, int sim) {
        if (to.isEmpty() || text.isEmpty()) return true;
        SmsManager manager = context.getSystemService(SmsManager.class);
        if (sim >= 0) {
            if (!Sims.isActive(context, sim)) return false;
            manager = manager.createForSubscriptionId(sim);
        }
        ArrayList<String> parts = manager.divideMessage(text);
        ArrayList<PendingIntent> results = new ArrayList<>();
        for (int i = 0; i < parts.size(); i++) results.add(PendingIntent.getBroadcast(context, sends.incrementAndGet(),
            new Intent(context, Receiver.class).setAction(Receiver.SENT), PendingIntent.FLAG_IMMUTABLE | PendingIntent.FLAG_ONE_SHOT));
        manager.sendMultipartTextMessage(to, null, parts, results, null);
        return true;
    }
}
