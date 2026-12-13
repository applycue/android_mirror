package com.mirror.server;

import java.lang.reflect.Field;
import java.lang.reflect.Method;

/**
 * Snapshot of the primary display dimensions, rotation, and layerStack obtained via
 * DisplayManagerGlobal reflection (works inside app_process without an Activity Context).
 */
public final class DisplayInfoSnapshot {
    public final int displayId;
    public final int logicalWidth;
    public final int logicalHeight;
    public final int rotation;
    public final int layerStack;

    public DisplayInfoSnapshot(int displayId, int logicalWidth, int logicalHeight, int rotation, int layerStack) {
        this.displayId = displayId;
        this.logicalWidth = logicalWidth;
        this.logicalHeight = logicalHeight;
        this.rotation = rotation;
        this.layerStack = layerStack;
    }

    /**
     * Computes target H.264 encoding dimensions that preserve aspect ratio,
     * respect maxSize, and align both width and height to multiples of 8.
     */
    public int[] computeVideoSize(int maxSize) {
        int w = logicalWidth;
        int h = logicalHeight;
        if (maxSize > 0 && (w > maxSize || h > maxSize)) {
            if (w >= h) {
                h = Math.round((float) h * maxSize / w);
                w = maxSize;
            } else {
                w = Math.round((float) w * maxSize / h);
                h = maxSize;
            }
        }
        // Hardware H.264 encoders require even dimensions, ideally multiples of 8
        w = Math.max(128, (w + 4) & ~7);
        h = Math.max(128, (h + 4) & ~7);
        return new int[] { w, h };
    }

    public boolean hasSameGeometry(DisplayInfoSnapshot other) {
        if (other == null) {
            return false;
        }
        return this.logicalWidth == other.logicalWidth
                && this.logicalHeight == other.logicalHeight
                && this.rotation == other.rotation;
    }

    public static DisplayInfoSnapshot query(int displayId) {
        try {
            Class<?> dmgClass = Class.forName("android.hardware.display.DisplayManagerGlobal");
            Method getInstance = dmgClass.getDeclaredMethod("getInstance");
            getInstance.setAccessible(true);
            Object dmg = getInstance.invoke(null);

            Method getDisplayInfo = dmgClass.getMethod("getDisplayInfo", int.class);
            Object info = getDisplayInfo.invoke(dmg, displayId);
            if (info == null) {
                throw new IllegalStateException("DisplayManagerGlobal.getDisplayInfo(" + displayId + ") returned null");
            }

            Class<?> infoClass = info.getClass();
            int width = getIntField(infoClass, info, "logicalWidth", 1080);
            int height = getIntField(infoClass, info, "logicalHeight", 2400);
            int rotation = getIntField(infoClass, info, "rotation", 0);
            int layerStack = getIntField(infoClass, info, "layerStack", 0);
            return new DisplayInfoSnapshot(displayId, width, height, rotation, layerStack);
        } catch (Throwable t) {
            System.err.println("[MirrorServer] Warning: fallback display info due to: " + t);
            return new DisplayInfoSnapshot(displayId, 1080, 2400, 0, 0);
        }
    }

    private static int getIntField(Class<?> cls, Object instance, String name, int fallback) {
        try {
            Field f = cls.getDeclaredField(name);
            f.setAccessible(true);
            return f.getInt(instance);
        } catch (Throwable ignored) {
            return fallback;
        }
    }
}
