#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SDK_ROOT="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Library/Android/sdk}}"

if [[ ! -d "$SDK_ROOT" ]]; then
  echo "Error: Android SDK not found at $SDK_ROOT (set ANDROID_HOME or ANDROID_SDK_ROOT)." >&2
  exit 1
fi

# Pick latest available android.jar and d8 from SDK
ANDROID_JAR="$(ls -1 "$SDK_ROOT"/platforms/android-*/android.jar 2>/dev/null | sort -V | tail -n 1)"
D8_BIN="$(ls -1 "$SDK_ROOT"/build-tools/*/d8 2>/dev/null | sort -V | tail -n 1)"

if [[ -z "$ANDROID_JAR" || ! -f "$ANDROID_JAR" ]]; then
  echo "Error: Could not find android.jar under $SDK_ROOT/platforms/" >&2
  exit 1
fi
if [[ -z "$D8_BIN" || ! -x "$D8_BIN" ]]; then
  echo "Error: Could not find d8 under $SDK_ROOT/build-tools/" >&2
  exit 1
fi

BUILD_DIR="$ROOT_DIR/.build/android-server"
CLASSES_DIR="$BUILD_DIR/classes"
RESOURCES_DIR="$ROOT_DIR/Sources/AndroidMirror/Resources"
OUTPUT_JAR="$RESOURCES_DIR/android-mirror-server.jar"

rm -rf "$BUILD_DIR"
mkdir -p "$CLASSES_DIR" "$RESOURCES_DIR"

echo "[1/2] Compiling Android agent Java sources against $(basename "$(dirname "$ANDROID_JAR")")..."
javac \
  --release 8 \
  -Xlint:-options \
  -cp "$ANDROID_JAR" \
  -d "$CLASSES_DIR" \
  "$ROOT_DIR"/android-server/src/com/mirror/server/*.java

echo "[2/2] Dexing classes into $OUTPUT_JAR using $(basename "$(dirname "$D8_BIN")")/d8..."
CLASS_FILES=()
while IFS= read -r -d '' file; do
  CLASS_FILES+=("$file")
done < <(find "$CLASSES_DIR" -name "*.class" -print0)

"$D8_BIN" \
  --release \
  --min-api 26 \
  --lib "$ANDROID_JAR" \
  --output "$OUTPUT_JAR" \
  "${CLASS_FILES[@]}"

echo "Built Android server JAR: $OUTPUT_JAR ($(wc -c < "$OUTPUT_JAR" | tr -d ' ') bytes)"
