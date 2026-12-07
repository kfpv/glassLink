#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
identity="${GLASSLINK_SIGNING_IDENTITY:-$(security find-identity -v -p codesigning | awk '/"Apple Development:/ {print $2; exit}')}"
app_bundle="${GLASSLINK_APP_BUNDLE:-build/glassLink.app}"
team="$(codesign -dv "$app_bundle" 2>&1 | sed -n 's/^TeamIdentifier=//p')"
test -n "$team"
bundle=build/dev.kfpv.glasslink.camera.extension.systemextension
mkdir -p "$bundle/Contents/MacOS"
for arch in arm64 x86_64; do
  xcrun clang -arch "$arch" -mmacosx-version-min=13.0 -O3 -fobjc-arc -Wall -Wextra App/Drivers/Camera/main.m -framework Foundation -framework CoreMediaIO -framework CoreMedia -framework CoreVideo -o "build/$arch/glassLinkCamera"
done
lipo -create build/arm64/glassLinkCamera build/x86_64/glassLinkCamera -output "$bundle/Contents/MacOS/glassLinkCamera"
python3 - "$bundle" "$team" <<'PY'
import pathlib,plistlib,sys
bundle,team=sys.argv[1:]
info={'CFBundleIdentifier':'dev.kfpv.glasslink.camera.extension','CFBundleName':'glassLink Camera',
      'CFBundleExecutable':'glassLinkCamera','CFBundlePackageType':'SYSX','CFBundleVersion':'1',
      'CFBundleShortVersionString':'0.1.0','LSMinimumSystemVersion':'13.0',
      'NSSystemExtensionUsageDescription':'Make the iMac camera available to MacBook apps.',
      'CMIOExtension':{'CMIOExtensionMachServiceName':team+'.dev.kfpv.glasslink.camera.extension'}}
pathlib.Path(bundle+'/Contents/Info.plist').write_bytes(plistlib.dumps(info))
pathlib.Path('build/camera.entitlements').write_bytes(plistlib.dumps({'com.apple.security.app-sandbox':True}))
pathlib.Path('build/app.entitlements').write_bytes(plistlib.dumps({'com.apple.developer.system-extension.install':True}))
PY
# A supplied provisioning profile is copied verbatim; no account credentials are stored.
if [[ -n "${GLASSLINK_CAMERA_PROFILE:-}" ]]; then cp "$GLASSLINK_CAMERA_PROFILE" "$bundle/Contents/embedded.provisionprofile"; fi
codesign --force --sign "$identity" --entitlements build/camera.entitlements --timestamp=none "$bundle"
codesign --verify --strict "$bundle"
mkdir -p "$app_bundle/Contents/Library/SystemExtensions"
ditto "$bundle" "$app_bundle/Contents/Library/SystemExtensions/$(basename "$bundle")"
