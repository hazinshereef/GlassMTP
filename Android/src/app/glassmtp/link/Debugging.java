package app.glassmtp.link;

import android.Manifest;
import android.content.Context;
import android.content.SharedPreferences;
import android.content.pm.PackageManager;
import android.provider.Settings;

/** Turns Android's Wireless debugging on while a linked Mac shows the screen. The Mac grants the permission for it over the cable. */
final class Debugging {
    private static final String SETTING = "adb_wifi_enabled";

    static boolean isAllowed(Context context) {
        return context.checkSelfPermission(Manifest.permission.WRITE_SECURE_SETTINGS) == PackageManager.PERMISSION_GRANTED;
    }

    /** Only turned off again if it was turned on here, also after this app was restarted in between. */
    static synchronized void set(Context context, boolean isOn) {
        SharedPreferences store = context.getSharedPreferences("debugging", Context.MODE_PRIVATE);
        if (!isAllowed(context)) return;
        boolean wasOn = Settings.Global.getInt(context.getContentResolver(), SETTING, 0) != 0;
        if (isOn && !wasOn) {
            store.edit().putBoolean("isOurs", true).commit();
            Settings.Global.putInt(context.getContentResolver(), SETTING, 1);
        } else if (!isOn && store.getBoolean("isOurs", false)) {
            if (wasOn) Settings.Global.putInt(context.getContentResolver(), SETTING, 0);
            store.edit().remove("isOurs").apply();
        }
    }
}
