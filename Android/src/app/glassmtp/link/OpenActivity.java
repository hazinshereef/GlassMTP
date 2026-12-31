package app.glassmtp.link;

import android.app.Activity;
import android.content.ActivityNotFoundException;
import android.content.Intent;
import android.widget.Toast;

/**
 * Opens a notification as if it had been tapped. The Mac starts this over USB debugging. It shows nothing itself, but Android only
 * lets an app that is in front open another one. Only Android's own tools hold the permission it asks for, so other apps can't use it.
 */
public final class OpenActivity extends Activity {
    private boolean isDone;

    @Override protected void onResume() {
        super.onResume();
        if (isDone) return;
        isDone = true;
        String key = getIntent().getStringExtra("key");
        if (key == null || !(Notifications.open(this, key) || openApp(key)))
            Toast.makeText(this, "This notification can't be opened.", Toast.LENGTH_LONG).show();
        finish();
    }

    /** Keys look like "0|com.example.app|…", where 0 is the phone's main user. */
    private boolean openApp(String key) {
        String[] parts = key.split("\\|", 3);
        Intent app = parts.length == 3 && parts[0].equals("0") ? getPackageManager().getLaunchIntentForPackage(parts[1]) : null;
        if (app == null) return false;
        try {
            startActivity(app);
            return true;
        } catch (ActivityNotFoundException | SecurityException e) { return false; }
    }
}
