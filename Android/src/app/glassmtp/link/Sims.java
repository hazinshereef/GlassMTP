package app.glassmtp.link;

import android.Manifest;
import android.content.Context;
import android.content.pm.PackageManager;
import android.telephony.ServiceState;
import android.telephony.SignalStrength;
import android.telephony.SubscriptionInfo;
import android.telephony.SubscriptionManager;
import android.telephony.TelephonyCallback;
import android.telephony.TelephonyDisplayInfo;
import android.telephony.TelephonyManager;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

/** The phone's SIM cards and their signal, kept up to date for the Mac. */
final class Sims extends SubscriptionManager.OnSubscriptionsChangedListener {
    static final String[] PERMISSIONS = {Manifest.permission.READ_PHONE_STATE};

    private final Context context;
    private final Map<Integer, Line> lines = new HashMap<>();
    private String sent = "";

    /** Only once they are allowed, because Android refuses it before that. */
    Sims(Context context) {
        this.context = context;
        context.getSystemService(SubscriptionManager.class).addOnSubscriptionsChangedListener(context.getMainExecutor(), this);
    }

    static boolean isAllowed(Context context) {
        return context.checkSelfPermission(Manifest.permission.READ_PHONE_STATE) == PackageManager.PERMISSION_GRANTED;
    }

    static boolean isActive(Context context, int id) { return active(context).stream().anyMatch(sim -> sim.getSubscriptionId() == id); }

    private static List<SubscriptionInfo> active(Context context) {
        List<SubscriptionInfo> sims = isAllowed(context) ? context.getSystemService(SubscriptionManager.class).getActiveSubscriptionInfoList() : null;
        return sims == null ? List.of() : sims;
    }

    synchronized void stop() {
        context.getSystemService(SubscriptionManager.class).removeOnSubscriptionsChangedListener(this);
        lines.values().forEach(Line::stop);
        lines.clear();
    }

    @Override public synchronized void onSubscriptionsChanged() {
        List<Integer> ids = new ArrayList<>();
        for (SubscriptionInfo sim : active(context)) ids.add(sim.getSubscriptionId());
        lines.entrySet().removeIf(line -> {
            if (ids.contains(line.getKey())) return false;
            line.getValue().stop();
            return true;
        });
        for (int id : ids) lines.computeIfAbsent(id, Line::new);
        changed();
    }

    private synchronized void changed() {
        JSONObject now = current();
        // Android reports far more often than anything visible changes.
        if (now.toString().equals(sent)) return;
        sent = now.toString();
        Events.sendToAll(now);
    }

    synchronized JSONObject current() {
        JSONArray list = new JSONArray();
        try {
            for (SubscriptionInfo sim : active(context)) {
                Line line = lines.get(sim.getSubscriptionId());
                boolean isOn = line != null && line.state == ServiceState.STATE_IN_SERVICE;
                list.put(new JSONObject().put("id", sim.getSubscriptionId()).put("slot", sim.getSimSlotIndex() + 1)
                    .put("name", String.valueOf(sim.getDisplayName())).put("carrier", String.valueOf(sim.getCarrierName()))
                    .put("hasService", isOn).put("level", isOn ? line.level : 0).put("network", isOn ? line.network : "")
                    .put("roaming", isOn && line.roaming).put("isDefault", sim.getSubscriptionId() == SubscriptionManager.getDefaultSmsSubscriptionId()));
            }
        } catch (JSONException e) { throw new IllegalStateException(e); }
        return Events.make("sims", "list", list);
    }

    private final class Line extends TelephonyCallback implements TelephonyCallback.SignalStrengthsListener,
        TelephonyCallback.ServiceStateListener, TelephonyCallback.DisplayInfoListener {
        private final TelephonyManager phone;
        private int level, state = ServiceState.STATE_OUT_OF_SERVICE;
        private boolean roaming;
        private String network = "";

        Line(int id) {
            phone = context.getSystemService(TelephonyManager.class).createForSubscriptionId(id);
            phone.registerTelephonyCallback(context.getMainExecutor(), this);
        }
        void stop() { phone.unregisterTelephonyCallback(this); }

        @Override public void onSignalStrengthsChanged(SignalStrength signal) { level = signal.getLevel(); changed(); }
        @Override public void onServiceStateChanged(ServiceState service) {
            state = service.getState();
            roaming = service.getRoaming();
            changed();
        }
        @Override public void onDisplayInfoChanged(TelephonyDisplayInfo info) { network = network(info); changed(); }
    }

    private static String network(TelephonyDisplayInfo info) {
        int extra = info.getOverrideNetworkType();
        if (extra == TelephonyDisplayInfo.OVERRIDE_NETWORK_TYPE_NR_NSA || extra == TelephonyDisplayInfo.OVERRIDE_NETWORK_TYPE_NR_ADVANCED) return "5G";
        return switch (info.getNetworkType()) {
            case TelephonyManager.NETWORK_TYPE_NR -> "5G";
            case TelephonyManager.NETWORK_TYPE_LTE -> "4G";
            case TelephonyManager.NETWORK_TYPE_UMTS, TelephonyManager.NETWORK_TYPE_HSDPA, TelephonyManager.NETWORK_TYPE_HSUPA,
                TelephonyManager.NETWORK_TYPE_HSPA, TelephonyManager.NETWORK_TYPE_HSPAP, TelephonyManager.NETWORK_TYPE_TD_SCDMA -> "3G";
            case TelephonyManager.NETWORK_TYPE_GSM, TelephonyManager.NETWORK_TYPE_GPRS, TelephonyManager.NETWORK_TYPE_EDGE -> "2G";
            case TelephonyManager.NETWORK_TYPE_IWLAN -> "Wi-Fi";
            default -> "";
        };
    }
}
