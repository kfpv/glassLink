import AppKit
import Combine
import Darwin
import Foundation
import AVFoundation
import SwiftUI
import ServiceManagement

private let serviceType = "_glasslink-wired._tcp."
private var retainedApp: LinkApp?

private func hardwareModel() -> String {
  var size = 0
  sysctlbyname("hw.model", nil, &size, nil, 0)
  var bytes = [CChar](repeating: 0, count: max(1, size))
  sysctlbyname("hw.model", &bytes, &size, nil, 0)
  return String(cString: bytes)
}

private func bridgeAddress() -> String? {
  IMLBridgeIPv6Address()
}

private func isIPv4(_ value: String) -> Bool {
  var address = in_addr()
  return inet_pton(AF_INET, value, &address) == 1
}
private func isIPAddress(_ value: String) -> Bool {
  if isIPv4(value) { return true }
  let parts = value.split(separator: "%", omittingEmptySubsequences: false)
  guard parts.count == 2, parts[1] == "bridge0" else { return false }
  var address = in6_addr()
  return String(parts[0]).withCString { inet_pton(AF_INET6, $0, &address) == 1 }
    && value.lowercased().hasPrefix("fe80:")
}

private func sameDirectSubnet(_ peer: String, _ local: String) -> Bool {
  if peer.contains(":") || local.contains(":") {
    return peer.hasPrefix("fe80:") && local.hasPrefix("fe80:") && peer != local
  }
  if peer.hasPrefix("169.254.") && local.hasPrefix("169.254.") { return peer != local }
  return peer.split(separator: ".").prefix(3) == local.split(separator: ".").prefix(3) && peer != local
}

final class LinkApp: NSObject, NSApplicationDelegate, NSWindowDelegate, NSPopoverDelegate,
  NetServiceDelegate, NetServiceBrowserDelegate {
  private var role: String
  private var manualPeer: String
  private let stateFile: String
  private let profiling: Bool
  private let receiverDrawables: Int
  private let streamInflight: Int
  private let experimentalCaptureBackend: String
  private let openPermissionHelper: Bool
  private let headless: Bool
  private let port: Int
  private let testSessions: Int
  private let reportPath: String
  private let model = hardwareModel()
  private var window: NSWindow?
  private var settingsController: SettingsTabViewController?
  private var windowContentSink: AnyCancellable?
  private let ui = LinkUIStore()
  private var statusItem: NSStatusItem?
  private let panel = NSPopover()
  private var panelClickMonitor: Any?
  private var panelOutsideClickMonitor: Any?
  private var panelResizeObserver: NSObjectProtocol?
  private var showMenuBar = !UserDefaults.standard.bool(forKey: "hideMenuBar")
  private var setupCompleted = false
  private var launchAtLogin = SMAppService.mainApp.status == .enabled
  private var audioInstallRequested = false
  private var cameraProviderInstalled = false
  private var cameraCheckedAt = Date.distantPast
  private var latencyHistory: [Double] = []
  private var latencySampledAt = Date.distantPast
  private var sessionStarted: Date?
  private var linkWarned = false
  private lazy var bluetoothSupported = model == "iMac18,3"
  private var bluetoothBusy: String?
  private var bluetoothError: String?
  private let bluetoothDiscovery = IMLBluetoothDiscovery()
  private var receiverStandbyArmed = false
  private let brightnessKeys = BrightnessKeys()
  private var routeBrightnessKeys = UserDefaults.standard.bool(forKey: "routeBrightnessKeys")
  private var tenBitQuality = UserDefaults.standard.bool(forKey: "tenBitQuality")
  private var videoCodec = VideoProfile.Codec(rawValue: UserDefaults.standard.string(forKey: "videoCodec") ?? "raw") ?? .raw
  private var peerProRes: Set<String> = []
  private let hardwareVideoCodecs = Set(IMLProResEncoder.hardwareCodecs())
  private var changingVideoProfile = false
  private var profileTransitionDeadline = Date.distantPast
  private var profileTransitionBridge = ""
  private weak var profileTransitionPreviousEngine: IMLEngine?
  private var profileTransitionGeneration: UInt64 = 0
  private var receiverProfileColors: [String:Data]?
  private var profileTransitionClient: ControlClient?
  private var peerProfileTransition: Set<String> = []
  private var peerFeedback: Set<String> = []
  private var peerLivePresentation: Set<String> = []
  private var presentationClient: ControlClient?
  private var peerNativeColor: Set<String> = []
  private var syncNightShift = UserDefaults.standard.object(forKey: "syncNightShift") as? Bool
    ?? UserDefaults.standard.bool(forKey: "matchNativeWarmth")
  private var syncTrueTone = UserDefaults.standard.object(forKey: "syncTrueTone") as? Bool
    ?? UserDefaults.standard.bool(forKey: "matchNativeWarmth")
  private let nativeColorQueue = DispatchQueue(label: "dev.kfpv.glasslink.native-color", qos: .utility)
  private var nativeColorQueryPending = false
  private var nativeColorCheckedAt = Date.distantPast
  private var nativeColorReport: [String: Any] = [:]
  private var nativeColorClient: ControlClient?
  private var lastNativeMatrix: [Double]?
  private var nativeStartupPeer: String?
  private var nativeStartupPreparedPeer: String?
  private var nativeStartupClient: ControlClient?
  private var nativeColorError = ""
  private var sessionFeedback = false
  private var activeVideoConfig: IMLConfig?
  private var shareSpeakers = UserDefaults.standard.bool(forKey: "shareSpeakers")
  private var shareMicrophone = UserDefaults.standard.bool(forKey: "shareMicrophone")
  private var shareCamera = UserDefaults.standard.bool(forKey: "shareCamera")
  private let systemAudio = SystemAudio()
  private let microphoneCapture = SessionMicrophoneCapture()
  private let microphoneSender = AudioSender()
  private let microphoneReceiver = AudioReceiver()
  private let cameraSender = CameraSender()
  private let cameraReceiver = CameraReceiver()
  private let systemCamera = SystemCamera()
  private var peripheralClient: ControlClient?
  private var receiverSettingsMode = false {
    didSet {
      guard receiverSettingsMode != oldValue else { return }
      engine?.setCursorHidden(!receiverSettingsMode)
      // Out of the stream, glassLink's own window (setup or settings) floats above it.
      if role == "receiver" { window?.level = receiverSettingsMode && NSApp.isActive ? .floating : .normal }
    }
  }
  private var receiverEscapeMonitor: Any?
  private var cameraDemandActive = false
  private var microphoneDemandActive = true
  private var levelClients: [Bool: ControlClient] = [:]
  private var peripheralRetryAt = Date.distantPast
  private var peripheralReport: [String: Any] = [:]
  private var peerSessionLocked = false
  private var permissionRequests: Set<String> = []
  private var smoothPresentation = UserDefaults.standard.object(forKey: "smoothPresentation") == nil
    || UserDefaults.standard.bool(forKey: "smoothPresentation")
  private var brightness = 0.5
  private var autoBrightness: Bool?   // nil: the iMac has no ambient sensor
  private var pendingAutoBrightness: Bool?
  private var volumeClient: ControlClient?
  private var nextVolumeQuery = Date.distantPast
  private var inputVolumeClient: ControlClient?
  private var nextInputVolumeQuery = Date.distantPast
  private let controlServer = ControlServer()
  private let audioSender = AudioSender()
  private let audioReceiver = AudioReceiver()
  private var peerAudioPorts: [String: UInt16] = [:]
  private var controlClient: ControlClient?
  private var peerControlPorts: [String: UInt16] = [:]
  private var pendingBrightness: Double?
  private var brightnessWork: DispatchWorkItem?
  private var nextBrightnessWrite = DispatchTime.now()
  private var controlError = ""
  private var brightnessLoaded = false
  private var brightnessRetryAt = Date.distantPast
  private let linkHealth = LinkHealth()
  private let receiverStandby = ReceiverStandby()
  private var monitorOnly = UserDefaults.standard.object(forKey: "monitorOnly") == nil
    || UserDefaults.standard.bool(forKey: "monitorOnly")
  private var displayReady = false
  private var engine: IMLEngine?
  private var desktop: NSObject?
  private var browser: NetServiceBrowser?
  private var publication: NetService?
  private var services: [String: NetService] = [:]
  private var peers: [String: (address: String, name: String)] = [:]
  private var timer: Timer?
  private var signals: [DispatchSourceSignal] = []
  private var wanted = true
  private var systemSleeping = false
  private var screensSleeping = false
  private var suspended: Bool { systemSleeping || screensSleeping }
  private var quitting = false
  private var connected = false
  private var permissionGranted = false
  private var requestedPermission = false
  private var requestedNativePermission = false
  private var listening = false
  private var boundAddress: String?
  private var peerAddress = ""
  private var peerName = ""
  private var status = ""
  private var discoveryError = ""
  private var retryAt = Date.distantPast
  private var failures = 0
  private var sessions = 0
  private var lastBridgeAddress: String?

  init(arguments: [String]) {
    func value(_ name: String) -> String? {
      guard let i = arguments.firstIndex(of: name), i + 1 < arguments.count else { return nil }
      return arguments[i + 1]
    }
    role = value("--role") ?? UserDefaults.standard.string(forKey: "role")
      ?? (hardwareModel().hasPrefix("iMac") ? "receiver" : "host")
    manualPeer = value("--peer") ?? UserDefaults.standard.string(forKey: "peer") ?? ""
    stateFile = value("--state-file") ?? ""
    profiling = arguments.contains("--profile")
    // Two drawables can block for hundreds of milliseconds on the Intel iMac
    // with synchronized presentation. Keep a third available for the renderer.
    receiverDrawables = Int(value("--drawables") ?? "3") ?? 0
    streamInflight = Int(value("--inflight") ?? "2") ?? 0
    experimentalCaptureBackend = value("--capture-backend") ?? "screenkit"
    openPermissionHelper = arguments.contains("--permission-helper")
    headless = arguments.contains("--headless")
    port = Int(value("--port") ?? "54330") ?? 0
    testSessions = Int(value("--test-sessions") ?? "0") ?? -1
    reportPath = value("--report") ?? ""
    super.init()
    guard ["host", "receiver"].contains(role), manualPeer.isEmpty || isIPAddress(manualPeer),
      (1...65530).contains(port), testSessions >= 0, (2...3).contains(receiverDrawables), (1...2).contains(streamInflight),
      ["screenkit", "displaystream"].contains(experimentalCaptureBackend),
      !headless || (role == "receiver" && arguments.contains("--transport-only")) else {
      fputs("GUI requires --role host|receiver and an optional IP --peer\n", stderr)
      exit(2)
    }
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    let defaults = UserDefaults.standard
    if defaults.object(forKey: "setupCompleted") == nil {
      // Installs from before the setup assistant already chose their settings.
      defaults.set(defaults.object(forKey: "role") != nil || defaults.object(forKey: "smoothPresentation") != nil, forKey: "setupCompleted")
    }
    setupCompleted = defaults.bool(forKey: "setupCompleted")
    if role == "receiver" { restoreDesktopVolume(); IMLReceiverRecoverIdleVolume() }
    systemAudio.enableProfiling(profiling)
    if !headless { buildUI() }
    NotificationCenter.default.addObserver(self, selector: #selector(receiverWindowBecameKey),
      name: NSWindow.didBecomeKeyNotification, object: nil)
    if role == "receiver", !headless {
      receiverEscapeMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown]) { [weak self] event in
        guard let self else { return event }
        let blackClick = event.type == .leftMouseDown && self.receiverStandby.isBlackKeyWindow
        let escape = event.type == .keyDown && event.keyCode == 53 &&
          (self.engine?.displayWindow.isKeyWindow == true || self.receiverStandby.isBlackKeyWindow)
        // Esc in Settings (after setup) goes back to the stream; during setup it stays "Back".
        if event.type == .keyDown, event.keyCode == 53, self.window?.isKeyWindow == true, self.setupCompleted,
           self.connected, self.displayReady, self.engine != nil {
          self.returnToStream(); return nil
        }
        guard blackClick || escape else { return event }
        self.showWindow(); return nil
      }
    }
    let center = NSWorkspace.shared.notificationCenter
    center.addObserver(self, selector: #selector(willSleep), name: NSWorkspace.willSleepNotification, object: nil)
    center.addObserver(self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil)
    center.addObserver(self, selector: #selector(screensDidSleep), name: NSWorkspace.screensDidSleepNotification, object: nil)
    center.addObserver(self, selector: #selector(screensDidWake), name: NSWorkspace.screensDidWakeNotification, object: nil)
    if !headless {
      center.addObserver(self, selector: #selector(workspaceAppDidActivate(_:)),
        name: NSWorkspace.didActivateApplicationNotification, object: nil)
    }
    linkHealth.onChange = { [weak self] in
      guard let self else { return }
      let warn = self.linkHealth.failures >= 3
      if warn && !self.linkWarned && !self.headless { self.showPanel() }
      self.linkWarned = warn; self.refreshUI(); self.saveState()
      let symbol = warn ? "display.trianglebadge.exclamationmark" : "display"
      self.statusItem?.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: warn ? "Thunderbolt link unstable" : "glassLink")
        ?? NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: "Thunderbolt link unstable")
    }
    controlServer.onError = { [weak self] error in
      self?.controlError = error
      self?.saveState()
    }
    controlServer.onProfileTransitionRequest = { [weak self] row in
      guard let self, self.role == "receiver", self.connected, self.displayReady,
        self.wanted, !self.suspended, let local = bridgeAddress(),
        let peer = row["peer"] as? String, isIPAddress(peer), sameDirectSubnet(peer,local),
        let bits = row["bits"] as? NSNumber, CFGetTypeID(bits) != CFBooleanGetTypeID(),
        [8.0,10.0].contains(bits.doubleValue) else { return ["error":"No connected viewer available"] }
      self.beginProfileTransition(); self.saveState()
      return ["prepared":true,"bits":bits.intValue]
    }
    controlServer.onPresentationRequest = { [weak self] enabled in
      guard let self, self.role == "receiver", self.wanted, !self.suspended,
        let instance = self.engine, instance.setSynchronizedPresentation(enabled) else {
        return ["error": "No connected viewer available"]
      }
      self.saveState()
      return ["synchronized": instance.synchronizedPresentation(), "session": self.sessions]
    }
    controlServer.onSnapshotRequest = { [weak self] in
      guard let self, self.role == "receiver", self.connected, let instance=self.engine else { return ["error":"No connected viewer available"] }
      let directory=FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/glassLink")
      do { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
      catch { return ["error":"Cannot create diagnostic directory"] }
      let path=directory.appendingPathComponent("viewer-snapshot.png").path
      guard instance.captureViewerScreenshot(path) else { return ["error":"Visible viewer capture failed"] }
      return ["path":path,"scope":"visible receiver window","session":self.sessions]
    }
    controlServer.onNativeColorRequest = { [weak self] matrix in
      guard let self, self.role == "receiver", self.connected,
        let instance = self.engine, instance.setNativeColorMatrix(matrix) else { return ["error":"No connected viewer available"] }
      self.saveState(); return ["active":instance.nativeColorActive(),"session":self.sessions]
    }
    controlServer.onPeripheralRequest = { [weak self] row, reply in self?.handlePeripherals(row, reply: reply) }
    systemAudio.onClientActivity = { [weak self] active, supported in
      guard let self, self.role == "host" else { return }
      let wanted = supported ? active : true
      guard self.microphoneDemandActive != wanted else { return }
      self.microphoneDemandActive = wanted; self.peripheralRetryAt = .distantPast
      self.tick()
    }
    audioReceiver.claimOutput = { IMLReceiverEnterVolumeMode("glasslink")?["error"] == nil }
    audioReceiver.releaseOutput = { _ = IMLReceiverLeaveDisplayAudio() }
    systemAudio.onSpeakers = { [weak self] samples in self?.audioSender.push(samples) }
    microphoneCapture.onSamples = { [weak self] samples in self?.microphoneSender.push(samples) }
    microphoneReceiver.onSamples = { [weak self] samples in self?.systemAudio.microphone(samples) }
    cameraReceiver.onFrame = { [weak self] pixels in self?.systemCamera.push(pixels) }
    systemCamera.onDemand = { [weak self] active in
      guard let self, self.role == "host", self.cameraDemandActive != active else { return }
      self.cameraDemandActive = active; self.peripheralRetryAt = .distantPast; self.tick()
    }
    brightnessKeys.onStep = { [weak self] delta in
      guard let self, self.brightnessLoaded else { return }
      self.changeBrightness(min(1, max(0, self.brightness + delta)))
      BrightnessHUD.show(self.brightness)
    }
    systemAudio.onLevels = { [weak self] input, volume, muted in
      guard let self, self.connected, self.role == "host", let port = self.peerControlPorts[self.peerAddress] else { return }
      guard input || (self.shareSpeakers && SystemAudio.speakersSelected()) else { return }
      self.levelClients[input] = ControlClient(host: self.peerAddress, port: port,
        request: ["v": 1, "op": "volume", "input": input, "value": volume, "muted": muted]) { [weak self] report in
          self?.levelClients.removeValue(forKey: input)
          self?.applyAudioReadback(report, input: input)
        }
    }
    for sig in [SIGINT, SIGTERM] {
      signal(sig, SIG_IGN)
      let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
      source.setEventHandler { [weak self] in self?.quit() }
      source.resume()
      signals.append(source)
    }
    timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.tick(); self?.saveState() }
    configureDiscovery()
    if role == "host" { requestCapturePermission() }
    tick()
    if !headless && (!setupCompleted || role == "receiver") { showWindow() }
    if openPermissionHelper && role == "host" && !permissionGranted { handle(.requestPermission(.screenRecording)) }
  }

  private func buildUI() {
    ui.handler = { [weak self] in self?.handle($0) }
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 520),
      styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
    window.title = "glassLink"
    window.isReleasedWhenClosed = false
    window.delegate = self
    self.window = window
    // Setup assistant until it is finished, then native toolbar Settings.
    let content = { (s: LinkUIState) in WindowContent(setup: !s.setupCompleted, tabs: SettingsTab.tabs(for: s)) }
    applyWindowContent(content(ui.state))
    windowContentSink = ui.$state
      .map(content)
      .removeDuplicates()
      .dropFirst()
      .receive(on: DispatchQueue.main)
      .sink { [weak self] in self?.applyWindowContent($0) }
    window.center()
    // Clicks on the status item go through togglePanel. AppKit's transient
    // behavior can close the popover on mouse-down before that action runs.
    panel.behavior = .applicationDefined
    panel.delegate = self
    panel.contentViewController = NSHostingController(rootView: AnyView(AssistantMenuView().environmentObject(ui)))
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    item.button?.image = NSImage(systemSymbolName: "display", accessibilityDescription: "glassLink")
    item.button?.target = self; item.button?.action = #selector(togglePanel)
    item.isVisible = showMenuBar
    statusItem = item
  }
  private struct WindowContent: Equatable { var setup: Bool; var tabs: [SettingsTab] }
  private func applyWindowContent(_ content: WindowContent) {
    guard let window else { return }
    let top = window.frame.maxY
    if content.setup {
      guard !(window.contentViewController is NSHostingController<AnyView>) else { return }
      window.toolbar = nil
      window.styleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
      window.titleVisibility = .hidden
      window.titlebarAppearsTransparent = true
      window.title = "glassLink"
      window.contentViewController = NSHostingController(rootView:
        AnyView(AssistantSetupView { [weak window] in window?.close() }.environmentObject(ui)))
      window.setContentSize(NSSize(width: 620, height: 520))
    } else {
      let settings = settingsController ?? SettingsTabViewController(store: ui)
      settingsController = settings
      settings.update(tabs: content.tabs)
      guard window.contentViewController !== settings else { return }
      window.styleMask = [.titled, .closable, .miniaturizable]
      window.titleVisibility = .visible
      window.titlebarAppearsTransparent = false
      window.toolbarStyle = .preference
      window.contentViewController = settings
      window.setContentSize(SettingsTabViewController.contentSize)
      settings.updateTitle()
    }
    window.setFrameTopLeftPoint(NSPoint(x: window.frame.minX, y: top))
  }
  @objc private func togglePanel() { panel.isShown ? panel.performClose(nil) : showPanel() }
  private func showPanel() {
    guard let button = statusItem?.button,
      let hosting = panel.contentViewController as? NSHostingController<AnyView> else { return }
    let availableHeight = button.window?.screen?.visibleFrame.height ?? 800
    panel.contentSize = hosting.sizeThatFits(in: NSSize(width: 320, height: availableHeight))
    let bounds = button.bounds
    let anchor = NSRect(x: bounds.midX - 0.5, y: bounds.minY, width: 1, height: bounds.height)
    panel.show(relativeTo: anchor, of: button, preferredEdge: .minY)
    guard panel.isShown else { return }
    if let panelWindow = hosting.view.window {
      pinPanel(panelWindow, below: button)
      panelResizeObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification,
        object: panelWindow, queue: .main) { [weak self, weak panelWindow, weak button] _ in
          DispatchQueue.main.async {
            guard let self, self.panel.isShown, let panelWindow, let button else { return }
            self.pinPanel(panelWindow, below: button)
          }
        }
    }
    let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
    panelClickMonitor = NSEvent.addLocalMonitorForEvents(matching: clicks.union(.keyDown)) { [weak self] event in
      guard let self, self.panel.isShown else { return event }
      if event.type == .keyDown {
        guard event.keyCode == 53 else { return event }
        self.panel.performClose(nil)
        return nil
      }
      if event.window === button.window,
         button.bounds.contains(button.convert(event.locationInWindow, from: nil)) { return event }
      if let panelWindow = self.panel.contentViewController?.view.window {
        var target = event.window
        while let window = target {
          if window === panelWindow { return event }
          target = window.parent
        }
      }
      self.panel.performClose(nil)
      return event
    }
    panelOutsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: clicks) { [weak self] _ in
      if let window = button.window,
        window.convertToScreen(button.convert(button.bounds, to: nil)).contains(NSEvent.mouseLocation) { return }
      self?.panel.performClose(nil)
    }
  }

  private func pinPanel(_ panelWindow: NSWindow, below button: NSStatusBarButton) {
    guard let buttonWindow = button.window else { return }
    let buttonFrame = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
    let frame = panelWindow.frame
    // The host can discover a taller layout after opening. Keep its top at the
    // menu bar so a resize always extends down the screen.
    let y = buttonFrame.minY - frame.height
    if abs(frame.minY - y) > 0.5 { panelWindow.setFrameOrigin(NSPoint(x: frame.minX, y: y)) }
  }

  func popoverDidClose(_ notification: Notification) {
    if let panelClickMonitor { NSEvent.removeMonitor(panelClickMonitor) }
    if let panelOutsideClickMonitor { NSEvent.removeMonitor(panelOutsideClickMonitor) }
    if let panelResizeObserver { NotificationCenter.default.removeObserver(panelResizeObserver) }
    panelClickMonitor = nil
    panelOutsideClickMonitor = nil
    panelResizeObserver = nil
  }

  @objc private func workspaceAppDidActivate(_ notification: Notification) {
    guard let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
      application.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
    panel.performClose(nil)
  }

  private func showWindow() {
    guard let window else { return }
    panel.performClose(nil)
    if role == "receiver" {
      receiverSettingsMode = true
      receiverStandby.setSettingsVisible(true)
      updateReceiverStandby()
      engine?.displayWindow.level = .normal
      NSApp.setActivationPolicy(.regular)
    }
    window.level = role == "receiver" ? .floating : .normal
    window.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
  }

  private func returnToStream() {
    guard let engine else { return }
    receiverSettingsMode = false
    receiverStandby.setSettingsVisible(false)
    window?.level = .normal; window?.orderOut(nil)
    updateReceiverWindowLevel()
    engine.focusDisplay()
  }

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    showWindow()
    return false
  }
  func applicationWillTerminate(_ notification: Notification) {
    bluetoothDiscovery.stop()
    if role == "receiver" { restoreDesktopVolume() }
    receiverStandby.close()
  }
  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
  func applicationDidResignActive(_ notification: Notification) {
    panel.performClose(nil)
    // A monitor window must not obscure Settings or a system permission prompt.
    if role == "receiver" { engine?.displayWindow.level = .normal; window?.level = .normal }
  }
  func applicationDidBecomeActive(_ notification: Notification) {
    if role == "receiver" {
      updateReceiverWindowLevel()
      window?.level = receiverSettingsMode ? .floating : .normal
      receiverStandby.refreshSleepPolicy()
    }
  }
  private func updateReceiverWindowLevel() {
    guard role == "receiver", !headless, let display = engine?.displayWindow else { return }
    guard NSApp.isActive, !receiverSettingsMode else { display.level = .normal; return }
    // Ventura shows Continuity onboarding even when opening only the built-in
    // camera. Cover that advisory only while the monitor has focus. Escape,
    // Settings, or another application's activation returns to normal level.
    let wanted = ReceiverStandby.monitorWindowLevel()
    if display.level != wanted { display.level = wanted }
  }
  @objc private func receiverWindowBecameKey(_ notification: Notification) {
    guard role == "receiver", !headless, let focused = notification.object as? NSWindow,
      let display = engine?.displayWindow else { return }
    if focused === display, receiverSettingsMode || !setupCompleted, NSApp.currentEvent?.type != .leftMouseDown,
       let window, window.isVisible {
      // The stream took focus by itself (reconnect, first frame), not because it was
      // clicked: glassLink's window stays on top until the person goes back to the stream.
      display.level = .normal; window.level = .floating
      window.makeKeyAndOrderFront(nil)
      return
    }
    if focused === display {
      let returningFromSettings = receiverSettingsMode
      receiverSettingsMode = false
      receiverStandby.setSettingsVisible(false)
      window?.level = .normal
      updateReceiverWindowLevel()
      display.orderFront(nil)
      setStatus(status)
      if returningFromSettings, let engine { focusReceiver(engine) }
    } else if focused === window {
      receiverSettingsMode = true
      receiverStandby.setSettingsVisible(true)
      display.level = .normal
      window?.level = .floating
      NSApp.setActivationPolicy(.regular)
    }
  }
  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    if engine == nil { return .terminateNow }
    quit()
    return .terminateCancel
  }

  // MARK: UI intents

  private func handle(_ intent: LinkIntent) {
    let defaults = UserDefaults.standard
    switch intent {
    case .setRole(let next):
      let value = next == .sender ? "host" : "receiver"
      guard value != role else { break }
      role = value; defaults.set(role, forKey: "role")
      desktop = nil; failures = 0; retryAt = .distantPast
      configureDiscovery(); engine?.stop(); tick()
    case .completeSetup:
      setupCompleted = true; defaults.set(true, forKey: "setupCompleted"); window?.level = .normal
      if role == "receiver", connected, let engine {
        receiverSettingsMode = false; receiverStandby.setSettingsVisible(false)
        window?.orderOut(nil); focusReceiver(engine)
      }
    case .restartSetup:
      setupCompleted = false; defaults.set(false, forKey: "setupCompleted"); showWindow()
    case .requestPermission(let kind): requestPermission(kind)
    case .install(let component): install(component)
    case .uninstall(.bluetoothHelper):
      bluetoothBusy = "Removing…"; bluetoothError = nil; bluetoothDiscovery.stop()
      BluetoothService.shared.uninstall { [weak self] result in self?.bluetoothFinished(result) }
    case .uninstall: break
    case .setVideoProfile(let id): changeVideoProfile(id)
    case .setShowMenuBar(let on):
      showMenuBar = on
      defaults.set(!on, forKey: "hideMenuBar")
      if !on { panel.performClose(nil) }
      statusItem?.isVisible = on
      updateActivationPolicy()
    case .setReduceTearing(let on): changePresentation(on)
    case .setSyncNightShift(let on):
      syncNightShift = on; defaults.set(on, forKey: "syncNightShift")
      sendNativeWarmth(selectedNativeWarmth())
      nativeColorCheckedAt = .distantPast; updateNativeWarmth()
    case .setSyncTrueTone(let on):
      syncTrueTone = on; defaults.set(on, forKey: "syncTrueTone")
      sendNativeWarmth(selectedNativeWarmth())
      nativeColorCheckedAt = .distantPast; updateNativeWarmth()
    case .setBrightness(let value):
      changeBrightness(value)
      return
    case .setAutoBrightness(let on): pendingAutoBrightness = on; autoBrightness = on; requestBrightness()
    case .setBrightnessKeys(let on):
      routeBrightnessKeys = on; defaults.set(on, forKey: "routeBrightnessKeys")
      if on { brightnessKeys.start(requestPermission: true) } else { brightnessKeys.stop() }
    case .setShareSpeakers(let on):
      if on && SystemAudio.installedDevice() == 0 { install(.audioDriver); break }
      shareSpeakers = on; defaults.set(on, forKey: "shareSpeakers")
      peripheralRetryAt = .distantPast; tick()
    case .setShareMicrophone(let on):
      if on && SystemAudio.installedDevice() == 0 { install(.audioDriver); break }
      shareMicrophone = on; defaults.set(on, forKey: "shareMicrophone")
      peripheralRetryAt = .distantPast; tick()
    case .setShareCamera(let on):
      if on && SystemCamera.installedDevice() == 0 { install(.cameraProvider); break }
      shareCamera = on; defaults.set(on, forKey: "shareCamera")
      peripheralRetryAt = .distantPast; tick()
    case .setMonitorOnly(let on):
      monitorOnly = on; defaults.set(on, forKey: "monitorOnly")
      receiverStandby.refreshSleepPolicy(); updateReceiverStandby()
    case .openLockScreenSettings:
      openURL("x-apple.systempreferences:com.apple.Lock-Screen-Settings.extension")
    case .blackScreenNow:
      guard role == "receiver", monitorOnly, wanted, !displayReady else { break }
      receiverStandbyArmed = true; receiverSettingsMode = false
      window?.orderOut(nil); panel.performClose(nil)
      receiverStandby.setSettingsVisible(false); updateReceiverStandby()
    case .setBluetoothSpeaker(let on):
      guard role == "receiver", bluetoothSupported, bluetoothBusy == nil else { break }
      bluetoothError = nil
      if on && BluetoothService.shared.installState != .current { install(.bluetoothHelper); break }
      BluetoothService.shared.setEnabled(on)
      if !on { bluetoothDiscovery.stop() }
    case .setBluetoothDiscoverable(let on):
      if !on { bluetoothDiscovery.stop() } else if !bluetoothDiscovery.start() { bluetoothError = "Turn Bluetooth on" }
    case .setBluetoothVolumeSync(let on): BluetoothService.shared.syncVolume = on
    case .setLaunchAtLogin(let on):
      do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
      catch { NSLog("glassLink: launch at login: %@", error.localizedDescription) }
      if SMAppService.mainApp.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
      launchAtLogin = SMAppService.mainApp.status == .enabled
    case .setManualPeer(let text):
      let address = text.trimmingCharacters(in: .whitespaces)
      guard address.isEmpty || isIPAddress(address) else { NSSound.beep(); break }
      manualPeer = address; defaults.set(address, forKey: "peer")
      retryAt = .distantPast; failures = 0; engine?.stop(); tick()
    case .reconnect: retryAt = .distantPast; tick()
    case .openNetworkSettings:
      openURL("x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork"); configureDiscovery()
    case .showLogs:
      let logs = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/glassLink")
      try? FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
      NSWorkspace.shared.open(logs)
    case .openSettings: showWindow()
    case .quit: quit()
    }
    refreshUI()
  }

  private func openURL(_ text: String) {
    if let url = URL(string: text) { NSWorkspace.shared.open(url) }
  }

  private func requestPermission(_ kind: PermissionKind) {
    switch kind {
    case .screenRecording:
      requestCapturePermission()
      guard !permissionGranted else { return }
      requestedPermission = true
      openURL("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
    case .accessibility:
      let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
      if !AXIsProcessTrustedWithOptions(options) { openURL("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") }
    case .microphone, .camera:
      let type: AVMediaType = kind == .microphone ? .audio : .video, name = kind.rawValue
      guard AVCaptureDevice.authorizationStatus(for: type) == .notDetermined else {
        openURL("x-apple.systempreferences:com.apple.preference.security?Privacy_" + (kind == .microphone ? "Microphone" : "Camera")); return
      }
      permissionRequests.insert(name)
      AVCaptureDevice.requestAccess(for: type) { [weak self] _ in
        DispatchQueue.main.async { self?.permissionRequests.remove(name); self?.refreshUI() }
      }
    }
  }

  private var obsURL: URL? { NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.obsproject.obs-studio") }

  private func install(_ component: ComponentKind) {
    switch component {
    case .audioDriver:
      audioInstallRequested = true; SystemAudio.install()
    case .cameraProvider:
      // The virtual camera comes from OBS: starting its Virtual Camera once installs the extension.
      cameraCheckedAt = .distantPast
      if let obs = obsURL { NSWorkspace.shared.openApplication(at: obs, configuration: .init()) { _, _ in } }
      else { openURL("https://obsproject.com/download") }
    case .bluetoothHelper:
      guard bluetoothSupported, bluetoothBusy == nil else { return }
      bluetoothBusy = "Installing…"; bluetoothError = nil
      let service = BluetoothService.shared
      service.install(syncVolume: service.syncVolume) { [weak self] result in self?.bluetoothFinished(result) }
    }
  }

  private func bluetoothFinished(_ result: Result<Void, Error>) {
    bluetoothBusy = nil
    if case .failure(let error) = result { bluetoothError = error.localizedDescription }
    refreshUI()
  }

  // MARK: UI projection

  private func refreshUI() {
    guard !headless, window != nil else { return }
    var next = LinkUIState()
    let host = role == "host"
    next.role = host ? .sender : .receiver
    next.detectedRole = model.hasPrefix("iMac") ? .receiver : .sender
    next.localAddress = bridgeAddress()
    if engine != nil { next.peerName = peerName; next.peerAddress = peerAddress }
    next.phase = phase(local: next.localAddress)
    next.networkBlocked = !discoveryError.isEmpty
    next.permissions[.screenRecording] = permissionGranted ? .granted : requestedPermission ? .waitingForUser : .notDetermined
    next.permissions[.accessibility] = AXIsProcessTrusted() ? .granted : routeBrightnessKeys ? .denied : .notDetermined
    for (kind, type) in [(PermissionKind.microphone, AVMediaType.audio), (.camera, .video)] {
      switch AVCaptureDevice.authorizationStatus(for: type) {
      case .authorized: next.permissions[kind] = .granted
      case .notDetermined: next.permissions[kind] = permissionRequests.contains(kind.rawValue) ? .waitingForUser : .notDetermined
      default: next.permissions[kind] = .denied
      }
    }
    next.remoteCameraDenied = peripheralReport["camera_permission"] as? Int == AVAuthorizationStatus.denied.rawValue
    if host {
      next.components[.audioDriver] = SystemAudio.installedDevice() != 0 ? .installed
        : audioInstallRequested ? .attention("Finish in Installer") : .notInstalled
      if Date().timeIntervalSince(cameraCheckedAt) >= 5 {
        cameraCheckedAt = Date(); cameraProviderInstalled = SystemCamera.installedDevice() != 0
      }
      next.components[.cameraProvider] = cameraProviderInstalled ? .installed
        : obsURL != nil ? .attention("Start OBS Virtual Camera") : .notInstalled
    } else if bluetoothSupported {
      let service = BluetoothService.shared
      let installed: [BluetoothHelperInstall: ComponentStatus] = [.notInstalled: .notInstalled, .outdated: .attention("Update needed"), .current: .installed]
      next.components[.bluetoothHelper] = bluetoothBusy.map { .working($0) } ?? bluetoothError.map { .attention($0) }
        ?? installed[service.installState]
      let phase = service.status?["phase"] as? String
      next.bluetooth.phase = !service.isEnabled ? .off : phase == "ready" ? .ready : phase == "error" ? .failed : .waiting
      next.bluetooth.discoverableSeconds = bluetoothDiscovery.requested ? bluetoothDiscovery.remainingSeconds : nil
      next.bluetooth.volumeSync = service.syncVolume
      next.bluetooth.supported = true
    }
    next.sender = .init(videoProfileID: VideoProfile(codec: videoCodec, bits: tenBitQuality ? 10 : 8).id,
      hardwareCodecs: peerProRes.contains(peerAddress) ? hardwareVideoCodecs : [],
      reduceTearing: smoothPresentation, syncNightShift: syncNightShift, syncTrueTone: syncTrueTone,
      brightness: brightness, brightnessAvailable: host && connected && peerControlPorts[peerAddress] != nil,
      autoBrightnessAvailable: autoBrightness != nil, autoBrightness: autoBrightness ?? false,
      brightnessKeys: routeBrightnessKeys, shareSpeakers: shareSpeakers, shareMicrophone: shareMicrophone,
      shareCamera: shareCamera, microphoneInUse: microphoneDemandActive, cameraInUse: cameraDemandActive)
    next.receiver = .init(monitorOnly: monitorOnly, panelSleepConfigured: receiverStandby.panelSleepAllowed)
    next.launchAtLogin = launchAtLogin
    next.showMenuBar = showMenuBar
    next.manualPeer = manualPeer
    if host, connected, let metrics = engine?.liveMetrics() as? [String: Any] {
      next.metrics = metrics.compactMapValues { ($0 as? NSNumber)?.doubleValue }
      if let median = next.metrics["median_ms"], Date().timeIntervalSince(latencySampledAt) >= 1 {
        latencySampledAt = Date(); latencyHistory = Array((latencyHistory + [median]).suffix(30))
      }
    }
    next.latencyHistory = latencyHistory
    next.setupCompleted = setupCompleted
    next.sessionStarted = sessionStarted
    if ui.state != next { ui.state = next }
  }

  private func phase(local: String?) -> LinkPhase {
    if suspended { return .sleeping }
    if linkHealth.failures >= 3 { return .linkUnstable }
    if local == nil { return .noCable }
    if changingVideoProfile { return .changingQuality }
    if connected {
      return (role == "host" ? peerSessionLocked : receiverStandby.sessionLocked == true) ? .peerLocked : .connected
    }
    if engine != nil { return role == "host" ? .connecting : .searching }
    if role == "host", videoCodec != .raw, status.hasPrefix("Waiting for receiver format") { return .blocked("iMac can’t decode ProRes") }
    if failures > 0, retryAt > Date() { return .reconnecting(seconds: Int(retryAt.timeIntervalSinceNow.rounded(.up))) }
    return .searching
  }

  private func restoreDesktopVolume() {
    guard ["glasslink", "casting"].contains(IMLReceiverVolumeModeState()["active"] as? String ?? "") else { return }
    _ = IMLReceiverEnterVolumeMode("desktop")
  }
  private func beginProfileTransition() {
    profileTransitionPreviousEngine = engine
    changingVideoProfile = true; profileTransitionDeadline = Date().addingTimeInterval(10)
    profileTransitionBridge = bridgeAddress() ?? ""
    profileTransitionGeneration &+= 1
    if role == "receiver", !headless { receiverStandby.beginProfileTransition() }
    setStatus("Changing display quality…")
  }
  private func endProfileTransition() {
    profileTransitionPreviousEngine = nil
    receiverProfileColors = nil
    changingVideoProfile = false; profileTransitionDeadline = .distantPast
    profileTransitionGeneration &+= 1
    profileTransitionClient?.cancel(); profileTransitionClient = nil
    receiverStandby.endProfileTransition()
  }
  private func abortProfileTransition() {
    endProfileTransition(); connected = false; displayReady = false
    desktop = nil; stopPeripherals(); audioSender.stop(); audioReceiver.stop()
    engine?.stop(); updateReceiverStandby()
  }
  private func changeVideoProfile(_ id: String) {
    guard !changingVideoProfile, let profile = VideoProfile.all.first(where: { $0.id == id }) else { return }
    guard profile.codec == .raw || hardwareVideoCodecs.contains(profile.codec.rawValue) && peerProRes.contains(peerAddress) else { return }
    guard tenBitQuality != (profile.bits == 10) || videoCodec != profile.codec else { return }
    videoCodec = profile.codec
    tenBitQuality = profile.bits == 10
    UserDefaults.standard.set(videoCodec.rawValue, forKey: "videoCodec")
    UserDefaults.standard.set(tenBitQuality, forKey: "tenBitQuality")
    guard let instance = engine, connected, let local = bridgeAddress() else { return }
    beginProfileTransition()
    let generation = profileTransitionGeneration
    let restart: () -> Void = { [weak self, weak instance] in
      guard let self, self.changingVideoProfile, self.profileTransitionGeneration == generation,
        let instance, self.engine === instance, self.bridgeAddressStillValid(local) else { return }
      self.retryAt = .distantPast; instance.stop()
    }
    if peerProfileTransition.contains(peerAddress), let port = peerControlPorts[peerAddress] {
      profileTransitionClient = ControlClient(host: peerAddress, port: port,
        request: ["v":1,"op":"profile-transition","bits":tenBitQuality ? 10 : 8,"peer":local]) { [weak self] reply in
          guard let self, self.profileTransitionGeneration == generation else { return }
          self.profileTransitionClient = nil
          // Old peers still use a bounded host restart; updated peers preserve their viewer.
          restart()
        }
    } else { restart() }
  }
  private func bridgeAddressStillValid(_ address: String) -> Bool {
    wanted && !suspended && bridgeAddress() == address
  }
  private func applyAudioReadback(_ report: [String: Any], input: Bool) {
    if let volume = report["volume"] as? NSNumber, let muted = report["muted"] as? NSNumber {
      systemAudio.syncLevels(input: input, volume: volume.doubleValue, muted: muted.boolValue)
    }
  }
  private func handlePeripherals(_ row: [String: Any], reply: @escaping ([String: Any]) -> Void) {
    guard role == "receiver", connected, let local = bridgeAddress(), let peer = row["peer"] as? String,
      isIPAddress(peer), sameDirectSubnet(peer, local), let base = row["port"] as? Int, (1...65530).contains(base) else {
      reply(["error": "No connected display peer"]); return
    }
    var flags: [String: Bool] = [:]
    for name in ["speakers", "microphone", "camera"] {
      guard let number = row[name] as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { reply(["error": "Invalid peripheral switch"]); return }
      flags[name] = number.boolValue
    }
    var microphoneActive = true
    if let value = row["microphone_active"] {
      guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { reply(["error":"Invalid microphone demand"]); return }
      microphoneActive = number.boolValue
    }
    var cameraActive = true
    if let value = row["camera_active"] {
      guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { reply(["error":"Invalid camera demand"]); return }
      cameraActive = number.boolValue
    }
    for (name, type) in [("microphone", AVMediaType.audio), ("camera", AVMediaType.video)] where flags[name] == true {
      if AVCaptureDevice.authorizationStatus(for: type) == .notDetermined && !permissionRequests.contains(name) {
        permissionRequests.insert(name); NSApp.setActivationPolicy(.regular); showWindow()
        AVCaptureDevice.requestAccess(for: type) { [weak self] _ in DispatchQueue.main.async { self?.permissionRequests.remove(name) } }
      }
    }
    if flags["microphone"] == true && microphoneActive && receiverStandby.sessionLocked != true && AVCaptureDevice.authorizationStatus(for: .audio) == .authorized {
      microphoneSender.start(host: peer, port: UInt16(base+4)); microphoneCapture.start()
    } else { microphoneCapture.stop(); microphoneSender.stop() }
    if flags["camera"] == true && cameraActive && receiverStandby.sessionLocked != true && AVCaptureDevice.authorizationStatus(for: .video) == .authorized {
      cameraSender.start(host: peer, port: UInt16(base+5))
    } else { cameraSender.stop() }
    reply(["session_locked": receiverStandby.sessionLocked as Any? ?? NSNull(),
      "microphone_permission": AVCaptureDevice.authorizationStatus(for: .audio).rawValue,
      "camera_permission": AVCaptureDevice.authorizationStatus(for: .video).rawValue,
      "microphone": microphoneCapture.report(), "camera": cameraSender.report()])
  }
  private func requestPeripherals(local: String) {
    guard peripheralClient == nil, Date() >= peripheralRetryAt, let controlPort = peerControlPorts[peerAddress] else { return }
    peripheralRetryAt = Date().addingTimeInterval(3)
    let demand = microphoneDemandActive, cameraDemand = cameraDemandActive
    peripheralClient = ControlClient(host: peerAddress, port: controlPort,
      request: ["v": 1, "op": "peripherals", "peer": local, "port": port,
        "speakers": shareSpeakers && SystemAudio.installedDevice() != 0,
        "microphone": shareMicrophone && SystemAudio.installedDevice() != 0,
        "microphone_active": demand, "camera": shareCamera, "camera_active": cameraDemand]) { [weak self] report in
          guard let self else { return }; self.peripheralClient = nil; self.peripheralReport = report
          self.peerSessionLocked = report["session_locked"] as? Bool ?? false
          if demand != self.microphoneDemandActive || cameraDemand != self.cameraDemandActive { self.peripheralRetryAt = .distantPast; self.tick() }
        }
  }
  private func stopPeripherals() {
    peripheralClient?.cancel(); peripheralClient = nil
    inputVolumeClient?.cancel(); inputVolumeClient = nil
    nextInputVolumeQuery = .distantPast
    for client in levelClients.values { client.cancel() }; levelClients.removeAll()
    systemAudio.stop(); microphoneCapture.stop(); microphoneSender.stop(); microphoneReceiver.stop()
    cameraSender.stop(); cameraReceiver.stop(); systemCamera.stop()
    peripheralRetryAt = .distantPast
    peerSessionLocked = false
    brightnessKeys.connected = false
  }
  private func requestVolume() {
    guard role == "host", connected, shareSpeakers, SystemAudio.speakersSelected(), volumeClient == nil,
      let port = peerControlPorts[peerAddress] else { return }
    let peer = peerAddress
    let row: [String: Any] = ["v": 1, "op": "volume"]
    volumeClient = ControlClient(host: peer, port: port, request: row) { [weak self] report in
      guard let self else { return }; self.volumeClient = nil
      guard self.connected, self.role == "host", self.peerAddress == peer, SystemAudio.speakersSelected() else { return }
      self.nextVolumeQuery = Date().addingTimeInterval(2)
      self.applyAudioReadback(report, input: false)
    }
  }
  private func requestInputVolume() {
    guard role == "host", connected, shareMicrophone, inputVolumeClient == nil,
      let port = peerControlPorts[peerAddress] else { return }
    let peer = peerAddress
    inputVolumeClient = ControlClient(host: peer, port: port,
      request: ["v": 1, "op": "volume", "input": true]) { [weak self] report in
        guard let self else { return }; self.inputVolumeClient = nil
        guard self.connected, self.role == "host", self.peerAddress == peer else { return }
        self.nextInputVolumeQuery = Date().addingTimeInterval(2)
        self.applyAudioReadback(report, input: true)
      }
  }
  private func changePresentation(_ on: Bool) {
    smoothPresentation = on
    UserDefaults.standard.set(smoothPresentation, forKey: "smoothPresentation")
    guard connected, peerLivePresentation.contains(peerAddress),
      let port = peerControlPorts[peerAddress] else { engine?.stop(); return }
    guard presentationClient == nil else { return }
    let peer = peerAddress, instance = engine, requested = smoothPresentation
    presentationClient = ControlClient(host: peer, port: port,
      request: ["v": 1, "op": "presentation", "synchronized": requested]) { [weak self] report in
        guard let self else { return }
        self.presentationClient = nil
        guard self.connected, self.peerAddress == peer, self.engine === instance else { return }
        if report["synchronized"] as? Bool == requested {
          self.activeVideoConfig?.displaySync = requested
        } else {
          // Older or changed peers renegotiate safely. A successful live change
          // never recreates capture, the virtual display, or the render window.
          self.engine?.stop()
        }
        self.saveState()
      }
  }

  private func updateReceiverStandby() {
    let enabled = receiverStandbyArmed && !headless && role == "receiver" && monitorOnly && wanted && !quitting && !systemSleeping
    receiverStandby.update(enabled: enabled, waiting: !displayReady, streamAttached: engine != nil)
  }

  private func focusReceiver(_ instance: IMLEngine) {
    guard role == "receiver", !headless else { return }
    // Changing Dock policy and ordering out setup can reset the key window.
    // Focus after those AppKit operations settle, and again after the first frame.
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self, weak instance] in
      guard let self, let instance, self.engine === instance, self.connected, self.displayReady, !self.receiverSettingsMode else { return }
      instance.focusDisplay()
      self.saveState()
    }
  }

  private func sendNativeWarmth(_ matrix: [Double]) {
    guard role == "host", connected, peerNativeColor.contains(peerAddress),
      let port = peerControlPorts[peerAddress], nativeColorClient == nil, matrix != lastNativeMatrix else { return }
    let session = sessions, peer = peerAddress
    nativeColorClient = ControlClient(host: peer, port: port,
      request: ["v":1,"op":"native-color","matrix":matrix]) { [weak self] report in
        guard let self else { return }
        self.nativeColorClient = nil
        guard self.sessions == session, self.peerAddress == peer, self.connected else { return }
        self.nativeColorError = report["error"] as? String ?? ""
        if self.nativeColorError.isEmpty { self.lastNativeMatrix = matrix }
        let selected = self.selectedNativeWarmth()
        if selected != matrix { self.sendNativeWarmth(selected) }
        self.saveState()
      }
  }
  private func selectedNativeWarmth() -> [Double] {
    NativeWarmth.matrix(from: nativeColorReport, nightShift: syncNightShift, trueTone: syncTrueTone)
  }

  private func updateNativeWarmth() {
    guard role == "host", connected, peerNativeColor.contains(peerAddress) else { return }
    let enabled = syncNightShift || syncTrueTone
    let interval: TimeInterval = enabled ? 2 : 30
    guard !nativeColorQueryPending, Date().timeIntervalSince(nativeColorCheckedAt) >= interval else { return }
    nativeColorQueryPending = true; nativeColorCheckedAt = Date()
    nativeColorQueue.async { [weak self] in
      let report = IMLNativeColorAdaptation() as? [String: Any] ?? [:]
      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        self.nativeColorQueryPending = false; self.nativeColorReport = report
        self.sendNativeWarmth(self.selectedNativeWarmth())
      }
    }
  }

  private func changeBrightness(_ value: Double) {
    brightness = value
    pendingBrightness = value
    if ui.state.sender.brightness != value { ui.state.sender.brightness = value }
    requestBrightness()
  }

  private func requestBrightness() {
    guard role == "host", connected, controlClient == nil, let port = peerControlPorts[peerAddress] else { return }
    if pendingBrightness != nil, DispatchTime.now() < nextBrightnessWrite {
      guard brightnessWork == nil else { return }
      let work = DispatchWorkItem { [weak self] in
        self?.brightnessWork = nil
        self?.requestBrightness()
      }
      brightnessWork = work
      DispatchQueue.main.asyncAfter(deadline: nextBrightnessWrite, execute: work)
      return
    }
    var row: [String: Any] = ["v": 1, "op": "brightness"]
    let requested = pendingBrightness
    if let requested {
      row["value"] = requested
      nextBrightnessWrite = .now() + .milliseconds(33)
    }
    pendingBrightness = nil
    if let automatic = pendingAutoBrightness { row["automatic"] = automatic }
    pendingAutoBrightness = nil
    let peer = peerAddress
    controlClient = ControlClient(host: peer, port: port, request: row) { [weak self] report in
      guard let self else { return }
      self.controlClient = nil
      guard self.connected, self.peerAddress == peer, self.role == "host" else { return }
      self.controlError = report["error"] as? String ?? ""
      self.brightnessLoaded = self.controlError.isEmpty
      self.brightnessRetryAt = Date().addingTimeInterval(self.controlError.isEmpty ? 2 : 3)
      if report["auto_available"] as? Bool != true || !self.controlError.isEmpty { self.autoBrightness = nil }
      else if self.pendingAutoBrightness == nil { self.autoBrightness = report["auto_enabled"] as? Bool ?? false }
      if requested == nil, self.pendingBrightness == nil, let value = (report["readback"] ?? report["brightness"]) as? NSNumber {
        self.brightness = value.doubleValue
        if self.ui.state.sender.brightness != self.brightness { self.ui.state.sender.brightness = self.brightness }
      }
      self.saveState()
      if self.pendingBrightness != nil || self.pendingAutoBrightness != nil { self.requestBrightness() }
    }
  }

  private func requestCapturePermission() {
    permissionGranted = IMLScreenPermission()
    guard !permissionGranted, !requestedNativePermission else { return }
    requestedNativePermission = true
    IMLRequestScreenPermission()
    permissionGranted = IMLScreenPermission()
  }

  @objc private func quit() {
    quitting = true
    bluetoothDiscovery.stop()
    if role == "receiver" { restoreDesktopVolume() }
    wanted = false
    status = "Stopped"
    saveState()
    timer?.invalidate()
    browser?.stop()
    publication?.stop()
    desktop = nil
    linkHealth.close()
    controlServer.stop(); controlClient?.cancel(); presentationClient?.cancel(); nativeColorClient?.cancel(); nativeColorClient = nil; lastNativeMatrix = nil; brightnessWork?.cancel()
    audioSender.stop(); audioReceiver.stop()
    stopPeripherals()
    volumeClient?.cancel()
    receiverStandby.close()
    if let engine { engine.stop() }
    else { NSApp.terminate(nil) }
  }

  @objc private func willSleep() {
    systemSleeping = true
    if changingVideoProfile { endProfileTransition() }
    controlServer.stop()
    audioSender.stop(); audioReceiver.stop()
    stopPeripherals()
    displayReady = false
    linkHealth.close()
    updateReceiverStandby()
    desktop = nil
    publication?.stop()
    publication = nil
    engine?.stop()
  }
  @objc private func didWake() {
    systemSleeping = false
    retryAt = Date().addingTimeInterval(2)
    configureDiscovery()
    tick()
  }
  @objc private func screensDidSleep() {
    guard role == "host" else { return }
    screensSleeping = true
    if changingVideoProfile { endProfileTransition() }
    desktop = nil
    engine?.stop()
    tick()
  }
  @objc private func screensDidWake() {
    if role == "receiver" {
      receiverStandby.refreshSleepPolicy { [weak self] _ in
        guard let self, self.connected, self.displayReady, !self.receiverSettingsMode,
          self.receiverStandby.sessionLocked != true, let engine = self.engine else { return }
        self.focusReceiver(engine)
      }
      return
    }
    guard role == "host" else { return }
    screensSleeping = false
    retryAt = .distantPast
    configureDiscovery()
    tick()
  }

  private func setStatus(_ text: String) {
    if text != status { logEvent(text) }
    status = text
    updateActivationPolicy()
    saveState()
  }

  private func updateActivationPolicy() {
    let displayLocked = role == "host" ? peerSessionLocked : receiverStandby.sessionLocked == true
    let policy: NSApplication.ActivationPolicy = headless || (showMenuBar && connected && !receiverSettingsMode && !displayLocked && discoveryError.isEmpty
      && (role == "receiver" || permissionGranted)) ? .accessory : .regular
    if NSApp.activationPolicy() != policy { NSApp.setActivationPolicy(policy) }
  }

  private func logEvent(_ message: String) {
    let directory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/glassLink")
    let file = directory.appendingPathComponent("events.jsonl")
    let event: [String: Any] = ["time": ISO8601DateFormatter().string(from: Date()),
      "role": role, "status": message, "peer": peerAddress,
      "local_address": bridgeAddress() ?? "", "sessions": sessions,
      "port": port, "headless": headless]
    guard var data = try? JSONSerialization.data(withJSONObject: event, options: [.sortedKeys]) else { return }
    data.append(10)
    do {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
      if size > 262144 {
        let previous = directory.appendingPathComponent("events.previous.jsonl")
        if FileManager.default.fileExists(atPath: previous.path) { try FileManager.default.removeItem(at: previous) }
        try FileManager.default.moveItem(at: file, to: previous)
      }
      if !FileManager.default.fileExists(atPath: file.path) {
        try data.write(to: file, options: .atomic)
      } else {
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
      }
    } catch { /* Logging must never block connection recovery. */ }
  }

  private func tick() {
    if role == "receiver", !connected { IMLReceiverRecoverIdleVolume() }
    defer { refreshUI() }
    if role == "host" && routeBrightnessKeys { brightnessKeys.start(); brightnessKeys.connected = connected }
    else { brightnessKeys.stop() }
    if role == "host" && !permissionGranted { permissionGranted = IMLScreenPermission() }
    if changingVideoProfile {
      if !wanted || quitting || suspended || bridgeAddress() != profileTransitionBridge { abortProfileTransition() }
      else if Date() >= profileTransitionDeadline {
        if let engine, engine === profileTransitionPreviousEngine, connected, displayReady {
          // A prepared request that never switched must not tear down a healthy old stream.
          endProfileTransition(); setStatus(role == "host" ? "Connected to \(peerName)" : "Receiving MacBook display")
        } else { abortProfileTransition() }
      }
    }
    guard wanted, !quitting, !suspended else {
      updateReceiverStandby()
      if !quitting { setStatus(suspended ? "Sleeping" : "Stopped") }
      return
    }
    // Headless tests retain IPv4 for fault-client compatibility. Normal GUI
    // sessions use scoped IPv6 and never wait for fallback DHCP addressing.
    let local = headless
      ? IMLAddresses().first(where: { $0.hasSuffix("(bridge0)") })?.components(separatedBy: " ").first
      : bridgeAddress()
    if role == "host", connected, !changingVideoProfile { updateNativeWarmth() }
    if role != "host" || !connected { autoBrightness = nil }
    if role == "host", shareSpeakers, connected, Date() >= nextVolumeQuery { requestVolume() }
    if role == "host", shareMicrophone, connected, Date() >= nextInputVolumeQuery { requestInputVolume() }
    if role == "host", connected, Date() >= brightnessRetryAt { requestBrightness() }
    if role == "receiver" && !headless, let local {
      controlServer.start(address: local, port: UInt16(min(65535, port + 2)))
      audioReceiver.start(address: local, port: UInt16(min(65535, port + 3)))
    } else if !controlServer.address.isEmpty { controlServer.stop() }
    if role != "receiver" || headless || local == nil { audioReceiver.stop() }
    if role == "host", shareSpeakers, connected, SystemAudio.speakersSelected(), let audioPort = peerAudioPorts[peerAddress] {
      audioSender.start(host: peerAddress, port: audioPort)
    } else { audioSender.stop() }
    if role == "host", connected, let local {
      let available = SystemAudio.installedDevice() != 0
      systemAudio.configure(speakers: shareSpeakers && available, microphone: shareMicrophone && available)
      if shareMicrophone && available { microphoneReceiver.start(address: local, port: UInt16(port+4), silent: true) }
      else { microphoneReceiver.stop() }
      systemCamera.configureDemand(enabled: shareCamera)
      if shareCamera { cameraReceiver.start(address: local, port: UInt16(port+5)) }
      else { cameraReceiver.stop(); systemCamera.stop() }
      requestPeripherals(local: local)
    }
    if role == "receiver", displayReady { updateReceiverWindowLevel() }
    if role == "receiver", monitorOnly, displayReady, !receiverSettingsMode, window?.isVisible != true,
       NSApp.isActive, let engine, !engine.displayWindow.isKeyWindow { engine.focusDisplay() }
    if !headless { linkHealth.update(waitingForLink: local == nil, connected: connected) }
    updateReceiverStandby()
    if local != lastBridgeAddress {
      lastBridgeAddress = local
      retryAt = .distantPast
      failures = 0
      if role == "host" { configureDiscovery() }
    }
    if local == nil {
      displayReady = false
      desktop = nil
      engine?.stop()
      if engine == nil { setStatus("Connect the Thunderbolt cable.") }
      return
    }
    if engine != nil {
      if connected {
        let locked = role == "host" ? peerSessionLocked : receiverStandby.sessionLocked == true
        if locked { setStatus(role == "host" ? "Unlock the iMac to show your display." : "Unlock this iMac to show the display.") }
        else if status.hasPrefix("Unlock") { setStatus(role == "host" ? "Connected to \(peerName)" : "Receiving MacBook display") }
      }
      if local != boundAddress && (role == "receiver" || manualPeer.isEmpty) { engine?.stop() }
      return
    }
    if role == "host" && !permissionGranted {
      setStatus("Allow Screen Recording to send your display.")
      return
    }
    if role == "receiver" {
      guard let local else { setStatus("Connect the Thunderbolt cable."); return }
      if Date() >= retryAt { startSession(address: local, name: "MacBook") }
    } else {
      let selected = manualPeer.isEmpty
        ? peers.values.filter { local != nil && sameDirectSubnet($0.address, local!) }.sorted { $0.name < $1.name }.first
        : (address: manualPeer, name: "iMac")
      guard let selected else {
        setStatus(!discoveryError.isEmpty ? discoveryError : (local == nil ? "Connect the Thunderbolt cable." : "Waiting for iMac…"))
        return
      }
      if Date() >= retryAt { startSession(address: selected.address, name: selected.name) }
    }
  }

  private func startSession(address: String, name: String) {
    // Configure warmth before opening the video socket, including a cold
    // reconnect. The waiting receiver accepts it before allocating its GPU.
    if role == "host", peerNativeColor.contains(address), let controlPort = peerControlPorts[address] {
      if nativeStartupPreparedPeer == address { nativeStartupPreparedPeer = nil }
      else {
        guard nativeStartupPeer == nil, let local = bridgeAddress() else { return }
        nativeStartupPeer = address
        nativeColorQueue.async { [weak self] in
          let report = IMLNativeColorAdaptation() as? [String:Any] ?? [:]
          DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard self.role == "host", self.wanted, !self.quitting, !self.suspended,
              self.engine == nil, bridgeAddress() == local else { self.nativeStartupPeer = nil; return }
            self.nativeColorReport = report
            let matrix = self.selectedNativeWarmth()
            self.nativeStartupClient = ControlClient(host:address,port:controlPort,
              request:["v":1,"op":"native-color","matrix":matrix]) { [weak self] _ in
                guard let self else { return }
                self.nativeStartupClient = nil; self.nativeStartupPeer = nil
                guard self.role == "host", self.wanted, !self.quitting, !self.suspended,
                  self.engine == nil, bridgeAddress() == local else { return }
                self.nativeStartupPreparedPeer = address
                self.startSession(address:address,name:name)
              }
          }
        }
        return
      }
    }
    lastNativeMatrix = nil
    if role == "host", videoCodec != .raw, !peerProRes.contains(address) {
      setStatus("Waiting for receiver format support…"); return
    }
    let config = IMLConfig()
    config.videoCodec = role == "host" ? videoCodec.rawValue : "raw"
    config.port = port
    config.networkInterface = "bridge0"
    config.width = 5120; config.height = 2880; config.fps = 60; config.bits = 8
    let sessionTenBit = role == "host" && tenBitQuality
    // The legacy API is an explicit 8-bit experiment. RGB10 currently loses
    // delta packing and raises total CPU/traffic, so 10-bit stays on SCK.
    config.captureBackend = role == "host" && !sessionTenBit ? experimentalCaptureBackend : "screenkit"
    config.packMethod = "direct"
    config.deltaMethod = "adaptive"
    config.receiverMemory = "auto"
    // Match NV12 chroma reconstruction at 10-bit; packed nearest remains a CLI baseline.
    config.renderPath = "planar"
    config.drawables = receiverDrawables
    config.inflight = streamInflight
    config.fullRange = role == "host"
    // Keep the same RGB encoding across bit-depth modes.
    config.colorSpace = "srgb"; config.virtualTransferFunction = 1
    if sessionTenBit {
      config.bits = 10; config.fps = 60
      config.captureFormat = "p010"; config.packMethod = "metal-integer"
      // This calibrated P010 capture path ignores SCStreamConfiguration's
      // 8-bit-only colorMatrix setting and emits Rec.601 coefficients.
      config.yuvMatrix = "rec601"
      config.colorSpace = "srgb"; config.virtualTransferFunction = 1
      config.virtualRefreshHz = 60; config.captureRate = 0
    }
    if role == "host", videoCodec != .raw {
      config.captureBackend = "screenkit"; config.deltaMethod = "off"
      config.fullRange = false; config.captureDepth = 5; config.captureRate = -1
      config.captureFormat = sessionTenBit ? "rgb10" : ([VideoProfile.Codec.prores4444, .prores4444XQ].contains(videoCodec) ? "bgra" : "auto")
      config.yuvMatrix = "rec709"
    }
    config.mirrorGamma = role == "host"
    config.animate = false
    // GUI system output comes from the bundled HAL device; SCK audio remains a CLI option.
    config.audioEnabled = false
    config.displaySync = smoothPresentation
    config.presentationOverride = role == "host"
    config.presentationFeedback = role == "host" && peerFeedback.contains(address)
    sessionFeedback = config.presentationFeedback
    config.profile = profiling || !reportPath.isEmpty
    config.keepVirtualDisplay = role == "host"
    config.preserveReceiverFrame = role == "receiver" && changingVideoProfile
    if profiling {
      let directory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/glassLink")
      try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      config.reportPath = directory.appendingPathComponent("latest-\(role).json").path
    }
    if !reportPath.isEmpty { config.reportPath = reportPath }
    if role == "host" { config.host = address } else { config.bindAddress = address }
    let instance = IMLEngine()
    if config.audioEnabled {
      instance.onAudio = { [weak self] samples in self?.audioSender.push(samples) }
    }
    instance.virtualDisplayObject = desktop
    if role == "receiver", !headless {
      instance.receiverWindow = receiverStandby.receiverWindow()
      if changingVideoProfile { instance.initialReceiverColorState = receiverProfileColors }
    }
    engine = instance
    activeVideoConfig = config
    boundAddress = headless ? address : bridgeAddress()
    peerAddress = address
    peerName = name
    connected = changingVideoProfile
    brightnessLoaded = false
    brightnessRetryAt = .distantPast
    displayReady = false
    updateReceiverStandby()
    listening = false
    let sessionRole = role
    setStatus(changingVideoProfile ? "Changing display quality…" : (role == "host" ? "Connecting to \(name)…" : "Waiting for MacBook…"))
    instance.onStatus = { [weak self, weak instance] message in
      guard let self, let instance, self.engine === instance else { return }
      if message == "Listening" {
        self.listening = true
        self.publish(address: address)
      } else if message == "Connected" {
        self.connected = true
        if sessionRole == "receiver" { self.receiverStandbyArmed = true }
        self.sessionStarted = Date(); self.latencyHistory = []
        if sessionRole == "host", self.changingVideoProfile { self.endProfileTransition() }
        self.listening = false
        self.sessions += 1
        self.failures = 0
        self.setStatus(sessionRole == "host" ? "Connected to \(name)" : "Receiving MacBook display")
        // Setup still open: it stays in front; the stream takes over when it's finished.
        if sessionRole == "receiver" && self.setupCompleted {
          self.receiverSettingsMode = false; self.receiverStandby.setSettingsVisible(false)
          self.window?.orderOut(nil); self.focusReceiver(instance)
        }
        self.linkHealth.update(waitingForLink: false, connected: true)
        if sessionRole == "host" { self.requestBrightness() }
      } else if message == "First frame presented" && sessionRole == "receiver" {
        if self.changingVideoProfile { self.endProfileTransition() }
        self.displayReady = true; self.updateReceiverStandby(); self.focusReceiver(instance)
      } else if message == "First frame ready" && sessionRole == "receiver" {
        self.displayReady = true
        self.updateReceiverStandby()
        self.focusReceiver(instance)
      }
      self.saveState()
    }
    instance.onFinish = { [weak self, weak instance] report in
      guard let self, let instance, self.engine === instance else { return }
      // Retrying the same failing handshake forever must not hold the virtual
      // display: terminal errors never succeed, and past the rediscovery
      // threshold (failures >= 3) no fast reconnect is coming. Transient drops
      // keep the display so reconnects skip rebuilding it.
      let terminal = ["Pairing code or protocol does not match",
                      "Invalid frame configuration", "Invalid configuration",
                      "Conflicting presentation options"]
        .contains(report["error"] as? String ?? "")
      let planned = self.changingVideoProfile && Date() < self.profileTransitionDeadline
        && self.bridgeAddressStillValid(self.profileTransitionBridge) && !terminal
      if self.changingVideoProfile && !planned { self.endProfileTransition() }
      if planned && sessionRole == "receiver" {
        let colors = instance.receiverColorState()
        if !colors.isEmpty { self.receiverProfileColors = colors }
      }
      self.desktop = self.wanted && !self.suspended && bridgeAddress() != nil
        && self.role == sessionRole && sessionRole == "host"
        && self.failures < 2 && !terminal
        ? instance.virtualDisplayObject : nil
      instance.virtualDisplayObject = nil
      self.engine = nil
      self.activeVideoConfig = nil
      if !planned { self.sessionStarted = nil }
      self.connected = planned
      self.displayReady = false
      if !planned {
        self.stopPeripherals()
        if sessionRole == "receiver" { self.audioReceiver.stop(); self.restoreDesktopVolume() }
        else { self.audioSender.stop() }
        self.publication?.stop(); self.publication = nil
      }
      self.updateReceiverStandby()
      self.listening = false
      if self.testSessions > 0 && self.sessions >= self.testSessions { self.quit(); return }
      if planned {
        self.failures = 0; self.retryAt = .distantPast
        self.setStatus("Changing display quality…")
        DispatchQueue.main.asyncAfter(deadline: .now()+0.05) { [weak self] in self?.tick() }
      } else {
        self.failures += 1
        if self.failures >= 3 && self.role == "host" && self.manualPeer.isEmpty { self.configureDiscovery() }
        self.retryAt = Date().addingTimeInterval(min(8, pow(2, Double(min(3,self.failures-1)))))
        if let error = report["error"] as? String { self.setStatus(error) }
        else { self.setStatus(self.wanted ? "Reconnecting…" : "Stopped") }
      }
      if self.quitting { self.saveState(); NSApp.terminate(nil); return }
      self.refreshUI(); self.saveState()
    }
    if role == "host" { instance.send(config) } else { instance.receive(config) }
  }

  private func configureDiscovery() {
    browser?.stop(); browser = nil
    publication?.stop(); publication = nil
    for service in services.values { service.stopMonitoring(); service.stop() }
    services.removeAll(); peers.removeAll(); peerControlPorts.removeAll(); peerLivePresentation.removeAll(); peerNativeColor.removeAll()
    peerProfileTransition.removeAll(); peerProRes.removeAll()
    discoveryError = ""
    if role == "host" {
      let b = NetServiceBrowser()
      b.delegate = self
      b.searchForServices(ofType: serviceType, inDomain: "local.")
      browser = b
    }
  }

  private func publish(address: String) {
    guard role == "receiver", publication == nil else { return }
    let service = NetService(domain: "local.", type: serviceType, name: "glassLink \(model)", port: Int32(port))
    let mode = CGDisplayCopyDisplayMode(CGMainDisplayID())
    let values = ["v": "2", "model": model,
      "width": String(mode?.pixelWidth ?? CGDisplayPixelsWide(CGMainDisplayID())),
      "height": String(mode?.pixelHeight ?? CGDisplayPixelsHigh(CGMainDisplayID())),
      "fps": "60", "bits": "8", "tb": address, "control": String(min(65535, port + 2)),
      "audio": String(min(65535, port + 3))]
    var capabilities = values
    capabilities["feedback"] = "1"
    capabilities["depths"] = "8,10"
    capabilities["live_presentation"] = "1"
    capabilities["native_color"] = "1"
    capabilities["profile_transition"] = "1"
    capabilities["prores_gpu"] = IMLProResDecoder.available() ? "1" : "0"
    service.setTXTRecord(NetService.data(fromTXTRecord: capabilities.mapValues { Data($0.utf8) }))
    service.delegate = self
    publication = service
    service.publish()
  }

  func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
    if let previous = services[service.name], previous !== service {
      previous.stopMonitoring(); previous.stop()
    }
    services[service.name] = service
    service.delegate = self
    service.startMonitoring()
    service.resolve(withTimeout: 5)
    saveState()
  }
  func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
    guard services[service.name] === service else { return }
    service.stopMonitoring(); service.stop()
    services.removeValue(forKey: service.name)
    peers.removeValue(forKey: service.name)
  }
  func netServiceDidResolveAddress(_ sender: NetService) {
    guard let data = sender.txtRecordData() else { saveState(); return }
    resolved(sender, data: data)
  }
  func netService(_ sender: NetService, didUpdateTXTRecord data: Data) {
    resolved(sender, data: data)
  }
  private func resolved(_ sender: NetService, data: Data) {
    guard services[sender.name] === sender else { return }
    let values = NetService.dictionary(fromTXTRecord: data).mapValues { String(data: $0, encoding: .utf8) ?? "" }
    guard values["v"] == "2", values["bits"] == "8", values["width"] == "5120",
      values["height"] == "2880", let address = values["tb"], isIPAddress(address), sender.port == port else { return }
    peers[sender.name] = (address, values["model"]?.hasPrefix("iMac") == true ? "iMac" : sender.name)
    if let text = values["control"], let port = UInt16(text), port > 0 { peerControlPorts[address] = port }
    if let text = values["audio"], let port = UInt16(text), port > 0 { peerAudioPorts[address] = port }
    if values["prores_gpu"] == "1" { peerProRes.insert(address) } else { peerProRes.remove(address) }
    if values["profile_transition"] == "1" { peerProfileTransition.insert(address) } else { peerProfileTransition.remove(address) }
    if values["native_color"] == "1" { peerNativeColor.insert(address) } else { peerNativeColor.remove(address) }
    if values["live_presentation"] == "1" { peerLivePresentation.insert(address) }
    else { peerLivePresentation.remove(address) }
    if values["feedback"] == "1" {
      peerFeedback.insert(address)
      // A saved manual peer can connect before Bonjour resolves its capabilities.
      // Renegotiate once so that connection also enables presentation profiling.
      if role == "host", peerAddress == address, engine != nil, !sessionFeedback {
        sessionFeedback = true; retryAt = .distantPast; engine?.stop()
      }
    }
    tick()
  }
  func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
    guard services[sender.name] === sender else { return }
    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self, weak sender] in
      guard let self, let sender, self.services[sender.name] === sender else { return }
      sender.resolve(withTimeout: 5)
    }
  }
  func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
    discoveryError = "Allow Local Network in System Settings, or use Connection."
    setStatus(discoveryError)
  }
  func netService(_ sender: NetService, didNotPublish errorDict: [String: NSNumber]) {
    setStatus("Discovery unavailable. Use the Thunderbolt address in Connection.")
  }

  private func saveState() {
    guard !stateFile.isEmpty else { return }
    let state: [String: Any] = ["role": role, "status": status, "engine_running": engine != nil,
      "receiver_drawables": receiverDrawables, "max_inflight": streamInflight,
      "capture_backend_requested": experimentalCaptureBackend,
      "capture_backend": role == "host" && !tenBitQuality ? experimentalCaptureBackend : "screenkit",
      "connected": connected, "listening": listening, "wanted": wanted,
      "dock_visible": NSApp.activationPolicy() == .regular,
      "receiver_settings_mode": receiverSettingsMode,
      "peer": peerAddress, "sessions": sessions, "screen_recording_granted": permissionGranted,
      "bridge_address": bridgeAddress() ?? "", "retained_virtual_display": desktop != nil,
      "virtual_display_present": desktop != nil || engine?.virtualDisplayObject != nil,
      "discovered_peers": peers.count, "discovered_services": services.count,
      "discovery_error": discoveryError,
      "recent_link_training_failures": linkHealth.failures,
      "link_failure_monitor_available": linkHealth.monitorAvailable,
      "link_failure_monitor_running": linkHealth.monitoring,
      "monitor_only": role == "receiver" && monitorOnly,
      "standby_black": receiverStandby.isBlack,
      "standby_armed": receiverStandbyArmed,
      "bluetooth_discovery_seconds": bluetoothDiscovery.remainingSeconds,
      "standby_prevents_idle_sleep": receiverStandby.holdsWakeAssertion,
      "standby_panel_sleep_allowed": receiverStandby.panelSleepAllowed,
      "standby_screen_saver_disabled": receiverStandby.screenSaverDisabled,
      "display_ready": displayReady,
      "receiver_session_locked": role == "host" ? peerSessionLocked : (receiverStandby.sessionLocked as Any? ?? NSNull()),
      "screens_sleeping": screensSleeping,
      "receiver_window_key": role == "receiver" && connected && displayReady && !headless ? engine?.displayWindow.isKeyWindow ?? false : false,
      "app_active": NSApp.isActive,
      "control_error": controlError,
      "control_listening_address": controlServer.address,
      "native_warmth_enabled": syncNightShift || syncTrueTone,
      "night_shift_sync": syncNightShift, "true_tone_sync": syncTrueTone,
      "native_warmth_source": nativeColorReport, "native_warmth_error": nativeColorError,
      "native_warmth_active": role == "receiver" ? engine?.nativeColorActive() ?? false : lastNativeMatrix != nil && lastNativeMatrix != NativeWarmth.identity && nativeColorError.isEmpty,
      "brightness_loaded": brightnessLoaded,
      "brightness_keys_enabled": routeBrightnessKeys, "brightness_keys_available": brightnessKeys.available,
      "receiver_render_layer_identity": role == "receiver" ? (receiverStandby.renderLayerIdentity as Any? ?? NSNull()) : NSNull(),
      "video_profile_transition": changingVideoProfile,
      "video_transition_progress_visible": receiverStandby.profileProgressVisible,
      "video_codec": activeVideoConfig?.videoCodec ?? videoCodec.rawValue,
      "video_bits": activeVideoConfig?.bits ?? (role == "host" && tenBitQuality ? 10 : 8),
      "video_target_fps": activeVideoConfig?.fps ?? 60,
      "speakers_enabled": role == "host" && shareSpeakers,
      "presentation_synchronized": role == "receiver" ? engine?.synchronizedPresentation() ?? true : smoothPresentation,
      "performance": engine?.liveMetrics() as? [String: Any] ?? [:],
      "presentation_feedback_enabled": engine != nil && sessionFeedback,
      "audio": role == "host" ? audioSender.report() : audioReceiver.report(),
      "camera_demand_active": cameraDemandActive, "microphone_enabled": shareMicrophone, "microphone_demand_active": microphoneDemandActive, "camera_enabled": shareCamera,
      "system_audio": systemAudio.report(),
      "microphone": role == "host" ? microphoneReceiver.report() : microphoneCapture.report(),
      "camera": role == "host" ? cameraReceiver.report() : cameraSender.report(),
      "camera_installation": systemCamera.installationStatus, "camera_device": systemCamera.report(), "peripherals": peripheralReport]
    if let data = try? JSONSerialization.data(withJSONObject: state, options: [.sortedKeys]) {
      try? data.write(to: URL(fileURLWithPath: stateFile), options: .atomic)
    }
  }
}

func runGUI(arguments: [String]) -> Never {
  let application = NSApplication.shared
  application.setActivationPolicy(arguments.contains("--headless") ? .accessory : .regular)
  let controller = LinkApp(arguments: arguments)
  retainedApp = controller
  application.delegate = controller
  application.run()
  exit(0)
}
