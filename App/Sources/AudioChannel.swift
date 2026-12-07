import AVFoundation
import CoreAudio
import Network

// Independent, bounded PCM stream. Stereo float32, 48 kHz, little endian.
// This queue never participates in video capture, frame credit, or rendering.
private let audioQueue = DispatchQueue(label: "dev.kfpv.glasslink.audio", qos: .userInitiated)
private func audioParameters() -> NWParameters {
  let tcp = NWProtocolTCP.Options(); tcp.noDelay = true; tcp.connectionTimeout = 2
  return NWParameters(tls: nil, tcp: tcp)
}
private func audioWord(_ data: Data, _ offset: Int) -> UInt32 {
  data[offset..<offset+4].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
}
private func audioRead(_ connection: NWConnection, _ count: Int, _ partial: Data = Data(),
                       completion: @escaping (Data?) -> Void) {
  connection.receive(minimumIncompleteLength: 1, maximumLength: count-partial.count) { bytes, _, done, error in
    var data = partial; if let bytes { data.append(bytes) }
    if data.count == count { completion(data) }
    else if done || error != nil { completion(nil) }
    else { audioRead(connection, count, data, completion: completion) }
  }
}

final class AudioSender {
  private var connection: NWConnection?
  private var transportState = "idle", waitingError = ""
  private var ready = false, sending = false
  private var sequence: UInt32 = 0
  private var sent = 0, dropped = 0, bytes = 0
  private var error = ""
  private var destination = ""
  private var pending: [Data] = []
  private var pendingBytes = 0
  private var sendStartedAt = 0.0
  private var heartbeatTimer: DispatchSourceTimer?
  private var lastSend = 0.0, heartbeats = 0
  var onReady: (() -> Void)?

  func start(host: String, port: UInt16) {
    audioQueue.async {
      let destination = "\(host):\(port)"
      if self.destination == destination && self.connection != nil { return }
      self.close(); self.destination = destination; self.transportState = "setup"; self.waitingError = ""
      let connection = NWConnection(host: .init(host), port: .init(rawValue: port)!, using: audioParameters())
      self.connection = connection
      connection.stateUpdateHandler = { [weak self, weak connection] state in
        guard let self, let connection, self.connection === connection else { return }
        self.transportState = String(describing: state)
        if case .waiting(let error) = state { self.waitingError = error.localizedDescription }
        switch state {
        case .ready: self.ready = true; self.error = ""; self.waitingError = ""; DispatchQueue.main.async { self.onReady?() }
        case .failed(let error): self.error = error.localizedDescription; self.close()
        default: break
        }
      }
      connection.start(queue: audioQueue)
      let timer = DispatchSource.makeTimerSource(queue: audioQueue)
      timer.schedule(deadline: .now()+0.5,repeating: .milliseconds(500),leeway: .milliseconds(50))
      timer.setEventHandler { [weak self] in
        guard let self, self.ready else { return }
        if self.sending && ProcessInfo.processInfo.systemUptime-self.sendStartedAt >= 2 {
          self.error = "Audio send timed out"; self.close(); return
        }
        guard !self.sending, self.pending.isEmpty,
          ProcessInfo.processInfo.systemUptime-self.lastSend >= 0.5 else { return }
        self.pending.append(Data()); self.sendNext()
      }
      self.heartbeatTimer = timer; timer.resume()
    }
  }

  func push(_ samples: Data) {
    audioQueue.async {
      guard !samples.isEmpty, samples.count % 8 == 0, samples.count <= 65536,
        self.connection != nil, self.ready else { self.dropped += 1; return }
      // AVAudioEngine may deliver a larger tap buffer than requested. Split it
      // into legal wire/HAL packets instead of silently discarding the whole tap.
      for offset in stride(from: 0, to: samples.count, by: 32768) {
        let chunk = samples.subdata(in: offset..<min(samples.count, offset+32768))
        while self.pendingBytes+chunk.count > 65536 && !self.pending.isEmpty {
          self.pendingBytes -= self.pending.removeFirst().count; self.dropped += 1
        }
        self.pending.append(chunk); self.pendingBytes += chunk.count
      }
      self.sendNext()
    }
  }
  private func sendNext() {
      guard let connection, ready, !sending, !pending.isEmpty else { return }
      let samples = pending.removeFirst(); pendingBytes -= samples.count
      sending = true
      sendStartedAt = ProcessInfo.processInfo.systemUptime
      var packet = Data()
      for word in [UInt32(0x41553031), self.sequence, UInt32(samples.count/8), UInt32(samples.count)] {
        var value = word.bigEndian; withUnsafeBytes(of: &value) { packet.append(contentsOf: $0) }
      }
      self.sequence &+= 1; packet.append(samples)
      connection.send(content: packet, completion: .contentProcessed { [weak self, weak connection] error in
        guard let self, let connection, self.connection === connection else { return }
        self.sending = false
        if let error { self.error = error.localizedDescription; self.close() }
        else {
          self.lastSend = ProcessInfo.processInfo.systemUptime
          if samples.isEmpty { self.heartbeats += 1 } else { self.sent += 1; self.bytes += samples.count }
          self.sendNext()
        }
      })
  }
  private func close() {
    heartbeatTimer?.cancel(); heartbeatTimer = nil
    sendStartedAt = 0; pending = []; pendingBytes = 0
    connection?.stateUpdateHandler = nil; connection?.cancel(); connection = nil
    ready = false; sending = false; destination = ""
  }
  func stop() { audioQueue.sync { close() } }
  func report() -> [String: Any] {
    audioQueue.sync { ["transport_state": transportState, "waiting_error": waitingError, "ready": ready, "heartbeats": heartbeats, "packets": sent, "dropped": dropped, "bytes": bytes, "queued_frames": pendingBytes/8, "error": error] }
  }
}

private final class AudioRing {
  let pointer: UnsafeMutableRawPointer
  init(limit: UInt32, prefill: UInt32) {
    pointer = IMLAudioRingCreateConfigured(limit, prefill)!
  }
  deinit { IMLAudioRingDestroy(pointer) }
}

final class AudioReceiver {
  private let bufferFrames: UInt32, prefillFrames: UInt32
  // Capacity must accommodate prefill plus the receiver IO quantum and an
  // arriving packet. The iMac's 44.1 kHz output pulls up to 558 converted frames.
  // 24 ms survives the observed 16.3 ms arrival-gap bound at every replayed
  // callback phase. 50 ms is a hard cap, not a fixed playout delay.
  init(bufferFrames: UInt32 = 2400, prefillFrames: UInt32 = 1152) {
    precondition(prefillFrames > 0 && prefillFrames <= bufferFrames && bufferFrames <= 8192)
    self.bufferFrames = bufferFrames; self.prefillFrames = prefillFrames
  }
  private var listener: NWListener?
  private var connection: NWConnection?
  private var engine: AVAudioEngine?
  private var source: AVAudioSourceNode?
  private var ring: AudioRing?
  private var received = 0, dropped = 0, malformed = 0, heartbeats = 0
  private var firstPacket = 0.0, lastPacket = 0.0, maximumGapMS = 0.0
  // Bounded passive arrival measurements. Includes source/network/scheduler
  // delays; does not attribute excess time specifically to the cable.
  private var gapIntervals = 0, gapSeconds = 0.0, maximumGapExcessMS = 0.0
  private var gapExcessCounts = [Int](repeating: 0, count: 5)
  private var recentGapEvents = [[String: Double]]()
  private var checksum: UInt64 = 0
  private var error = "", bound = ""
  private var watchdog: DispatchSourceTimer?
  private var readStartedAt = 0.0
  private var generation: UInt64 = 0
  private var silent = false
  private var outputDevice: AudioDeviceID = 0
  var onReady: (() -> Void)?
  var onPacket: (() -> Void)?
  var onError: ((String) -> Void)?
  var onSamples: ((Data) -> Void)?
  // These callbacks run on the audio transport queue.
  var claimOutput: (() -> Bool)?
  var releaseOutput: (() -> Void)?
  private var ownsOutput = false

  func start(address: String, port: UInt16, silent: Bool = false, outputDevice: AudioDeviceID = 0, prewarm: Bool = false) {
    audioQueue.async {
      if self.bound == "\(address):\(port)" && self.listener != nil { return }
      self.close(); self.silent = silent; self.outputDevice = outputDevice
      self.bound = "\(address):\(port)"
      if prewarm && !silent {
        do { try self.preparePlayback() }
        catch { self.error = error.localizedDescription; self.close(); DispatchQueue.main.async { self.onError?(error.localizedDescription) }; return }
      }
      let parameters = audioParameters()
      parameters.requiredLocalEndpoint = .hostPort(host: .init(address), port: .init(rawValue: port)!)
      do {
        let listener = try NWListener(using: parameters); self.listener = listener
        listener.stateUpdateHandler = { [weak self, weak listener] state in
          guard let self, let listener, self.listener === listener else { return }
          if case .ready = state { DispatchQueue.main.async { self.onReady?() } }
          if case .failed(let error) = state {
            self.error = error.localizedDescription; self.close()
            DispatchQueue.main.async { self.onError?(error.localizedDescription) }
          }
        }
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        listener.start(queue: audioQueue)
      } catch { self.error = error.localizedDescription; self.close(); DispatchQueue.main.async { self.onError?(error.localizedDescription) } }
    }
  }

  private func accept(_ connection: NWConnection) {
    guard self.connection == nil else { connection.cancel(); return }
    self.connection = connection; generation &+= 1
    connection.stateUpdateHandler = { [weak self, weak connection] state in
      guard let self, let connection, self.connection === connection else { return }
      if case .ready = state {
        if let claimOutput = self.claimOutput {
          guard claimOutput() else { self.error = "Could not claim iMac speakers"; self.closeConnection(); return }
          self.ownsOutput = true
        }
        let timer = DispatchSource.makeTimerSource(queue: audioQueue)
        timer.schedule(deadline: .now()+0.5, repeating: .milliseconds(500), leeway: .milliseconds(50))
        timer.setEventHandler { [weak self, weak connection] in
          guard let self, let connection, self.connection === connection else { return }
          if ProcessInfo.processInfo.systemUptime-self.readStartedAt >= 2 {
            self.error = "Audio packet timed out"; self.closeConnection()
          }
        }
        self.watchdog = timer; timer.resume(); self.readHeader(connection)
      }
      if case .failed(let error) = state { self.error = error.localizedDescription; self.closeConnection() }
    }
    connection.start(queue: audioQueue)
  }

  private func readHeader(_ connection: NWConnection) {
    readStartedAt = ProcessInfo.processInfo.systemUptime
    audioRead(connection, 16) { [weak self] header in
      guard let self, self.connection === connection else { return }
      guard let header else { self.closeConnection(); return }
      let frames = Int(audioWord(header, 8)), size = Int(audioWord(header, 12))
      guard audioWord(header, 0) == 0x41553031, frames >= 0, frames <= 4096, size == frames*8 else {
        self.malformed += 1; self.closeConnection(); return
      }
      if frames == 0 {
        self.heartbeats += 1; self.lastPacket = 0; self.error = ""; self.readHeader(connection); return
      }
      audioRead(connection, size) { [weak self] samples in
        guard let self, self.connection === connection else { return }
        guard let samples else { self.closeConnection(); return }
        let now = ProcessInfo.processInfo.systemUptime
        if self.firstPacket == 0 { self.firstPacket = now }
        if self.lastPacket != 0 {
          let gap = now-self.lastPacket, excess = max(0, gap*1000-Double(frames)/48)
          self.maximumGapMS = max(self.maximumGapMS, gap*1000)
          self.maximumGapExcessMS = max(self.maximumGapExcessMS, excess)
          self.gapIntervals += 1; self.gapSeconds += gap
          if excess >= 2 { self.gapExcessCounts[0] += 1 }
          if excess >= 5 { self.gapExcessCounts[1] += 1 }
          if excess >= 8 { self.gapExcessCounts[2] += 1 }
          if excess >= 16 { self.gapExcessCounts[3] += 1 }
          if excess >= 32 { self.gapExcessCounts[4] += 1 }
          if excess >= 8 {
            if self.recentGapEvents.count == 16 { self.recentGapEvents.removeFirst() }
            self.recentGapEvents.append(["uptime_seconds": now, "gap_ms": gap*1000, "excess_ms": excess, "frames": Double(frames)])
          }
        }
        self.lastPacket = now
        self.checksum &+= samples.withUnsafeBytes { raw in
          var sum: UInt64 = 0
          for byte in raw.bindMemory(to: UInt8.self) { sum &+= UInt64(byte) }
          return sum
        }
        self.received += 1; self.error = ""
        do { try self.play(samples, frames: frames) }
        catch { self.error = error.localizedDescription; self.closeConnection(); return }
        if let onPacket = self.onPacket { DispatchQueue.main.async(execute: onPacket) }
        self.readHeader(connection)
      }
    }
  }

  private func play(_ samples: Data, frames: Int) throws {
    if let onSamples { onSamples(samples); return }
    if silent { return }
    try preparePlayback()
    if let ring {
      samples.withUnsafeBytes { raw in
        if IMLAudioRingWrite(ring.pointer, raw.baseAddress!, UInt32(frames)) == 0 { dropped += 1 }
      }
    }
  }
  private func preparePlayback() throws {
    let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
    if engine == nil {
      let engine = AVAudioEngine(), ring = AudioRing(limit: bufferFrames, prefill: prefillFrames)
      if outputDevice != 0, let unit = engine.outputNode.audioUnit {
        var device = outputDevice
        let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &device, UInt32(MemoryLayout<AudioDeviceID>.size))
        if status != noErr { throw NSError(domain: "glassLinkAudio", code: Int(status)) }
      }
      let source = AVAudioSourceNode(format: format) { _, _, count, list in
        let buffers = UnsafeMutableAudioBufferListPointer(list)
        guard buffers.count == 2, let left = buffers[0].mData, let right = buffers[1].mData else { return kAudio_ParamError }
        IMLAudioRingRead(ring.pointer, left.assumingMemoryBound(to: Float.self), right.assumingMemoryBound(to: Float.self), count)
        return noErr
      }
      engine.attach(source); engine.connect(source, to: engine.mainMixerNode, format: format)
      self.ring = ring; self.source = source; self.engine = engine
      try engine.start()
    }
  }
  func prewarm() {
    audioQueue.async {
      guard self.listener != nil, !self.silent, self.onSamples == nil else { return }
      do { try self.preparePlayback() } catch { self.error = error.localizedDescription }
    }
  }
  private func closeConnection() {
    lastPacket = 0
    watchdog?.cancel(); watchdog = nil; readStartedAt = 0; generation &+= 1
    connection?.stateUpdateHandler = nil; connection?.cancel(); connection = nil
    engine?.stop(); source = nil; engine = nil; ring = nil
    if ownsOutput { ownsOutput = false; releaseOutput?() }
  }
  private func close() {
    closeConnection(); listener?.stateUpdateHandler = nil; listener?.cancel(); listener = nil; bound = ""
  }
  func stop() { audioQueue.sync { close() } }
  func report() -> [String: Any] {
    audioQueue.sync {
      func stat(_ key: UInt32) -> UInt64 {
        guard let ring else { return 0 }; return IMLAudioRingStat(ring.pointer, key)
      }
      var row: [String: Any] = ["listening": listener != nil, "connected": connection != nil,
        "packets": received, "heartbeats": heartbeats, "dropped": dropped, "checksum": checksum, "error": error, "silent": silent,
        "malformed": malformed, "maximum_packet_gap_ms": maximumGapMS]
      row["queued_frames"] = stat(0)
      row["maximum_playout_queue_ms"] = Double(stat(1))/48
      row["underrun_frames"] = stat(2)
      row["rendered_frames"] = stat(3)
      row["maximum_render_callback_frames"] = stat(4)
      row["packet_rate"] = gapSeconds > 0 ? Double(gapIntervals)/gapSeconds : 0
      row["packet_gap_intervals"] = gapIntervals
      row["packet_gap_observed_seconds"] = gapSeconds
      row["maximum_packet_gap_excess_ms"] = maximumGapExcessMS
      row["packet_gap_excess_thresholds_ms"] = [2, 5, 8, 16, 32]
      row["packet_gap_excess_counts"] = gapExcessCounts
      row["recent_packet_gap_events"] = recentGapEvents
      return row
    }
  }
}
