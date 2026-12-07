# Built-in Bluetooth speaker experiment

Status on 2026-11-09: a Pixel 8 Pro sent standard A2DP SBC audio to the
built-in radio, the receiver decoded and rendered it through CoreAudio, and the
user confirmed audible playback after the physical iMac output was unmuted.
The original output had been muted at zero.

The main app now bundles the receiver and a root radio helper. The GUI stays
under the normal user account. The helper temporarily releases the native A2DP
port and watches the app lifetime. Bluetooth speaker volume, glassLink volume,
and local desktop volume have separate persistent settings. A Bluetooth pause
keeps its connected session's volume; disconnect restores the desktop setting.
See [the app guide](../../BLUETOOTH.md).

AVRCP absolute volume is implemented behind **Sync phone volume (experimental)**,
which defaults off. On November 9, the Pixel sent actual SetAbsoluteVolume
commands after the receiver initiated AVCTP at AVDTP OPEN. The commands changed
the hardware speaker volume and persisted matching values. The user confirmed
it worked. Reverse synchronization and repeated reconnects remain unverified.
Earlier MacBook radio tests did not complete a usable AVRCP exchange.
The private callback wrapper is used only in this experimental mode. Baseline
speaker mode preserves the native AVRCP configuration.

Test machine: iMac18,3, macOS 13.7.8, built-in BCM20703A2. Earlier findings below
are retained as investigation history, not the current playback status.

## Build and inspect

```sh
bash App/tools/bluetooth/build.sh
"build/bluetooth/glassLink Bluetooth Prototype.app/Contents/MacOS/sink-probe" --validate
"build/bluetooth/glassLink Bluetooth Prototype.app/Contents/MacOS/sink-probe" --validate --psm 0x1001
"build/bluetooth/glassLink Bluetooth Prototype.app/Contents/MacOS/sink-probe"
"build/bluetooth/glassLink Bluetooth Peer.app/Contents/MacOS/peer-probe" --help
```

The validation commands only parse the SDP record in process. Default execution
reads controller metadata without publishing. `--api-info` reads Objective-C
runtime method names; it does not construct or invoke private manager objects.

## Live diagnostic modes

```sh
# Standard AVDTP port. On the tested iMac this fails publication with daemon
# result 402 because the native audio stack already registers the port.
"build/bluetooth/glassLink Bluetooth Prototype.app/Contents/MacOS/sink-probe" --publish --seconds 10

# Diagnostic custom port. Publication succeeds, but this is not a replacement
# for the standard A2DP port used by Android.
"build/bluetooth/glassLink Bluetooth Prototype.app/Contents/MacOS/sink-probe" --publish --psm 0x1001 --seconds 60
```

`--listen-only` requests channel notifications without publishing a service.
A non-nil notification object is not proof that system-owned traffic reaches us.
The custom-port mode also requests notifications for port 25, so that the test
can distinguish a custom channel from the system's audio connection.

`--speaker-class` asks macOS to temporarily advertise the speaker device class.
It restores the previously reported class on SIGINT/SIGTERM or timeout. Apple
limits the temporary class request to 120 seconds, so a longer process lifetime
does not imply the requested class remains active throughout.

Records are transient, never persistent. The probe removes its record on orderly
exit. It neither changes the Bluetooth controller's power nor removes pairings.
It logs protocol metadata, not media bytes, microphone input, or audio files.
The default probe rejects stream configuration. `--receive-audio` enables the
SBC receiver described below. Standard Pixel signaling, configuration, media decoding and audible playback were verified on November 9.

## Ventura limitations found

- Short service-class UUIDs caused bluetoothd to crash during service publication
  twice. Its local SDP search dereferences a null context. The equivalent
  128-bit Bluetooth-base service UUID avoids that path. Keep it full length;
  do not reintroduce a short service-class UUID on this OS.
- Port 25 / 0x0019 is owned by Apple's AVDTP stack by default. Publication fails
  with daemon result 402. The temporary override below releases it. Dynamic port
  4097 / 0x1001 publishes and removes successfully.
- A synthetic MacBook client reached the custom port, but bluetoothd rejected it
  with `Can't find service UUID associated with psm:0x1001`. This is a second
  legacy API routing failure, not successful protocol delivery.
- With the MacBook Bluetooth connection closed, the Pixel still reached Apple's
  native AVDTP handler. It returned six endpoints and the phone disconnected.
  The advertised service did not change the native handler into a sink.
- `DisableA2DP` appears in connection policy code. We did not establish that it
  deregisters the audio port, and did not change it or restart bluetoothd for it.
- Private `CBClassicManager` registration fixed custom-port routing in later
  tests. It has not replaced Apple's AVDTP handler on port 25.

## Standard speaker prototype and temporary launcher

On November 9, an explicit Classic connection to the nearby Pixel caused full
SDP discovery. The daemon found AudioSource, and the diagnostic read its PSM as
25. This repaired the previously missing discovery metadata in that run;
incoming standard Pixel audio was subsequently verified.

The source now supports `--prime-source ADDRESS` on the receiver, and
`--source ADDRESS` after a speaker-test launcher mode. It requests a Classic
connection with the Audio Source UUID and reports success only after finding
that paired peer's source service on port 25. The attempt is bounded to 30
seconds. An unavailable phone does not stop the listener. This discovery step preceded the successful standard Pixel media session. Example after building:

```sh
build/bluetooth/native-a2dp-disable-probe --speaker-fifteen-minute-test --source PHONE_ADDRESS
```

The receiver now reads discoverability from CBClassicManager. The legacy
preference getter returned zero even while bluetoothd confirmed discovery was
on; relying on that getter produced misleading readiness metadata.

The actual port-ownership solution is a root-user preference in
`com.apple.MobileBluetooth.debug`, dictionary `a2dp`, boolean `ServiceSettings`.
Setting it to false and restarting bluetoothd disables the native A2DP source
service. The daemon logged `Using override value 0 for service a2dp`, and our
public IOBluetooth SDP/L2CAP receiver then registered standard port 25.

This needs administrator execution for the configuration step and daemon
restart. The receiver and decoder run as the normal user. No USB takeover,
private signing entitlement, SIP change or kernel extension is involved.
Disabling the native A2DP source temporarily removes the iMac's normal outgoing
Bluetooth music service. Restarts briefly disconnect its Bluetooth peripherals.

Build on the iMac with `bash App/tools/bluetooth/build.sh`. In the existing iMac
root shell, the complete temporary test is one command:

```sh
build/bluetooth/native-a2dp-disable-probe --speaker-five-minute-test
```

This iMac18,3-only diagnostic saves the exact prior root preference, disables the
native service, restarts bluetoothd, waits for startup, then launches the receiver
as the logged-in console user. It publishes the sink, enables discoverability temporarily,
and accepts SBC at 44.1/48 kHz stereo/joint stereo. Select the iMac as a media
output on the source device. The generated test is deliberately quiet; the
receiver's playback queue volume is 0.3.

The receiver runs for 270 seconds, then restores discoverability and its
transient service. The root helper restores the previous preference and restarts
the native daemon. Ctrl-C also restores it. Startup and Ctrl-C restoration were
verified, including the receiver's normal-user UID and no remaining probe.
The two-minute automatic restore was also verified in earlier tests.

The helper keeps a root-only recovery snapshot until successful restoration.
If the helper itself was killed with SIGKILL or the machine lost power mid-test,
run this from the iMac root shell:

```sh
build/bluetooth/native-a2dp-disable-probe --restore-backup
```

The helper refuses a second test while a recovery snapshot exists. Nothing is
installed as a launch daemon or login item. This prototype hardcodes the tested
machine model and normal username; it is not a general privileged installer.

### What passed

- Before the override, a MacBook DISCOVER query decoded six native endpoints,
  all sources. With our receiver on port 25 it decoded one sink, SEID 1.
- Standard DISCOVER, GET_CAPABILITIES, SET_CONFIGURATION and OPEN reached our
  receiver. The MacBook's native stack also opened a separate media channel and
  published `iMac van Kristupa` as a CoreAudio Bluetooth output.
- libsbc 2.1 encode/decode and corrupt-CRC tests passed at 44.1 and 48 kHz on
  both machines. Its pinned upstream source and LGPL license remain under
  `build/bluetooth/sbc/sbc-2.1`.
- The iMac playback self-test generated 225 RTP/SBC packets locally, decoded
  144,000 stereo frames, and completed all 144,000 through built-in CoreAudio
  output. It reported no decode errors, packet loss or dropped PCM frames. This
  bypasses Bluetooth. Its silence-fill count includes the explicit drain after
  the clip and is not a clean live-streaming underrun measurement.

```sh
"build/bluetooth/glassLink Bluetooth Peer.app/Contents/MacOS/sbc-tone-source" --codec-test
"build/bluetooth/glassLink Bluetooth Prototype.app/Contents/MacOS/sink-probe" --playback-selftest
```

### What has not passed

The optional `--register-classic-service` experiment adds the full Audio Sink
UUID through CBClassicManager after public publication. Registration succeeded,
but the Pixel retry at 15:54 still failed with the same missing-UUID error.
This is not a fix and is not enabled by the speaker launcher.

The generic incoming-channel handler looks up the remote peer's service-to-PSM
mapping. During the Pixel failure, the daemon performed only a D2D/networking
SDP lookup. The cached phone services showed PAN on PSM 15 and no Audio Source
record on PSM 25. The normal public SDP query is a return-zero stub in the
tested Ventura IOBluetooth framework, so immediate query success is not useful
evidence. `source-sdp-probe.m` reads cached service metadata and can reproduce
that query timeout. It is a diagnostic, not a discovery repair.

`native-audio-source --discover-source ADDRESS` tests the newer Classic connect
API with an explicit source UUID. It reports success only if the link is up and
an Audio Source record actually exists on PSM 25. The Pixel was unreachable
during the later 19:24 test. The privileged CBController API also returned
CBErrorDomain -71168 when run as root on the iMac. These tests do not establish
that every native-stack workaround is blocked.

`--speaker-fifteen-minute-test` is available for coordinated diagnostics. It
runs the receiver for 870 seconds with the same restoration behavior, and
renews the temporary speaker device class every 90 seconds. It does not enable
the failed extra Classic registration. The receiver logs its expiry time.

A synchronized Pixel retry at 15:42 on November 8 established a fresh pairing
and encryption successfully, then requested PSM 25. bluetoothd rejected the
incoming channel with `Can't find service UUID associated with psm:0x19`.
No channel reached the receiver. Owning the port and MacBook negotiation did
not prove that Android incoming channels would route correctly. Re-pairing
again is not a fix for this demonstrated daemon routing failure.

The optional diagnostic `--connect-source ADDRESS`, used with `--publish
--receive-audio`, attempts outgoing signaling to an already paired source.
Its first Pixel test failed asynchronously with `0xe00002bc`; it is not a
working fallback or part of the temporary speaker launcher.

No standard media packets have yet reached the receiver during a normal source
playback test. A MacBook AudioQueue tone completed locally but produced no
AVDTP START or received PCM. That is not an end-to-end audio success. The direct
HAL alternative is prepared but has not completed a live test because the native
output was not reliably recreated during subsequent connection attempts.

The generic MacBook test source hit Apple's same-PSM channel reuse/rejection,
result 24; it is retained for codec and signaling diagnostics, not as a proven
media sender. The native MacBook stack bypassed that issue and opened two
channels successfully. Private CBController/CBConnection control returned
CBErrorDomain -71168. UI automation failed with stale AX elements and
`noWindowsAvailable`. A requested Pixel test window ended without a connection
arriving, so phone compatibility is still unverified.

`SBCSink.m` handles stream setup and RTP/SBC parsing. `LivePCMPlayback.m` uses a
fixed 48,000-byte ring and three small output buffers; it does not retain a music
recording. AAC, AVRCP volume/transport controls, fragmented SBC media packets,
latency tuning, long-running reconnect behavior and glassLink standby integration
are not implemented or verified. Do not install this as a production service
before a real phone media test succeeds.

## Successful custom service and audio test

`private-service-probe.m` obtains `CBClassicManager` through the IOBluetooth
coordinator, registers a vendor service UUID, and attaches paired-peer L2CAP
callbacks. This corrects the legacy UUID-to-PSM association failure above.
Both IOBluetooth and CoreBluetooth must be linked. This uses private macOS APIs
and is isolated from the main app.

The build script puts this test at the Peer app's `peer-probe` executable.
The earlier public client is retained alongside it as `legacy-peer-probe`.

```sh
# iMac, using the already-paired MacBook's Bluetooth address:
"build/bluetooth/glassLink Bluetooth Peer.app/Contents/MacOS/peer-probe" --publish --peer MACBOOK_ADDRESS --audio-test --seconds 120

# MacBook, after server publication completes:
"build/bluetooth/glassLink Bluetooth Peer.app/Contents/MacOS/peer-probe" --connect IMAC_ADDRESS --psm 4103 --audio-test --seconds 40
```

4103 was the dynamically allocated port in the clean successful run, not a fixed
protocol constant. Check the server's local SDP database after publication before
reusing it. Run only one server for this UUID at once. Omitting `--audio-test`
on both ends runs a tiny discovery-shaped request/reply check instead. That is
a custom-channel test, not full AVDTP negotiation. These examples assume the
existing Bluetooth permission grant and paired machines.

Verified in the live audio run:

- MacBook sent 288,016 bytes, including a 16-byte header and 144,000 mono PCM
  samples at 48 kHz, signed 16-bit. The quiet 440 Hz tone was generated in process.
- iMac selected its built-in CoreAudio output without changing the default output.
  AudioQueue completed all 144,000 frames. This checks the software playback path;
  the room's acoustic output was not recorded or independently measured.
- iMac returned a sample count and FNV-1a checksum. MacBook verified both.
- It took 9.56 seconds from channel opening to buffered playback starting.
  Playback lasted three seconds. This is not evidence of real-time music
  performance, low latency, SBC/AAC decoding, or native phone compatibility.

The server removes its transient service on timeout or SIGINT/SIGTERM. The tests
use no microphone, system-audio capture, media recordings, login items, or drivers.
Logs and the full report are in the main checkout under
`measurements/bluetooth-built-in-2026-11-08`.

## Internal USB ownership experiment

The iMac's built-in controller appears in IORegistry as USB VID 0x05ac, PID 0x8296,
location 0x14500000. Another user-space Bluetooth stack could in principle provide
A2DP if it owned this radio. Ownership and restoration have not been demonstrated.

`build-usb-probe.py` downloads pinned libusb 1.0.30 source, checks its SHA256, and
builds a standalone probe using the upstream Xcode configuration. It installs
nothing and needs only Command Line Tools and Python 3. Build it on the iMac:

```sh
python3 App/tools/bluetooth/build-usb-probe.py
build/bluetooth/usb/usb-controller-probe --inspect
```

Both unprivileged and root libusb scans exposed two other USB devices but could
not create the legacy USB plug-in for the Bluetooth device. Debug output reports
`out of resources` for location 0x14500000. The built-in device therefore never
reaches libusb's detach operation.

The same build script also builds `usb-host-probe.m` with Apple's modern
IOUSBHost framework. It matches the exact VID/PID and location, then either tries
a normal open with `--open`, or immediate capture and destruction with
`--capture-and-restore`. Root execution through the user's supplied tmux session
found exactly one controller. Both modes returned `kIOReturnUnsupported`,
0xe00002c7. Neither acquired the device.

IORegistry exposes the restriction directly on that controller:

```text
UsbUserClientEntitlementRequired = com.apple.bluetooth.control
```

A separate copy of the modern probe was ad-hoc signed with
`usb-host-probe.entitlements`. macOS killed it before execution. AMFI logs state
that the code has restricted entitlements and its signature validation failed.
Root alone and self-declaring the entitlement are therefore insufficient on
this system. The entitlement file is retained as evidence of the failed test,
not as a working signing recipe. The normal build does not apply it.

The libusb `--capture-and-restore` mode is also prepared but has not reached its
detach operation. It refuses unprivileged execution and ambiguous/missing device
matches. If device capture were available, it would disconnect all Bluetooth
peripherals temporarily. Apple's documented destruction behavior resets the
captured device and registers its drivers again. Restoration would still need
a live verification before building a dependable product around this approach.

The USB tests made no SIP change, kernel extension, pairing reset, firmware
upload, preference edit or driver unload. The later native-service override is
documented above. The native controller remained
powered and bluetoothd stayed PID 52923 after the root tests. All probes exited.

This USB route remains blocked by the private entitlement. It is no longer
necessary for the demonstrated standard-port signaling route above, which uses
the native service override instead.

References:

- [libusb macOS capture implementation at v1.0.30](https://github.com/libusb/libusb/blob/v1.0.30/libusb/os/darwin_usb.c)
- [BTstack libusb port](https://github.com/bluekitchen/btstack/blob/master/port/libusb/README.md)
