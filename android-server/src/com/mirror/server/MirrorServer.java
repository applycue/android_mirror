package com.mirror.server;

import android.net.LocalServerSocket;
import android.net.LocalSocket;
import android.os.Build;
import android.os.Looper;

import java.io.BufferedInputStream;
import java.io.BufferedOutputStream;
import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.EOFException;
import java.io.IOException;
import java.util.concurrent.atomic.AtomicReference;

/**
 * Main entrypoint invoked on the Android device via:
 * CLASSPATH=/data/local/tmp/android-mirror-server.jar app_process / com.mirror.server.MirrorServer [maxSize] [bitRate]
 */
public final class MirrorServer {
    private MirrorServer() {}

    public static void main(String[] args) {
        Thread.setDefaultUncaughtExceptionHandler((t, e) -> {
            System.err.println("[MirrorServer] Uncaught exception on " + t.getName() + ": " + e);
            e.printStackTrace(System.err);
        });

        try {
            if (Looper.getMainLooper() == null) {
                Looper.prepareMainLooper();
            }
        } catch (Throwable ignored) {
        }

        int maxSize = 1280;
        int bitRate = 8_000_000;
        if (args.length >= 1) {
            maxSize = parsePositiveInt(args[0], maxSize);
        }
        if (args.length >= 2) {
            bitRate = parsePositiveInt(args[1], bitRate);
        }

        try (LocalServerSocket serverSocket = new LocalServerSocket(Protocol.SOCKET_NAME)) {
            System.out.println("MIRROR_SERVER_LISTENING");
            System.out.flush();

            try (LocalSocket clientSocket = serverSocket.accept()) {
                handleSession(clientSocket, maxSize, bitRate);
            }
        } catch (Throwable t) {
            System.err.println("[MirrorServer] Fatal error: " + t.getMessage());
            t.printStackTrace(System.err);
            System.exit(1);
        }
        System.exit(0);
    }

    private static void handleSession(LocalSocket socket, int maxSize, int bitRate) throws IOException {
        DataInputStream in = new DataInputStream(new BufferedInputStream(socket.getInputStream(), 16 * 1024));
        DataOutputStream out = new DataOutputStream(new BufferedOutputStream(socket.getOutputStream(), 128 * 1024));

        int displayId = 0;
        DisplayInfoSnapshot initialInfo = DisplayInfoSnapshot.query(displayId);
        AtomicReference<DisplayInfoSnapshot> sharedInfo = new AtomicReference<>(initialInfo);

        InputInjector injector = new InputInjector(displayId, sharedInfo);
        DisplayCapture capture = new DisplayCapture(displayId, maxSize, bitRate, sharedInfo);

        // Wake the device display on connect so the user sees their lockscreen/home right away
        injector.wakeScreenIfNeeded();

        int[] initialVideoSize = initialInfo.computeVideoSize(maxSize);
        String deviceName = buildDeviceName();

        Protocol.writeHandshake(
                out,
                deviceName,
                initialVideoSize[0],
                initialVideoSize[1],
                initialInfo.logicalWidth,
                initialInfo.logicalHeight,
                initialInfo.rotation
        );

        Thread controlThread = new Thread(() -> runControlLoop(in, injector, capture), "mirror-control-reader");
        controlThread.setDaemon(true);
        controlThread.start();

        try {
            capture.streamLoop(out, initialInfo);
        } finally {
            capture.stop();
        }
    }

    private static void runControlLoop(DataInputStream in, InputInjector injector, DisplayCapture capture) {
        try {
            while (!Thread.currentThread().isInterrupted()) {
                byte msgType = in.readByte();
                switch (msgType) {
                    case Protocol.MSG_TOUCH: {
                        int action = in.readUnsignedByte();
                        int pointerId = in.readInt();
                        float normX = in.readFloat();
                        float normY = in.readFloat();
                        injector.injectTouch(action, pointerId, normX, normY);
                        break;
                    }
                    case Protocol.MSG_SCROLL: {
                        float normX = in.readFloat();
                        float normY = in.readFloat();
                        float hScroll = in.readFloat();
                        float vScroll = in.readFloat();
                        injector.injectScroll(normX, normY, hScroll, vScroll);
                        break;
                    }
                    case Protocol.MSG_KEY: {
                        int action = in.readUnsignedByte();
                        int keyCode = in.readInt();
                        int metaState = in.readInt();
                        int repeat = in.readInt();
                        injector.injectKey(action, keyCode, metaState, repeat);
                        break;
                    }
                    case Protocol.MSG_TEXT: {
                        int len = in.readInt();
                        String text = Protocol.readUtf8(in, len);
                        injector.injectText(text);
                        break;
                    }
                    case Protocol.MSG_CLIPBOARD: {
                        boolean pasteNow = in.readUnsignedByte() != 0;
                        int len = in.readInt();
                        String text = Protocol.readUtf8(in, len);
                        injector.setClipboardAndPaste(text, pasteNow);
                        break;
                    }
                    case Protocol.MSG_COMMAND: {
                        int cmd = in.readUnsignedByte();
                        if (cmd == Protocol.CMD_REQUEST_SYNC_FRAME) {
                            capture.requestSyncFrame();
                        } else if (cmd == Protocol.CMD_WAKE_SCREEN) {
                            injector.wakeScreenIfNeeded();
                        } else if (cmd == Protocol.CMD_EXPAND_NOTIFICATIONS) {
                            injector.setNotificationShadeExpanded(true);
                        } else if (cmd == Protocol.CMD_COLLAPSE_PANELS) {
                            injector.setNotificationShadeExpanded(false);
                        }
                        break;
                    }
                    default:
                        System.err.println("[MirrorServer] Unknown control packet type: " + msgType);
                        return;
                }
            }
        } catch (EOFException ignored) {
            // Client disconnected normally
        } catch (IOException e) {
            System.err.println("[MirrorServer] Control stream closed: " + e.getMessage());
        } finally {
            capture.stop();
        }
    }

    private static String buildDeviceName() {
        String manufacturer = Build.MANUFACTURER != null ? Build.MANUFACTURER.trim() : "";
        String model = Build.MODEL != null ? Build.MODEL.trim() : "Android Device";
        if (manufacturer.isEmpty() || model.toLowerCase().startsWith(manufacturer.toLowerCase())) {
            return model;
        }
        return Character.toUpperCase(manufacturer.charAt(0)) + manufacturer.substring(1) + " " + model;
    }

    private static int parsePositiveInt(String raw, int fallback) {
        try {
            int parsed = Integer.parseInt(raw);
            return parsed > 0 ? parsed : fallback;
        } catch (NumberFormatException ignored) {
            return fallback;
        }
    }
}
