import Foundation
import Network

private let controlQueue = DispatchQueue(label: "dev.kfpv.glasslink.control")

private func controlParameters() -> NWParameters {
  let tcp = NWProtocolTCP.Options()
  tcp.noDelay = true
  tcp.connectionTimeout = 2
  return NWParameters(tls: nil, tcp: tcp)
}

private func controlPacket(_ row: [String: Any]) -> Data? {
  guard let body = try? JSONSerialization.data(withJSONObject: row), body.count <= 4096 else { return nil }
  var length = UInt32(body.count).bigEndian
  var data = withUnsafeBytes(of: &length) { Data($0) }
  data.append(body)
  return data
}

private func controlRead(_ connection: NWConnection, count: Int, accumulated: Data = Data(),
  completion: @escaping (Data?) -> Void) {
  connection.receive(minimumIncompleteLength: 1, maximumLength: count - accumulated.count) { data, _, done, error in
    var bytes = accumulated
    if let data { bytes.append(data) }
    if bytes.count == count { completion(bytes) }
    else if done || error != nil { completion(nil) }
    else { controlRead(connection, count: count, accumulated: bytes, completion: completion) }
  }
}

private func controlReadPacket(_ connection: NWConnection, completion: @escaping ([String: Any]?) -> Void) {
  controlRead(connection, count: 4) { header in
    guard let header else { completion(nil); return }
    let length = header.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    guard length > 0 && length <= 4096 else { completion(nil); return }
    controlRead(connection, count: Int(length)) { data in
      guard let data, let row = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        completion(nil); return
      }
      completion(row)
    }
  }
}

final class ControlClient {
  private var connection: NWConnection?
  private var timeout: DispatchWorkItem?
  private var completion: (([String: Any]) -> Void)?
  private let started = DispatchTime.now().uptimeNanoseconds

  init(host: String, port: UInt16, request: [String: Any], completion: @escaping ([String: Any]) -> Void) {
    self.completion = completion
    let connection = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: controlParameters())
    self.connection = connection
    let timer = DispatchWorkItem { [weak self] in self?.finish(["error": "Control request timed out"]) }
    timeout = timer
    controlQueue.asyncAfter(deadline: .now() + 2, execute: timer)
    connection.stateUpdateHandler = { [weak self] state in
      guard let self, self.completion != nil else { return }
      switch state {
      case .ready:
        guard let packet = controlPacket(request) else { self.finish(["error": "Invalid control request"]); return }
        connection.send(content: packet, completion: .contentProcessed { [weak self] error in
          guard let self else { return }
          if let error { self.finish(["error": error.localizedDescription]); return }
          controlReadPacket(connection) { [weak self] row in
            self?.finish(row ?? ["error": "Truncated or invalid control reply"])
          }
        })
      case .failed(let error): self.finish(["error": error.localizedDescription])
      default: break
      }
    }
    connection.start(queue: controlQueue)
  }

  private func finish(_ row: [String: Any]) {
    guard let completion else { return }
    self.completion = nil
    timeout?.cancel(); timeout = nil
    connection?.stateUpdateHandler = nil
    connection?.cancel(); connection = nil
    var result = row
    result["control_roundtrip_ms"] = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
    DispatchQueue.main.async { completion(result) }
  }

  func cancel() { controlQueue.async { [weak self] in self?.finish(["error": "Control request cancelled"]) } }
}

final class ControlServer {
  private var listener: NWListener?
  private var connections: [ObjectIdentifier: NWConnection] = [:]
  private var deadlines: [ObjectIdentifier: DispatchWorkItem] = [:]
  private var generation: UInt64 = 0
  private var retryAt = Date.distantPast
  private(set) var address = ""
  var onReady: (() -> Void)?
  var onError: ((String) -> Void)?
  var onHandled: (() -> Void)?
  var onSnapshotRequest: (() -> [String: Any])?
  var onNativeColorRequest: (([NSNumber]) -> [String: Any])?
  var onProfileTransitionRequest: (([String: Any]) -> [String: Any])?
  var onPresentationRequest: ((Bool) -> [String: Any])?
  var onPeripheralRequest: (([String: Any], @escaping ([String: Any]) -> Void) -> Void)?

  func start(address: String, port: UInt16) {
    guard Date() >= retryAt else { return }
    guard self.address != address || listener == nil else { return }
    stop()
    self.address = address
    let parameters = controlParameters()
    parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(address), port: NWEndpoint.Port(rawValue: port)!)
    do {
      let listener = try NWListener(using: parameters)
      self.listener = listener
      let generation = controlQueue.sync { self.generation &+= 1; return self.generation }
      listener.stateUpdateHandler = { [weak self, weak listener] state in
        DispatchQueue.main.async {
          guard let self, let listener, self.listener === listener else { return }
          if case .ready = state { self.onReady?() }
          if case .failed(let error) = state {
            self.stop(); self.retryAt = Date().addingTimeInterval(3)
            self.onError?(error.localizedDescription)
          }
        }
      }
      listener.newConnectionHandler = { [weak self] connection in
        guard let self, self.generation == generation else { connection.cancel(); return }
        self.accept(connection)
      }
      listener.start(queue: controlQueue)
    } catch { self.address = ""; retryAt = Date().addingTimeInterval(3); onError?(error.localizedDescription) }
  }

  private func accept(_ connection: NWConnection) {
    guard connections.count < 8 else { connection.cancel(); return }
    let id = ObjectIdentifier(connection)
    connections[id] = connection
    let timer = DispatchWorkItem { [weak self] in self?.close(id) }
    deadlines[id] = timer
    controlQueue.asyncAfter(deadline: .now() + 2, execute: timer)
    connection.stateUpdateHandler = { [weak self, weak connection] state in
      guard let self, let connection, self.connections[id] != nil else { return }
      if case .ready = state {
        controlReadPacket(connection) { [weak self] row in
          guard let self, self.connections[id] != nil else { return }
          let send: ([String: Any]) -> Void = { [weak self] reply in
            controlQueue.async {
              guard let self, self.connections[id] != nil, let packet = controlPacket(reply) else { return }
              connection.send(content: packet, isComplete: true, completion: .contentProcessed { [weak self] _ in
                self?.close(id); DispatchQueue.main.async { self?.onHandled?() }
              })
            }
          }
          if let row, row["op"] as? String == "peripherals", row["v"] as? Int == 1 {
            DispatchQueue.main.async { [weak self] in
              guard let handler = self?.onPeripheralRequest else { send(["error": "Peripherals unavailable"]); return }
              handler(row, send)
            }
          } else if let row, row["op"] as? String == "profile-transition", row["v"] as? Int == 1 {
            DispatchQueue.main.async { [weak self] in send(self?.onProfileTransitionRequest?(row) ?? ["error":"Profile transition unavailable"]) }
          } else if let row, row["op"] as? String == "presentation", row["v"] as? Int == 1 {
            guard let enabled = row["synchronized"] as? NSNumber,
              CFGetTypeID(enabled) == CFBooleanGetTypeID() else { send(["error": "Invalid presentation mode"]); return }
            DispatchQueue.main.async { [weak self] in
              send(self?.onPresentationRequest?(enabled.boolValue) ?? ["error": "Live presentation control unavailable"])
            }
          } else if let row, row["op"] as? String == "native-color", row["v"] as? Int == 1 {
            guard let matrix = row["matrix"] as? [NSNumber], matrix.count == 9,
              matrix.allSatisfy({ CFGetTypeID($0) != CFBooleanGetTypeID() && $0.doubleValue.isFinite && abs($0.doubleValue) <= 4 }) else { send(["error":"Invalid native color matrix"]); return }
            DispatchQueue.main.async { [weak self] in
              send(self?.onNativeColorRequest?(matrix) ?? ["error":"Native color control unavailable"])
            }
          } else if let row, row["op"] as? String == "viewer-snapshot", row["v"] as? Int == 1 {
            DispatchQueue.main.async { [weak self] in send(self?.onSnapshotRequest?() ?? ["error":"Viewer snapshot unavailable"]) }
          } else { send(row.map(Self.handle) ?? ["error": "Invalid control packet"]) }
        }
      } else if case .failed = state { self.close(id) }
    }
    connection.start(queue: controlQueue)
  }

  static func handle(_ row: [String: Any]) -> [String: Any] {
    guard row["v"] as? Int == 1, let operation = row["op"] as? String,
      ["brightness", "volume"].contains(operation) else { return ["error": "Unknown control operation"] }
    let value: NSNumber?
    if let raw = row["value"] {
      guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
        number.doubleValue.isFinite, (0...1).contains(number.doubleValue) else { return ["error": "Invalid control value"] }
      value = number
    } else { value = nil }
    if operation == "volume" {
      var muted: NSNumber?
      if let raw = row["muted"] {
        guard let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return ["error": "Invalid mute value"] }
        muted = number
      }
      var input = false
      if let raw = row["input"] {
        guard let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return ["error": "Invalid input selector"] }
        input = number.boolValue
      }
      if !input, value != nil || muted != nil,
         ["bluetooth", "casting"].contains(IMLReceiverVolumeModeState()["active"] as? String ?? "") {
        return ["error": "The iMac speakers are in use"]
      }
      return IMLAudioLevel(input, value, muted) as? [String: Any] ?? ["error": "Audio controls unavailable"]
    }
    if let raw = row["automatic"] {
      guard let enabled = raw as? NSNumber, CFGetTypeID(enabled) == CFBooleanGetTypeID() else {
        return ["error": "Invalid automatic brightness value"]
      }
      let automatic = IMLAutoBrightness(0, enabled) as? [String: Any] ?? [:]
      guard automatic["auto_available"] as? Bool == true, automatic["error"] == nil else {
        return automatic.merging(["error": automatic["error"] ?? "Automatic brightness is unavailable"]) { _, new in new }
      }
    }
    return IMLBrightness(0, value) as? [String: Any] ?? ["error": "Brightness result unavailable"]
  }

  private func close(_ id: ObjectIdentifier) {
    deadlines.removeValue(forKey: id)?.cancel()
    let connection = connections.removeValue(forKey: id)
    connection?.stateUpdateHandler = nil
    connection?.cancel()
  }

  func stop() {
    // Serialize shutdown with all pending reads and replies.
    let old = listener
    listener = nil; address = ""
    old?.stateUpdateHandler = nil; old?.newConnectionHandler = nil; old?.cancel()
    controlQueue.sync {
      generation &+= 1
      for id in Array(connections.keys) { close(id) }
    }
  }
}
