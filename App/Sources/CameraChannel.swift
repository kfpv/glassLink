import AVFoundation
import CoreMediaIO
import Network
import SystemExtensions
import AppKit

private let cameraQueue = DispatchQueue(label: "dev.kfpv.glasslink.camera", qos: .userInitiated)
private let physicalCameraQueue = DispatchQueue(label: "dev.kfpv.glasslink.camera.physical", qos: .userInitiated)
private func cameraParameters() -> NWParameters {
  let tcp = NWProtocolTCP.Options(); tcp.noDelay = true; tcp.connectionTimeout = 2
  return NWParameters(tls: nil, tcp: tcp)
}
private func cameraRead(_ connection: NWConnection, _ size: Int, _ accumulated: Data = Data(), completion: @escaping (Data?) -> Void) {
  connection.receive(minimumIncompleteLength: 1, maximumLength: size-accumulated.count) { chunk, _, done, error in
    var data = accumulated; if let chunk { data.append(chunk) }
    if data.count == size { completion(data) }
    else if done || error != nil { completion(nil) }
    else { cameraRead(connection, size, data, completion: completion) }
  }
}
private func cameraWord(_ bytes: Data, _ offset: Int) -> UInt32 { bytes[offset..<offset+4].reduce(0) { ($0 << 8) | UInt32($1) } }

final class CameraSender: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
  private var session: AVCaptureSession?
  private var connection: NWConnection?
  private var ready = false, sending = false
  private var deadline: DispatchWorkItem?
  private var destination = "", error = ""
  private var frames = 0, dropped = 0
  private var captured = 0, lastPTS = 0.0
  private var intervals = [Double]()
  private var captureMetadata = [String: Any]()
  private var startedAt = 0.0, readyMs = 0.0, firstFrameMs = 0.0, sendMs = 0.0
  private var capturing = false, starting = false
  private let reportLock = NSLock()
  private var snapshot: [String: Any] = ["running": false, "starting": false, "frames": 0, "captured": 0, "error": ""]
  private var snapshotAt = 0.0
  private func publishReport(force: Bool = false) {
    let now = ProcessInfo.processInfo.systemUptime
    guard force || now-snapshotAt >= 0.25 else { return }
    snapshotAt = now
    let sorted = intervals.sorted()
    let report: [String: Any] = ["running": capturing, "starting": starting, "frames": frames, "captured": captured,
      "capture_metadata": captureMetadata,
      "capture_interval_median_ms": sorted.isEmpty ? 0 : sorted[sorted.count/2],
      "capture_interval_p95_ms": sorted.isEmpty ? 0 : sorted[min(sorted.count-1, Int(Double(sorted.count)*0.95))],
      "dropped": dropped, "error": error, "connection_ready_ms": readyMs, "first_frame_ms": firstFrameMs, "last_send_ms": sendMs]
    reportLock.lock(); snapshot = report; reportLock.unlock()
  }
  func start(host: String, port: UInt16) {
    physicalCameraQueue.async {
      let target = "\(host):\(port)"
      if self.destination == target && self.connection != nil { return }
      self.close(); self.destination = target; self.startedAt = ProcessInfo.processInfo.systemUptime
      self.readyMs = 0; self.firstFrameMs = 0; self.sendMs = 0
      guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { self.error = "Camera permission required"; self.publishReport(force: true); return }
      let connection = NWConnection(host: .init(host), port: .init(rawValue: port)!, using: cameraParameters()); self.connection = connection
      connection.stateUpdateHandler = { [weak self, weak connection] state in
        guard let self, let connection, self.connection === connection else { return }
        if case .ready = state {
          self.ready = true; self.readyMs = (ProcessInfo.processInfo.systemUptime-self.startedAt)*1000
          self.starting = true; self.publishReport(force: true)
          do { try self.capture() } catch { self.error = error.localizedDescription; self.close() }
        } else if case .failed(let error) = state { self.error = error.localizedDescription; self.close() }
      }
      connection.start(queue: physicalCameraQueue)
    }
  }
  private func capture() throws {
    // Sharing this Mac's camera must not auto-select Continuity or virtual cameras.
    let cameras = AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera], mediaType: .video, position: .unspecified)
    guard let device = cameras.devices.first(where: { !$0.isContinuityCamera }) else { throw NSError(domain: "Built-in camera unavailable", code: 1) }
    let session = AVCaptureSession(); session.beginConfiguration()
    session.sessionPreset = .hd1280x720
    let input: AVCaptureDeviceInput
    do { input = try AVCaptureDeviceInput(device: device) }
    catch { session.commitConfiguration(); throw error }
    let output = AVCaptureVideoDataOutput()
    output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
    output.alwaysDiscardsLateVideoFrames = true; output.setSampleBufferDelegate(self, queue: physicalCameraQueue)
    guard session.canAddInput(input), session.canAddOutput(output) else { session.commitConfiguration(); throw NSError(domain: "Camera configuration unsupported", code: 2) }
    session.addInput(input); session.addOutput(output); session.commitConfiguration()
    // A preset alone permits automatic low-light frame-rate reduction.
    if let range = device.activeFormat.videoSupportedFrameRateRanges.first(where: { $0.maxFrameRate >= 29 }) {
      try device.lockForConfiguration()
      let duration = range.maxFrameRate <= 30 ? range.minFrameDuration : CMTime(value: 1, timescale: 30)
      device.activeVideoMinFrameDuration = duration
      device.activeVideoMaxFrameDuration = duration
      device.unlockForConfiguration()
    }
    self.captureMetadata = ["requested_fps": 30, "device_name": device.localizedName, "device_type": device.deviceType.rawValue,
      "minimum_frame_duration_ms": device.activeVideoMinFrameDuration.seconds*1000,
      "maximum_frame_duration_ms": device.activeVideoMaxFrameDuration.seconds*1000]
    self.captured = 0; self.lastPTS = 0; self.intervals.removeAll(keepingCapacity: true)
    self.session = session; session.startRunning(); capturing = session.isRunning; starting = false; self.error = ""; publishReport(force: true)
  }
  func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
    defer { publishReport() }
    captured += 1
    let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
    if lastPTS > 0 { if intervals.count == 300 { intervals.removeFirst() }; intervals.append((pts-lastPTS)*1000) }; lastPTS = pts
    if let pixels = CMSampleBufferGetImageBuffer(sampleBuffer), captured == 1 {
      for (key, name) in [(kCVImageBufferYCbCrMatrixKey, "yuv_matrix"),
                          (kCVImageBufferColorPrimariesKey, "primaries"),
                          (kCVImageBufferTransferFunctionKey, "transfer_function")] {
        if let value = CVBufferCopyAttachment(pixels, key, nil) { captureMetadata[name] = String(describing: value) }
      }
    }
    guard let wire = self.connection, ready, !sending, let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) else { dropped += 1; return }
    let width = CVPixelBufferGetWidth(pixels), height = CVPixelBufferGetHeight(pixels)
    guard width == 1280, height == 720, CVPixelBufferGetPlaneCount(pixels) == 2 else { error = "Camera did not produce 720p NV12"; return }
    sending = true
    if firstFrameMs == 0 { firstFrameMs = (ProcessInfo.processInfo.systemUptime-startedAt)*1000 }
    let sentAt = ProcessInfo.processInfo.systemUptime
    let deadline = DispatchWorkItem { [weak self, weak wire] in
      guard let self, let wire, self.connection === wire, self.sending else { return }
      self.error = "Camera acknowledgment timed out"; self.close()
    }
    self.deadline = deadline; physicalCameraQueue.asyncAfter(deadline: .now()+3, execute: deadline)
    CVPixelBufferLockBaseAddress(pixels, .readOnly); defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
    var packet = Data(capacity: width*height*3/2+16)
    for word in [UInt32(0x43413031),UInt32(width),UInt32(height),UInt32(width*height*3/2)] {
      var big = word.bigEndian; withUnsafeBytes(of: &big) { packet.append(contentsOf: $0) }
    }
    for plane in 0...1 {
      let base = CVPixelBufferGetBaseAddressOfPlane(pixels, plane)!, stride = CVPixelBufferGetBytesPerRowOfPlane(pixels, plane)
      for row in 0..<(plane == 0 ? height : height/2) { packet.append(base.advanced(by: row*stride).assumingMemoryBound(to: UInt8.self), count: width) }
    }
    wire.send(content: packet, completion: .contentProcessed { [weak self, weak wire] failure in
      guard let self, let wire, self.connection === wire else { return }
      self.sendMs = (ProcessInfo.processInfo.systemUptime-sentAt)*1000
      if let failure { self.error = failure.localizedDescription; self.close(); return }
      // One remote acknowledgment bounds the queue even when a camera client stalls.
      cameraRead(wire, 1) { [weak self] ack in
        guard let self, self.connection === wire else { return }
        if ack == Data([1]) { self.deadline?.cancel(); self.deadline = nil; self.sending = false; self.frames += 1; self.publishReport() }
        else { self.close() }
      }
    })
  }
  private func close() {
    deadline?.cancel(); deadline = nil
    connection?.stateUpdateHandler = nil; connection?.cancel(); connection = nil
    ready = false; sending = false; destination = ""; capturing = false; starting = false
    publishReport(force: true)
    session?.stopRunning(); session = nil
  }
  // AVFoundation startup/shutdown can block. Neither may block AppKit or video controls.
  func stop() { physicalCameraQueue.async { self.close() } }
  func report() -> [String: Any] {
    reportLock.lock(); defer { reportLock.unlock() }; return snapshot
  }
}

final class CameraReceiver {
  private var listener: NWListener?, connection: NWConnection?
  private var deadline: DispatchWorkItem?
  private var address = "", error = ""
  private var frames = 0
  var onFrame: ((CVPixelBuffer) -> Void)?
  var onReady: (() -> Void)?
  func start(address: String, port: UInt16) {
    cameraQueue.async {
      if self.address == address && self.listener != nil { return }
      self.close(); self.address = address
      let parameters = cameraParameters(); parameters.requiredLocalEndpoint = .hostPort(host: .init(address), port: .init(rawValue: port)!)
      do {
        let listener = try NWListener(using: parameters); self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in
          guard let self, self.connection == nil else { connection.cancel(); return }; self.connection = connection
          connection.stateUpdateHandler = { [weak self] state in
            guard let self, self.connection === connection else { return }
            if case .ready = state { self.read(connection) }
            if case .failed(let failure) = state { self.error = failure.localizedDescription; self.closeConnection() }
          }; connection.start(queue: cameraQueue)
        }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
          guard let self, let listener, self.listener === listener else { return }
          if case .ready = state { DispatchQueue.main.async { self.onReady?() } }
          if case .failed(let failure) = state { self.error = failure.localizedDescription; self.close() }
        }
        listener.start(queue: cameraQueue)
      } catch { self.error = error.localizedDescription; self.close() }
    }
  }
  private func read(_ connection: NWConnection) {
    deadline?.cancel(); let deadline = DispatchWorkItem { [weak self] in if self?.connection === connection { self?.closeConnection() } }
    // Opening a physical camera can take several seconds before its first frame.
    self.deadline = deadline; cameraQueue.asyncAfter(deadline: .now()+(self.frames == 0 ? 10 : 3), execute: deadline)
    cameraRead(connection, 16) { [weak self] header in
      guard let self, self.connection === connection else { return }
      guard let header else { self.closeConnection(); return }
      guard cameraWord(header,0) == 0x43413031, cameraWord(header,4) == 1280, cameraWord(header,8) == 720,
        cameraWord(header,12) == 1382400 else { self.error = "Invalid camera frame"; self.closeConnection(); return }
      cameraRead(connection, 1382400) { [weak self] bytes in
        guard let self, self.connection === connection else { return }
        guard let bytes else { self.closeConnection(); return }
        var pixels: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary
        guard CVPixelBufferCreate(nil,1280,720,kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,attributes,&pixels) == kCVReturnSuccess, let pixels else { self.error = "Camera surface allocation failed"; self.closeConnection(); return }
        CVPixelBufferLockBaseAddress(pixels, [])
        bytes.withUnsafeBytes { raw in
          var offset = 0
          for plane in 0...1 {
            let base = CVPixelBufferGetBaseAddressOfPlane(pixels,plane)!, stride = CVPixelBufferGetBytesPerRowOfPlane(pixels,plane)
            for row in 0..<(plane == 0 ? 720 : 360) { memcpy(base.advanced(by: row*stride),raw.baseAddress!.advanced(by: offset),1280); offset += 1280 }
          }
        }; CVPixelBufferUnlockBaseAddress(pixels, [])
        CVBufferSetAttachment(pixels,kCVImageBufferColorPrimariesKey,kCVImageBufferColorPrimaries_ITU_R_709_2,.shouldPropagate)
        CVBufferSetAttachment(pixels,kCVImageBufferYCbCrMatrixKey,kCVImageBufferYCbCrMatrix_ITU_R_709_2,.shouldPropagate)
        CVBufferSetAttachment(pixels,kCVImageBufferTransferFunctionKey,kCVImageBufferTransferFunction_ITU_R_709_2,.shouldPropagate)
        self.frames += 1; self.onFrame?(pixels)
        connection.send(content: Data([1]), completion: .contentProcessed { [weak self] failure in
          guard let self, self.connection === connection else { return }
          if failure != nil { self.closeConnection() } else { self.read(connection) }
        })
      }
    }
  }
  private func closeConnection() { deadline?.cancel(); deadline = nil; connection?.stateUpdateHandler = nil; connection?.cancel(); connection = nil }
  private func close() { closeConnection(); listener?.stateUpdateHandler = nil; listener?.newConnectionHandler = nil; listener?.cancel(); listener = nil; address = "" }
  func stop() { cameraQueue.sync { close() } }
  func report() -> [String: Any] { cameraQueue.sync { ["listening": listener != nil, "connected": connection != nil, "frames": frames, "error": error] } }
}

final class SystemCamera: NSObject, OSSystemExtensionRequestDelegate {
  private var device: CMIODeviceID = 0, stream: CMIOStreamID = 0
  private var queue: CMSimpleQueue?
  private var enqueued = 0, dropped = 0
  private var deliveryError = ""
  private var provider = ""
  private var watchedDevice: CMIODeviceID = 0
  private var demandListener: CMIOObjectPropertyListenerBlock?
  private var demandTimer: DispatchSourceTimer?
  private var demandEnabled = false, probingDemand = false
  private var demandDeviceLookup: () -> CMIODeviceID = { SystemCamera.installedDevice() }
  private var lastDemand: Bool?
  private var lastProbeAt = 0.0, lastFrameAt = 0.0
  private var demandProbes = 0, maximumDemandProbeMs = 0.0
  var onDemand: ((Bool) -> Void)?
  private func publishDemand(_ active: Bool) {
    guard lastDemand != active else { return }
    lastDemand = active
    DispatchQueue.main.async { [weak self] in self?.onDemand?(active) }
  }
  private func readDemand(_ id: CMIODeviceID) -> Bool? {
    var address = CMIOObjectPropertyAddress(mSelector: UInt32(kCMIODevicePropertyDeviceIsRunningSomewhere),
      mScope: UInt32(kCMIOObjectPropertyScopeGlobal), mElement: 0)
    var value: UInt32 = 0, used: UInt32 = 0
    guard CMIOObjectGetPropertyData(id, &address, 0, nil, 4, &used, &value) == 0 else { return nil }
    return value != 0
  }
  func configureDemand(enabled: Bool, deviceLookup: @escaping () -> CMIODeviceID = { SystemCamera.installedDevice() }) {
    cameraQueue.async { [weak self] in
      guard let self else { return }
      self.demandEnabled = enabled
      self.demandDeviceLookup = deviceLookup
      guard enabled else { self.stopDemand(); self.closeSink(); return }
      self.refreshDemandWatch()
      guard self.demandTimer == nil else { return }
      let timer = DispatchSource.makeTimerSource(queue: cameraQueue)
      timer.schedule(deadline: .now()+1, repeating: 1, leeway: .milliseconds(100))
      timer.setEventHandler { [weak self] in
        guard let self else { return }
        if self.watchedDevice == 0 { self.refreshDemandWatch() }
        guard self.watchedDevice != 0 else { return }
        if self.queue == nil {
          if let active = self.readDemand(self.watchedDevice) { self.publishDemand(active) }
          else { self.removeDemandWatch(); self.refreshDemandWatch() }
        } else if ProcessInfo.processInfo.systemUptime-self.lastFrameAt > 1 { self.checkDemandBeforeFrame() }
      }
      self.demandTimer = timer; timer.resume()
    }
  }
  private func refreshDemandWatch() {
    guard demandEnabled, watchedDevice == 0 else { return }
    let id = demandDeviceLookup()
    guard id != 0 else { publishDemand(false); return }
    var address = CMIOObjectPropertyAddress(mSelector: UInt32(kCMIODevicePropertyDeviceIsRunningSomewhere),
      mScope: UInt32(kCMIOObjectPropertyScopeGlobal), mElement: 0)
    let listener: CMIOObjectPropertyListenerBlock = { [weak self] _, _ in
      guard let self, !self.probingDemand, self.queue == nil, self.watchedDevice == id else { return }
      if let active = self.readDemand(id) { self.publishDemand(active) }
      else { self.removeDemandWatch(); self.refreshDemandWatch() }
    }
    guard CMIOObjectAddPropertyListenerBlock(id, &address, cameraQueue, listener) == 0 else {
      deliveryError = "Camera use monitoring unavailable"; publishDemand(false); return
    }
    watchedDevice = id; demandListener = listener
    deliveryError = ""
    publishDemand(readDemand(id) ?? false)
  }
  private func removeDemandWatch() {
    if let listener = demandListener, watchedDevice != 0 {
      var address = CMIOObjectPropertyAddress(mSelector: UInt32(kCMIODevicePropertyDeviceIsRunningSomewhere),
        mScope: UInt32(kCMIOObjectPropertyScopeGlobal), mElement: 0)
      _ = CMIOObjectRemovePropertyListenerBlock(watchedDevice, &address, cameraQueue, listener)
    }
    demandListener = nil; watchedDevice = 0; lastProbeAt = 0
    closeSink(); publishDemand(false)
  }
  private func stopDemand() {
    demandTimer?.cancel(); demandTimer = nil
    demandEnabled = false; removeDemandWatch()
  }
  private func checkDemandBeforeFrame() {
    let now = ProcessInfo.processInfo.systemUptime
    guard demandEnabled, queue != nil, now-lastProbeAt >= 1 else { return }
    lastProbeAt = now; probingDemand = true
    let beginning = now
    let stopped = CMIODeviceStopStream(device, stream)
    Thread.sleep(forTimeInterval: 0.002)
    let active = stopped == 0 ? readDemand(watchedDevice) : nil
    if active == true {
      if CMIODeviceStartStream(device, stream) != 0 { deliveryError = "Camera sink resume failed"; closeSink(); publishDemand(false) }
      else { publishDemand(true) }
    } else {
      queue = nil; device = 0; stream = 0
      if active == nil { deliveryError = "Camera use monitoring failed"; removeDemandWatch() }
      publishDemand(false)
    }
    probingDemand = false; demandProbes += 1
    maximumDemandProbeMs = max(maximumDemandProbeMs, (ProcessInfo.processInfo.systemUptime-beginning)*1000)
  }
  private func closeSink() {
    if device != 0 && stream != 0 { _ = CMIODeviceStopStream(device,stream) }
    queue = nil; device = 0; stream = 0
  }
  var onStatus: ((String) -> Void)?
  private(set) var installationStatus = "" { didSet { onStatus?(installationStatus) } }
  static let identifier = "dev.kfpv.glasslink.camera.extension"
  func install() {
    let probe = Process(), output = Pipe()
    probe.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
    probe.arguments = ["-d", "--entitlements", ":-", Bundle.main.bundlePath]
    probe.standardOutput = output; probe.standardError = FileHandle.nullDevice
    do {
      try probe.run(); let data = output.fileHandleForReading.readDataToEndOfFile(); probe.waitUntilExit()
      let values = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any]
      guard values?["com.apple.developer.system-extension.install"] as? Bool == true else {
        installationStatus = "Native camera sharing requires a system-extension-enabled signed build. Apple's Personal Team cannot sign it. Camera transport and the microphone work independently."
        return
      }
    } catch { installationStatus = "Cannot verify camera installation entitlement: \(error.localizedDescription)"; return }
    let request = OSSystemExtensionRequest.activationRequest(forExtensionWithIdentifier: Self.identifier, queue: .main)
    request.delegate = self; OSSystemExtensionManager.shared.submitRequest(request)
  }
  func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) { installationStatus = "Approve glassLink Camera in System Settings" }
  func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) { installationStatus = result == .completed ? "Installed" : "Restart required" }
  func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) { installationStatus = error.localizedDescription }
  func request(_ request: OSSystemExtensionRequest, actionForReplacingExtension existing: OSSystemExtensionProperties, withExtension ext: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction { .replace }

  private static func objects(_ id: CMIOObjectID, _ selector: UInt32, _ scope: UInt32 = UInt32(kCMIOObjectPropertyScopeGlobal)) -> [CMIOObjectID] {
    var address = CMIOObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: 0), size: UInt32 = 0
    guard CMIOObjectGetPropertyDataSize(id,&address,0,nil,&size) == 0, size <= 4096 else { return [] }
    var objects = [CMIOObjectID](repeating: 0,count: Int(size)/4), used: UInt32 = 0
    guard CMIOObjectGetPropertyData(id,&address,0,nil,size,&used,&objects) == 0 else { return [] }; return objects
  }
  static let obsDeviceUID = "7626645E-4425-469E-9D8B-97E0FA59AC75"
  private static func uid(_ id: CMIODeviceID) -> String? {
    var address = CMIOObjectPropertyAddress(mSelector: UInt32(kCMIODevicePropertyDeviceUID),
      mScope: UInt32(kCMIOObjectPropertyScopeGlobal), mElement: 0)
    var raw: Unmanaged<CFString>?, used: UInt32 = 0
    guard CMIOObjectGetPropertyData(id, &address, 0, nil,
      UInt32(MemoryLayout<CFString?>.size), &used, &raw) == 0, let raw else { return nil }
    return raw.takeRetainedValue() as String
  }
  static func installedDevice() -> CMIODeviceID {
    var allow: UInt32 = 1
    var modern = CMIOObjectPropertyAddress(mSelector: UInt32(kCMIOHardwarePropertyAllowScreenCaptureDevices),
      mScope: UInt32(kCMIOObjectPropertyScopeGlobal), mElement: 0)
    _ = CMIOObjectSetPropertyData(CMIOObjectID(UInt32(kCMIOObjectSystemObject)), &modern, 0, nil, 4, &allow)
    var obs: CMIODeviceID = 0
    for id in objects(CMIOObjectID(UInt32(kCMIOObjectSystemObject)), UInt32(kCMIOHardwarePropertyDevices)) {
      let identifier = uid(id)
      if identifier == "dev.kfpv.glasslink.camera" { return id }
      if identifier == obsDeviceUID { obs = id }
    }
    return obs
  }
  static func providerName() -> String {
    let device = installedDevice()
    return device == 0 ? "" : (uid(device) == obsDeviceUID ? "OBS Virtual Camera" : "glassLink Camera")
  }
  func submit(_ pixels: CVPixelBuffer) { cameraQueue.async { self.push(pixels) } }
  func push(_ pixels: CVPixelBuffer) {
    // Called on cameraQueue, serialized with network delivery and shutdown.
    if demandEnabled {
      checkDemandBeforeFrame()
      guard lastDemand == true else { return }
    }
    lastFrameAt = ProcessInfo.processInfo.systemUptime
    if device == 0 {
      device = Self.installedDevice()
      guard device != 0 else { deliveryError = "Virtual camera unavailable"; dropped += 1; return }
      provider = Self.uid(device) == Self.obsDeviceUID ? "OBS Virtual Camera" : "glassLink Camera"
      // Query output streams by scope rather than assuming a fixed array index.
      // If a provider exposes both streams globally, inspect its direction.
      var outputs = Self.objects(device, UInt32(kCMIODevicePropertyStreams), UInt32(kCMIODevicePropertyScopeOutput))
      if outputs.isEmpty {
        outputs = Self.objects(device, UInt32(kCMIODevicePropertyStreams)).filter { id in
          var address = CMIOObjectPropertyAddress(mSelector: UInt32(kCMIOStreamPropertyDirection),
            mScope: UInt32(kCMIOObjectPropertyScopeGlobal), mElement: 0)
          var direction: UInt32 = UInt32.max, used: UInt32 = 0
          return CMIOObjectGetPropertyData(id, &address, 0, nil, 4, &used, &direction) == 0 && direction == 0
        }
      }
      guard let stream = outputs.first else { deliveryError = "Virtual camera has no sink stream"; device = 0; dropped += 1; return }
      self.stream = stream
      var raw: Unmanaged<CMSimpleQueue>?
      let copied = CMIOStreamCopyBufferQueue(stream, { _, _, _ in }, nil, &raw)
      guard copied == 0, let raw else { deliveryError = "Camera sink queue unavailable: \(copied)"; device = 0; dropped += 1; return }
      queue = raw.takeRetainedValue()
      let started = CMIODeviceStartStream(device,stream)
      guard started == 0 else { deliveryError = "Camera sink start failed: \(started)"; queue = nil; device = 0; dropped += 1; return }
    }
    guard let queue, CMSimpleQueueGetCount(queue) < CMSimpleQueueGetCapacity(queue) else { dropped += 1; return }
    var format: CMVideoFormatDescription?, sample: CMSampleBuffer?
    CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil,imageBuffer: pixels,formatDescriptionOut: &format)
    guard let format else { deliveryError = "Camera frame format unavailable"; dropped += 1; return }
    var timing = CMSampleTimingInfo(duration: CMTime(value: 1,timescale: 30),presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),decodeTimeStamp: .invalid)
    CMSampleBufferCreateReadyWithImageBuffer(allocator: nil,imageBuffer: pixels,formatDescription: format,sampleTiming: &timing,sampleBufferOut: &sample)
    if let sample {
      let token = Unmanaged.passRetained(sample).toOpaque()
      let result = CMSimpleQueueEnqueue(queue,element: token)
      if result != 0 { Unmanaged<CMSampleBuffer>.fromOpaque(token).release(); dropped += 1; deliveryError = "Camera enqueue failed: \(result)" }
      else { enqueued += 1; deliveryError = "" }
    } else {
      dropped += 1; deliveryError = "Camera sample allocation failed"
    }
  }
  // Isolated CLI experiment. Preserve the sink queue while checking external demand.
  func probeConsumerActivity(pauseMs: Double) -> [String: Any] {
    cameraQueue.sync {
      guard device != 0, stream != 0 else { return ["error": "No active sink"] }
      let beginning = ProcessInfo.processInfo.systemUptime
      let stopped = CMIODeviceStopStream(device, stream)
      if pauseMs > 0 { Thread.sleep(forTimeInterval: pauseMs/1000) }
      var address = CMIOObjectPropertyAddress(mSelector: UInt32(kCMIODevicePropertyDeviceIsRunningSomewhere),
        mScope: UInt32(kCMIOObjectPropertyScopeGlobal), mElement: 0)
      var active: UInt32 = 0, used: UInt32 = 0
      let status = CMIOObjectGetPropertyData(device, &address, 0, nil, 4, &used, &active)
      let restarted = CMIODeviceStartStream(device, stream)
      return ["stop_status": stopped, "activity_status": status, "external_active": active != 0,
        "restart_status": restarted, "elapsed_ms": (ProcessInfo.processInfo.systemUptime-beginning)*1000]
    }
  }
  func report() -> [String: Any] {
    cameraQueue.sync { ["provider": provider, "running": queue != nil,
      "enqueued": enqueued, "dropped": dropped, "error": deliveryError, "stream": stream,
      "demand_enabled": demandEnabled, "external_consumer_active": lastDemand as Any? ?? NSNull(),
      "demand_probes": demandProbes, "maximum_demand_probe_ms": maximumDemandProbeMs] }
  }
  func stop() { cameraQueue.sync { stopDemand(); closeSink() } }
}
