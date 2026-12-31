package app.glassmtp.link;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.content.Context;
import android.content.Intent;
import android.content.pm.ServiceInfo;
import android.database.ContentObserver;
import android.graphics.Bitmap;
import android.media.MediaScannerConnection;
import android.media.ThumbnailUtils;
import android.net.ConnectivityManager;
import android.net.LinkAddress;
import android.net.LinkProperties;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.net.nsd.NsdManager;
import android.net.nsd.NsdServiceInfo;
import android.os.BatteryManager;
import android.os.Build;
import android.os.Environment;
import android.os.Handler;
import android.os.IBinder;
import android.os.Looper;
import android.os.PowerManager;
import android.os.storage.StorageManager;
import android.os.storage.StorageVolume;
import android.provider.Settings;
import android.provider.Telephony;
import android.security.keystore.KeyGenParameterSpec;
import android.security.keystore.KeyProperties;
import android.util.Size;
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.IOException;
import java.net.InetAddress;
import java.net.URLConnection;
import java.security.GeneralSecurityException;
import java.security.KeyPairGenerator;
import java.security.KeyStore;
import java.util.ArrayList;
import java.util.List;
import javax.net.ssl.KeyManagerFactory;
import javax.net.ssl.SSLContext;

/** Keeps the link available to Macs while the phone app is closed. */
public final class LinkService extends Service implements Responder.Host {
    private static final String KEY = "link";
    /** Why sharing couldn't start, for the app's screen. */
    static volatile String problem;
    static volatile LinkService running;

    private Server server;
    private PowerManager.WakeLock awake;
    private NsdManager.RegistrationListener announcement;
    private ContentObserver messages;
    private volatile Sims sims;
    private final Handler handler = new Handler(Looper.getMainLooper());

    static void start(Context context) {
        if (Store.isNeeded(context)) context.startForegroundService(new Intent(context, LinkService.class));
    }

    @Override public IBinder onBind(Intent intent) { return null; }

    @Override public void onCreate() {
        NotificationManager manager = getSystemService(NotificationManager.class);
        manager.createNotificationChannel(new NotificationChannel("link", "Sharing with your Mac", NotificationManager.IMPORTANCE_LOW));
        Notification notification = new Notification.Builder(this, "link").setSmallIcon(R.drawable.link)
            .setContentTitle("Ready for your Mac").setContentText("Only Macs you linked can connect.").setOngoing(true)
            .setContentIntent(PendingIntent.getActivity(this, 0, new Intent(this, MainActivity.class), PendingIntent.FLAG_IMMUTABLE)).build();
        startForeground(1, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE);

        awake = getSystemService(PowerManager.class).newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "glassmtp:files");
        awake.setReferenceCounted(false);
        running = this;
        new Thread(this::share, "server").start();

        watch();
    }

    /** Also when something has just been allowed. */
    void watch() {
        watchMessages();
        if (sims == null && Sims.isAllowed(this)) sims = new Sims(this);
    }
    /** Null until they are allowed. */
    static Sims sims() {
        LinkService service = running;
        return service == null ? null : service.sims;
    }

    /** Does nothing until text messages are allowed, because Android refuses it before that. */
    private void watchMessages() {
        if (messages != null || !Messages.isAllowed(this)) return;
        Handler handler = new Handler(Looper.getMainLooper());
        Runnable changed = () -> Events.sendToAll(Events.make("messagesChanged"));
        messages = new ContentObserver(handler) {
            @Override public void onChange(boolean self) {
                // One message causes several changes.
                handler.removeCallbacks(changed);
                handler.postDelayed(changed, 500);
            }
        };
        getContentResolver().registerContentObserver(Telephony.Sms.CONTENT_URI, true, messages);
    }

    @Override public int onStartCommand(Intent intent, int flags, int id) {
        stopIfUnneeded();
        return START_STICKY;
    }

    /** Without a linked Mac or a code that is showing, the phone doesn't listen or announce itself. */
    void stopIfUnneeded() {
        handler.removeCallbacksAndMessages(null);
        if (!Store.isNeeded(this)) stopSelf();
        else if (Store.all(this).isEmpty()) handler.postDelayed(this::stopIfUnneeded, 5000);
    }

    /** Some carriers and VPNs use the same kind of addresses as a home network, so those connections are left out. */
    private boolean isShared(InetAddress address) {
        ConnectivityManager manager = getSystemService(ConnectivityManager.class);
        @SuppressWarnings("deprecation") Network[] networks = manager.getAllNetworks();
        for (Network network : networks) {
            NetworkCapabilities kind = manager.getNetworkCapabilities(network);
            LinkProperties link = manager.getLinkProperties(network);
            if (kind == null || link == null || !(kind.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) || kind.hasTransport(NetworkCapabilities.TRANSPORT_VPN))) continue;
            for (LinkAddress own : link.getLinkAddresses()) if (own.getAddress().equals(address)) return false;
        }
        return true;
    }

    @Override public void onDestroy() {
        running = null;
        handler.removeCallbacksAndMessages(null);
        if (sims != null) sims.stop();
        if (messages != null) getContentResolver().unregisterContentObserver(messages);
        synchronized (this) {
            if (server != null) server.close();
            if (announcement != null) getSystemService(NsdManager.class).unregisterService(announcement);
        }
        if (awake.isHeld()) awake.release();
    }

    void disconnectAll() { if (server != null) server.disconnectAll(); }

    private void share() {
        try {
            KeyStore store = KeyStore.getInstance("AndroidKeyStore");
            store.load(null);
            if (!store.containsAlias(KEY)) {
                KeyPairGenerator generator = KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC, "AndroidKeyStore");
                generator.initialize(new KeyGenParameterSpec.Builder(KEY, KeyProperties.PURPOSE_SIGN)
                    .setDigests(KeyProperties.DIGEST_NONE, KeyProperties.DIGEST_SHA256).build());
                generator.generateKeyPair();
            }
            KeyManagerFactory keys = KeyManagerFactory.getInstance(KeyManagerFactory.getDefaultAlgorithm());
            keys.init(store, null);
            SSLContext tls = SSLContext.getInstance("TLS");
            tls.init(keys.getKeyManagers(), null, null);
            synchronized (this) {
                if (running != this) return;
                server = new Server(tls, store.getCertificate(KEY).getEncoded(), Server.PORT, id -> Store.secret(this, id), this::serve, this::isShared);
                announce();
            }
            problem = null;
            server.run();
        } catch (IOException | GeneralSecurityException | RuntimeException e) {
            problem = "Sharing couldn't start: " + e.getMessage();
            stopSelf();
        }
    }

    private void serve(byte channel, byte[] id, java.net.Socket socket, java.io.DataInputStream in, java.io.DataOutputStream out) throws IOException {
        switch (channel) {
            case Server.PAIR: Pairing.serve(in, out, (mac, name, secret) -> Store.link(this, mac, name, secret)); break;
            case Server.FILES: new Responder(roots(), this, in, out).serve(); break;
            case Server.EVENTS: Events.serve(this, socket, in, out); break;
            default: break;
        }
    }

    /** Lets Macs on the same network find the phone. The name gives nothing away about its owner. */
    private void announce() {
        NsdServiceInfo info = new NsdServiceInfo();
        info.setServiceName("GlassMTP Link");
        info.setServiceType("_glassmtp._tcp");
        info.setPort(Server.PORT);
        announcement = new NsdManager.RegistrationListener() {
            @Override public void onRegistrationFailed(NsdServiceInfo service, int error) {}
            @Override public void onUnregistrationFailed(NsdServiceInfo service, int error) {}
            @Override public void onServiceRegistered(NsdServiceInfo service) {}
            @Override public void onServiceUnregistered(NsdServiceInfo service) {}
        };
        getSystemService(NsdManager.class).registerService(info, NsdManager.PROTOCOL_DNS_SD, announcement);
    }

    private List<Responder.Root> roots() {
        List<Responder.Root> roots = new ArrayList<>();
        if (!Environment.isExternalStorageManager()) return roots;
        for (StorageVolume volume : getSystemService(StorageManager.class).getStorageVolumes()) {
            File folder = volume.getDirectory();
            if (folder != null && volume.getState().equals(Environment.MEDIA_MOUNTED))
                roots.add(new Responder.Root(volume.isPrimary() ? "Internal storage" : volume.getDescription(this), folder));
        }
        return roots;
    }

    @Override public String name() {
        String name = Settings.Global.getString(getContentResolver(), Settings.Global.DEVICE_NAME);
        return name == null ? Build.MODEL : name;
    }
    @Override public String maker() { return Build.MANUFACTURER; }
    @Override public String model() { return Build.MODEL; }
    @Override public String version() { return "Android " + Build.VERSION.RELEASE; }
    @Override public int battery() { return getSystemService(BatteryManager.class).getIntProperty(BatteryManager.BATTERY_PROPERTY_CAPACITY); }
    @Override public void busy(int seconds) { awake.acquire(seconds * 1000L); }
    @Override public void changed(File file) { MediaScannerConnection.scanFile(this, new String[] {file.getPath()}, null, null); }

    @Override public byte[] thumbnail(File file) {
        String type = URLConnection.guessContentTypeFromName(file.getName().toLowerCase(java.util.Locale.ROOT));
        if (type == null) type = android.webkit.MimeTypeMap.getSingleton().getMimeTypeFromExtension(
            file.getName().substring(file.getName().lastIndexOf('.') + 1).toLowerCase(java.util.Locale.ROOT));
        if (type == null || !(type.startsWith("image/") || type.startsWith("video/"))) return null;
        try {
            Size size = new Size(320, 320);
            Bitmap image = type.startsWith("video/") ? ThumbnailUtils.createVideoThumbnail(file, size, null)
                : ThumbnailUtils.createImageThumbnail(file, size, null);
            ByteArrayOutputStream jpeg = new ByteArrayOutputStream();
            image.compress(Bitmap.CompressFormat.JPEG, 80, jpeg);
            return jpeg.toByteArray();
        } catch (IOException | RuntimeException e) { return null; }
    }
}
