import AppKit
import AVFoundation
import CoreAudio

private func selector(_ text: String) -> UInt32 { text.utf8.reduce(0) { ($0 << 8) | UInt32($1) } }
private func audioGet<T: Numeric>(_ id: AudioObjectID, _ property: UInt32, _ scope: UInt32 = kAudioObjectPropertyScopeGlobal, _ fallback: T) -> T {
  var address = AudioObjectPropertyAddress(mSelector: property, mScope: scope, mElement: kAudioObjectPropertyElementMain)
  var value = fallback, size = UInt32(MemoryLayout<T>.size)
  withUnsafeMutableBytes(of: &value) { raw in
    _ = AudioObjectGetPropertyData(id, &address, 0, nil, &size, raw.baseAddress!)
  }
  return value
}
private func audioSet<T: Numeric>(_ id: AudioObjectID, _ property: UInt32, _ scope: UInt32 = kAudioObjectPropertyScopeGlobal, _ value: T) -> OSStatus {
  var address = AudioObjectPropertyAddress(mSelector: property, mScope: scope, mElement: kAudioObjectPropertyElementMain), value = value
  return withUnsafeBytes(of: &value) { raw in AudioObjectSetPropertyData(id, &address, 0, nil, UInt32(raw.count), raw.baseAddress!) }
}
private func audioList(_ id: AudioObjectID, _ property: UInt32, _ scope: UInt32 = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID] {
  var address = AudioObjectPropertyAddress(mSelector: property, mScope: scope, mElement: 0), size: UInt32 = 0
  guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size <= 4096 else { return [] }
  var objects = [AudioObjectID](repeating: 0, count: Int(size)/4)
  guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &objects) == noErr else { return [] }
  return objects
}

private func audioUID(_ id: AudioDeviceID) -> String? {
  guard id != 0 else { return nil }
  var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID, mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
  var raw: Unmanaged<CFString>?, size = UInt32(MemoryLayout<CFString?>.size)
  guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &raw) == noErr, let raw else { return nil }
  return raw.takeRetainedValue() as String
}
private func audioDevice(uid: String?) -> AudioDeviceID {
  guard let uid else { return 0 }
  // The legacy translation API is explicitly required for hidden HAL devices;
  // the normal device list and modern UID translation omit them.
  var identifier = uid as CFString, device: AudioDeviceID = 0
  withUnsafeMutablePointer(to: &identifier) { input in
    withUnsafeMutablePointer(to: &device) { output in
      var translation = AudioValueTranslation(mInputData: UnsafeMutableRawPointer(input), mInputDataSize: UInt32(MemoryLayout<CFString>.size),
        mOutputData: UnsafeMutableRawPointer(output), mOutputDataSize: 4)
      var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDeviceForUID, mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
      var size = UInt32(MemoryLayout<AudioValueTranslation>.size)
      _ = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &translation)
    }
  }
  return device
}

private final class TapNotificationOwner {
  weak var audio: SystemAudio?
  init(_ audio: SystemAudio) { self.audio = audio }
}

final class SystemAudio {
  private let halQueue: DispatchQueue
  private let pollIntervalMs: Int
  private let strictTiming: Bool
  init(pollIntervalMs: Int = 5, interactive: Bool = true, strictTiming: Bool = true) {
    self.pollIntervalMs = max(2, min(20, pollIntervalMs)); self.strictTiming = strictTiming
    halQueue = DispatchQueue(label: "dev.kfpv.glasslink.hal", qos: interactive ? .userInteractive : .userInitiated)
  }
  private var maintenanceIntervalMs = 0
  private var timer: DispatchSourceTimer?
  private(set) var device: AudioDeviceID = 0
  private var outputVolume: AudioObjectID = 0, outputMute: AudioObjectID = 0
  private var inputVolume: AudioObjectID = 0, inputMute: AudioObjectID = 0
  private var deviceRecoveries = 0
  private var enabledMask: Int32 = 0
  private var lastLevels: [Float32] = []
  private var iterations = 0, bytes = 0
  private var deviceChecks = 0, levelChecks = 0
  private var profiling = false, lastPollAt = 0.0, lastOutputAt = 0.0
  private var maximumPollGapMs = 0.0, maximumPollWorkMs = 0.0, maximumOutputGapMs = 0.0
  private var maximumReadMs = 0.0, maximumLevelReadMs = 0.0, maximumDeviceCheckMs = 0.0
  private var maximumOutputFrames = 0
  private var nativeTap: UnsafeMutableRawPointer?
  private let tapQueue = DispatchQueue(label: "dev.kfpv.glasslink.hal.output", qos: .userInteractive)
  private var tapTimer: DispatchSourceTimer?
  private let tapNotificationFrames: UInt32 = {
    guard let value = ProcessInfo.processInfo.environment["GLASSLINK_TAP_NOTIFY_FRAMES"],
      let frames = UInt32(value), [192, 384, 480].contains(frames) else { return 0 }
    return frames
  }()
  private var hasNativeTap = false
  private var tapBytes = 0, tapMaximumFrames = 0
  private var tapProfile = false, tapLastOutputAt = 0.0, tapMaximumOutputGapMs = 0.0
  private var tapDevice: AudioDeviceID = 0
  private var tapError: Int32 = 0
  private var activityDevice: AudioDeviceID = 0
  private var activityWatchValid = false
  private var nativeTapIdle = false
  private var activityEvents = 0
  private var sourceIdleSince = 0.0
  private var nativeClientActive: Bool?
  private var microphoneDemandSupported = false
  private var reportedDemandSupport: Bool?
  var onClientActivity: ((Bool, Bool) -> Void)?
  private lazy var activityListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.activityEvents += 1; self?.refreshTap() }
  private func watchActivity() {
    let target = enabledMask != 0 ? device : 0
    guard activityDevice != target else { return }
    var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere, mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
    if activityDevice != 0 && activityWatchValid { AudioObjectRemovePropertyListenerBlock(activityDevice, &address, halQueue, activityListener) }
    activityDevice = target; activityWatchValid = false
    if target != 0 { activityWatchValid = AudioObjectAddPropertyListenerBlock(target, &address, halQueue, activityListener) == noErr }
  }
  private let levelsQueue = DispatchQueue(label: "dev.kfpv.glasslink.hal.levels", qos: .utility)
  private var levelReadPending = false
  private var levelEpoch: UInt64 = 0
  func enableProfiling(_ enabled: Bool) {
    halQueue.async { self.profiling = enabled }; tapQueue.async { self.tapProfile = enabled }
  }
  private var microphonePending = Data()
  private var microphoneFeedAt = 0.0
  private var microphoneDroppedFrames = 0
  private var microphoneWriteErrors = 0, microphoneWriteCalls = 0
  private var remoteLevelSyncCalls = 0, remoteLevelWrites = 0
  private var maximumMicrophoneQueueMs = 0.0, maximumMicrophoneWriteMs = 0.0
  var onSpeakers: ((Data) -> Void)?
  var onLevels: ((Bool, Double, Bool) -> Void)?

  static func defaultDevices() -> [String: Any] {
    let system = AudioObjectID(kAudioObjectSystemObject)
    let output: AudioDeviceID = audioGet(system, kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal, 0)
    let input: AudioDeviceID = audioGet(system, kAudioHardwarePropertyDefaultInputDevice, kAudioObjectPropertyScopeGlobal, 0)
    return ["output": output, "input": input, "output_uid": audioUID(output) ?? "", "input_uid": audioUID(input) ?? ""]
  }
  static func supportsMicrophoneDemand(_ device: AudioDeviceID) -> Bool {
    guard device != 0 else { return false }
    var address = AudioObjectPropertyAddress(mSelector: selector("imlv"), mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
    var raw: Unmanaged<CFNumber>?, size = UInt32(MemoryLayout<CFNumber?>.size)
    guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &raw) == noErr, let raw else { return false }
    let number = raw.takeRetainedValue(); guard CFGetTypeID(number) == CFNumberGetTypeID() else { return false }; var version: Int32 = 0
    return CFNumberGetValue(number, .sInt32Type, &version) && version >= 1
  }
  static func speakersSelected() -> Bool {
    let device = installedDevice()
    guard device != 0 else { return false }
    return audioGet(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice,
                    kAudioObjectPropertyScopeGlobal, AudioDeviceID(0)) == device
  }
  static func installedDevice() -> AudioDeviceID { audioDevice(uid: "dev.kfpv.glasslink.audio.duplex") }
  static func deviceAvailability() -> [String: Any] {
    let device = installedDevice()
    return ["device": device, "input_streams": audioList(device, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput).count,
      "output_streams": audioList(device, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput).count,
      "alive": audioGet(device, kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyScopeGlobal, UInt32(0)),
      "hidden": audioGet(device, kAudioDevicePropertyIsHidden, kAudioObjectPropertyScopeGlobal, UInt32(1))]
  }
  static func install() {
    guard let url = Bundle.main.url(forResource: "glassLinkAudio", withExtension: "pkg") else { return }
    // Installer retains its package URL. An app update must not replace that payload.
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("glassLinkAudio-\(UUID().uuidString)")
    do {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      let package = directory.appendingPathComponent("glassLinkAudio.pkg")
      try FileManager.default.copyItem(at: url, to: package)
      NSWorkspace.shared.open(package)
    } catch { NSLog("Cannot prepare glassLink Audio installer: %@", error.localizedDescription) }
  }
  func configure(speakers: Bool, microphone: Bool) {
    halQueue.async {
      let mask: Int32 = (speakers ? 1 : 0) | (microphone ? 2 : 0)
      let previousMask = self.enabledMask
      self.enabledMask = mask
      let currentDevice = Self.installedDevice()
      let changedDevice = currentDevice != self.device
      if currentDevice != self.device {
        self.device = currentDevice; self.findControls(); self.lastLevels = []
      }
      if changedDevice || previousMask != mask { self.microphoneDemandSupported = Self.supportsMicrophoneDemand(self.device); self.levelEpoch &+= 1; self.applyConfiguration() }
      if !microphone { self.microphonePending = Data(); self.microphoneFeedAt = 0 }
      if mask == 0 {
        self.timer?.cancel(); self.timer = nil; self.maintenanceIntervalMs = 0; self.lastLevels = []; return
      }
      self.updatePolling()
    }
  }
  private func updatePolling() {
    // Microphone packets and native speaker callbacks own their data cadence.
    // Only the legacy property speaker backend needs the fast polling clock.
    let interval = enabledMask & 1 != 0 && !hasNativeTap && !nativeTapIdle ? pollIntervalMs : 100
    guard enabledMask != 0 else { timer?.cancel(); timer = nil; maintenanceIntervalMs = 0; return }
    guard timer == nil || interval != maintenanceIntervalMs else { return }
    timer?.cancel(); maintenanceIntervalMs = interval; iterations = 0
    let timer = DispatchSource.makeTimerSource(flags: strictTiming ? .strict : [], queue: halQueue)
    timer.schedule(deadline: .now(), repeating: .milliseconds(interval),
      leeway: strictTiming ? .nanoseconds(0) : .milliseconds(1))
    timer.setEventHandler { [weak self] in self?.poll() }
    self.timer = timer; timer.resume()
  }

  private func applyConfiguration() {
    if device != 0 { setProperty("imle", NSNumber(value: enabledMask)) }
    refreshTap()
    // Sharing makes the native device available. System Settings owns routing;
    // reconnects, feature toggles and shutdown must not override the user's choice.
  }
  private func refreshTap() {
    watchActivity()
    let sourceRunning: UInt32 = device == 0 ? 0 : audioGet(device, kAudioDevicePropertyDeviceIsRunningSomewhere, kAudioObjectPropertyScopeGlobal, 1)
    let active = enabledMask != 0 && (!activityWatchValid || sourceRunning != 0)
    if nativeClientActive != active || reportedDemandSupport != microphoneDemandSupported {
      nativeClientActive = active; reportedDemandSupport = microphoneDemandSupported
      let supported = microphoneDemandSupported
      if let onClientActivity { DispatchQueue.main.async { onClientActivity(active, supported) } }
    }
    let idle = activityWatchValid && sourceRunning == 0
    if idle && hasNativeTap {
      let now = ProcessInfo.processInfo.systemUptime
      if sourceIdleSince == 0 {
        sourceIdleSince = now
        halQueue.asyncAfter(deadline: .now()+0.06) { [weak self] in
          guard let self, self.sourceIdleSince == now else { return }; self.refreshTap()
        }
      }
      if now-sourceIdleSince < 0.05 { return }
    } else { sourceIdleSince = 0 }
    nativeTapIdle = idle
    let wanted = enabledMask & 1 != 0 && device != 0 && (!activityWatchValid || sourceRunning != 0) ? audioDevice(uid: "dev.kfpv.glasslink.audio.outputtap") : 0
    guard wanted != tapDevice || (wanted != 0 && !hasNativeTap) else { return }
    tapDevice = wanted; tapError = 0
    tapQueue.sync {
      tapTimer?.cancel(); tapTimer = nil
      if let nativeTap { IMLAudioTapDestroy(nativeTap) }; nativeTap = nil
      if wanted != 0 {
        if tapNotificationFrames != 0 {
          let owner = Unmanaged.passRetained(TapNotificationOwner(self)).toOpaque()
          nativeTap = IMLAudioTapCreateNotifying(wanted, tapQueue, { pointer in
            guard let pointer else { return }
            Unmanaged<TapNotificationOwner>.fromOpaque(pointer).takeUnretainedValue().audio?.drainTap()
          }, { pointer in
            if let pointer { Unmanaged<TapNotificationOwner>.fromOpaque(pointer).release() }
          }, owner, tapNotificationFrames, &tapError)
        } else { nativeTap = IMLAudioTapCreate(wanted, &tapError) }
      }
      hasNativeTap = nativeTap != nil; tapLastOutputAt = 0
      if hasNativeTap && tapNotificationFrames == 0 {
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: tapQueue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(5), leeway: .nanoseconds(0))
        timer.setEventHandler { [weak self] in self?.drainTap() }; tapTimer = timer; timer.resume()
      }
    }
    updatePolling()
  }
  private func drainTap() {
    guard let nativeTap else { return }
    var pcm = Data(count: 480*8)
    for _ in 0..<16 {
      let frames = pcm.withUnsafeMutableBytes { IMLAudioTapRead(nativeTap, $0.baseAddress, 480) }
      if frames == 0 { break }
      if tapProfile {
        let delivered = ProcessInfo.processInfo.systemUptime
        if tapLastOutputAt > 0 { tapMaximumOutputGapMs = max(tapMaximumOutputGapMs, (delivered-tapLastOutputAt)*1000) }
        tapLastOutputAt = delivered; tapMaximumFrames = max(tapMaximumFrames, Int(frames))
      }
      let data = pcm.prefix(Int(frames)*8); tapBytes += data.count; onSpeakers?(data)
    }
  }
  private func findControls() {
    outputVolume = 0; outputMute = 0; inputVolume = 0; inputMute = 0
    guard device != 0 else { return }
    for control in audioList(device, kAudioObjectPropertyControlList) {
      let scope: UInt32 = audioGet(control, kAudioControlPropertyScope, kAudioObjectPropertyScopeGlobal, 0)
      let kind: UInt32 = audioGet(control, kAudioObjectPropertyClass, kAudioObjectPropertyScopeGlobal, 0)
      if kind == kAudioVolumeControlClassID {
        if scope == kAudioObjectPropertyScopeInput { inputVolume = control } else { outputVolume = control }
      } else if kind == kAudioMuteControlClassID {
        if scope == kAudioObjectPropertyScopeInput { inputMute = control } else { outputMute = control }
      }
    }
  }
  private func setProperty(_ name: String, _ value: CFPropertyList) {
    var address = AudioObjectPropertyAddress(mSelector: selector(name), mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
    var pointer = Unmanaged.passUnretained(value).toOpaque()
    let began = profiling && name == "imlp" ? ProcessInfo.processInfo.systemUptime : 0
    let status = AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout.size(ofValue: pointer)), &pointer)
    if name == "imlp" {
      microphoneWriteCalls += 1
      if status != noErr { microphoneWriteErrors += 1 }
      if profiling { maximumMicrophoneWriteMs = max(maximumMicrophoneWriteMs, (ProcessInfo.processInfo.systemUptime-began)*1000) }
    }
  }
  private func poll() {
    let began = profiling ? ProcessInfo.processInfo.systemUptime : 0
    if profiling {
      if lastPollAt > 0 { maximumPollGapMs = max(maximumPollGapMs, (began-lastPollAt)*1000) }
      lastPollAt = began
    }
    defer {
      iterations &+= 1
      if profiling { maximumPollWorkMs = max(maximumPollWorkMs, (ProcessInfo.processInfo.systemUptime-began)*1000) }
    }
    if iterations % max(1, 1000/max(1,maintenanceIntervalMs)) == 0 {
      let checkAt = profiling ? ProcessInfo.processInfo.systemUptime : 0
      deviceChecks += 1
      let refreshed = Self.installedDevice()
      // Detect a driver upgrade even if coreaudiod reuses its object ID.
      microphoneDemandSupported = Self.supportsMicrophoneDemand(refreshed)
      // Object IDs and control IDs can change when coreaudiod restarts.
      if refreshed != device || (device != 0 && audioUID(device) != "dev.kfpv.glasslink.audio.duplex") {
        device = refreshed; findControls(); lastLevels = []; deviceRecoveries += 1
        microphonePending = Data(); microphoneFeedAt = 0
        applyConfiguration()
      }
      if profiling { maximumDeviceCheckMs = max(maximumDeviceCheckMs, (ProcessInfo.processInfo.systemUptime-checkAt)*1000) }
      refreshTap()
    }
    guard device != 0 else { return }
    if enabledMask & 1 != 0 && !nativeTapIdle {
      let readAt = profiling ? ProcessInfo.processInfo.systemUptime : 0
      if !hasNativeTap {
      var address = AudioObjectPropertyAddress(mSelector: selector("imls"), mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
      var raw: Unmanaged<CFData>?, size = UInt32(MemoryLayout<CFData?>.size)
      if AudioObjectGetPropertyData(device, &address, 0, nil, &size, &raw) == noErr, let raw {
        let data = raw.takeRetainedValue() as Data
        if !data.isEmpty {
          if profiling {
            let delivered = ProcessInfo.processInfo.systemUptime
            if lastOutputAt > 0 { maximumOutputGapMs = max(maximumOutputGapMs, (delivered-lastOutputAt)*1000) }
            lastOutputAt = delivered; maximumOutputFrames = max(maximumOutputFrames, data.count/8)
          }
          bytes += data.count; onSpeakers?(data)
        }
      }
      }
      if profiling { maximumReadMs = max(maximumReadMs, (ProcessInfo.processInfo.systemUptime-readAt)*1000) }
    }
    if iterations % max(1, 100/max(1,maintenanceIntervalMs)) == 0 && !levelReadPending {
      levelReadPending = true
      let controls = [outputVolume, outputMute, inputVolume, inputMute], queriedDevice = device, profileRead = profiling, queriedEpoch = levelEpoch
      levelChecks += 1
      levelsQueue.async { [weak self] in
        let levelsAt = profileRead ? ProcessInfo.processInfo.systemUptime : 0
        let values: [Float32] = [audioGet(controls[0], kAudioLevelControlPropertyScalarValue, kAudioObjectPropertyScopeGlobal, 1),
          Float32(audioGet(controls[1], kAudioBooleanControlPropertyValue, kAudioObjectPropertyScopeGlobal, UInt32(0))),
          audioGet(controls[2], kAudioLevelControlPropertyScalarValue, kAudioObjectPropertyScopeGlobal, 1),
          Float32(audioGet(controls[3], kAudioBooleanControlPropertyValue, kAudioObjectPropertyScopeGlobal, UInt32(0)))]
        let elapsed = profileRead ? (ProcessInfo.processInfo.systemUptime-levelsAt)*1000 : 0
        self?.halQueue.async { [weak self] in
          guard let self else { return }
          self.levelReadPending = false
          guard self.device == queriedDevice, self.enabledMask != 0, self.levelEpoch == queriedEpoch else { return }
          if profileRead { self.maximumLevelReadMs = max(self.maximumLevelReadMs, elapsed) }
          self.applyLevels(values)
        }
      }
    }
  }
  private func applyLevels(_ values: [Float32]) {
      if values != lastLevels {
        let previous = lastLevels; lastLevels = values
        if previous.isEmpty { return }
        for index in 0...1 where previous.count != 4 || previous[index*2] != values[index*2] || previous[index*2+1] != values[index*2+1] {
          guard enabledMask & (index == 0 ? 1 : 2) != 0 else { continue }
          DispatchQueue.main.async { self.onLevels?(index == 1, Double(values[index*2]), values[index*2+1] != 0) }
        }
      }
  }
  func microphone(_ data: Data) {
    let enqueuedAt = DispatchTime.now().uptimeNanoseconds
    halQueue.async {
      if self.profiling { self.maximumMicrophoneQueueMs = max(self.maximumMicrophoneQueueMs, Double(DispatchTime.now().uptimeNanoseconds-enqueuedAt)/1e6) }
      guard self.device != 0, self.enabledMask & 2 != 0, data.count % 8 == 0, data.count <= 32768 else { return }
      // Feed complete packets. The driver owns the single playout clock.
      self.microphonePending.append(data)
      let excess = self.microphonePending.count-9600*8
      if excess > 0 { self.microphonePending.removeFirst(excess); self.microphoneDroppedFrames += excess/8 }
      while !self.microphonePending.isEmpty {
        let count = min(32768, self.microphonePending.count)
        self.setProperty("imlp", self.microphonePending.prefix(count) as CFData)
        // Removing the entire prefix leaves an empty Data slice retaining its
        // allocation. Appending to that slice grows storage over microphone use.
        if count == self.microphonePending.count { self.microphonePending = Data() }
        else { self.microphonePending.removeFirst(count) }
      }

    }
  }
  func syncLevels(input: Bool, volume: Double, muted: Bool) {
    halQueue.async {
      guard self.device != 0, volume.isFinite, (0...1).contains(volume) else { return }
      self.remoteLevelSyncCalls += 1
      let index = input ? 2 : 0, scalar = Float32(volume), mute = Float32(muted ? 1 : 0)
      let volumeChanged = self.lastLevels.count != 4 || self.lastLevels[index] != scalar
      let muteChanged = self.lastLevels.count != 4 || self.lastLevels[index+1] != mute
      guard volumeChanged || muteChanged else { return }
      self.levelEpoch &+= 1
      if volumeChanged {
        self.remoteLevelWrites += 1
        _ = audioSet(input ? self.inputVolume : self.outputVolume, kAudioLevelControlPropertyScalarValue, kAudioObjectPropertyScopeGlobal, scalar)
      }
      if muteChanged {
        self.remoteLevelWrites += 1
        _ = audioSet(input ? self.inputMute : self.outputMute, kAudioBooleanControlPropertyValue, kAudioObjectPropertyScopeGlobal, UInt32(muted ? 1 : 0))
      }
      // These were hardware readbacks, not a request to change the hardware again.
      if self.lastLevels.count == 4 { self.lastLevels[input ? 2 : 0] = Float32(volume); self.lastLevels[input ? 3 : 1] = muted ? 1 : 0 }
    }
  }
  func stop() {
    halQueue.sync {
      timer?.cancel(); timer = nil; maintenanceIntervalMs = 0
      levelEpoch &+= 1
      tapQueue.sync {
        tapTimer?.cancel(); tapTimer = nil
        if let nativeTap { IMLAudioTapDestroy(nativeTap) }; nativeTap = nil
      }
      hasNativeTap = false; tapDevice = 0
      if device != 0 { setProperty("imle", NSNumber(value: 0)) }; enabledMask = 0
      watchActivity(); nativeTapIdle = false; sourceIdleSince = 0
      nativeClientActive = nil; reportedDemandSupport = nil
      lastLevels = []
      microphonePending = Data(); microphoneFeedAt = 0
    }
  }
  func report() -> [String: Any] { halQueue.sync {
    let tap = tapQueue.sync { (tapBytes, tapMaximumFrames, tapMaximumOutputGapMs,
      nativeTap.map { IMLAudioTapStat($0, 1) } ?? 0, nativeTap.map { IMLAudioTapStat($0, 2) } ?? 0,
      nativeTap.map { Double(IMLAudioTapStat($0, 4))/1e6 } ?? 0) }
    return ["native_client_active": nativeClientActive as Any? ?? NSNull(), "microphone_demand_supported": microphoneDemandSupported, "remote_level_sync_calls": remoteLevelSyncCalls, "remote_level_writes": remoteLevelWrites, "microphone_write_calls": microphoneWriteCalls, "microphone_write_errors": microphoneWriteErrors, "maximum_microphone_queue_ms": maximumMicrophoneQueueMs, "maximum_microphone_write_ms": maximumMicrophoneWriteMs, "device": device, "enabled": enabledMask, "bytes": bytes+tap.0, "device_recoveries": deviceRecoveries,
    "native_tap_idle": nativeTapIdle, "activity_events": activityEvents, "demand_watch_valid": activityWatchValid, "tap_notification_frames": tapNotificationFrames, "maintenance_interval_ms": maintenanceIntervalMs, "polls": iterations, "device_checks": deviceChecks, "level_checks": levelChecks,
    "profiling": profiling, "maximum_poll_gap_ms": maximumPollGapMs, "maximum_poll_work_ms": maximumPollWorkMs,
    "maximum_speaker_read_ms": maximumReadMs, "maximum_level_read_ms": maximumLevelReadMs,
    "maximum_device_check_ms": maximumDeviceCheckMs, "maximum_output_gap_ms": max(maximumOutputGapMs,tap.2),
    "maximum_output_frames": max(maximumOutputFrames,tap.1),
    "speaker_backend": enabledMask & 1 == 0 ? "disabled" : nativeTapIdle ? "inactive" : hasNativeTap ? "native_io" : "property", "tap_device": tapDevice, "tap_error": tapError,
    "tap_frames": tap.3, "tap_dropped_frames": tap.4, "tap_callback_gap_ms": tap.5,
    "microphone_queued_frames": microphonePending.count/8, "microphone_dropped_frames": microphoneDroppedFrames] } }
}

final class SessionMicrophoneCapture: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
  private let queue = DispatchQueue(label: "dev.kfpv.glasslink.microphone.session", qos: .userInitiated)
  private let reportLock = NSLock()
  private var captureRunning = false, captureStarting = false
  private var session: AVCaptureSession?
  private var audioOutput: AVCaptureAudioDataOutput?
  private var firstFrames = 0
  private var packets = 0, frames = 0, maximumFrames = 0
  private var error = "", startedAt = 0.0, firstAt = 0.0, lastAt = 0.0
  private var intervals: [Double] = []
  var onSamples: ((Data) -> Void)?
  func start() {
    queue.async {
      guard self.session == nil else { return }
      guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { self.setCaptureError("Microphone permission required"); return }
      do {
        guard let device = AVCaptureDevice.default(for: .audio) else { throw NSError(domain: "Microphone unavailable", code: 1) }
        let input = try AVCaptureDeviceInput(device: device), output = AVCaptureAudioDataOutput()
        output.audioSettings = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000,
          AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
          AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false]
        output.setSampleBufferDelegate(self, queue: self.queue)
        let session = AVCaptureSession(); session.beginConfiguration()
        guard session.canAddInput(input), session.canAddOutput(output) else { session.commitConfiguration(); throw NSError(domain: "Microphone configuration unsupported", code: 2) }
        session.addInput(input); session.addOutput(output); session.commitConfiguration()
        self.reportLock.lock()
        self.captureStarting = true; self.captureRunning = false
        self.packets = 0; self.frames = 0; self.maximumFrames = 0; self.firstFrames = 0
        self.firstAt = 0; self.lastAt = 0; self.intervals.removeAll(keepingCapacity: true)
        self.startedAt = ProcessInfo.processInfo.systemUptime
        self.error = ""; self.reportLock.unlock()
        self.session = session; self.audioOutput = output
        session.startRunning()
        self.reportLock.lock(); self.captureStarting = false; self.captureRunning = session.isRunning; self.reportLock.unlock()
      } catch { self.setCaptureError(error.localizedDescription) }
    }
  }
  private func setCaptureError(_ value: String) { reportLock.lock(); error = value; captureStarting = false; reportLock.unlock() }
  func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
    guard output === audioOutput, session?.isRunning == true else { return }
    guard let description = CMSampleBufferGetFormatDescription(sample),
      let format = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
      format.mSampleRate == 48000, format.mChannelsPerFrame == 2, format.mBitsPerChannel == 32,
      format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
      format.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0,
      let block = CMSampleBufferGetDataBuffer(sample) else { setCaptureError("Microphone output format differs from requested PCM"); return }
    let count = CMSampleBufferGetNumSamples(sample), bytes = CMBlockBufferGetDataLength(block)
    guard count > 0, bytes == count*8, bytes <= 65536 else { setCaptureError("Microphone buffer size unsupported"); return }
    var data = Data(count: bytes)
    let status = data.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes, destination: $0.baseAddress!) }
    guard status == 0 else { setCaptureError("Microphone buffer copy failed"); return }
    let now = ProcessInfo.processInfo.systemUptime
    reportLock.lock()
    if firstAt == 0 { firstAt = now; firstFrames = count }
    if lastAt > 0 { if intervals.count == 600 { intervals.removeFirst() }; intervals.append((now-lastAt)*1000) }
    lastAt = now; packets += 1; frames += count; maximumFrames = max(maximumFrames, count)
    reportLock.unlock()
    onSamples?(data)
  }
  func stop() { queue.async {
    self.session?.stopRunning(); self.session = nil; self.audioOutput = nil
    self.reportLock.lock(); self.captureRunning = false; self.captureStarting = false; self.reportLock.unlock()
  } }
  func report() -> [String: Any] {
    reportLock.lock(); defer { reportLock.unlock() }
      let sorted = intervals.sorted()
      return ["running": captureRunning, "starting": captureStarting, "packets": packets, "samples": frames,
        "maximum_frames": maximumFrames, "startup_ms": firstAt>0 ? (firstAt-startedAt)*1000 : 0,
        "interval_median_ms": sorted.isEmpty ? 0 : sorted[sorted.count/2],
        "interval_p95_ms": sorted.isEmpty ? 0 : sorted[min(sorted.count-1, Int(Double(sorted.count)*0.95))],
        "sample_rate_observed": lastAt>firstAt ? Double(frames-firstFrames)/(lastAt-firstAt) : 0,
        "error": error]
  }
}
