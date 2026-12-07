#!/bin/bash
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
deps="$root/build/prores-gpu-deps"
ffmpeg_ref=793f6013e775827b3b7a5b8845ae9d239949cfa2
glslang_version=16.6.0
moltenvk_version=1.4.2
moltenvk_sha=f95765a6229cb7b915990a2890ce12ebe36a730b021545d3d52ae69ce4c4024e

if [[ -f "$deps/ffmpeg-x86-build/libavcodec/libavcodec.a" &&
      -f "$deps/ffmpeg-x86-build/libavutil/libavutil.a" &&
      -f "$deps/MoltenVK/MoltenVK/dylib/macOS/libMoltenVK.dylib" ]]; then
  echo "ProRes dependencies are already built."
  exit 0
fi
if [[ -e "$deps" ]]; then
  echo "Move the incomplete dependency directory aside before retrying: $deps" >&2
  exit 1
fi

export DEVELOPER_DIR="${DEVELOPER_DIR:-$(xcode-select -p)}"
export SDKROOT="${SDKROOT:-$(xcrun --sdk macosx --show-sdk-path)}"
jobs=${GLASSLINK_BUILD_JOBS:-2}
mkdir -p "$deps"
cd "$deps"

curl -fsSL --retry 3 "https://github.com/KhronosGroup/MoltenVK/releases/download/v$moltenvk_version/MoltenVK-macos.tar" -o MoltenVK.tar
printf '%s  MoltenVK.tar\n' "$moltenvk_sha" | shasum -a 256 -c -
tar -xf MoltenVK.tar

curl -fsSL --retry 3 "https://codeload.github.com/KhronosGroup/glslang/tar.gz/refs/tags/$glslang_version" -o glslang.tar.gz
tar -xzf glslang.tar.gz
cmake -S "glslang-$glslang_version" -B glslang-build -DCMAKE_BUILD_TYPE=Release \
  -DENABLE_OPT=OFF -DENABLE_HLSL=OFF
cmake --build glslang-build --target glslang-standalone --parallel "$jobs"

curl -fsSL --retry 3 "https://codeload.github.com/FFmpeg/FFmpeg/tar.gz/$ffmpeg_ref" -o ffmpeg.tar.gz
mkdir FFmpeg-master ffmpeg-x86-build
tar -xzf ffmpeg.tar.gz --strip-components=1 -C FFmpeg-master
patch -d FFmpeg-master -p1 -t -N < "$root/App/tools/tests/ffmpeg_prores_moltenvk.patch"
cd ffmpeg-x86-build
../FFmpeg-master/configure --arch=x86_64 --target-os=darwin --enable-cross-compile --cc=clang \
  --disable-debug --disable-autodetect --disable-everything --disable-doc --disable-x86asm --disable-network \
  --disable-programs --enable-vulkan --enable-decoder=prores --enable-hwaccel=prores_vulkan \
  --extra-cflags='-arch x86_64 -mmacosx-version-min=13.0 -I../MoltenVK/MoltenVK/include' \
  --extra-ldflags='-arch x86_64 -mmacosx-version-min=13.0' \
  --glslc=../glslang-build/StandAlone/glslang
make -j"$jobs" libavcodec/libavcodec.a libavutil/libavutil.a
