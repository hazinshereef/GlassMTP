package app.glassmtp.link;

import android.app.Activity;
import android.app.ActivityOptions;
import android.app.Notification;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.RemoteInput;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.os.Bundle;
import android.service.notification.NotificationListenerService;
import android.service.notification.StatusBarNotification;
import java.util.ArrayList;
import java.util.List;
import org.json.JSONArray;
import org.json.JSONObject;

/** Passes notifications on to linked Macs. Android runs this once the user turns on notification access. */
public final class Notifications extends NotificationListenerService {
    private static volatile Notifications running;

    static boolean isAllowed(Context context) {
        return context.getSystemService(NotificationManager.class)
            .isNotificationListenerAccessGranted(new ComponentName(context, Notifications.class));
    }

    @Override public void onListenerConnected() {
        running = this;
        for (JSONObject notification : current()) Events.sendToAll(notification);
    }
    @Override public void onListenerDisconnected() { running = null; }

    @Override public void onNotificationPosted(StatusBarNotification posted) {
        if (!Events.hasMac()) return;
        JSONObject event = describe(posted);
        if (event != null) Events.sendToAll(event);
    }
    @Override public void onNotificationRemoved(StatusBarNotification removed) {
        Events.sendToAll(Events.make("removed", "id", removed.getKey()));
    }

    static List<JSONObject> current() {
        List<JSONObject> found = new ArrayList<>();
        for (StatusBarNotification posted : active()) {
            JSONObject event = describe(posted);
            if (event != null) found.add(event);
        }
        return found;
    }

    private static StatusBarNotification[] active() {
        Notifications service = running;
        try {
            StatusBarNotification[] all = service == null ? null : service.getActiveNotifications();
            return all == null ? new StatusBarNotification[0] : all;
        } catch (SecurityException e) { return new StatusBarNotification[0]; }
    }

    /** Null for ones not worth passing on, such as music players, downloads and this app's own. */
    private static JSONObject describe(StatusBarNotification posted) {
        Notifications service = running;
        Notification notification = posted.getNotification();
        if (service == null || posted.isOngoing() || posted.getPackageName().equals(service.getPackageName())
            || (notification.flags & Notification.FLAG_GROUP_SUMMARY) != 0) return null;
        Bundle extras = notification.extras;
        String title = text(extras, Notification.EXTRA_TITLE);
        String text = text(extras, Notification.EXTRA_BIG_TEXT);
        if (text.isEmpty()) text = text(extras, Notification.EXTRA_TEXT);
        if (title.isEmpty() && text.isEmpty()) return null;
        String app = posted.getPackageName();
        PackageManager packages = service.getPackageManager();
        try { app = packages.getApplicationLabel(packages.getApplicationInfo(app, 0)).toString(); }
        catch (PackageManager.NameNotFoundException e) { /* its package name will do */ }
        return Events.make("notification", "id", posted.getKey(), "app", app, "title", title, "text", text,
            "time", posted.getPostTime(), "canReply", replyAction(notification) != null, "canDismiss", posted.isClearable(),
            "actions", new JSONArray(buttons(notification).stream().map(action -> action.title.toString()).toList()));
    }

    private static String text(Bundle extras, String key) {
        CharSequence value = extras.getCharSequence(key);
        return value == null ? "" : value.subSequence(0, Math.min(value.length(), 4000)).toString();
    }

    private static Notification.Action replyAction(Notification notification) {
        if (notification.actions != null) for (Notification.Action action : notification.actions) {
            if (action.getRemoteInputs() != null) for (RemoteInput input : action.getRemoteInputs())
                if (input.getAllowFreeFormInput()) return action;
        }
        return null;
    }

    /** Presses "Mark as read" on the messages app's notification about this conversation. False if there is none. */
    static boolean markRead(Context context, String messagesApp, String name, String number, List<String> texts) {
        StatusBarNotification found = null;
        for (StatusBarNotification posted : active()) {
            Notification notification = posted.getNotification();
            if (!posted.getPackageName().equals(messagesApp) || (notification.flags & Notification.FLAG_GROUP_SUMMARY) != 0
                || readAction(notification) == null) continue;
            String title = text(notification.extras, Notification.EXTRA_TITLE);
            if (title.equals(name) || isSame(title, number)) { found = posted; break; }
            // Some apps put something else in the title. Two people may send the same words, so this only counts without a better match.
            if (texts.contains(text(notification.extras, Notification.EXTRA_TEXT))) found = posted;
        }
        if (found == null) return false;
        try {
            readAction(found.getNotification()).actionIntent.send();
            return true;
        } catch (PendingIntent.CanceledException e) { return false; }
    }

    private static boolean isSame(String a, String b) {
        String x = a.replaceAll("[^0-9]", ""), y = b.replaceAll("[^0-9]", "");
        return x.length() > 7 && y.length() > 7 && x.substring(Math.max(0, x.length() - 9)).equals(y.substring(Math.max(0, y.length() - 9)));
    }

    private static Notification.Action readAction(Notification notification) {
        List<Notification.Action> actions = new ArrayList<>(new Notification.WearableExtender(notification).getActions());
        if (notification.actions != null) actions.addAll(List.of(notification.actions));
        for (Notification.Action action : actions)
            if (action.getSemanticAction() == Notification.Action.SEMANTIC_ACTION_MARK_AS_READ && action.actionIntent != null) return action;
        // Not every app says what its buttons do.
        for (Notification.Action action : actions)
            if (action.title != null && action.title.toString().equalsIgnoreCase("mark as read") && action.actionIntent != null) return action;
        return null;
    }

    /** Buttons that work without looking at the phone: no typing, and nothing that opens an app there. */
    private static List<Notification.Action> buttons(Notification notification) {
        List<Notification.Action> found = new ArrayList<>();
        if (notification.actions != null) for (Notification.Action action : notification.actions)
            if (action.title != null && action.title.length() > 0 && action.actionIntent != null && !action.actionIntent.isActivity()
                && (action.getRemoteInputs() == null || action.getRemoteInputs().length == 0)) found.add(action);
        return found;
    }

    static boolean press(String key, String title) {
        for (StatusBarNotification posted : active()) if (posted.getKey().equals(key))
            for (Notification.Action action : buttons(posted.getNotification())) if (action.title.toString().equals(title)) {
                try {
                    action.actionIntent.send();
                    return true;
                } catch (PendingIntent.CanceledException e) { return false; }
            }
        return false;
    }

    /** Does what a tap on the notification does. False if it is gone or doesn't lead anywhere. */
    static boolean open(Activity from, String key) {
        for (StatusBarNotification posted : active()) {
            PendingIntent page = posted.getKey().equals(key) ? posted.getNotification().contentIntent : null;
            if (page == null) continue;
            ActivityOptions options = ActivityOptions.makeBasic()
                .setPendingIntentBackgroundActivityStartMode(ActivityOptions.MODE_BACKGROUND_ACTIVITY_START_ALLOWED);
            try { page.send(from, 0, null, null, null, null, options.toBundle()); }
            catch (PendingIntent.CanceledException e) { return false; }
            if ((posted.getNotification().flags & Notification.FLAG_AUTO_CANCEL) != 0) dismiss(key);
            return true;
        }
        return false;
    }

    static void snooze(String key, long minutes) {
        Notifications service = running;
        if (service != null) service.snoozeNotification(key, Math.max(1, Math.min(minutes, 24 * 60)) * 60_000);
    }

    /** Like "Clear all" on the phone. */
    static void dismissAll() {
        Notifications service = running;
        if (service != null) service.cancelAllNotifications();
    }

    static void dismiss(String key) {
        Notifications service = running;
        if (service != null) service.cancelNotification(key);
    }

    static boolean reply(Context context, String key, String text) {
        for (StatusBarNotification posted : active()) {
            Notification.Action action = posted.getKey().equals(key) ? replyAction(posted.getNotification()) : null;
            if (action == null) continue;
            Intent intent = new Intent();
            Bundle answers = new Bundle();
            for (RemoteInput input : action.getRemoteInputs()) if (input.getAllowFreeFormInput()) answers.putCharSequence(input.getResultKey(), text);
            RemoteInput.addResultsToIntent(action.getRemoteInputs(), intent, answers);
            try {
                action.actionIntent.send(context, 0, intent);
                return true;
            } catch (PendingIntent.CanceledException e) { return false; }
        }
        return false;
    }
}
