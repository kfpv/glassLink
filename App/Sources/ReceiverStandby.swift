import AppKit
import IOKit.pwr_mgt

final class ReceiverStandby {
  static func monitorWindowLevel() -> NSWindow.Level {
    var level = Int(CGWindowLevelForKey(.mainMenuWindow)) + 1
    if let rows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] {
      for row in rows {
        guard row[kCGWindowOwnerName as String] as? String == "ContinuityCaptureOnboardingUI",
          let pid = row[kCGWindowOwnerPID as String] as? Int32,
          NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.apple.ContinuityCaptureOnboardingUI",
          let advisoryLevel = row[kCGWindowLayer as String] as? Int else { continue }
        level = max(level, advisoryLevel + 1)
      }
    }
    return NSWindow.Level(rawValue: level)
  }
  private var window: NSWindow?
  private var blackView: NSView?
  private var showingBlack = false
  private var settingsVisible = false
  private(set) var profileTransitionActive = false
  private var transitionProgress: NSVisualEffectView?
  private var transitionDelay: DispatchWorkItem?
  private var transitionAwake: IOPMAssertionID = 0
  func beginProfileTransition() {
    guard !profileTransitionActive, let window = receiverWindow() else { return }
    profileTransitionActive = true
    waitingSince = nil; requestedDisplaySleep = false
    IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
      IOPMAssertionLevel(kIOPMAssertionLevelOn), "glassLink profile transition" as CFString, &transitionAwake)
    if hiddenCursor == 0, let number = window.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
       CGDisplayHideCursor(number.uint32Value) == .success { hiddenCursor = number.uint32Value }
    let work = DispatchWorkItem { [weak self] in
      guard let self, self.profileTransitionActive, let content = self.window?.contentView else { return }
      let blur = NSVisualEffectView(frame: content.bounds)
      blur.autoresizingMask = [.width, .height]; blur.blendingMode = .withinWindow
      blur.material = .popover; blur.state = .active; blur.appearance = NSAppearance(named: .aqua)
      let spinner = NSProgressIndicator(frame: NSRect(x: (content.bounds.width-32)/2, y: (content.bounds.height-32)/2, width: 32, height: 32))
      spinner.style = .spinning; spinner.isIndeterminate = true
      spinner.autoresizingMask = [.minXMargin,.maxXMargin,.minYMargin,.maxYMargin]
      blur.addSubview(spinner); content.addSubview(blur); spinner.startAnimation(nil)
      self.transitionProgress = blur
    }
    transitionDelay = work; DispatchQueue.main.asyncAfter(deadline: .now()+1, execute: work)
  }
  func endProfileTransition() {
    profileTransitionActive = false
    transitionDelay?.cancel(); transitionDelay = nil
    transitionProgress?.removeFromSuperview(); transitionProgress = nil
    if transitionAwake != 0 { IOPMAssertionRelease(transitionAwake); transitionAwake = 0 }
    if hiddenCursor != 0 { CGDisplayShowCursor(hiddenCursor); hiddenCursor = 0 }
  }
  var renderLayerIdentity: Int? { window?.contentView?.layer.map { ObjectIdentifier($0).hashValue } }
  var profileProgressVisible: Bool { transitionProgress?.superview != nil }
  func setSettingsVisible(_ visible: Bool) {
    settingsVisible = visible
    window?.level = visible ? .normal : Self.monitorWindowLevel()
  }
  func receiverWindow() -> NSWindow? {
    if let window { return window }
    guard let screen = NSScreen.screens.first(where: { screen in
      guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return false }
      return CGDisplayIsBuiltin(number.uint32Value) != 0
    }) ?? NSScreen.main else { return nil }
    let window = IMLCreateReceiverWindow(screen)
    window.sharingType = .readOnly
    window.level = settingsVisible ? .normal : Self.monitorWindowLevel()
    self.window = window
    return window
  }
  private var awake: IOPMAssertionID = 0
  private var blackDisplayAwake: IOPMAssertionID = 0
  private var hiddenCursor: CGDirectDisplayID = 0
  private var waitingSince: Date?
  private var requestedDisplaySleep = false
  private var policyQueryRunning = false
  private var policyCompletions: [(Bool) -> Void] = []
  private var policyCheckedAt = Date.distantPast
  private(set) var panelSleepAllowed = false
  private(set) var sessionLocked: Bool?
  private(set) var screenSaverDisabled = false
  static func consoleSessionLocked() -> Bool? {
    let root = IORegistryGetRootEntry(kIOMainPortDefault)
    guard root != 0 else { return nil }
    defer { IOObjectRelease(root) }
    guard let raw = IORegistryEntryCreateCFProperty(root, "IOConsoleUsers" as CFString, kCFAllocatorDefault, 0),
      let users = raw.takeRetainedValue() as? [[String: Any]],
      let console = users.first(where: { ($0["kCGSSessionOnConsoleKey"] as? Bool) == true && ($0["kCGSSessionUserIDKey"] as? Int) == Int(getuid()) }) else { return nil }
    // macOS exposes this in the registry, but it is not a documented API.
    // Unknown results stay unknown; never infer unlock permission from a policy.
    return console["CGSSessionScreenIsLocked"] as? Bool ?? false
  }

  // Query the OS rather than trusting an app preference or guessing from
  // defaults domains. Unknown policies must never trigger a locking sleep.
  func refreshSleepPolicy(completion: ((Bool) -> Void)? = nil) {
    if let completion { policyCompletions.append(completion) }
    guard !policyQueryRunning else { return }
    policyQueryRunning = true
    DispatchQueue.global(qos: .utility).async { [weak self] in
      let locked = Self.consoleSessionLocked()
      let hostIdle = CFPreferencesCopyValue("idleTime" as CFString, "com.apple.screensaver" as CFString,
        kCFPreferencesCurrentUser, kCFPreferencesCurrentHost) as? NSNumber
      let userIdle = CFPreferencesCopyValue("idleTime" as CFString, "com.apple.screensaver" as CFString,
        kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? NSNumber
      let saverDisabled = (hostIdle ?? userIdle)?.intValue == 0
      let task = Process(); let pipe = Pipe()
      task.executableURL = URL(fileURLWithPath: "/usr/sbin/sysadminctl")
      task.arguments = ["-screenLock", "status"]
      task.standardOutput = pipe; task.standardError = pipe
      var allowed = false
      do {
        try task.run()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3) {
          if task.isRunning { task.terminate() }
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        let output = String(data: data, encoding: .utf8) ?? ""
        allowed = task.terminationStatus == 0 && output.contains("screenLock is off")
      } catch { allowed = false }
      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        self.sessionLocked = locked
        self.screenSaverDisabled = saverDisabled
        self.panelSleepAllowed = allowed && saverDisabled
        self.policyCheckedAt = Date()
        self.policyQueryRunning = false
        let callbacks = self.policyCompletions; self.policyCompletions.removeAll()
        for callback in callbacks { callback(self.panelSleepAllowed) }
      }
    }
  }
  var isBlack: Bool { showingBlack && window?.isVisible == true }
  var isBlackKeyWindow: Bool { isBlack && window?.isKeyWindow == true }
  var holdsWakeAssertion: Bool { awake != 0 }

  func update(enabled: Bool, waiting: Bool, streamAttached: Bool) {
    let enabled = enabled && !settingsVisible
    if (enabled || !waiting) && Date().timeIntervalSince(policyCheckedAt) >= 5 { refreshSleepPolicy() }
    if enabled && awake == 0 {
      IOPMAssertionCreateWithName(kIOPMAssertionTypeNoIdleSleep as CFString,
        IOPMAssertionLevel(kIOPMAssertionLevelOn), "glassLink monitor standby" as CFString, &awake)
    } else if !enabled && awake != 0 {
      IOPMAssertionRelease(awake); awake = 0
    }
    // A black fallback must also prevent OS idle display sleep. Otherwise a
    // password policy we rejected can still lock the receiver behind our window.
    let keepBlackAwake = enabled && waiting && (!requestedDisplaySleep || !panelSleepAllowed)
    if keepBlackAwake && blackDisplayAwake == 0 {
      IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
        IOPMAssertionLevel(kIOPMAssertionLevelOn), "glassLink black standby" as CFString, &blackDisplayAwake)
    } else if !keepBlackAwake && blackDisplayAwake != 0 {
      IOPMAssertionRelease(blackDisplayAwake); blackDisplayAwake = 0
    }
    if profileTransitionActive {
      window?.level = settingsVisible ? .normal : Self.monitorWindowLevel()
      return
    }
    guard enabled && waiting else {
      if waiting && !enabled { window?.orderOut(nil) }
      showingBlack = false
      if hiddenCursor != 0 { CGDisplayShowCursor(hiddenCursor); hiddenCursor = 0 }
      waitingSince = nil; requestedDisplaySleep = false
      return
    }
    guard let screen = NSScreen.screens.first(where: { screen in
      guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return false }
      return CGDisplayIsBuiltin(number.uint32Value) != 0
    }) ?? NSScreen.main else { return }
    if hiddenCursor == 0,
       let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
      let display = number.uint32Value
      if CGDisplayHideCursor(display) == .success { hiddenCursor = display }
    }
    if waitingSince == nil { waitingSince = Date() }
    // Keep IP and SSH awake, but let the physical panel power down. A new
    // stream declares user activity in Engine and wakes the display again.
    if !requestedDisplaySleep, let since = waitingSince, Date().timeIntervalSince(since) >= 30 {
      // Recheck immediately before requesting panel sleep. A changed OS policy
      // invalidates permission; no authentication setting is changed by us.
      if Date().timeIntervalSince(policyCheckedAt) > 1 { refreshSleepPolicy() }
    }
    if !requestedDisplaySleep, panelSleepAllowed,
       Date().timeIntervalSince(policyCheckedAt) <= 1,
       let since = waitingSince, Date().timeIntervalSince(since) >= 30 {
      requestedDisplaySleep = true
      if blackDisplayAwake != 0 { IOPMAssertionRelease(blackDisplayAwake); blackDisplayAwake = 0 }
      let task = Process()
      task.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
      task.arguments = ["displaysleepnow"]
      try? task.run()
    }
    guard let window = receiverWindow() else { return }
    if !streamAttached && window.contentView !== blackView {
      let fill = NSView(frame: window.contentView?.bounds ?? NSRect(origin: .zero, size: screen.frame.size))
      fill.wantsLayer = true; fill.layer?.backgroundColor = NSColor.black.cgColor
      blackView = fill
      window.contentView = fill
      window.ignoresMouseEvents = false
    }
    if window.frame != screen.frame { window.setFrame(screen.frame, display: true) }
    window.level = settingsVisible ? .normal : Self.monitorWindowLevel()
    let enteringBlack = !showingBlack || !window.isVisible
    showingBlack = true
    if enteringBlack {
      window.makeKeyAndOrderFront(nil)
      NSApp.activate(ignoringOtherApps: true)
    }
  }

  func close() {
    endProfileTransition()
    window?.orderOut(nil)
    showingBlack = false
    if hiddenCursor != 0 { CGDisplayShowCursor(hiddenCursor); hiddenCursor = 0 }
    waitingSince = nil; requestedDisplaySleep = false
    if awake != 0 { IOPMAssertionRelease(awake); awake = 0 }
    if blackDisplayAwake != 0 { IOPMAssertionRelease(blackDisplayAwake); blackDisplayAwake = 0 }
  }
}
