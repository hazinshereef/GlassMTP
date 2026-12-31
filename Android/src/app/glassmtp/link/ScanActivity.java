package app.glassmtp.link;

import android.Manifest;
import android.app.Activity;
import android.content.pm.PackageManager;
import android.graphics.Color;
import android.graphics.ImageFormat;
import android.hardware.camera2.CameraAccessException;
import android.hardware.camera2.CameraCaptureSession;
import android.hardware.camera2.CameraCharacteristics;
import android.hardware.camera2.CameraDevice;
import android.hardware.camera2.CameraManager;
import android.hardware.camera2.CaptureRequest;
import android.hardware.camera2.params.OutputConfiguration;
import android.hardware.camera2.params.SessionConfiguration;
import android.media.Image;
import android.media.ImageReader;
import android.os.Bundle;
import android.os.Handler;
import android.os.HandlerThread;
import android.view.Gravity;
import android.view.SurfaceHolder;
import android.view.SurfaceView;
import android.widget.FrameLayout;
import android.widget.TextView;
import java.nio.ByteBuffer;
import java.util.List;

/** Scans the code that GlassMTP shows on the Mac. Pictures are only looked at, never kept. */
public final class ScanActivity extends Activity implements SurfaceHolder.Callback {
    // Every Android camera offers this size.
    private static final int WIDTH = 1280, HEIGHT = 720;

    private SurfaceView preview;
    private TextView hint;
    private HandlerThread thread;
    private Handler handler;
    private CameraDevice camera;
    private ImageReader pictures;
    private boolean hasSurface, isVisible, isDone;

    @Override protected void onCreate(Bundle state) {
        super.onCreate(state);
        FrameLayout page = new FrameLayout(this);
        page.setBackgroundColor(Color.BLACK);
        preview = new SurfaceView(this);
        preview.getHolder().setFixedSize(WIDTH, HEIGHT);
        preview.getHolder().addCallback(this);
        int width = getResources().getDisplayMetrics().widthPixels;
        page.addView(preview, new FrameLayout.LayoutParams(width, width * WIDTH / HEIGHT, Gravity.CENTER));
        hint = new TextView(this);
        hint.setTextSize(18);
        hint.setTextColor(Color.WHITE);
        hint.setBackgroundColor(0xB0000000);
        hint.setGravity(Gravity.CENTER);
        int space = Math.round(20 * getResources().getDisplayMetrics().density);
        hint.setPadding(space, space, space, space * 3);
        hint.setText("On your Mac, open GlassMTP and choose Link over Wi-Fi. Point the camera at the code.");
        hint.setAccessibilityLiveRegion(android.view.View.ACCESSIBILITY_LIVE_REGION_POLITE);
        page.addView(hint, new FrameLayout.LayoutParams(FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.WRAP_CONTENT, Gravity.BOTTOM));
        setContentView(page);
        if (!isAllowed()) requestPermissions(new String[] {Manifest.permission.CAMERA}, 0);
    }

    private boolean isAllowed() { return checkSelfPermission(Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED; }

    @Override public void onRequestPermissionsResult(int request, String[] permissions, int[] results) {
        if (isAllowed()) start(); else hint.setText("The camera isn't allowed. Go back and choose Type a code instead, or allow Camera in App info.");
    }

    @Override protected void onResume() {
        super.onResume();
        isVisible = true;
        start();
    }
    @Override protected void onPause() {
        super.onPause();
        isVisible = false;
        stop();
    }
    @Override public void surfaceCreated(SurfaceHolder holder) {}
    @Override public void surfaceChanged(SurfaceHolder holder, int format, int width, int height) {
        hasSurface = width == WIDTH && height == HEIGHT;
        start();
    }
    @Override public void surfaceDestroyed(SurfaceHolder holder) {
        hasSurface = false;
        stop();
    }

    private void start() {
        if (thread != null || !hasSurface || !isVisible || isDone || !isAllowed()) return;
        thread = new HandlerThread("camera");
        thread.start();
        handler = new Handler(thread.getLooper());
        pictures = ImageReader.newInstance(WIDTH, HEIGHT, ImageFormat.YUV_420_888, 2);
        pictures.setOnImageAvailableListener(this::look, handler);
        CameraManager manager = getSystemService(CameraManager.class);
        try {
            String back = null;
            for (String id : manager.getCameraIdList()) {
                Integer facing = manager.getCameraCharacteristics(id).get(CameraCharacteristics.LENS_FACING);
                if (back == null || (facing != null && facing == CameraCharacteristics.LENS_FACING_BACK)) {
                    back = id;
                    if (facing != null && facing == CameraCharacteristics.LENS_FACING_BACK) break;
                }
            }
            if (back == null) { fail(); return; }
            HandlerThread current = thread;
            manager.openCamera(back, new CameraDevice.StateCallback() {
                @Override public void onOpened(CameraDevice opened) { runOnUiThread(() -> {
                    // The page may have closed while the camera was starting.
                    if (thread != current) { opened.close(); return; }
                    camera = opened;
                    show();
                }); }
                @Override public void onDisconnected(CameraDevice lost) { lost.close(); }
                @Override public void onError(CameraDevice broken, int error) { broken.close(); fail(); }
            }, handler);
        } catch (CameraAccessException | SecurityException | IllegalArgumentException e) { fail(); }
    }

    private void show() {
        try {
            CaptureRequest.Builder request = camera.createCaptureRequest(CameraDevice.TEMPLATE_PREVIEW);
            request.addTarget(preview.getHolder().getSurface());
            request.addTarget(pictures.getSurface());
            request.set(CaptureRequest.CONTROL_AF_MODE, CaptureRequest.CONTROL_AF_MODE_CONTINUOUS_PICTURE);
            camera.createCaptureSession(new SessionConfiguration(SessionConfiguration.SESSION_REGULAR,
                List.of(new OutputConfiguration(preview.getHolder().getSurface()), new OutputConfiguration(pictures.getSurface())),
                getMainExecutor(), new CameraCaptureSession.StateCallback() {
                    @Override public void onConfigured(CameraCaptureSession session) {
                        try { if (camera != null) session.setRepeatingRequest(request.build(), null, handler); }
                        catch (CameraAccessException | IllegalStateException e) { /* the page has just closed */ }
                    }
                    @Override public void onConfigureFailed(CameraCaptureSession session) { fail(); }
                }));
        } catch (CameraAccessException | IllegalStateException | IllegalArgumentException e) { fail(); }
    }

    private void fail() { runOnUiThread(() -> hint.setText("The camera couldn't start. Go back and choose Type a code instead.")); }

    private void stop() {
        if (camera != null) camera.close();
        if (thread != null) {
            // On the camera's own thread, so a picture is never closed while it is being read.
            ImageReader old = pictures;
            handler.post(old::close);
            thread.quitSafely();
        }
        camera = null;
        thread = null;
    }

    private void look(ImageReader reader) {
        String text;
        try (Image image = reader.acquireLatestImage()) {
            if (image == null) return;
            Image.Plane grey = image.getPlanes()[0];
            ByteBuffer buffer = grey.getBuffer();
            // The last row may be shorter than the others.
            byte[] bytes = new byte[grey.getRowStride() * image.getHeight()];
            buffer.get(bytes, 0, Math.min(buffer.remaining(), bytes.length));
            text = Qr.read(bytes, grey.getRowStride(), image.getWidth(), image.getHeight());
        } catch (IllegalStateException e) { return; }
        if (text != null) runOnUiThread(() -> {
            if (isDone) return;
            if (!Store.accept(text)) { hint.setText("That isn't a GlassMTP code. Use the one shown under Link over Wi-Fi on your Mac."); return; }
            isDone = true;
            Store.setOn(this, true);
            finish();
        });
    }
}
