import AppKit
import ServiceManagement
import AVFoundation
import Darwin
import Foundation

let arguments = Array(CommandLine.arguments.dropFirst())
func option(_ name: String, _ fallback: String) -> String {
  guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else {
    return fallback
  }
  return arguments[index + 1]
}
func flag(_ name: String) -> Bool { arguments.contains(name) }
func fail(_ message: String) -> Never {
  fputs(message + "\n", stderr)
  exit(2)
}
let command = arguments.first ?? "gui"
if command == "gui" { runGUI(arguments: Array(arguments.dropFirst())) }
if command == "help" || flag("--help") {
  print(
    """
    glassLink
      gui [--role host|receiver] [--peer IP] [--profile] [--drawables 2|3] [--inflight 1|2]
          [--capture-backend screenkit|displaystream] (8-bit experimental override)
      receive [--bind IP] [--port 54330] [--code CODE]
      send IP [--mode 5k60|4k60|5k30] [--bits 8|10] [--video-codec raw|proresProxy|proresLT|prores422|proresHQ|prores4444|prores4444XQ] [--code CODE]
      permissions [--request]
      addresses
      devices [--install-audio|--install-camera|--enable-login|--disable-login]
      bench stream IP --frames 180 [--bits 8|10] [--mode 5k60]
      bench transport IP --frames 180  (receiver: --transport-only)
      bench source|capture|prepare|pack|render|upload|generate --frames 120
      bench inspect --display ID --frames 1    read existing display without creating a source

    Shared options:
      --width PIXELS --height PIXELS --fps FPS   override mode
      --frames COUNT                           0 runs until stopped
      --report FILE                            JSON stage timings + CPU/RAM
      --trace FILE                             CSV per-stage timings
      --profile                                enable stage measurements
      --range video|full                       8-bit NV12 range experiment
      --presentation vsync|immediate|transaction  receiver presentation experiment
      --mirror-gamma                           transmit virtual display gamma, including f.lux
      --presentation-feedback                  live capture-to-presentation-return measurements
      --screenshot FILE                        receiver on-screen PNG check
      --synthetic                              demanding synthetic source
      --animate                                changing full-screen capture test
      --external-source --display ID           probe a separate source process
      --inflight 1|2                           bounded frames awaiting render ACK
      --memory auto|private|shared|iosurface          receiver upload path, IOSurface 8-bit
      --drawables 2|3                          receiver presentation buffers
      --socket-buffer BYTES                    65536..8388608, default 4194304
      --capture-rate FPS --capture-depth 1..8   capture scheduling experiment
                                               rate -1 leaves capture unthrottled
      --color-space rec709|srgb|display-p3                 capture and receiver RGB color space
      --capture-backend screenkit|displaystream  legacy API experiment, never automatic
      --capture-format auto|bgra|rgb10|linear|linear-hdr|linear-canonical|p010
                                               floating-point capture experiment
      --capture-filter windows|applications    whole-display filter comparison
      --delta adaptive|tiles|off              adaptive full-frame fallback / exact tiles / baseline
      --pack metal|metal-integer|cpu|direct     integer variant requires P010; direct requires NV12
      --pipeline overlap|serial                compare pack/transfer scheduling
      --marker off|gpu|cpu                     isolated capture benchmark probe
      --source-clock timer|displaylink         benchmark source pacing
      --source-colorspace rec709|srgb|display-p3          benchmark source color conversion
      --ack-stage gpu|receive       experimental sender credit boundary
      --stream-qos default|initiated|interactive  sender/receiver queue
      --capture-qos default|initiated|interactive capture callback queue
      --source-pattern noise|ramp|colors|sparse|mixed|burst|fade|scroll|tiny|chroma
      --delta-cooldown 0...30                  dense-frame fallback experiment
      --verify-dirty-metadata                  isolated capture correctness probe
      --source-immediate                       unthrottled test-source presentation
      --virtual-transfer-function 0..3          private virtual-mode precision experiment
      --virtual-refresh-hz 30..240             virtual refresh independent of video FPS
      --source-fps 1..240                      independent synthetic-source update rate
      --source-timing-file FILE                shared synthetic-source timing, no pixels
      --audio-buffer-ms MS --audio-prefill-ms MS  receiver jitter-buffer experiment
      --source-warmup SECONDS                  start source before capture, 0..10
      --uncached-textures                      receiver mapping comparison
      --render-path packed|planar              10-bit GPU unpack comparison
      --interface NAME                        override automatic local subnet binding

    Modes are candidate configurations, not yet certified presets.
    Video is uncompressed NV12 or losslessly packed 10-bit 4:2:0 over TCP.
    """)
  exit(0)
}
if command == "addresses" {
  IMLAddresses().forEach { print($0) }
  if let address = IMLBridgeIPv6Address() { print("\(address) (bridge0, direct IPv6)") }
  exit(0)
}
let application = NSApplication.shared
// Window-free control commands must not take focus from the receiver.
let hasWindow = command == "send" || command == "receive" || command == "bench"
application.setActivationPolicy(hasWindow ? .accessory : .prohibited)
application.finishLaunching()
if command == "devices" {
  let camera = SystemCamera()
  if flag("--enable-login") || flag("--disable-login") {
    guard !(flag("--enable-login") && flag("--disable-login")) else { fail("Conflicting login options") }
    do {
      if flag("--enable-login") { try SMAppService.mainApp.register() }
      else { try SMAppService.mainApp.unregister() }
    } catch { fail("Login registration failed: \(error.localizedDescription)") }
  }
  if flag("--install-audio") { SystemAudio.install() }
  if flag("--install-camera") {
    camera.install()
    DispatchQueue.main.asyncAfter(deadline: .now()+8) {
      print(String(data: try! JSONSerialization.data(withJSONObject: ["camera_installation": camera.installationStatus]),encoding: .utf8)!); exit(0)
    }
    withExtendedLifetime(camera) { application.run() }; exit(1)
  }
  print(String(data: try! JSONSerialization.data(withJSONObject: ["audio": SystemAudio.installedDevice(), "camera": SystemCamera.installedDevice(), "login_status": SMAppService.mainApp.status.rawValue]),encoding: .utf8)!)
  exit(0)
}
if command == "permissions" {
  if flag("--request") { IMLRequestScreenPermission() }
  print("Screen Recording: \(IMLScreenPermission() ? "granted" : "not granted")")
  exit(IMLScreenPermission() ? 0 : 3)
}
let config = IMLConfig()
config.videoCodec = option("--video-codec", "raw")
guard VideoProfile.Codec(rawValue: config.videoCodec) != nil else { fail("Invalid video codec") }
let mode = option("--mode", "5k60")
switch mode {
case "5k60":
  config.width = 5120
  config.height = 2880
  config.fps = 60
case "4k60":
  config.width = 3840
  config.height = 2160
  config.fps = 60
case "5k30":
  config.width = 5120
  config.height = 2880
  config.fps = 30
default: fail("Unknown mode")
}
func number(_ name: String, _ fallback: Int) -> Int {
  guard let value = Int(option(name, String(fallback))) else { fail("Invalid number for \(name)") }
  return value
}
config.width = number("--width", config.width)
config.height = number("--height", config.height)
config.fps = number("--fps", config.fps)
config.drawables = number("--drawables", 3)
let presentation = option("--presentation", "vsync")
guard ["vsync", "immediate", "transaction"].contains(presentation) else { fail("Unknown presentation mode") }
config.displaySync = presentation != "immediate"
config.transactionPresentation = presentation == "transaction"
config.presentationOverride = flag("--presentation") && (command == "send" || (command == "bench" && arguments.contains("stream")))
config.mirrorGamma = flag("--mirror-gamma")
config.presentationFeedback = flag("--presentation-feedback")
let range = option("--range", "video")
guard ["video", "full"].contains(range) else { fail("Unknown color range") }
config.fullRange = range == "full"

config.markerMethod = option("--marker", "gpu")
config.colorSpace = option("--color-space", config.videoCodec == "raw" ? "rec709" : "srgb")
if !["rec709", "srgb", "display-p3"].contains(config.colorSpace) { fail("Invalid color space") }
config.captureBackend = option("--capture-backend", "screenkit")
if !["screenkit", "displaystream"].contains(config.captureBackend) { fail("Invalid capture backend") }
if config.captureBackend == "displaystream" && !["auto", "rgb10"].contains(option("--capture-format", "auto")) { fail("Legacy capture supports auto 8-bit or rgb10 only") }
config.captureFormat = option("--capture-format", "auto")
config.captureFilter = option("--capture-filter", "windows")
config.captureRate = number("--capture-rate", 0)
config.captureDepth = number("--capture-depth", 3)
let ackStage = option("--ack-stage", "gpu")
guard ["gpu", "receive"].contains(ackStage) else { fail("Invalid acknowledgment stage") }
config.receiveAcknowledgment = ackStage == "receive"
config.streamQoS = option("--stream-qos", "default")
config.captureQoS = option("--capture-qos", "default")
guard ["default", "initiated", "interactive"].contains(config.streamQoS),
  ["default", "initiated", "interactive"].contains(config.captureQoS) else { fail("Invalid queue QoS") }
config.captureDisplayID = number("--display", 0)
guard config.captureDisplayID >= 0 && config.captureDisplayID <= Int(UInt32.max) else { fail("Invalid display ID") }
config.sourceWarmup = number("--source-warmup", 0)
guard (0...10).contains(config.sourceWarmup) else { fail("Source warmup must be 0..10 seconds") }
config.sourceClock = option("--source-clock", "timer")
config.sourceTimingFile = option("--source-timing-file", "")
guard ["timer", "displaylink"].contains(config.sourceClock) else { fail("Unknown source clock") }
config.tracePath = option("--trace", "")
config.profile =
  flag("--profile") || arguments.contains("--report") || arguments.contains("--trace")
  || command == "bench"
config.animate = flag("--animate")
config.virtualTransferFunction = number("--virtual-transfer-function", -1)
config.virtualRefreshHz = number("--virtual-refresh-hz", 0)
config.sourceFPS = number("--source-fps", 0)
guard (0...240).contains(config.sourceFPS) else { fail("Invalid source update rate") }
guard config.virtualRefreshHz == 0 || (30...240).contains(config.virtualRefreshHz) else { fail("Invalid virtual refresh rate") }
guard (-1...3).contains(config.virtualTransferFunction) else { fail("Invalid virtual transfer experiment") }
config.sourceImmediate = flag("--source-immediate")
config.deltaCooldownFrames = number("--delta-cooldown", 1)
if !(0...30).contains(config.deltaCooldownFrames) { fail("delta cooldown must be 0...30 frames") }
config.sourcePattern = option("--source-pattern", "noise")
config.yuvMatrix = option("--yuv-matrix", "rec709")
if !["rec601", "rec709"].contains(config.yuvMatrix) { fail("Invalid YUV matrix") }
if !["noise", "ramp", "colors", "sparse", "mixed", "burst", "fade", "scroll", "tiny", "chroma"].contains(config.sourcePattern) { fail("Invalid source pattern") }
config.sourceColorSpace = option("--source-colorspace", "rec709")
if !["rec709", "srgb", "display-p3"].contains(config.sourceColorSpace) { fail("Invalid source color space") }
config.dirtyVerifyStride = number("--dirty-verify-stride", 1)
if !(1...30).contains(config.dirtyVerifyStride) { fail("dirty verification stride must be 1...30") }
config.verifyDirtyMetadata = flag("--verify-dirty-metadata")
if config.verifyDirtyMetadata && command != "bench" { fail("dirty metadata verification requires bench capture|inspect") }
config.externalSource = flag("--external-source")
if config.externalSource && config.captureDisplayID == 0 { fail("external-source requires --display ID") }
config.cacheTextures = !flag("--uncached-textures")
let pipeline = option("--pipeline", "overlap")
guard ["overlap", "serial"].contains(pipeline) else { fail("Unknown pipeline") }
config.overlap = pipeline == "overlap"
config.inflight = number("--inflight", 2)
config.socketBuffer = number("--socket-buffer", 4_194_304)
config.receiverMemory = option("--memory", "auto")
config.renderPath = option("--render-path", "packed")
config.networkInterface = option("--interface", "auto")
guard ["packed", "planar"].contains(config.renderPath) else { fail("Unknown render path") }
config.bits = number("--bits", 8)
guard !config.fullRange || (config.bits == 8 && config.captureFormat == "auto") ||
  (config.bits == 10 && ["p010", "rgb10"].contains(config.captureFormat)) else {
  fail("Full range requires automatic 8-bit NV12, native 10-bit P010 or RGB10 capture")
}
let packFixture = command == "bench" && arguments.count > 1 && ["pack", "prepare"].contains(arguments[1])
// Bit-exact integer GPU packing is the default for native P010 (matches the GUI);
// float GPU packing remains the default for 444/RGB10 10-bit capture.
let defaultPack = (config.bits == 8 && !packFixture) ? "direct"
  : (config.bits == 10 && config.captureFormat == "p010" ? "metal-integer" : "metal")
config.packMethod = option("--pack", defaultPack)
config.deltaMethod = option("--delta", "adaptive")
guard ["adaptive", "tiles", "off"].contains(config.deltaMethod) else { fail("Unknown delta method") }
config.port = number("--port", 54330)
config.frameLimit = number("--frames", 0)
config.bindAddress = option("--bind", "0.0.0.0")
config.pairingCode = option("--code", "")
config.reportPath = option("--report", "")
config.screenshotPath = option("--screenshot", "")
config.synthetic = flag("--synthetic") || command == "bench"
let values = Set([
  "--video-codec", "--mode", "--width", "--height", "--fps", "--drawables", "--pack", "--delta", "--marker",
  "--dirty-verify-stride", "--delta-cooldown", "--capture-format", "--capture-rate", "--capture-depth", "--trace", "--inflight",
  "--socket-buffer", "--memory", "--bits", "--port", "--frames", "--bind", "--code",
  "--color-space", "--yuv-matrix", "--virtual-transfer-function", "--virtual-refresh-hz", "--source-fps", "--source-timing-file", "--capture-backend", "--ack-stage", "--stream-qos", "--capture-qos", "--report", "--screenshot", "--pipeline", "--source-clock", "--source-colorspace", "--source-pattern", "--source-warmup", "--capture-filter",
  "--render-path",
  "--interface",
  "--range", "--presentation",
  "--display",
])
let switches = Set([
  "--profile", "--animate", "--synthetic", "--transport-only", "--uncached-textures",
  "--mirror-gamma",
  "--presentation-feedback",
  "--external-source", "--source-immediate", "--verify-dirty-metadata",
])
var index =
  command == "send"
  ? 2
  : (command == "bench"
    ? (["stream", "transport"].contains(arguments.count > 1 ? arguments[1] : "") ? 3 : 2) : 1)
while index < arguments.count {
  let value = arguments[index]
  if values.contains(value) {
    guard index + 1 < arguments.count, !arguments[index + 1].hasPrefix("--") else {
      fail("Missing value for \(value)")
    }
    index += 2
  } else if switches.contains(value) {
    index += 1
  } else {
    fail("Unknown option: \(value)")
  }
}
guard ["metal", "metal-integer", "cpu", "direct"].contains(config.packMethod),
  ["off", "gpu", "cpu"].contains(config.markerMethod),
  ["windows", "applications"].contains(config.captureFilter),
  ["auto", "bgra", "rgb10", "linear", "linear-hdr", "linear-canonical", "p010"].contains(config.captureFormat),
  ["auto", "private", "shared", "iosurface"].contains(config.receiverMemory)
else { fail("Invalid pipeline option") }
// Compressed output precision is independent of the encoder input layout.
// Raw RGB10 still requires the matching ten-bit packing/rendering pipeline.
let compressedRGBInput = command == "send" && config.videoCodec != "raw" && config.captureFormat == "rgb10"
if ["rgb10", "linear", "linear-hdr", "linear-canonical", "p010"].contains(config.captureFormat) && config.bits != 10 && !compressedRGBInput {
  fail("This capture format requires --bits 10")
}
if config.captureFormat == "bgra" && config.bits != 8 { fail("bgra requires --bits 8") }
if config.packMethod == "metal-integer" && !(config.bits == 10 && config.captureFormat == "p010") {
  fail("Integer GPU packing requires native P010 10-bit capture")
}
if config.packMethod == "direct" && (config.bits != 8 || config.captureFormat != "auto") {
  fail("Direct send requires automatic NV12 8-bit capture")
}
if config.packMethod == "cpu" && !((config.bits == 8 && config.captureFormat == "auto") || (config.bits == 10 && config.captureFormat == "p010")) {
  fail("CPU packing requires automatic NV12 8-bit or native P010 10-bit capture")
}
if command == "bench" && arguments.count > 1 && arguments[1] == "pack"
  && config.packMethod == "direct"
{
  fail("Direct send skips packing. Use bench capture or a transport test.")
}
if command == "bench" && arguments.count > 1 && arguments[1] == "pack"
  && !["auto", "p010"].contains(config.captureFormat)
{
  fail("Pack fixtures currently support --capture-format auto")
}
if command == "bench" && arguments.count > 1 && arguments[1] == "render"
  && config.bits == 10 && config.receiverMemory == "iosurface"
{
  fail("IOSurface rendering supports 8-bit only")
}
if command == "bench" && arguments.count > 1 && arguments[1] == "capture"
  && !["auto", "p010"].contains(config.captureFormat) && config.markerMethod != "off"
  && !(config.markerMethod == "cpu" && ["bgra", "rgb10", "linear", "linear-hdr", "linear-canonical"].contains(config.captureFormat))
{
  fail("Use --marker cpu for RGB capture probes, or --marker off for other alternative formats")
}
let engine = IMLEngine()
engine.onStatus = { message in fputs(message + "\n", stderr) }
engine.onFinish = { report in
  let data = try! JSONSerialization.data(withJSONObject: report, options: [.sortedKeys])
  print(String(data: data, encoding: .utf8)!)
  fflush(stdout)
  exit(report["error"] == nil ? 0 : 1)
}
signal(SIGINT, SIG_IGN)
signal(SIGTERM, SIG_IGN)
let interrupts = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
let termination = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
interrupts.setEventHandler { engine.stop() }
termination.setEventHandler { engine.stop() }
interrupts.resume()
termination.resume()
if command == "receive" {
  engine.receive(config)
} else if command == "send" {
  guard arguments.count > 1, !arguments[1].hasPrefix("--") else {
    fail("send requires an IPv4 address")
  }
  config.host = arguments[1]
  engine.send(config)
} else if command == "bench" {
  guard arguments.count > 1 else { fail("bench requires a stage") }
  let stage = arguments[1]
  if config.verifyDirtyMetadata && !["capture", "inspect"].contains(stage) { fail("dirty metadata verification requires bench capture|inspect") }
  if ["stream", "transport"].contains(stage) {
    guard arguments.count > 2 else { fail("Network benchmark requires an IPv4 address") }
    config.host = arguments[2]
    if config.frameLimit == 0 { config.frameLimit = 180 }
    engine.send(config)
  } else {
    config.synthetic = stage == "render"
    if ["capture", "prepare"].contains(stage) { config.animate = true }
    if stage == "inspect" {
      guard config.captureDisplayID > 0 else { fail("inspect requires --display ID") }
      config.animate = config.externalSource
      if config.frameLimit == 0 { config.frameLimit = 1 }
    }
    engine.benchmark(stage == "inspect" ? "capture" : stage, configuration: config)
  }
} else {
  fail("Unknown command")
}
application.run()
