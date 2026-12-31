#!/usr/bin/env bash
set -euo pipefail
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
cd "$(dirname "$0")"

if [ ! -x ./phone-pad-hid ] || [ hid_injector.swift -nt ./phone-pad-hid ]; then
  echo "Compiling bare-metal Swift UDP + CGEvent HID injector..."
  swiftc -O hid_injector.swift -o phone-pad-hid
fi

# Build signed PhonePadAirPods.app (Mac AirPods Pro IMU + CoreBluetooth BLE Peripheral)
APP_DIR="./PhonePadAirPods.app"
APP_BIN="$APP_DIR/Contents/MacOS/PhonePadAirPods"
if [ ! -x "$APP_BIN" ] || [ airpods_bridge.swift -nt "$APP_BIN" ] || [ impact_haptics.swift -nt "$APP_BIN" ]; then
  echo "Building native macOS AirPods Pro + CoreBluetooth BLE + Impact Haptics bridge..."
  mkdir -p "$APP_DIR/Contents/MacOS"
  cat > "$APP_DIR/Contents/Info.plist" << 'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key>
  <string>com.identitehome.phonepad.airpods</string>
  <key>CFBundleName</key>
  <string>PhonePadAirPods</string>
  <key>CFBundleExecutable</key>
  <string>PhonePadAirPods</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>1.1</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSMotionUsageDescription</key>
  <string>PhonePad reads AirPods Pro head motion for hands-free game controls and telemetry.</string>
  <key>NSBluetoothAlwaysUsageDescription</key>
  <string>PhonePad uses Bluetooth Low Energy for wireless controller input from your iPhone.</string>
  <key>NSAudioCaptureUsageDescription</key>
  <string>PhonePad taps game audio in real time to drive DualSense-style impact haptics on your iPhone.</string>
</dict>
</plist>
PLIST
  swiftc -O airpods_bridge.swift impact_haptics.swift \
    -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "$APP_DIR/Contents/Info.plist" \
    -o "$APP_BIN"
  SIGN_ID="${PHONEPAD_SIGN_ID:-$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development:/{print $2; exit}')}"
  codesign --force --sign "${SIGN_ID:--}" "$APP_DIR" 2>/dev/null || codesign --force --sign - "$APP_DIR"
fi

# Advertise Bonjour UDP service (_phonepad._udp :8445) across USB & Wi-Fi interfaces
pkill -f "dns-sd -R PhonePad _phonepad._udp" 2>/dev/null || true
/usr/bin/dns-sd -R PhonePad _phonepad._udp local 8445 >/dev/null 2>&1 &

# Launch Mac AirPods + BLE bridge in background (LSUIElement = no Dock icon)
pkill -f "PhonePadAirPods.app/Contents/MacOS/PhonePadAirPods" 2>/dev/null || true
open -g -a "$PWD/PhonePadAirPods.app" || true

exec python3 server.py
