package com.mirror.server;

import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.IOException;
import java.nio.charset.StandardCharsets;

/**
 * Wire protocol constants and framing helpers between the on-device Android agent
 * and the macOS client over an ADB-forwarded LocalSocket ("localabstract:android_mirror").
 */
public final class Protocol {
    private Protocol() {}

    public static final String SOCKET_NAME = "android_mirror";
    public static final byte[] MAGIC = new byte[] { 'A', 'M', 'I', 'R' };
    public static final int AUTH_TOKEN_BYTE_LENGTH = 16;
    public static final int DEVICE_NAME_FIELD_LENGTH = 64;

    // Server -> Mac packet types
    public static final byte PKT_VIDEO_FRAME = 0x01;
    public static final byte PKT_DISPLAY_CONFIG = 0x02;

    // Video packet flags
    public static final int VIDEO_FLAG_CONFIG = 1 << 0;
    public static final int VIDEO_FLAG_KEYFRAME = 1 << 1;

    // Mac -> Server control message types
    public static final byte MSG_TOUCH = 0x10;
    public static final byte MSG_SCROLL = 0x11;
    public static final byte MSG_KEY = 0x12;
    public static final byte MSG_TEXT = 0x13;
    public static final byte MSG_CLIPBOARD = 0x14;
    public static final byte MSG_COMMAND = 0x15;

    // Touch action codes (mirrors MotionEvent constants for single/multi pointer)
    public static final int TOUCH_ACTION_DOWN = 0;
    public static final int TOUCH_ACTION_UP = 1;
    public static final int TOUCH_ACTION_MOVE = 2;
    public static final int TOUCH_ACTION_CANCEL = 3;

    // Key action codes
    public static final int KEY_ACTION_DOWN = 0;
    public static final int KEY_ACTION_UP = 1;
    public static final int KEY_ACTION_CLICK = 2;

    // Command sub-codes (MSG_COMMAND)
    public static final int CMD_REQUEST_SYNC_FRAME = 0;
    public static final int CMD_WAKE_SCREEN = 1;
    public static final int CMD_EXPAND_NOTIFICATIONS = 2;
    public static final int CMD_COLLAPSE_PANELS = 3;

    public static void writeHandshake(
            DataOutputStream out,
            String deviceName,
            int videoWidth,
            int videoHeight,
            int physicalWidth,
            int physicalHeight,
            int rotation
    ) throws IOException {
        synchronized (out) {
            out.write(MAGIC);
            byte[] nameBytes = new byte[DEVICE_NAME_FIELD_LENGTH];
            if (deviceName != null) {
                byte[] raw = deviceName.getBytes(StandardCharsets.UTF_8);
                System.arraycopy(raw, 0, nameBytes, 0, Math.min(raw.length, DEVICE_NAME_FIELD_LENGTH - 1));
            }
            out.write(nameBytes);
            out.writeInt(videoWidth);
            out.writeInt(videoHeight);
            out.writeInt(physicalWidth);
            out.writeInt(physicalHeight);
            out.writeByte(rotation & 0xFF);
            out.flush();
        }
    }

    public static void writeDisplayConfig(
            DataOutputStream out,
            int videoWidth,
            int videoHeight,
            int physicalWidth,
            int physicalHeight,
            int rotation
    ) throws IOException {
        synchronized (out) {
            out.writeByte(PKT_DISPLAY_CONFIG);
            out.writeInt(videoWidth);
            out.writeInt(videoHeight);
            out.writeInt(physicalWidth);
            out.writeInt(physicalHeight);
            out.writeByte(rotation & 0xFF);
            out.flush();
        }
    }

    public static void writeVideoPacket(
            DataOutputStream out,
            int flags,
            long ptsUs,
            byte[] payload,
            int offset,
            int length
    ) throws IOException {
        synchronized (out) {
            out.writeByte(PKT_VIDEO_FRAME);
            out.writeByte(flags & 0xFF);
            out.writeLong(ptsUs);
            out.writeInt(length);
            out.write(payload, offset, length);
            out.flush();
        }
    }

    public static String readUtf8(DataInputStream in, int byteLength) throws IOException {
        if (byteLength <= 0 || byteLength > 1024 * 1024) {
            return "";
        }
        byte[] buf = new byte[byteLength];
        in.readFully(buf);
        return new String(buf, StandardCharsets.UTF_8);
    }
}
