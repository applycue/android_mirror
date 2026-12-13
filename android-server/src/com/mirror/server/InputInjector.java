package com.mirror.server;

import android.content.ClipData;
import android.os.IBinder;
import android.os.SystemClock;
import android.view.InputDevice;
import android.view.InputEvent;
import android.view.KeyCharacterMap;
import android.view.KeyEvent;
import android.view.MotionEvent;

import java.lang.reflect.Method;
import java.util.concurrent.atomic.AtomicReference;

/**
 * Injects real-time touch (single & multi-touch pinch), trackpad scroll, hardware/navigation keys,
 * keyboard typing, clipboard paste, and notification shade gestures directly via InputManager.
 */
public final class InputInjector {
    private static final int INJECT_INPUT_EVENT_MODE_ASYNC = 0;
    private static final int MAX_POINTERS = 4;

    private final int displayId;
    private final AtomicReference<DisplayInfoSnapshot> sharedDisplayInfo;

    private final Object inputManager;
    private final Method injectInputEventMethod;
    private final Method setDisplayIdMethod;

    // Multi-touch pointer tracking (supports single finger tap/drag + 2-finger pinch)
    private final int[] activePointerIds = new int[MAX_POINTERS];
    private final float[] activeX = new float[MAX_POINTERS];
    private final float[] activeY = new float[MAX_POINTERS];
    private int activeCount = 0;
    private long touchDownTime = 0L;

    private final MotionEvent.PointerProperties[] pointerProps = new MotionEvent.PointerProperties[MAX_POINTERS];
    private final MotionEvent.PointerCoords[] pointerCoords = new MotionEvent.PointerCoords[MAX_POINTERS];

    private final MotionEvent.PointerProperties[] scrollProps = new MotionEvent.PointerProperties[1];
    private final MotionEvent.PointerCoords[] scrollCoords = new MotionEvent.PointerCoords[1];

    private KeyCharacterMap keyCharacterMap;

    public InputInjector(int displayId, AtomicReference<DisplayInfoSnapshot> sharedDisplayInfo) {
        this.displayId = displayId;
        this.sharedDisplayInfo = sharedDisplayInfo;

        Object resolvedManager = null;
        Method resolvedInject = null;
        try {
            // Android 14+ (API 34+) prefers InputManagerGlobal.getInstance()
            Class<?> imgClass = Class.forName("android.hardware.input.InputManagerGlobal");
            Method getInstance = imgClass.getDeclaredMethod("getInstance");
            getInstance.setAccessible(true);
            resolvedManager = getInstance.invoke(null);
            resolvedInject = imgClass.getMethod("injectInputEvent", InputEvent.class, int.class);
        } catch (Throwable ignored) {
            try {
                Class<?> imClass = Class.forName("android.hardware.input.InputManager");
                Method getInstance = imClass.getDeclaredMethod("getInstance");
                getInstance.setAccessible(true);
                resolvedManager = getInstance.invoke(null);
                resolvedInject = imClass.getMethod("injectInputEvent", InputEvent.class, int.class);
            } catch (Throwable t) {
                System.err.println("[MirrorServer] Failed to bind InputManager: " + t);
            }
        }
        this.inputManager = resolvedManager;
        this.injectInputEventMethod = resolvedInject;

        Method setDisp = null;
        try {
            setDisp = InputEvent.class.getMethod("setDisplayId", int.class);
        } catch (Throwable ignored) {
        }
        this.setDisplayIdMethod = setDisp;

        for (int i = 0; i < MAX_POINTERS; i++) {
            MotionEvent.PointerProperties p = new MotionEvent.PointerProperties();
            p.toolType = MotionEvent.TOOL_TYPE_FINGER;
            pointerProps[i] = p;
            pointerCoords[i] = new MotionEvent.PointerCoords();
        }

        MotionEvent.PointerProperties sp = new MotionEvent.PointerProperties();
        sp.id = 0;
        sp.toolType = MotionEvent.TOOL_TYPE_MOUSE;
        scrollProps[0] = sp;
        scrollCoords[0] = new MotionEvent.PointerCoords();
    }

    private float clamp01(float val) {
        if (Float.isNaN(val)) return 0.5f;
        return Math.max(0.0f, Math.min(1.0f, val));
    }

    private float[] toDeviceCoords(float normX, float normY) {
        DisplayInfoSnapshot info = sharedDisplayInfo.get();
        int width = (info != null && info.logicalWidth > 0) ? info.logicalWidth : 1080;
        int height = (info != null && info.logicalHeight > 0) ? info.logicalHeight : 2400;
        float x = clamp01(normX) * (width - 1);
        float y = clamp01(normY) * (height - 1);
        return new float[] { x, y };
    }

    public synchronized void injectTouch(int action, int pointerId, float normX, float normY) {
        float[] xy = toDeviceCoords(normX, normY);
        float x = xy[0];
        float y = xy[1];
        long now = SystemClock.uptimeMillis();

        if (action == Protocol.TOUCH_ACTION_CANCEL) {
            if (activeCount > 0) {
                emitTouchEvent(touchDownTime, now, MotionEvent.ACTION_CANCEL, 0.0f);
                activeCount = 0;
            }
            return;
        }

        int index = findPointerIndex(pointerId);

        if (action == Protocol.TOUCH_ACTION_DOWN) {
            if (index < 0) {
                if (activeCount >= MAX_POINTERS) {
                    return;
                }
                index = activeCount++;
                activePointerIds[index] = pointerId;
            }
            activeX[index] = x;
            activeY[index] = y;

            int motionAction;
            if (activeCount == 1) {
                touchDownTime = now;
                motionAction = MotionEvent.ACTION_DOWN;
            } else {
                motionAction = MotionEvent.ACTION_POINTER_DOWN
                        | (index << MotionEvent.ACTION_POINTER_INDEX_SHIFT);
            }
            emitTouchEvent(touchDownTime, now, motionAction, 1.0f);
        } else if (action == Protocol.TOUCH_ACTION_MOVE) {
            if (index < 0) {
                return;
            }
            activeX[index] = x;
            activeY[index] = y;
            emitTouchEvent(touchDownTime, now, MotionEvent.ACTION_MOVE, 1.0f);
        } else if (action == Protocol.TOUCH_ACTION_UP) {
            if (index < 0) {
                return;
            }
            activeX[index] = x;
            activeY[index] = y;

            int motionAction;
            float pressure;
            if (activeCount == 1) {
                motionAction = MotionEvent.ACTION_UP;
                pressure = 0.0f;
            } else {
                motionAction = MotionEvent.ACTION_POINTER_UP
                        | (index << MotionEvent.ACTION_POINTER_INDEX_SHIFT);
                pressure = 1.0f;
            }
            emitTouchEvent(touchDownTime, now, motionAction, pressure);
            removePointerAt(index);
        }
    }

    private int findPointerIndex(int pointerId) {
        for (int i = 0; i < activeCount; i++) {
            if (activePointerIds[i] == pointerId) {
                return i;
            }
        }
        return -1;
    }

    private void removePointerAt(int index) {
        for (int i = index; i < activeCount - 1; i++) {
            activePointerIds[i] = activePointerIds[i + 1];
            activeX[i] = activeX[i + 1];
            activeY[i] = activeY[i + 1];
        }
        activeCount--;
    }

    private void emitTouchEvent(long downTime, long eventTime, int motionAction, float pressure) {
        for (int i = 0; i < activeCount; i++) {
            pointerProps[i].id = activePointerIds[i];
            pointerProps[i].toolType = MotionEvent.TOOL_TYPE_FINGER;
            MotionEvent.PointerCoords c = pointerCoords[i];
            c.clear();
            c.x = activeX[i];
            c.y = activeY[i];
            c.pressure = pressure;
            c.size = 1.0f;
        }

        MotionEvent event = MotionEvent.obtain(
                downTime,
                eventTime,
                motionAction,
                activeCount,
                pointerProps,
                pointerCoords,
                0,
                0,
                1.0f,
                1.0f,
                0,
                0,
                InputDevice.SOURCE_TOUCHSCREEN,
                0
        );
        try {
            injectEvent(event);
        } finally {
            event.recycle();
        }
    }

    public synchronized void injectScroll(float normX, float normY, float hScroll, float vScroll) {
        if (hScroll == 0.0f && vScroll == 0.0f) {
            return;
        }
        float[] xy = toDeviceCoords(normX, normY);
        long now = SystemClock.uptimeMillis();

        MotionEvent.PointerCoords c = scrollCoords[0];
        c.clear();
        c.x = xy[0];
        c.y = xy[1];
        c.setAxisValue(MotionEvent.AXIS_HSCROLL, hScroll);
        c.setAxisValue(MotionEvent.AXIS_VSCROLL, vScroll);

        MotionEvent event = MotionEvent.obtain(
                now,
                now,
                MotionEvent.ACTION_SCROLL,
                1,
                scrollProps,
                scrollCoords,
                0,
                0,
                1.0f,
                1.0f,
                0,
                0,
                InputDevice.SOURCE_MOUSE,
                0
        );
        try {
            injectEvent(event);
        } finally {
            event.recycle();
        }
    }

    public void injectKey(int action, int keyCode, int metaState, int repeat) {
        long now = SystemClock.uptimeMillis();
        if (action == Protocol.KEY_ACTION_CLICK) {
            sendSingleKeyEvent(now, now, KeyEvent.ACTION_DOWN, keyCode, 0, metaState);
            sendSingleKeyEvent(now, SystemClock.uptimeMillis(), KeyEvent.ACTION_UP, keyCode, 0, metaState);
        } else {
            int androidAction = (action == Protocol.KEY_ACTION_UP) ? KeyEvent.ACTION_UP : KeyEvent.ACTION_DOWN;
            sendSingleKeyEvent(now, now, androidAction, keyCode, repeat, metaState);
        }
    }

    private void sendSingleKeyEvent(
            long downTime,
            long eventTime,
            int androidAction,
            int keyCode,
            int repeat,
            int metaState
    ) {
        KeyEvent event = new KeyEvent(
                downTime,
                eventTime,
                androidAction,
                keyCode,
                repeat,
                metaState,
                KeyCharacterMap.VIRTUAL_KEYBOARD,
                0,
                KeyEvent.FLAG_FROM_SYSTEM,
                InputDevice.SOURCE_KEYBOARD
        );
        injectEvent(event);
    }

    public void injectText(String text) {
        if (text == null || text.isEmpty()) {
            return;
        }
        if (keyCharacterMap == null) {
            keyCharacterMap = KeyCharacterMap.load(KeyCharacterMap.VIRTUAL_KEYBOARD);
        }
        StringBuilder unmappable = null;
        char[] single = new char[1];

        for (int i = 0; i < text.length(); i++) {
            char ch = text.charAt(i);
            if (ch == '\n' || ch == '\r') {
                injectKey(Protocol.KEY_ACTION_CLICK, KeyEvent.KEYCODE_ENTER, 0, 0);
                continue;
            } else if (ch == '\t') {
                injectKey(Protocol.KEY_ACTION_CLICK, KeyEvent.KEYCODE_TAB, 0, 0);
                continue;
            }
            single[0] = ch;
            KeyEvent[] events = keyCharacterMap.getEvents(single);
            if (events != null && events.length > 0) {
                for (KeyEvent ev : events) {
                    injectEvent(ev);
                }
            } else {
                // Emoji / non-Latin Unicode surrogate pairs -> fallback via clipboard paste
                if (unmappable == null) {
                    unmappable = new StringBuilder();
                }
                unmappable.append(ch);
            }
        }

        if (unmappable != null && unmappable.length() > 0) {
            setClipboardAndPaste(unmappable.toString(), true);
        }
    }

    public void setClipboardAndPaste(String text, boolean pasteImmediately) {
        if (text == null) {
            return;
        }
        boolean copied = setSystemClipboard(text);
        if (pasteImmediately && copied) {
            // KEYCODE_PASTE = 279 (API 24+)
            injectKey(Protocol.KEY_ACTION_CLICK, 279, 0, 0);
        }
    }

    private boolean setSystemClipboard(String text) {
        try {
            Object binder = getSystemServiceBinder("clipboard");
            if (binder == null) {
                return false;
            }
            Class<?> stubClass = Class.forName("android.content.IClipboard$Stub");
            Method asInterface = stubClass.getMethod("asInterface", IBinder.class);
            Object clipboard = asInterface.invoke(null, binder);
            if (clipboard == null) {
                return false;
            }

            ClipData clip = ClipData.newPlainText("android-mirror", text);
            for (Method m : clipboard.getClass().getMethods()) {
                if (!"setPrimaryClip".equals(m.getName())) {
                    continue;
                }
                Class<?>[] params = m.getParameterTypes();
                Object[] args = buildClipboardArgs(params, clip);
                if (args != null) {
                    m.invoke(clipboard, args);
                    return true;
                }
            }
        } catch (Throwable t) {
            System.err.println("[MirrorServer] Clipboard sync failed: " + t);
        }
        return false;
    }

    private static Object[] buildClipboardArgs(Class<?>[] params, ClipData clip) {
        if (params.length == 0 || !ClipData.class.isAssignableFrom(params[0])) {
            return null;
        }
        Object[] args = new Object[params.length];
        args[0] = clip;
        boolean seenPackageName = false;
        for (int i = 1; i < params.length; i++) {
            Class<?> p = params[i];
            if (p == String.class) {
                if (!seenPackageName) {
                    args[i] = "com.android.shell";
                    seenPackageName = true;
                } else {
                    args[i] = null; // attributionTag
                }
            } else if (p == int.class) {
                args[i] = 0; // userId = 0 / deviceId = 0
            } else if (p == boolean.class) {
                args[i] = true; // userIntended
            } else {
                return null;
            }
        }
        return args;
    }

    public void wakeScreenIfNeeded() {
        try {
            Object binder = getSystemServiceBinder("power");
            if (binder != null) {
                Class<?> stubClass = Class.forName("android.os.IPowerManager$Stub");
                Object powerManager = stubClass.getMethod("asInterface", IBinder.class).invoke(null, binder);
                Method isInteractive = powerManager.getClass().getMethod("isInteractive");
                Boolean interactive = (Boolean) isInteractive.invoke(powerManager);
                if (Boolean.TRUE.equals(interactive)) {
                    return; // Already awake
                }
            }
        } catch (Throwable ignored) {
        }
        // KEYCODE_WAKEUP = 224
        injectKey(Protocol.KEY_ACTION_CLICK, KeyEvent.KEYCODE_WAKEUP, 0, 0);
    }

    public void setNotificationShadeExpanded(boolean expand) {
        try {
            Object binder = getSystemServiceBinder("statusbar");
            if (binder == null) {
                return;
            }
            Class<?> stubClass = Class.forName("com.android.internal.statusbar.IStatusBarService$Stub");
            Object statusBar = stubClass.getMethod("asInterface", IBinder.class).invoke(null, binder);
            String methodName = expand ? "expandNotificationsPanel" : "collapsePanels";
            statusBar.getClass().getMethod(methodName).invoke(statusBar);
        } catch (Throwable t) {
            System.err.println("[MirrorServer] StatusBar action failed: " + t);
        }
    }

    private static Object getSystemServiceBinder(String serviceName) throws Exception {
        Class<?> smClass = Class.forName("android.os.ServiceManager");
        Method getService = smClass.getMethod("getService", String.class);
        return getService.invoke(null, serviceName);
    }

    private void injectEvent(InputEvent event) {
        if (inputManager == null || injectInputEventMethod == null) {
            return;
        }
        try {
            if (setDisplayIdMethod != null) {
                setDisplayIdMethod.invoke(event, displayId);
            }
            injectInputEventMethod.invoke(inputManager, event, INJECT_INPUT_EVENT_MODE_ASYNC);
        } catch (Throwable t) {
            System.err.println("[MirrorServer] injectInputEvent error: " + t);
        }
    }
}
