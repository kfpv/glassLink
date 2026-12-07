import CryptoKit
import Foundation
import Security

/// Whether the Bluetooth speaker launch daemon is installed, and whether it runs
/// the helper bundled with this app build.
enum BluetoothHelperInstall { case notInstalled, outdated, current }

/// The receiver's Bluetooth speaker. A root launch daemon (installed once with
/// one administrator prompt by install-daemon.sh) starts the radio helper while
/// this app runs and the user-owned request file says enabled. Enabling and
/// disabling only write that file and never elevate.
final class BluetoothService {
  static let shared = BluetoothService()

  private static let label = "dev.kfpv.glasslink.bluetooth"
  private static let installBase = URL(fileURLWithPath: "/Library/PrivilegedHelperTools/\(label)")
  private static let daemonPlist = URL(fileURLWithPath: "/Library/LaunchDaemons/\(label).plist")
  private static let helperPaths = [
    "native-a2dp-disable-probe",
    "glassLink Bluetooth Prototype.app/Contents/MacOS/sink-probe",
  ]
  private static let volumeSyncDefaultsKey = "bluetoothAbsoluteVolume"

  private let requestURL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/glassLink/bluetooth-request.json")
  private let statusURL = URL(fileURLWithPath: "/var/run/glasslink-bluetooth-\(getuid()).json")
  private let bundledBluetooth = Bundle.main.resourceURL?.appendingPathComponent("Bluetooth")
  private var installerURL: URL? { bundledBluetooth?.appendingPathComponent("install-daemon.sh") }

  private lazy var bundledInstallerHash: String? = {
    guard let installerURL, let data = try? Data(contentsOf: installerURL) else { return nil }
    return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }()
  private var checkedInstall: (manifest: String, state: BluetoothHelperInstall)?

  // The CodeDirectory covers the executable and sealed resources. Re-signing
  // can change the CMS signature bytes while leaving the CodeDirectory intact.
  private static func codeDirectoryHash(at url: URL) -> Data? {
    var code: SecStaticCode?
    guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else { return nil }
    var info: CFDictionary?
    guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess
    else { return nil }
    return (info as? [String: Any])?[kSecCodeInfoUnique as String] as? Data
  }

  private init() {
    // A daemon watches the request file; rewriting it on launch starts the
    // helper for this app session right away instead of at the next interval.
    if installState != .notInstalled, isEnabled { setEnabled(true) }
  }

  var installState: BluetoothHelperInstall {
    guard FileManager.default.fileExists(atPath: Self.daemonPlist.path),
      let text = try? String(contentsOf: Self.installBase.appendingPathComponent("VERSION"), encoding: .utf8)
    else {
      checkedInstall = nil
      return .notInstalled
    }
    if let checkedInstall, checkedInstall.manifest == text { return checkedInstall.state }
    guard let bundledBluetooth, let bundledInstallerHash else { return .current }
    let installedBluetooth = Self.installBase.appendingPathComponent("glassLink.app/Contents/Resources/Bluetooth")
    let installerMatches = text.split(whereSeparator: \.isNewline).contains("installer_sha256=\(bundledInstallerHash)")
    let match = installerMatches && Self.helperPaths.allSatisfy { path in
      guard let bundled = Self.codeDirectoryHash(at: bundledBluetooth.appendingPathComponent(path)) else { return false }
      return bundled == Self.codeDirectoryHash(at: installedBluetooth.appendingPathComponent(path))
    }
    let state: BluetoothHelperInstall = match ? .current : .outdated
    checkedInstall = (text, state)
    return state
  }

  /// Installs or upgrades the daemon with one administrator prompt, then enables
  /// the speaker. The completion runs on the main queue.
  func install(syncVolume: Bool, completion: @escaping (Result<Void, Error>) -> Void) {
    guard let installer = installerURL, FileManager.default.isReadableFile(atPath: installer.path) else {
      DispatchQueue.main.async { completion(.failure(Self.error(1, "The Bluetooth helper is not included in this build."))) }
      return
    }
    UserDefaults.standard.set(syncVolume, forKey: Self.volumeSyncDefaultsKey)
    let previous = readRequest()
    // Written before installing so the daemon's first run already sees it.
    writeRequest(enabled: true, syncVolume: syncVolume)
    let command = ["/bin/bash", installer.path, Bundle.main.bundlePath, String(getuid())].map(Self.shellQuoted).joined(separator: " ")
    runPrivileged(command) { [weak self] result in
      guard let self else { return }
      switch result {
      case .success:
        self.checkedInstall = nil
        self.setEnabled(true)
      case .failure:
        self.writeRequest(enabled: previous["enabled"] as? Bool ?? false, syncVolume: syncVolume)
      }
      completion(result)
    }
  }

  /// Removes the daemon with one administrator prompt. Its helper restores the
  /// Bluetooth preferences before it exits. The completion runs on the main queue.
  func uninstall(completion: @escaping (Result<Void, Error>) -> Void) {
    let script = Self.installBase.appendingPathComponent("glassLink.app/Contents/Resources/Bluetooth/install-daemon.sh")
    let installer = FileManager.default.fileExists(atPath: script.path) ? script : installerURL
    guard let installer else {
      DispatchQueue.main.async { completion(.failure(Self.error(1, "The Bluetooth helper is not included in this build."))) }
      return
    }
    setEnabled(false)
    runPrivileged(["/bin/bash", installer.path, "--uninstall"].map(Self.shellQuoted).joined(separator: " "), completion: completion)
  }

  /// Writes the request file only; the resident helper or daemon acts on it.
  func setEnabled(_ on: Bool) {
    let syncVolume = readRequest()["avrcp"] as? Bool ?? UserDefaults.standard.bool(forKey: Self.volumeSyncDefaultsKey)
    writeRequest(enabled: on, syncVolume: syncVolume)
  }

  var isEnabled: Bool { readRequest()["enabled"] as? Bool == true }

  /// The volume-sync (AVRCP absolute volume) choice. The helper rereads it each
  /// time it prepares Bluetooth, so a change applies on the next enable.
  var syncVolume: Bool {
    get { readRequest()["avrcp"] as? Bool ?? UserDefaults.standard.bool(forKey: Self.volumeSyncDefaultsKey) }
    set {
      UserDefaults.standard.set(newValue, forKey: Self.volumeSyncDefaultsKey)
      writeRequest(enabled: isEnabled, syncVolume: newValue)
    }
  }

  /// The root helper's state file: pid, app_pid, phase, absolute_volume.
  var status: [String: Any]? {
    guard let data = try? Data(contentsOf: statusURL) else { return nil }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
  }

  private func readRequest() -> [String: Any] {
    guard let data = try? Data(contentsOf: requestURL),
      let row = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [:] }
    return row
  }

  private func writeRequest(enabled: Bool, syncVolume: Bool) {
    do {
      try FileManager.default.createDirectory(at: requestURL.deletingLastPathComponent(), withIntermediateDirectories: true)
      let data = try JSONSerialization.data(withJSONObject: ["enabled": enabled, "avrcp": syncVolume])
      try data.write(to: requestURL, options: .atomic)
    } catch {
      NSLog("glassLink: could not write Bluetooth request: \(error.localizedDescription)")
    }
  }

  /// Runs a shell command as root through osascript's administrator prompt, off
  /// the main thread, and reports on the main queue.
  private func runPrivileged(_ command: String, completion: @escaping (Result<Void, Error>) -> Void) {
    DispatchQueue.global(qos: .userInitiated).async {
      let process = Process()
      process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
      process.arguments = [
        "-e", "on run argv", "-e", "do shell script (item 1 of argv) with administrator privileges", "-e", "end run",
        command,
      ]
      let errors = Pipe()
      process.standardOutput = FileHandle.nullDevice
      process.standardError = errors
      var result: Result<Void, Error> = .success(())
      do {
        try process.run()
        let output = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
          let message = String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
          result = .failure(message.contains("(-128)")
            ? CocoaError(.userCancelled)
            : Self.error(2, message.isEmpty ? "Bluetooth authorization failed." : message))
        }
      } catch {
        result = .failure(error)
      }
      DispatchQueue.main.async { completion(result) }
    }
  }

  private static func shellQuoted(_ value: String) -> String {
    "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
  }

  private static func error(_ code: Int, _ message: String) -> NSError {
    NSError(domain: "glassLink", code: code, userInfo: [NSLocalizedDescriptionKey: message])
  }
}
