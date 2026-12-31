package app.glassmtp.link;

import android.app.Activity;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;

/** Starts sharing after a restart or update, and hears whether a text message was sent. */
public final class Receiver extends BroadcastReceiver {
    static final String SENT = "app.glassmtp.link.SENT";

    @Override public void onReceive(Context context, Intent intent) {
        if (!SENT.equals(intent.getAction())) LinkService.start(context);
        else if (getResultCode() != Activity.RESULT_OK)
            Events.sendToAll(Events.make("error", "text", "Your message wasn't sent. Check your phone's signal and SIM settings."));
    }
}
