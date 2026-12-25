#!/bin/bash
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$DIR/.." && pwd)"
SDK="${ANDROID_SDK_ROOT:-$HOME/Library/Android/sdk}"
BT="$SDK/build-tools/37.0.0"
ANDROID_JAR="$SDK/platforms/android-35/android.jar"
KEYSTORE="${BUDS_KEYSTORE:-$DIR/build/debug.jks}"
OUT="$DIR/build"
FINAL_APK="$ROOT/GalaxyBudsFlasher-1.1.0.apk"

if [ ! -f "$ROOT/Resources/buds_patches.bdsp" ]; then
  echo "ERROR: Missing $ROOT/Resources/buds_patches.bdsp (run GalaxyBudsLDAC/gen_patch_bundle.py first)" >&2
  exit 1
fi

rm -rf "$OUT"
mkdir -p "$OUT/assets/ui" "$OUT/res_flat" "$OUT/gen" "$OUT/classes" "$OUT/dex"

echo "[1/6] Staging shared UI & offline .bdsp patch bundle into assets..."
cp -R "$ROOT/Resources/ui/"* "$OUT/assets/ui/"
cp "$ROOT/Resources/buds_patches.bdsp" "$OUT/assets/buds_patches.bdsp"

echo "[2/6] Compiling Android resources & linking manifest..."
"$BT/aapt2" compile --dir "$DIR/res" -o "$OUT/res_flat/res.zip"
"$BT/aapt2" link \
  -I "$ANDROID_JAR" \
  --manifest "$DIR/AndroidManifest.xml" \
  -A "$OUT/assets" \
  --java "$OUT/gen" \
  -o "$OUT/unsigned_unaligned.apk" \
  "$OUT/res_flat/res.zip"

echo "[3/6] Compiling Java 17 sources..."
javac --release 11 \
  -classpath "$ANDROID_JAR" \
  -d "$OUT/classes" \
  $(find "$OUT/gen" -name '*.java') \
  "$DIR/src/com/tsifrokayf/budsflasher/"*.java

echo "[4/6] Converting bytecode to DEX (d8, min-api 29)..."
"$BT/d8" \
  --min-api 29 \
  --lib "$ANDROID_JAR" \
  --output "$OUT/dex" \
  $(find "$OUT/classes" -name '*.class')

echo "[5/6] Packaging, aligning, and signing APK..."
(cd "$OUT/dex" && zip -qj "$OUT/unsigned_unaligned.apk" classes.dex)
"$BT/zipalign" -f -p 4 "$OUT/unsigned_unaligned.apk" "$OUT/unsigned.apk"

if [ ! -f "$KEYSTORE" ]; then
  KEYSTORE="$OUT/debug.jks"
  keytool -genkeypair -v -keystore "$KEYSTORE" -storepass hzfix123 -keypass hzfix123 \
    -alias hzfix -keyalg RSA -keysize 2048 -validity 10000 -dname "CN=Tsifrokayf, O=BudsFlasher" >/dev/null 2>&1
fi

"$BT/apksigner" sign \
  --ks "$KEYSTORE" \
  --ks-key-alias hzfix \
  --ks-pass pass:hzfix123 \
  --key-pass pass:hzfix123 \
  --out "$FINAL_APK" \
  "$OUT/unsigned.apk"

echo "[6/6] Verifying APK signature..."
"$BT/apksigner" verify "$FINAL_APK"
ls -lh "$FINAL_APK"
echo "ANDROID BUILD OK -> $FINAL_APK"
