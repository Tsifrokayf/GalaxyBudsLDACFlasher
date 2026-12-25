#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="GalaxyBuds LDAC Flasher.app"
APP_DIR="$ROOT/$APP_NAME"
CONTENTS="$APP_DIR/Contents"
MACOS="$CONTENTS/MacOS"
RES="$CONTENTS/Resources"
BIN_NAME="GalaxyBudsLDACFlasher"

echo "[1/5] Preparing app bundle structure..."
rm -rf "$APP_DIR"
mkdir -p "$MACOS" "$RES/ui"

echo "[2/5] Compiling native Swift binary (IOBluetooth + WebKit + CryptoKit)..."
swiftc \
  -O \
  -framework Cocoa \
  -framework WebKit \
  -framework IOBluetooth \
  -framework UniformTypeIdentifiers \
  -framework CryptoKit \
  "$ROOT/Sources/Models.swift" \
  "$ROOT/Sources/SppProtocol.swift" \
  "$ROOT/Sources/FotaEngine.swift" \
  "$ROOT/Sources/BluetoothBridge.swift" \
  "$ROOT/Sources/BackupAndPatchService.swift" \
  "$ROOT/Sources/FlasherController.swift" \
  "$ROOT/Sources/AppDelegate.swift" \
  "$ROOT/Sources/main.swift" \
  -o "$MACOS/$BIN_NAME"

echo "[3/5] Installing macOS AppIcon.icns..."
if [ -f "$ROOT/Resources/AppIcon.icns" ]; then
  cp "$ROOT/Resources/AppIcon.icns" "$RES/AppIcon.icns"
else
  python3 "$ROOT/scripts/build_icons.py"
  cp "$ROOT/Resources/AppIcon.icns" "$RES/AppIcon.icns"
fi

echo "[4/5] Copying UI assets, patcher bundle, and Info.plist..."
cp -R "$ROOT/Resources/ui/"* "$RES/ui/"

# Bundle the open-source BES Cortex-M33 patcher cleanly inside the app (zero proprietary firmware .bin files)
PATCHER_SRC="$ROOT/patcher"
if [ ! -d "$PATCHER_SRC" ]; then
  PATCHER_SRC="$ROOT/../GalaxyBudsLDAC"
fi
if [ -d "$PATCHER_SRC" ]; then
  mkdir -p "$RES/GalaxyBudsLDAC"
  cp "$PATCHER_SRC"/*.py "$PATCHER_SRC"/*.c "$PATCHER_SRC"/*.h "$PATCHER_SRC"/*.S "$RES/GalaxyBudsLDAC/"
fi

cat > "$CONTENTS/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>ru</string>
  <key>CFBundleDisplayName</key>
  <string>Galaxy Buds LDAC Flasher</string>
  <key>CFBundleExecutable</key>
  <string>GalaxyBudsLDACFlasher</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundleIdentifier</key>
  <string>com.galaxybuds.ldacflasher</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>Galaxy Buds LDAC Flasher</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>1.1.0</string>
  <key>CFBundleVersion</key>
  <string>110</string>
  <key>LSMinimumSystemVersion</key>
  <string>13.0</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSBluetoothAlwaysUsageDescription</key>
  <string>Galaxy Buds LDAC Flasher использует Bluetooth RFCOMM (SPP) для определения модели наушников, чтения версии прошивки и безопасной прошивки по Samsung FOTA.</string>
  <key>NSBluetoothPeripheralUsageDescription</key>
  <string>Galaxy Buds LDAC Flasher использует Bluetooth для связи с наушниками Samsung Galaxy Buds.</string>
</dict>
</plist>
PLIST

echo "[5/5] Ad-hoc signing app bundle..."
codesign --force --deep --sign - "$APP_DIR"

echo "BUILD OK -> $APP_DIR"
