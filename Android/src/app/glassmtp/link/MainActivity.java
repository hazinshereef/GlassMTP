package app.glassmtp.link;

import android.Manifest;
import android.app.Activity;
import android.app.AlertDialog;
import android.content.ComponentName;
import android.content.Intent;
import android.net.Uri;
import android.os.Bundle;
import android.os.Environment;
import android.os.Handler;
import android.os.Looper;
import android.os.PowerManager;
import android.provider.Settings;
import android.view.WindowManager;
import android.widget.Button;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.Switch;
import android.widget.TextView;
import java.util.Map;

/** Linking a Mac, and choosing what it may see. */
public final class MainActivity extends Activity {
    private final Handler handler = new Handler(Looper.getMainLooper());
    private LinearLayout page;
    private String shown = "";
    private Store.Request asked;
    private AlertDialog question;

    @Override protected void onCreate(Bundle state) {
        super.onCreate(state);
        page = new LinearLayout(this);
        page.setOrientation(LinearLayout.VERTICAL);
        page.setPadding(dp(24), dp(16), dp(24), dp(32));
        ScrollView scroll = new ScrollView(this);
        scroll.setFitsSystemWindows(true);
        scroll.addView(page);
        setContentView(scroll);
        if (checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != android.content.pm.PackageManager.PERMISSION_GRANTED)
            requestPermissions(new String[] {Manifest.permission.POST_NOTIFICATIONS}, 0);
    }

    @Override protected void onResume() {
        super.onResume();
        LinkService.start(this);
        if (LinkService.running != null) LinkService.running.watch();
        // Permissions may have changed in Settings.
        Events.sendToAll(Events.hello(this));
        shown = "";
        update();
    }
    @Override protected void onPause() {
        super.onPause();
        handler.removeCallbacksAndMessages(null);
    }

    @Override protected void onDestroy() {
        super.onDestroy();
        if (question != null) question.dismiss();
    }

    /** Whoever knows the code still needs the user's yes, for example after scanning a code that isn't from their own Mac. */
    private void ask() {
        Store.Request request = Store.request();
        if (request == asked) return;
        if (question != null) question.dismiss();
        asked = request;
        question = request == null ? null : new AlertDialog.Builder(this).setCancelable(false)
            .setTitle("Link “" + request.name + "”?")
            .setMessage("It will be able to use everything you turn on here, such as your files and text messages, until you unlink it. Only continue if this is your own Mac and you are linking it right now.")
            .setNegativeButton("Don't link", (dialog, which) -> request.answer.complete(false))
            .setPositiveButton("Link", (dialog, which) -> request.answer.complete(true)).show();
    }

    private void update() {
        ask();
        String code = Store.code();
        // While a code is showing, nobody should be able to record it.
        if (code == null) getWindow().clearFlags(WindowManager.LayoutParams.FLAG_SECURE);
        else getWindow().addFlags(WindowManager.LayoutParams.FLAG_SECURE | WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        String now = code + Store.all(this) + Events.hello(this) + Events.hasMac() + LinkService.problem + Store.isOn(this);
        if (!now.equals(shown)) {
            shown = now;
            draw(code);
        }
        handler.postDelayed(this::update, 1000);
    }

    private void draw(String code) {
        page.removeAllViews();
        Switch on = new Switch(this);
        on.setText("Share with my Mac");
        on.setTextSize(18);
        on.setMinHeight(dp(48));
        on.setChecked(Store.isOn(this));
        on.setOnCheckedChangeListener((view, checked) -> {
            Store.setOn(this, checked);
            if (checked) LinkService.start(this); else stopService(new Intent(this, LinkService.class));
        });
        page.addView(on);
        if (LinkService.problem != null) text(LinkService.problem, 14);

        heading("Linked Macs");
        Map<String, String> macs = Store.all(this);
        if (!macs.isEmpty()) text(Events.hasMac() ? "Connected now" : "Not connected right now", 14);
        macs.forEach((id, name) -> button("Unlink " + name, () -> new AlertDialog.Builder(this)
            .setMessage("Unlink " + name + "? It can't connect again until you link it with a new code.")
            .setNegativeButton("Cancel", null)
            .setPositiveButton("Unlink", (dialog, which) -> {
                Store.remove(this, id);
                if (LinkService.running != null) {
                    LinkService.running.disconnectAll();
                    LinkService.running.stopIfUnneeded();
                }
            }).show()));
        if (code != null && Store.isScanned()) {
            text("Linking with your Mac…", 16);
            text("Both must be on the same Wi-Fi, or your Mac on this phone's hotspot. Keep the code open on your Mac.", 14);
        } else if (code != null) {
            text("On your Mac, open GlassMTP, choose Link over Wi-Fi, then Type a Code Instead. It works once, for five minutes.", 14);
            TextView view = text(code.replaceAll("(.{4})(?!$)", "$1 "), 24);
            view.setTypeface(android.graphics.Typeface.MONOSPACE);
        } else {
            text("On your Mac, open GlassMTP and choose Link over Wi-Fi to see a code.", 14);
            button("Scan the code on my Mac", () -> startActivity(new Intent(this, ScanActivity.class)));
            button("Type a code instead", () -> {
                Store.setOn(this, true);
                Store.newCode();
                LinkService.start(this);
            });
        }

        heading("What your Mac can use");
        step("Files", Environment.isExternalStorageManager(), "See, add, rename and delete files on this phone.", () ->
            open(new Intent(Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION, app())));
        step("Notifications", Notifications.isAllowed(this), "See, reply to, snooze and dismiss notifications, and press their buttons.", () ->
            open(new Intent(Settings.ACTION_NOTIFICATION_LISTENER_DETAIL_SETTINGS)
                .putExtra(Settings.EXTRA_NOTIFICATION_LISTENER_COMPONENT_NAME, new ComponentName(this, Notifications.class).flattenToString())));
        step("Text messages", Messages.isAllowed(this), (Messages.canEdit(this) ? "Read, send and delete SMS" : "Read and send SMS")
            + ", with names from your contacts. Reading them on your Mac marks them as read here, if Notifications are on too. Sending may cost money, as usual.", () ->
            requestPermissions(Messages.PERMISSIONS, 1));
        step("SIM cards", Sims.isAllowed(this), "See the signal of each SIM, and choose which one sends a text message. Android calls this the Phone permission. Your Mac can't make calls.", () ->
            requestPermissions(Sims.PERMISSIONS, 4));
        step("Contacts", Contacts.isAllowed(this), "See names, phone numbers and email addresses.", () ->
            requestPermissions(Contacts.PERMISSIONS, 2));
        step("Editing contacts", Contacts.canEdit(this), "Add, change and delete contacts, also in accounts they are synced with.", () ->
            requestPermissions(Contacts.EDITING, 3));
        text("If Android says a setting is restricted, tap App info below, then the three dots at the top, then Allow restricted settings.", 14);
        button("App info", () -> open(new Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, app())));

        heading("Staying connected");
        if (!getSystemService(PowerManager.class).isIgnoringBatteryOptimizations(getPackageName()))
            button("Keep working in the background", () -> open(new Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS, app())));
        text("Does your Mac keep losing this phone? Some phones, such as Xiaomi, Oppo, OnePlus and Vivo, close apps anyway. Tap App info above and allow Autostart, Auto launch or background activity, whatever your phone calls it.", 14);
        text("No shared Wi-Fi? Turn on this phone's hotspot and join it from your Mac once. After that your Mac can join by itself.", 14);
        button("Hotspot settings", () -> open(new Intent(Settings.ACTION_WIRELESS_SETTINGS)));
    }

    @Override public void onRequestPermissionsResult(int request, String[] permissions, int[] results) {
        if (request == 0) return;
        // Android stops asking after a second no.
        for (String permission : permissions) if (checkSelfPermission(permission) != android.content.pm.PackageManager.PERMISSION_GRANTED
            && !shouldShowRequestPermissionRationale(permission)) {
            open(new Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, app()));
            return;
        }
    }

    private Uri app() { return Uri.fromParts("package", getPackageName(), null); }
    private void open(Intent intent) {
        try { startActivity(intent); }
        catch (android.content.ActivityNotFoundException e) { startActivity(new Intent(Settings.ACTION_SETTINGS)); }
    }

    private void step(String title, boolean allowed, String about, Runnable allow) {
        text(title + (allowed ? ": on" : ": off"), 16);
        text(about, 14);
        button(allowed ? "Change" : "Turn on", allow).setContentDescription((allowed ? "Change " : "Turn on ") + title);
    }
    private void heading(String title) {
        TextView view = text(title, 20);
        view.setPadding(0, dp(24), 0, dp(4));
        view.setAccessibilityHeading(true);
    }
    private TextView text(String words, int size) {
        TextView view = new TextView(this);
        view.setText(words);
        view.setTextSize(size);
        view.setPadding(0, dp(4), 0, dp(4));
        page.addView(view);
        return view;
    }
    private Button button(String title, Runnable action) {
        Button button = new Button(this);
        button.setText(title);
        button.setAllCaps(false);
        button.setOnClickListener(view -> action.run());
        page.addView(button);
        return button;
    }
    private int dp(int size) { return Math.round(size * getResources().getDisplayMetrics().density); }
}
