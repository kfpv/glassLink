#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
identity="${GLASSLINK_SIGNING_IDENTITY:-$(security find-identity -v -p codesigning | awk '/"Apple Development:/ {print $2; exit}')}"
bundle=build/glassLinkAudio.driver
package_stage="$(mktemp -d "${TMPDIR:-/tmp}/glasslink-audio-package.XXXXXX")"
trap 'rm -rf "$package_stage"' EXIT
mkdir -p "$bundle/Contents/MacOS" "$package_stage/root/Library/Audio/Plug-Ins/HAL" "$package_stage/scripts"
for arch in arm64 x86_64; do
  xcrun clang -arch "$arch" -mmacosx-version-min=13.0 -O3 -std=c11 -Wall -Wextra -bundle App/Drivers/Audio/glassLinkAudio.c -framework CoreFoundation -o "build/$arch/glassLinkAudio"
done
lipo -create build/arm64/glassLinkAudio build/x86_64/glassLinkAudio -output "$bundle/Contents/MacOS/glassLinkAudio"
cat > "$bundle/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd"><plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>dev.kfpv.glasslink.audio</string>
<key>CFBundleName</key><string>glassLink Audio</string>
<key>CFBundleExecutable</key><string>glassLinkAudio</string>
<key>CFBundlePackageType</key><string>BNDL</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>0.1.0</string>
<key>CFPlugInDynamicRegistration</key><false/>
<key>CFPlugInFactories</key><dict><key>749413D3-B19D-4B6B-8206-262A10D07866</key><string>glassLinkAudioFactory</string></dict>
<key>CFPlugInTypes</key><dict><key>443ABAB8-E7B3-491A-B985-BEB9187030DB</key><array><string>749413D3-B19D-4B6B-8206-262A10D07866</string></array></dict>
</dict></plist>
PLIST
codesign --force --sign "$identity" --timestamp=none "$bundle"
codesign --verify --strict "$bundle"
ditto --noextattr --norsrc "$bundle" "$package_stage/root/Library/Audio/Plug-Ins/HAL/glassLinkAudio.driver"
codesign --verify --strict "$package_stage/root/Library/Audio/Plug-Ins/HAL/glassLinkAudio.driver"
cat > "$package_stage/scripts/postinstall" <<'SCRIPT'
#!/bin/sh
# Let HAL enumerate the new user-space driver. No kernel extensions or reboot.
/usr/bin/killall coreaudiod 2>/dev/null || true
exit 0
SCRIPT
chmod 755 "$package_stage/scripts/postinstall"
pkgbuild --root "$package_stage/root" --scripts "$package_stage/scripts" --identifier dev.kfpv.glasslink.audio.installer --version 0.1.0 --install-location / build/glassLinkAudio.pkg
