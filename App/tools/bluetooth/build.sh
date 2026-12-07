#!/bin/bash
set -euo pipefail
task_root="$(cd "$(dirname "$0")/../../.." && pwd)"
task_out="$task_root/build/bluetooth/glassLink Bluetooth Prototype.app"
task_arch="${GLASSLINK_BLUETOOTH_ARCH:-$(uname -m)}"
mkdir -p "$task_out/Contents/MacOS"
python3 "$task_root/App/tools/bluetooth/build-sbc.py"
clang -arch "$task_arch" -fobjc-arc -Wall -Wextra -Werror -mmacosx-version-min=13.0 \
  -framework Foundation -framework IOBluetooth -framework CoreBluetooth -framework AudioToolbox -framework CoreAudio \
  -I"$task_root/build/bluetooth/sbc/sbc-2.1/sbc" -I"$task_root/App/Sources" \
  "$task_root/App/tools/bluetooth/sink-probe.m" "$task_root/App/tools/bluetooth/SBCSink.m" \
  "$task_root/App/tools/bluetooth/AVRCPVolume.m" "$task_root/App/Sources/ReceiverVolumeModes.m" "$task_root/App/tools/bluetooth/LivePCMPlayback.m" "$task_root/build/bluetooth/sbc/libsbc.a" \
  -o "$task_out/Contents/MacOS/sink-probe"
cat > "$task_out/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>dev.kfpv.glasslink.bluetooth-prototype</string>
<key>CFBundleName</key><string>glassLink Bluetooth Prototype</string>
<key>CFBundleExecutable</key><string>sink-probe</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSUIElement</key><true/>
<key>NSBluetoothAlwaysUsageDescription</key><string>Test receiving phone audio through the iMac built-in Bluetooth radio.</string>
</dict></plist>
PLIST
codesign --force --sign - "$task_out"
clang -arch "$task_arch" -fobjc-arc -Wall -Wextra -Werror -mmacosx-version-min=13.0 \
  -framework Foundation "$task_root/App/tools/bluetooth/native-a2dp-disable-probe.m" \
  -o "$task_root/build/bluetooth/native-a2dp-disable-probe"
printf '%s\n' "$task_out"
