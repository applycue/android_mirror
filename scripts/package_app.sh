#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

# 1. Build on-device Android server JAR first
"$ROOT_DIR/scripts/build_server.sh"

# 2. Build release macOS binary via SwiftPM
echo "[3/4] Building native macOS release binary..."
swift build -c release

BIN_DIR="$(swift build -c release --show-bin-path)"
EXECUTABLE="$BIN_DIR/AndroidMirror"

# 3. Assemble AndroidMirror.app bundle
APP_DIR="$ROOT_DIR/build/AndroidMirror.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

echo "[4/4] Packaging $APP_DIR..."
rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cp "$EXECUTABLE" "$MACOS_DIR/AndroidMirror"
cp "$ROOT_DIR/Sources/AndroidMirror/Resources/android-mirror-server.jar" "$RESOURCES_DIR/android-mirror-server.jar"

# Copy SwiftPM resource bundle if present so Bundle.module works inside .app
if [[ -d "$BIN_DIR/AndroidMirror_AndroidMirror.bundle" ]]; then
  cp -R "$BIN_DIR/AndroidMirror_AndroidMirror.bundle" "$RESOURCES_DIR/"
fi

cat > "$CONTENTS_DIR/Info.plist" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>AndroidMirror</string>
    <key>CFBundleIdentifier</key>
    <string>com.androidmirror.mac</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Android Mirror</string>
    <key>CFBundleDisplayName</key>
    <string>Android Mirror</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
EOF

# Sign with macOS Hardened Runtime (--options runtime) to block DYLD injection & task_for_pid attaches
codesign --force --deep --options runtime --sign - "$APP_DIR"

echo "Successfully packaged (Hardened Runtime enabled): $APP_DIR"
