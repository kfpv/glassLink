# glassLink

A standalone AppKit app and CLI that sends a full 5K virtual desktop over Thunderbolt Bridge and renders it on the iMac with Metal. The installed GUI uses uncompressed full-range 8-bit NV12, automatic discovery, f.lux gamma forwarding and synchronized presentation. The host has separate speaker, microphone and camera toggles, physical iMac brightness control, and a Reduce tearing option.

Raw synthetic transport can sustain 5K60. Whole-desktop capture cadence remains variable in controlled tests; the complete path is not certified stable 5K60. The host also offers an experimental 10-bit 30 FPS profile, verified with changing on-screen content. Full captured 10-bit 60 FPS remains unresolved.

## Build and install

1. On the MacBook, install Xcode 26 or newer, CMake, and Python 3. The iMac only needs the built app. Open Xcode once to finish setup. In **Xcode → Settings → Locations**, select Xcode under **Command Line Tools**.
2. In **Xcode → Settings → Accounts**, add your Apple Account. Select your team, choose **Manage Certificates**, and create an **Apple Development** certificate if you don't already have one.
3. Download and unzip the source archive, open Terminal in its folder, and run:

   ```sh
   bash App/build.sh
   ```

The first run downloads and builds the pinned Intel ProRes dependencies. It then builds and signs `build/glassLink.app` for Intel and Apple Silicon. Build once and copy the same app to both Macs. If Xcode lists multiple identities, set `GLASSLINK_SIGNING_IDENTITY` to select one. Use the same team for updates so macOS can recognize the app and Bluetooth helper.

Builds reuse unchanged native objects and driver packages. Swift uses incremental compilation with persistent per-file dependency and object files for each architecture. Resources and signing are rebuilt when needed. The default is two Swift compiler jobs; set `GLASSLINK_BUILD_JOBS` between 1 and 16 to change it. Keep `build/arm64`, `build/x86_64`, and `build/incremental-build.json` to retain the caches. Removing `build` forces a clean build.

The builder signs and verifies a staged bundle, then atomically exchanges it with `build/glassLink.app`. Failed builds leave the previously published app available. It rejects concurrent builds and publication if inputs changed during compilation. `python3 App/tools/build_app.py --check` verifies that the published bundle matches current inputs and has valid signatures. Building does not replace either installed or running app.

Install the matching `build/glassLink.app` in `/Applications` on both computers and launch both apps normally. A short setup assistant runs on first launch: the MacBook picks Sends, the iMac picks Displays, then optional extras. Connect the Thunderbolt cable. Afterwards glassLink lives in the menu bar; its panel holds the everyday controls and Settings (⌘,) the rest. Bonjour and scoped link-local IPv6 avoid manual IP entry; Settings → Advanced allows an override. The UI is SwiftUI in `App/Sources/UI`: views read `LinkUIState` and send `LinkIntent`, which `LinkApp` projects and handles.

If macOS asks you to verify the copy you built and transferred, try opening it once. Then open **System Settings → Privacy & Security** and use **Open Anyway** if macOS offers it. Do this only for your own intact build. The exception applies to launching the app. Helper and extension approval still follow their own signing requirements. [Apple’s Open Anyway instructions](https://support.apple.com/en-us/102445)

Screen Recording approval is required on the sender. Drag the app icon shown in setup (or Settings → Permissions) into System Settings if needed, enable it, and accept the additional first-use Allow prompt. Restart when macOS requests it. The receiver does not require Screen Recording permission.

Speaker and microphone sharing use the bundled native duplex audio driver on the MacBook. Enabling them can request its normal administrator installer. No BlackHole dependency exists. Microphone capture requires Microphone approval on the iMac. Native output volume, mute and input gain synchronize with the physical iMac controls. Turning off sharing restores the previous system devices.

Camera sharing requires Camera approval on the iMac and OBS Virtual Camera on the MacBook. The build also includes the native camera extension. Activating that extension requires Apple’s System Extension entitlement and provisioning, which Personal Team signing does not supply.

Brightness controls the actual iMac backlight through a separate connection. Brightness keys can route to the iMac when the pointer is on the virtual display, after Accessibility approval. This is separate from the macOS Displays slider, which the tested virtual-display API cannot expose.

## Bluetooth speaker setup

On an iMac18,3, turn on **Bluetooth speaker** in the menu bar panel (or in
setup, or Settings → Bluetooth). The first time, it installs a helper with one
administrator prompt and restarts Bluetooth once; later toggles never ask again.
**Phone controls volume** (beta) lets the phone set the iMac speaker volume.

With the speaker on, **Pair phone → Start** makes the iMac discoverable for five
minutes. Pair the phone in its Bluetooth settings and select the iMac as the
media output. Later connections use the existing pairing.

Connecting the display leaves Bluetooth audio playing. With **Speakers** enabled
on the MacBook, selecting **glassLink** as the MacBook's sound output gives the
MacBook priority and disconnects the phone's audio. Selecting another output on
the MacBook makes the iMac available for Bluetooth again.

Bluetooth reception uses experimental macOS APIs, tested on an iMac18,3 running
Ventura with a Pixel. The receiver logs connection and buffer timing to
`/var/log/glasslink-bluetooth-<uid>.log`.

## Background and sleep behavior

Synchronized presentation now defaults to three drawable textures on the receiver. Two caused repeated 300–500 ms acquisition waits on the tested Intel iMac. The stream still allows at most two frames in flight. Three drawables can add roughly a refresh of latency under continuous motion; the measured trade-off and remaining capture-cadence limits are documented in the October 21 lag investigation. `gui --drawables 2|3 --inflight 1|2` provides explicit diagnostic overrides.

The GUI appears in the Dock during setup or errors and hides after successful connection. Closing its window keeps it running in the menu bar. Quit (in the panel) stops it. Launch at login is enabled on both current installations; it starts after account login, not before it. Automatic iMac account login remains a separate OS setup step.

The connection starts with the cable link and stops when it disappears. There are no Start/Stop buttons. The virtual desktop is removed on link loss. Physical Thunderbolt training failures can delay the network interface becoming usable; repeated failures open the menu bar panel with a warning.

Receiver Monitor only stays black while disconnected, requests display sleep after 30 seconds, and prevents idle system sleep to preserve remote access. A new stream wakes the panel. Deep system sleep and Thunderbolt wake are not certified.

## Diagnostics and benchmarks

Run `/Applications/glassLink.app/Contents/MacOS/glasslink help` for the CLI. `gui --profile --state-file /tmp/glasslink-state.json` enables diagnostic state and stage profiles. Profiles are saved under `~/Library/Logs/glassLink`; bounded event logs record status changes without pixel content.

The compact performance display reports rolling median, p95 and delivered FPS. Its latency boundary is capture timestamp to reported Metal presentation plus feedback return. It does not measure photons.

Use short isolated stages before end-to-end tests. `bench source`, `capture`, `prepare`, `pack`, `transport`, `render`, and `stream` separate costs. `bench inspect --display ID` reads an existing display. `--external-source --display ID` validates a separate source process rather than accidentally benchmarking wallpaper.

`App/tests/external_capture.py` owns a separate source, validates changing counters, runs capture or the full network/render path, and restores the installed GUIs. `--pattern noise` is demanding; `--pattern ramp` is a lighter calibration. `--source-immediate` removes source-presentation throttling, independently of the receiver's tearing setting. Capture rate, format and backend are explicit experimental options. Legacy CGDisplayStream is obsolete and never selected automatically.

`App/tests/stream.py` uses a separate benchmark port and verifies an actual on-screen renderer screenshot. Large compositor screenshots run separately from timing because they perturb short measurements. `App/tests/resources.py` records process CPU/RSS and whole-GPU/WindowServer baselines. `audio-device-test` silently verifies native routing and restoration with sharing stopped. `App/tests/audio_hal.c --live-input` reads the installed native microphone and reports metadata without saving audio.

The historical temporary f.lux hardware relay is stopped. Do not restart it alongside shader gamma forwarding, or warmth may be applied twice. Earlier README details are preserved in `measurements/readme-before-october-3-consolidation.md`.

The external capture harness supports `--timing` to measure source submission and GPU completion against capture callbacks across separate processes. Its `--stage prepare` measures capture plus packing, and `--stage stream` includes source-to-presentation feedback. Experimental full-range RGB10 capture can also be packed to 10-bit YUV; native P010 remains the GUI choice. For example, run `python3 App/tests/external_capture.py --stage inspect --bits 8 --format auto --colorspace srgb --color-space srgb --clock timer --source-immediate --pattern noise --capture-rate 120 --frames 180 --timing`. Each run restores the installed GUI. Run these tests serially because the harness stops display apps before creating its owned virtual display.

Signed PTS-to-callback and WindowServer-display-time-to-callback differences can be negative. They describe timestamp relationships, not negative physical latency. Source-submission-to-callback is measured independently. Metadata-only timing is disabled in ordinary GUI operation.
