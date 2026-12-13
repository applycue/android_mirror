package com.mirror.server;

import android.graphics.Rect;
import android.hardware.display.DisplayManager;
import android.hardware.display.VirtualDisplay;
import android.media.MediaCodec;
import android.media.MediaCodecInfo;
import android.media.MediaFormat;
import android.os.Build;
import android.os.Bundle;
import android.os.IBinder;
import android.view.Surface;

import java.io.DataOutputStream;
import java.io.IOException;
import java.lang.reflect.Method;
import java.nio.ByteBuffer;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicReference;

/**
 * Captures the primary Android screen into a hardware H.264 MediaCodec encoder
 * and streams framed Annex-B NAL packets to the connected macOS client.
 * Automatically reconfigures on device rotation or resolution changes.
 */
public final class DisplayCapture {
    private final int displayId;
    private final int maxSize;
    private final int bitRate;
    private final AtomicReference<DisplayInfoSnapshot> sharedDisplayInfo;
    private final AtomicBoolean running = new AtomicBoolean(true);
    private volatile MediaCodec activeCodec;

    public DisplayCapture(
            int displayId,
            int maxSize,
            int bitRate,
            AtomicReference<DisplayInfoSnapshot> sharedDisplayInfo
    ) {
        this.displayId = displayId;
        this.maxSize = maxSize;
        this.bitRate = bitRate;
        this.sharedDisplayInfo = sharedDisplayInfo;
    }

    public void stop() {
        running.set(false);
    }

    public void requestSyncFrame() {
        MediaCodec codec = activeCodec;
        if (codec != null) {
            try {
                Bundle params = new Bundle();
                params.putInt(MediaCodec.PARAMETER_KEY_REQUEST_SYNC_FRAME, 0);
                codec.setParameters(params);
            } catch (Throwable ignored) {
            }
        }
    }

    public void streamLoop(DataOutputStream out, DisplayInfoSnapshot initialInfo) throws IOException {
        DisplayInfoSnapshot currentInfo = initialInfo;
        boolean firstIteration = true;

        while (running.get()) {
            sharedDisplayInfo.set(currentInfo);
            int[] videoSize = currentInfo.computeVideoSize(maxSize);
            int videoWidth = videoSize[0];
            int videoHeight = videoSize[1];

            if (!firstIteration) {
                Protocol.writeDisplayConfig(
                        out,
                        videoWidth,
                        videoHeight,
                        currentInfo.logicalWidth,
                        currentInfo.logicalHeight,
                        currentInfo.rotation
                );
            }
            firstIteration = false;

            boolean rotated = encodeUntilRotationOrStop(out, currentInfo, videoWidth, videoHeight);
            if (!rotated || !running.get()) {
                break;
            }
            currentInfo = DisplayInfoSnapshot.query(displayId);
        }
    }

    private boolean encodeUntilRotationOrStop(
            DataOutputStream out,
            DisplayInfoSnapshot activeInfo,
            int videoWidth,
            int videoHeight
    ) throws IOException {
        MediaCodec codec = null;
        Surface inputSurface = null;
        MirrorDisplayHandle displayHandle = null;

        try {
            codec = createConfiguredEncoder(videoWidth, videoHeight);
            inputSurface = codec.createInputSurface();
            codec.start();
            activeCodec = codec;

            displayHandle = createMirrorDisplay(activeInfo, videoWidth, videoHeight, inputSurface);

            MediaCodec.BufferInfo bufferInfo = new MediaCodec.BufferInfo();
            byte[] transferBuf = new byte[256 * 1024];
            long lastRotationPollMs = System.currentTimeMillis();

            while (running.get()) {
                int outputIndex = codec.dequeueOutputBuffer(bufferInfo, 20_000L); // 20ms timeout
                if (outputIndex >= 0) {
                    ByteBuffer encoded = codec.getOutputBuffer(outputIndex);
                    if (encoded != null && bufferInfo.size > 0) {
                        encoded.position(bufferInfo.offset);
                        encoded.limit(bufferInfo.offset + bufferInfo.size);

                        if (transferBuf.length < bufferInfo.size) {
                            transferBuf = new byte[Math.max(bufferInfo.size, transferBuf.length * 2)];
                        }
                        encoded.get(transferBuf, 0, bufferInfo.size);

                        int flags = 0;
                        if ((bufferInfo.flags & MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0) {
                            flags |= Protocol.VIDEO_FLAG_CONFIG;
                        }
                        if ((bufferInfo.flags & MediaCodec.BUFFER_FLAG_KEY_FRAME) != 0) {
                            flags |= Protocol.VIDEO_FLAG_KEYFRAME;
                        }

                        Protocol.writeVideoPacket(
                                out,
                                flags,
                                bufferInfo.presentationTimeUs,
                                transferBuf,
                                0,
                                bufferInfo.size
                        );
                    }
                    codec.releaseOutputBuffer(outputIndex, false);

                    if ((bufferInfo.flags & MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) {
                        return false;
                    }
                }

                long now = System.currentTimeMillis();
                if (now - lastRotationPollMs >= 250L) {
                    lastRotationPollMs = now;
                    DisplayInfoSnapshot latest = DisplayInfoSnapshot.query(displayId);
                    if (!latest.hasSameGeometry(activeInfo)) {
                        sharedDisplayInfo.set(latest);
                        return true; // Trigger encoder & display rebuild for new orientation
                    }
                }
            }
            return false;
        } finally {
            activeCodec = null;
            if (displayHandle != null) {
                displayHandle.release();
            }
            if (codec != null) {
                try {
                    codec.stop();
                } catch (Throwable ignored) {
                }
                try {
                    codec.release();
                } catch (Throwable ignored) {
                }
            }
            if (inputSurface != null) {
                try {
                    inputSurface.release();
                } catch (Throwable ignored) {
                }
            }
        }
    }

    private MediaCodec createConfiguredEncoder(int width, int height) throws IOException {
        MediaCodec codec = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_VIDEO_AVC);
        MediaFormat format = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, width, height);
        format.setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface);
        format.setInteger(MediaFormat.KEY_BIT_RATE, bitRate);
        format.setInteger(MediaFormat.KEY_FRAME_RATE, 60);
        format.setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 2);
        format.setLong(MediaFormat.KEY_REPEAT_PREVIOUS_FRAME_AFTER, 100_000L);
        if (Build.VERSION.SDK_INT >= 29) {
            format.setInteger(MediaFormat.KEY_MAX_B_FRAMES, 0);
        }
        codec.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE);
        return codec;
    }

    private MirrorDisplayHandle createMirrorDisplay(
            DisplayInfoSnapshot info,
            int videoWidth,
            int videoHeight,
            Surface surface
    ) {
        // Strategy 1: DisplayManager.createVirtualDisplay(String, int, int, int, Surface) (Android 10-16+)
        try {
            Method createVd = DisplayManager.class.getMethod(
                    "createVirtualDisplay",
                    String.class,
                    int.class,
                    int.class,
                    int.class,
                    Surface.class
            );
            VirtualDisplay vd = (VirtualDisplay) createVd.invoke(
                    null,
                    "android-mirror",
                    videoWidth,
                    videoHeight,
                    info.displayId,
                    surface
            );
            if (vd != null) {
                return MirrorDisplayHandle.fromVirtualDisplay(vd);
            }
        } catch (Throwable t) {
            System.err.println("[MirrorServer] DisplayManager.createVirtualDisplay unavailable, trying fallback: " + t);
        }

        // Strategy 2: SurfaceControl.createDisplay (Android 9-13)
        try {
            Class<?> sc = Class.forName("android.view.SurfaceControl");
            boolean secure = Build.VERSION.SDK_INT < 30
                    || (Build.VERSION.SDK_INT == 30 && !"S".equals(Build.VERSION.CODENAME));
            Method createDisplay = sc.getMethod("createDisplay", String.class, boolean.class);
            IBinder token = (IBinder) createDisplay.invoke(null, "android-mirror", secure);
            configureSurfaceControlDisplay(sc, token, surface, info, videoWidth, videoHeight);
            Method destroyDisplay = sc.getMethod("destroyDisplay", IBinder.class);
            return MirrorDisplayHandle.fromSurfaceToken(token, destroyDisplay);
        } catch (Throwable t) {
            System.err.println("[MirrorServer] SurfaceControl.createDisplay unavailable, trying DisplayControl: " + t);
        }

        // Strategy 3: DisplayControl via ClassLoaderFactory from services.jar (Android 14+ OEM ROM fallback)
        try {
            Class<?> clfClass = Class.forName("com.android.internal.os.ClassLoaderFactory");
            Method createCl = clfClass.getDeclaredMethod(
                    "createClassLoader",
                    String.class,
                    String.class,
                    String.class,
                    ClassLoader.class,
                    int.class,
                    boolean.class,
                    String.class
            );
            createCl.setAccessible(true);
            ClassLoader cl = (ClassLoader) createCl.invoke(
                    null,
                    "/system/framework/services.jar",
                    null,
                    null,
                    ClassLoader.getSystemClassLoader(),
                    0,
                    true,
                    null
            );
            Class<?> dcClass = cl.loadClass("com.android.server.display.DisplayControl");
            Method loadLib = Runtime.class.getDeclaredMethod("loadLibrary0", Class.class, String.class);
            loadLib.setAccessible(true);
            loadLib.invoke(Runtime.getRuntime(), dcClass, "android_servers");

            Method createDisplay = dcClass.getMethod("createVirtualDisplay", String.class, boolean.class);
            IBinder token = (IBinder) createDisplay.invoke(null, "android-mirror", false);
            Class<?> sc = Class.forName("android.view.SurfaceControl");
            configureSurfaceControlDisplay(sc, token, surface, info, videoWidth, videoHeight);
            Method destroyDisplay = dcClass.getMethod("destroyVirtualDisplay", IBinder.class);
            return MirrorDisplayHandle.fromSurfaceToken(token, destroyDisplay);
        } catch (Throwable t) {
            throw new IllegalStateException("Unable to create mirror display via any Android API strategy", t);
        }
    }

    private static void configureSurfaceControlDisplay(
            Class<?> sc,
            IBinder displayToken,
            Surface surface,
            DisplayInfoSnapshot info,
            int videoWidth,
            int videoHeight
    ) throws Exception {
        Method openTx = sc.getMethod("openTransaction");
        Method closeTx = sc.getMethod("closeTransaction");
        Method setSurface = sc.getMethod("setDisplaySurface", IBinder.class, Surface.class);
        Method setProj = sc.getMethod("setDisplayProjection", IBinder.class, int.class, Rect.class, Rect.class);
        Method setStack = sc.getMethod("setDisplayLayerStack", IBinder.class, int.class);

        Rect layerStackRect = new Rect(0, 0, info.logicalWidth, info.logicalHeight);
        Rect displayRect = new Rect(0, 0, videoWidth, videoHeight);

        openTx.invoke(null);
        try {
            setSurface.invoke(null, displayToken, surface);
            setProj.invoke(null, displayToken, 0, layerStackRect, displayRect);
            setStack.invoke(null, displayToken, info.layerStack);
        } finally {
            closeTx.invoke(null);
        }
    }

    private static final class MirrorDisplayHandle {
        private final VirtualDisplay virtualDisplay;
        private final IBinder surfaceToken;
        private final Method destroyMethod;

        private MirrorDisplayHandle(VirtualDisplay vd, IBinder token, Method destroyMethod) {
            this.virtualDisplay = vd;
            this.surfaceToken = token;
            this.destroyMethod = destroyMethod;
        }

        static MirrorDisplayHandle fromVirtualDisplay(VirtualDisplay vd) {
            return new MirrorDisplayHandle(vd, null, null);
        }

        static MirrorDisplayHandle fromSurfaceToken(IBinder token, Method destroyMethod) {
            return new MirrorDisplayHandle(null, token, destroyMethod);
        }

        void release() {
            if (virtualDisplay != null) {
                try {
                    virtualDisplay.release();
                } catch (Throwable ignored) {
                }
            }
            if (surfaceToken != null && destroyMethod != null) {
                try {
                    destroyMethod.invoke(null, surfaceToken);
                } catch (Throwable ignored) {
                }
            }
        }
    }
}
