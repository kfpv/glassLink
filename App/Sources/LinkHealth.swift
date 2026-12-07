import AppKit
import Foundation

struct LinkFailureHistory {
  private var events: [(Date, String)] = []
  mutating func count(at now: Date = Date()) -> Int {
    events.removeAll { now.timeIntervalSince($0.0) > 60 }
    return events.count
  }
  mutating func record(_ message: String, at now: Date = Date()) -> Int {
    _ = count(at: now)
    guard message.contains("link training took"), message.contains("status = 0xe00002d8") else { return events.count }
    // Some Intel macOS logs duplicate the same kernel message.
    if let last = events.last, last.1 == message, now.timeIntervalSince(last.0) < 2 { return events.count }
    events.append((now, message))
    return events.count
  }
  mutating func clear() { events.removeAll() }
}

final class LinkHealth {
  private var process: Process?
  private var output: Pipe?
  private var errorOutput: Pipe?
  private var input = Data()
  private var history = LinkFailureHistory()
  private var retryAt = Date.distantPast
  private(set) var failures = 0
  private(set) var monitoring = false
  private(set) var monitorAvailable = true
  var onChange: (() -> Void)?

  func update(waitingForLink: Bool, connected: Bool) {
    if connected {
      stop(); history.clear(); failures = 0
      return
    }
    let recentFailures = history.count()
    if recentFailures != failures { failures = recentFailures; onChange?() }
    if waitingForLink && !monitoring && Date() >= retryAt { start() }
    else if !waitingForLink { stop() }
  }

  private func start() {
    let task = Process(), pipe = Pipe(), errors = Pipe()
    task.executableURL = URL(fileURLWithPath: "/usr/bin/log")
    task.arguments = ["stream", "--style", "ndjson", "--predicate",
      "process == 'kernel' AND eventMessage CONTAINS 'link training took' AND eventMessage CONTAINS 'status = 0xe00002d8'"]
    task.standardOutput = pipe; task.standardError = errors
    process = task; output = pipe; errorOutput = errors; input.removeAll()
    pipe.fileHandleForReading.readabilityHandler = { [weak self, weak task] handle in
      let data = handle.availableData
      guard !data.isEmpty else { return }
      DispatchQueue.main.async {
        guard let self, self.process === task else { return }
        self.consume(data)
      }
    }
    // Drain diagnostic errors so a child can never block on a full stderr pipe.
    errors.fileHandleForReading.readabilityHandler = { handle in _ = handle.availableData }
    task.terminationHandler = { [weak self, weak task] _ in
      DispatchQueue.main.async {
        guard let self, self.process === task else { return }
        self.monitorAvailable = false
        self.retryAt = Date().addingTimeInterval(30)
        self.stop(); self.onChange?()
      }
    }
    do { try task.run(); monitoring = true; monitorAvailable = true }
    catch { monitorAvailable = false; retryAt = Date().addingTimeInterval(30); stop(); onChange?() }
  }

  private func consume(_ data: Data) {
    input.append(data)
    if input.count > 262144 { input.removeAll(); return }
    while let newline = input.firstIndex(of: 10) {
      let line = Data(input[..<newline])
      input.removeSubrange(...newline)
      guard let row = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
        let message = row["eventMessage"] as? String else { continue }
      recordKernelMessage(message)
    }
  }

  func recordKernelMessage(_ message: String) {
    failures = history.record(message)
    onChange?()
  }

  func stop() {
    let task = process
    process = nil; monitoring = false
    output?.fileHandleForReading.readabilityHandler = nil
    errorOutput?.fileHandleForReading.readabilityHandler = nil
    if task?.isRunning == true { task?.terminate() }
    output = nil; errorOutput = nil; input.removeAll()
  }

  func close() { stop() }
}
