import SwiftUI

// The UI contract. Views read `LinkUIState` and send `LinkIntent`; `LinkApp`
// projects its fields into the state and handles every intent.

enum LinkRole: String { case sender, receiver }

enum PermissionKind: String, CaseIterable, Identifiable {
  case screenRecording, accessibility, microphone, camera
  var id: String { rawValue }
  var title: String {
    switch self {
    case .screenRecording: "Screen Recording"
    case .accessibility: "Accessibility"
    case .microphone: "Microphone"
    case .camera: "Camera"
    }
  }
  var symbol: String {
    switch self {
    case .screenRecording: "rectangle.dashed.badge.record"
    case .accessibility: "accessibility"
    case .microphone: "mic.fill"
    case .camera: "video.fill"
    }
  }
}

enum PermissionStatus: Equatable { case notDetermined, waitingForUser, granted, denied }

enum ComponentKind: String, CaseIterable, Identifiable {
  case audioDriver, cameraProvider, bluetoothHelper
  var id: String { rawValue }
  var title: String {
    switch self {
    case .audioDriver: "glassLink Audio"
    case .cameraProvider: "Virtual camera"
    case .bluetoothHelper: "Bluetooth helper"
    }
  }
  var symbol: String {
    switch self {
    case .audioDriver: "hifispeaker.2.fill"
    case .cameraProvider: "web.camera.fill"
    case .bluetoothHelper: "wave.3.right"
    }
  }
  /// What the person agrees to, shown before anything runs.
  var consent: String {
    switch self {
    case .audioDriver: "Admin password once"
    case .cameraProvider: "Start OBS Virtual Camera once"
    case .bluetoothHelper: "Admin password once · Bluetooth restarts once"
    }
  }
}

enum ComponentStatus: Equatable {
  case notInstalled, installed
  case working(String)
  case attention(String)
  case unsupported(String)
  var isInstalled: Bool { self == .installed }
  var isBusy: Bool { if case .working = self { true } else { false } }
}

enum LinkPhase: Equatable {
  case sleeping, noCable, linkUnstable, searching, connecting, connected, peerLocked, changingQuality
  case reconnecting(seconds: Int)
  case blocked(String)
  var isLive: Bool { self == .connected || self == .changingQuality || self == .peerLocked }
}

struct LinkUIState: Equatable {
  struct Sender: Equatable {
    var videoProfileID = "raw-8"
    var hardwareCodecs: Set<String> = []   // empty unless the receiver decodes ProRes
    var reduceTearing = true
    var syncNightShift = false
    var syncTrueTone = false
    var brightness = 0.5
    var brightnessAvailable = false
    var autoBrightnessAvailable = false
    var autoBrightness = false
    var brightnessKeys = false
    var shareSpeakers = false
    var shareMicrophone = false
    var shareCamera = false
    var microphoneInUse = false
    var cameraInUse = false
  }
  struct Receiver: Equatable {
    var monitorOnly = true
    var panelSleepConfigured = false
  }
  enum BluetoothPhase: Equatable {
    case off, ready, waiting, failed
    var isOn: Bool { self == .ready || self == .waiting }
  }
  struct Bluetooth: Equatable {
    var supported = false
    var phase = BluetoothPhase.off
    var discoverableSeconds: Int?
    var volumeSync = false
  }

  var role = LinkRole.sender
  var detectedRole = LinkRole.sender
  var localAddress: String?
  var peerName: String?
  var peerAddress: String?
  var phase = LinkPhase.noCable
  var networkBlocked = false
  var permissions: [PermissionKind: PermissionStatus] = [:]
  var remoteCameraDenied = false
  var components: [ComponentKind: ComponentStatus] = [:]
  var sender = Sender()
  var receiver = Receiver()
  var bluetooth = Bluetooth()
  var launchAtLogin = false
  var showMenuBar = true
  var manualPeer = ""
  var metrics: [String: Double] = [:]
  var latencyHistory: [Double] = []
  var setupCompleted = false
  var sessionStarted: Date?

  func permission(_ kind: PermissionKind) -> PermissionStatus { permissions[kind] ?? .notDetermined }
  func component(_ kind: ComponentKind) -> ComponentStatus { components[kind] ?? .notInstalled }
  var requiredPermissions: [PermissionKind] { role == .sender ? [.screenRecording] : [] }
  var requiredReady: Bool { requiredPermissions.allSatisfy { permission($0) == .granted } }
  var videoProfileLabel: String {
    VideoProfile.all.first { $0.id == sender.videoProfileID }?.label ?? sender.videoProfileID
  }
  var videoProfiles: [VideoProfile] {
    VideoProfile.all.filter { $0.codec == .raw || sender.hardwareCodecs.contains($0.codec.rawValue) || $0.id == sender.videoProfileID }
  }
  var permissionsShown: [PermissionKind] {
    role == .sender ? [.screenRecording, .accessibility] : [.microphone, .camera]
  }
  var componentsShown: [ComponentKind] {
    role == .sender ? [.audioDriver, .cameraProvider] : bluetooth.supported ? [.bluetoothHelper] : []
  }
}

enum LinkIntent: Equatable {
  case setRole(LinkRole), completeSetup, restartSetup
  case requestPermission(PermissionKind)
  case install(ComponentKind), uninstall(ComponentKind)
  case setVideoProfile(String), setReduceTearing(Bool)
  case setSyncNightShift(Bool), setSyncTrueTone(Bool)
  case setBrightness(Double), setAutoBrightness(Bool), setBrightnessKeys(Bool)
  case setShareSpeakers(Bool), setShareMicrophone(Bool), setShareCamera(Bool)
  case setMonitorOnly(Bool), openLockScreenSettings, blackScreenNow
  case setBluetoothSpeaker(Bool), setBluetoothDiscoverable(Bool), setBluetoothVolumeSync(Bool)
  case setLaunchAtLogin(Bool), setManualPeer(String)
  case setShowMenuBar(Bool)
  case reconnect, openNetworkSettings, showLogs, openSettings, quit
}

final class LinkUIStore: ObservableObject {
  @Published var state = LinkUIState()
  var handler: ((LinkIntent) -> Void)?
  func send(_ intent: LinkIntent) { handler?(intent) }
  /// Reads from state, writes by intent: the app stays the single source of truth.
  func binding<Value>(_ path: KeyPath<LinkUIState, Value>, _ intent: @escaping (Value) -> LinkIntent) -> Binding<Value> {
    Binding(get: { self.state[keyPath: path] }, set: { self.send(intent($0)) })
  }
}

// MARK: Status copy

enum StatusTone { case neutral, progress, good, warning, critical
  var color: Color {
    switch self {
    case .neutral, .progress: .secondary
    case .good: .green
    case .warning: .orange
    case .critical: .red
    }
  }
}

struct StatusLine {
  var headline: String
  var detail = ""
  var tone = StatusTone.neutral
  var action: (title: String, intent: LinkIntent)?
}

extension LinkUIState {
  var status: StatusLine {
    if role == .sender && permission(.screenRecording) != .granted {
      return .init(headline: "Allow Screen Recording", tone: .warning, action: ("Allow", .requestPermission(.screenRecording)))
    }
    if networkBlocked {
      return .init(headline: "Local Network is off", tone: .warning, action: ("Open Settings", .openNetworkSettings))
    }
    let mac = role == .sender ? "the iMac" : "this iMac"
    switch phase {
    case .sleeping: return .init(headline: "Paused")
    case .noCable: return .init(headline: "Connect the cable")
    case .linkUnstable: return .init(headline: "Cable unstable", detail: "Reseat it", tone: .critical)
    case .searching: return .init(headline: role == .sender ? "Looking for iMac…" : "Waiting for MacBook", tone: .progress)
    case .connecting: return .init(headline: "Connecting…", tone: .progress)
    case .connected: return .init(headline: "Connected", detail: role == .sender ? videoProfileLabel : "", tone: .good)
    case .peerLocked: return .init(headline: "Unlock \(mac)", tone: .warning)
    case .changingQuality: return .init(headline: "Switching…", tone: .progress)
    case .reconnecting(let s): return .init(headline: "Reconnecting in \(s)s", tone: .warning, action: ("Retry", .reconnect))
    case .blocked(let message): return .init(headline: message, tone: .warning)
    }
  }

  var sessionDuration: String? {
    guard let sessionStarted, phase.isLive else { return nil }
    let s = Int(Date().timeIntervalSince(sessionStarted))
    return s < 3600 ? String(format: "%d:%02d", s / 60, s % 60) : String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
  }
  var discoverableText: String? {
    bluetooth.discoverableSeconds.map { String(format: "%d:%02d", $0 / 60, $0 % 60) }
  }
  var cable: CableState {
    switch phase {
    case .noCable, .sleeping: .absent
    case .linkUnstable: .faulty
    case .connected, .changingQuality: .streaming
    default: .idle
    }
  }
}
