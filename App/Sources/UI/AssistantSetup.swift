import AppKit
import SwiftUI

// First run: one centred question per screen. Turning a feature on sets it up
// right there: a system prompt or password appears directly; a step in System
// Settings is explained first in an alert. While it's pending the switch is a
// spinner (click it to give up). Afterwards: menu bar.

private enum Feature: String, CaseIterable, Identifiable {
  case sound, brightnessKeys, nightShift, trueTone   // sender
  case standby, shareMicrophone, bluetooth    // receiver
  case launchAtLogin                          // both
  // Camera sharing is optional and fiddly (OBS), so it lives in Settings only.
  var id: String { rawValue }

  static func available(for role: LinkRole) -> [Feature] {
    (role == .sender ? [.sound, .brightnessKeys, .nightShift, .trueTone] : [.standby, .shareMicrophone, .bluetooth]) + [.launchAtLogin]
  }
  var title: String {
    switch self {
    case .sound: "Sound & mic"
    case .brightnessKeys: "Brightness keys"
    case .nightShift: "Sync Night Shift"
    case .trueTone: "Sync True Tone"
    case .standby: "Dedicated monitor"
    case .shareMicrophone: "Mic for MacBook"
    case .bluetooth: "Bluetooth speaker"
    case .launchAtLogin: "Open at login"
    }
  }
  var symbol: String {
    switch self {
    case .sound: "hifispeaker.2.fill"
    case .brightnessKeys: "sun.max.fill"
    case .nightShift: "moon.fill"
    case .trueTone: "sun.haze.fill"
    case .standby: "moon.zzz.fill"
    case .shareMicrophone: "mic.fill"
    case .bluetooth: "wave.3.right"
    case .launchAtLogin: "power"
    }
  }
  var info: String {
    switch self {
    case .sound: "Plays the MacBook's sound on the iMac and lets the MacBook use the iMac's mic."
    case .brightnessKeys: "The MacBook's brightness keys also dim the iMac."
    case .nightShift: "The iMac follows the MacBook's Night Shift warmth."
    case .trueTone: "The iMac follows the MacBook's color adjustment for the light in the room."
    case .standby: "The iMac is a display, not a computer: without the MacBook it goes back to a black screen and sleeps."
    case .shareMicrophone: "Lets the MacBook use this iMac's microphone."
    case .bluetooth: "Your phone can play audio through the iMac's speakers over Bluetooth."
    case .launchAtLogin: "glassLink starts when you log in, so the link is ready without opening it."
    }
  }
  var component: ComponentKind? {
    switch self { case .sound: .audioDriver; case .bluetooth: .bluetoothHelper; default: nil }
  }
}

private enum Step: Hashable { case welcome, role, permissions, features, connect, done }

struct AssistantSetupView: View {
  @EnvironmentObject var store: LinkUIStore
  @State private var step = Step.welcome
  @State private var picked: Set<Feature>?
  @State private var pending: Set<Feature> = []
  @State private var forward = true
  var onFinish: () -> Void

  private var s: LinkUIState { store.state }
  private var steps: [Step] {
    var list: [Step] = [.welcome, .role]
    if !s.requiredPermissions.isEmpty { list.append(.permissions) }
    list.append(.features)
    return list + [.connect, .done]
  }
  private var index: Int { steps.firstIndex(of: step) ?? 0 }

  var body: some View {
    VStack(spacing: 0) {
      HStack {
        if index > 0 && step != .done {
          Button { go(-1) } label: {
            HStack(spacing: 6) { Image(systemName: "chevron.left").font(.system(size: 11, weight: .semibold)); Text("Back").font(.system(size: 12)); KeyCap("esc") }
          }
          .buttonStyle(.plain).foregroundStyle(.secondary).keyboardShortcut(.cancelAction)
        }
        Spacer()
      }
      .frame(height: 20).padding(.horizontal, 24).padding(.top, 16)

      page.id(step)
        .frame(maxWidth: 420)
        .transition(.asymmetric(insertion: .offset(x: forward ? 30 : -30).combined(with: .opacity), removal: .opacity))
        .frame(maxWidth: .infinity, maxHeight: .infinity)

      VStack(spacing: 18) {
        Button(action: advance) { Text(primaryTitle).frame(minWidth: 180) }
          .buttonStyle(.borderedProminent).controlSize(.large).disabled(!canContinue).keyboardShortcut(.defaultAction)
        Color.clear.frame(height: 14)
        HStack(spacing: 6) {
          ForEach(steps.indices, id: \.self) { i in
            Capsule().fill(i == index ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.quaternary)).frame(width: i == index ? 14 : 5, height: 5)
          }
        }
      }
      .padding(.bottom, 26)
    }
    .frame(minWidth: 620, minHeight: 520)
    .onChange(of: Feature.available(for: s.role).filter(satisfied)) { ready in
      // Setup finished (installed, permission granted, panel sleep configured).
      for f in ready where pending.contains(f) { pending.remove(f); enable(f) }
    }
    .onChange(of: step == .connect && s.phase.isLive) { connected in
      // Already connected: show it for a moment, then move on by itself.
      guard connected else { return }
      DispatchQueue.main.asyncAfter(deadline: .now() + 2.6) { if step == .connect && s.phase.isLive { go(1) } }
    }
    .onChange(of: s.permission(.microphone)) { status in
      if status == .denied, pending.contains(.shareMicrophone) { explainBlockedMicrophone() }
    }
    .onChange(of: s.component(.bluetoothHelper)) { status in
      guard pending.contains(.bluetooth) else { return }
      switch status {
      case .attention(let error) where error != "Update needed":   // "Update needed" = upgrade cancelled
        if alert("Bluetooth speaker couldn't be set up", error, "Try Again") { startSetup(.bluetooth) } else { giveUp(.bluetooth) }
      case .notInstalled, .attention: giveUp(.bluetooth)   // password prompt cancelled
      default: break
      }
    }
  }

  // MARK: Navigation

  private var primaryTitle: String {
    switch step {
    case .welcome: "Begin"
    case .done: "Done"
    case .connect: s.phase.isLive ? "Continue" : "Later"
    default: "Continue"
    }
  }
  private var canContinue: Bool {
    switch step {
    case .permissions: s.requiredReady
    default: true
    }
  }
  private func advance() {
    switch step {
    case .done:
      store.send(.completeSetup); onFinish(); return
    default: break
    }
    go(1)
  }
  private func go(_ delta: Int) {
    let list = steps
    forward = delta > 0
    withAnimation(.uiSpring) { step = list[max(0, min(list.count - 1, index + delta))] }
  }
  // MARK: Features

  /// Initially reflects what's already on, so revisiting setup prompts for nothing.
  private func isPicked(_ f: Feature) -> Bool { picked?.contains(f) ?? currentlyOn(f) }
  private func currentlyOn(_ f: Feature) -> Bool {
    switch f {
    case .sound: s.sender.shareSpeakers
    case .brightnessKeys: s.sender.brightnessKeys
    case .nightShift: s.sender.syncNightShift
    case .trueTone: s.sender.syncTrueTone
    case .standby: s.receiver.monitorOnly
    case .shareMicrophone: s.permission(.microphone) == .granted
    case .bluetooth: s.bluetooth.phase.isOn
    case .launchAtLogin: s.launchAtLogin
    }
  }
  /// Everything the feature needs from the system is already in place.
  private func satisfied(_ f: Feature) -> Bool {
    switch f {
    case .sound, .bluetooth: s.component(f.component!).isInstalled
    case .brightnessKeys: s.permission(.accessibility) == .granted
    case .nightShift, .trueTone, .launchAtLogin: true
    case .standby: s.receiver.panelSleepConfigured
    case .shareMicrophone: s.permission(.microphone) == .granted
    }
  }
  private func setPicked(_ f: Feature, _ on: Bool) {
    var set = picked ?? Set(Feature.available(for: s.role).filter(currentlyOn))
    if on { set.insert(f) } else { set.remove(f) }
    picked = set
    if !on { pending.remove(f); disable(f) }
    else if satisfied(f) { enable(f) }
    else { DispatchQueue.main.async { startSetup(f) } }   // alerts must not run inside a view update
  }
  private func giveUp(_ f: Feature) {
    pending.remove(f); picked?.remove(f); disable(f)
  }
  /// Shows a centred alert; true when the first button was chosen.
  private func alert(_ title: String, _ text: String, _ button: String) -> Bool {
    let a = NSAlert(); a.messageText = title; a.informativeText = text
    a.addButton(withTitle: button); a.addButton(withTitle: "Not Now")
    return a.runModal() == .alertFirstButtonReturn
  }
  private func startSetup(_ f: Feature) {
    pending.insert(f)
    switch f {
    case .sound, .bluetooth:
      store.send(.install(f.component!))   // macOS asks for the password itself
    case .shareMicrophone:
      if s.permission(.microphone) == .denied { explainBlockedMicrophone() }
      else { store.send(.requestPermission(.microphone)) }   // the system prompt is enough
    case .brightnessKeys:
      guard alert("Allow brightness keys",
                  "In System Settings, turn on glassLink under Privacy & Security → Accessibility.",
                  "Open System Settings") else { return giveUp(f) }
      store.send(.setBrightnessKeys(true)); store.send(.requestPermission(.accessibility))
    case .standby:
      guard alert("Keep the iMac from locking",
                  "In System Settings → Lock Screen, set “Require password after screen saver begins or display is turned off” to Never, so the iMac can wake straight into the MacBook's screen.",
                  "Open System Settings") else { return giveUp(f) }
      store.send(.setMonitorOnly(true)); store.send(.openLockScreenSettings)
    case .nightShift, .trueTone, .launchAtLogin:
      pending.remove(f); enable(f)
    }
  }
  private func explainBlockedMicrophone() {
    if alert("Microphone access is off",
             "In System Settings, turn on glassLink under Privacy & Security → Microphone.",
             "Open System Settings") {
      store.send(.requestPermission(.microphone))   // opens the Microphone pane once denied
    } else { giveUp(.shareMicrophone) }
  }
  private func enable(_ f: Feature) {
    switch f {
    case .sound: store.send(.setShareSpeakers(true)); store.send(.setShareMicrophone(true))
    case .brightnessKeys: store.send(.setBrightnessKeys(true))
    case .nightShift: store.send(.setSyncNightShift(true))
    case .trueTone: store.send(.setSyncTrueTone(true))
    case .standby: store.send(.setMonitorOnly(true))
    case .shareMicrophone: break
    case .bluetooth: if !s.bluetooth.phase.isOn { store.send(.setBluetoothSpeaker(true)) }
    case .launchAtLogin: store.send(.setLaunchAtLogin(true))
    }
  }
  private func disable(_ f: Feature) {
    switch f {
    case .sound: store.send(.setShareSpeakers(false)); store.send(.setShareMicrophone(false))
    case .brightnessKeys: store.send(.setBrightnessKeys(false))
    case .nightShift: store.send(.setSyncNightShift(false))
    case .trueTone: store.send(.setSyncTrueTone(false))
    case .standby: store.send(.setMonitorOnly(false))
    case .shareMicrophone: break   // macOS permissions can only be revoked in System Settings
    case .bluetooth: if s.bluetooth.phase.isOn { store.send(.setBluetoothSpeaker(false)) }
    case .launchAtLogin: store.send(.setLaunchAtLogin(false))
    }
  }

  // MARK: Pages

  @ViewBuilder private var page: some View {
    switch step {
    case .welcome:
      VStack(spacing: 34) { LinkDiagram(cable: .streaming); headline("Your iMac,\nas a display.") }
    case .role:
      VStack(spacing: 30) {
        headline("This Mac")
        HStack(spacing: 14) { roleCard(.sender, "Sends", "laptopcomputer"); roleCard(.receiver, "Displays", "desktopcomputer") }
      }
    case .permissions:
      VStack(spacing: 30) {
        headline("Allow")
        VStack(spacing: 2) {
          ForEach(s.requiredPermissions) { kind in KitRow(kind.title, symbol: kind.symbol) { StatusAccessory(permission: kind) } }
        }
        .padding(6).surface(14)
        if s.permission(.screenRecording) == .waitingForUser { DragAppTile().transition(.opacity) }
      }
    case .features:
      VStack(spacing: 30) {
        headline("Features")
        VStack(spacing: 14) {
          VStack(spacing: 2) { ForEach(Feature.available(for: s.role)) { featureRow($0) } }.padding(6).surface(14)
          Text("You can change these later in Settings.").font(.system(size: 12)).foregroundStyle(.secondary)
        }
      }
    case .connect:
      // Not connected yet: the cable diagram and a status line. Once connected, the
      // diagram shrinks and drops below a seal that pops in, then "Connected" appears.
      let connected = s.phase.isLive
      VStack(spacing: connected ? 16 : 30) {
        if connected { ConnectedSeal().transition(.scale(scale: 0.5).combined(with: .opacity)) }
        LinkDiagram(cable: s.cable)
          .scaleEffect(connected ? 0.42 : 1)
          .frame(height: connected ? 24 : 58)
          .opacity(connected ? 0.6 : 1)
        VStack(spacing: 6) {
          headline(connected ? "Connected" : s.status.headline)
            .id(connected)
            .transition(.asymmetric(insertion: .opacity.animation(.easeIn(duration: 0.3).delay(0.4)),
                                    removal: .opacity.animation(.easeOut(duration: 0.08))))
          if !connected && !s.status.detail.isEmpty { Text(s.status.detail).font(.system(size: 12)).foregroundStyle(.secondary) }
        }
      }
      .animation(.spring(response: 0.55, dampingFraction: 0.82), value: connected)
    case .done:
      VStack(spacing: 22) {
        Image(systemName: "checkmark.circle").font(.system(size: 44, weight: .ultraLight)).foregroundStyle(Color.accentColor)
        headline("Ready")
        Group {
          if s.role == .sender { Text("It’s in the menu bar.") }
          else { HStack(spacing: 5) { Text("Press"); KeyCap("esc"); Text("for settings") } }
        }.font(.system(size: 12)).foregroundStyle(.secondary)
      }
    }
  }

  private func headline(_ text: String) -> some View {
    Text(text).font(.system(size: 26, weight: .bold)).multilineTextAlignment(.center)
  }

  private func roleCard(_ role: LinkRole, _ title: String, _ symbol: String) -> some View {
    let on = s.role == role
    return Button { store.send(.setRole(role)) } label: {
      VStack(spacing: 14) {
        Image(systemName: symbol).font(.system(size: 56, weight: .thin)).foregroundStyle(on ? Color.accentColor : .primary).frame(height: 70)
        Text(title).font(.system(size: 13, weight: on ? .semibold : .regular))
      }
      .frame(width: 170, height: 150)
      .surface(14)
      .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(on ? Color.accentColor : .clear, lineWidth: 2))
      .overlay(alignment: .top) {
        if s.detectedRole == role {
          Text("Detected").font(.system(size: 10, weight: .semibold)).foregroundStyle(.white)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(Capsule().fill(Color.accentColor)).offset(y: -9)
        }
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
  }

  private func featureRow(_ f: Feature) -> some View {
    let unavailable = f == .bluetooth && !s.bluetooth.supported
    let waiting = pending.contains(f) && !satisfied(f)
    return KitRow(f.title, symbol: f.symbol, info: f.info) {
      if waiting {
        // The spinner takes the switch's place; clicking it gives up.
        Button { giveUp(f) } label: { ProgressView().controlSize(.small).frame(width: 32, height: 20) }
          .buttonStyle(.plain).help("Cancel")
      } else {
        Toggle("", isOn: Binding(get: { isPicked(f) }, set: { setPicked(f, $0) }))
          .labelsHidden().toggleStyle(.switch).controlSize(.small).disabled(unavailable)
      }
    }
    .opacity(unavailable ? 0.4 : 1)
  }
}
