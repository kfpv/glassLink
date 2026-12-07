# Third-party notices

The repository's MIT license covers original project code. Third-party code and
dependencies retain their own licenses.

- [TargetBridge](https://github.com/swellweb/targetBridge) informed the project.
  Its [MIT notice](LICENSES/TargetBridge-MIT.txt) applies to any reused portions.
- The Intel ProRes build uses [FFmpeg](https://ffmpeg.org/) under the LGPL.
  The build helper pins the upstream revision and applies the patch in
  `App/tools/tests`. [LGPL 2.1 text](LICENSES/FFmpeg-LGPL-2.1.txt)
- The Intel GPU decoder uses [MoltenVK](https://github.com/KhronosGroup/MoltenVK)
  under Apache 2.0. [MoltenVK license](https://github.com/KhronosGroup/MoltenVK/blob/v1.4.2/LICENSE)
- The Bluetooth receiver uses [BlueZ libsbc](https://kernel.org/pub/linux/bluetooth/)
  under LGPL 2.1 or later. Its build script downloads the pinned source and keeps
  the source archive and license with the built app.
- Building the FFmpeg shaders uses [glslang](https://github.com/KhronosGroup/glslang).
  [glslang license](https://github.com/KhronosGroup/glslang/blob/16.6.0/LICENSE.txt)
