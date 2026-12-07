import AppKit
import SwiftUI

/// Settings panes. Everything not needed day to day lives here.
enum SettingsTab: String, CaseIterable, Identifiable {
  case general, display, sound, bluetooth, permissions, advanced
  var id: String { rawValue }
  var title: String {
    switch self {
    case .general: "General"
    case .display: "Display"
    case .sound: "Sound"
    case .bluetooth: "Bluetooth"
    case .permissions: "Permissions"
    case .advanced: "Advanced"
    }
  }
  var symbol: String {
    switch self {
    case .general: "gearshape"
    case .display: "display"
    case .sound: "speaker.wave.2"
    case .bluetooth: "wave.3.right"
    case .permissions: "hand.raised"
    case .advanced: "wrench.and.screwdriver"
    }
  }
  static func tabs(for s: LinkUIState) -> [SettingsTab] {
    s.role == .sender ? [.general, .display, .sound, .permissions, .advanced]
      : [.general] + (s.bluetooth.supported ? [.bluetooth] : []) + [.permissions, .advanced]
  }
}

/// Native preferences window content with a stable size across tabs.
final class SettingsTabViewController: NSTabViewController {
  static let contentSize = NSSize(width: 500, height: 380)
  private let store: LinkUIStore
  private(set) var tabs: [SettingsTab] = []

  init(store: LinkUIStore) {
    self.store = store
    super.init(nibName: nil, bundle: nil)
    tabStyle = .toolbar
    transitionOptions = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? [] : [.crossfade, .allowUserInteraction]
  }
  required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

  func update(tabs newTabs: [SettingsTab]) {
    guard newTabs != tabs else { return }
    let selected = selectedTabViewItemIndex >= 0 && selectedTabViewItemIndex < tabs.count ? tabs[selectedTabViewItemIndex] : nil
    tabs = newTabs
    for item in tabViewItems { removeTabViewItem(item) }
    for tab in newTabs {
      let pane = NSHostingController(rootView: SettingsPane(tab: tab).environmentObject(store))
      pane.sizingOptions = []
      pane.title = tab.title
      let item = NSTabViewItem(viewController: pane)
      item.label = tab.title
      item.identifier = tab.rawValue
      item.image = NSImage(systemSymbolName: tab.symbol, accessibilityDescription: tab.title)
      addTabViewItem(item)
    }
    selectedTabViewItemIndex = selected.flatMap(newTabs.firstIndex(of:)) ?? 0
    updateTitle()
  }

  override func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
    super.tabView(tabView, didSelect: tabViewItem)
    updateTitle()
  }

  func updateTitle() {
    guard tabs.indices.contains(selectedTabViewItemIndex) else { return }
    view.window?.title = tabs[selectedTabViewItemIndex].title
  }
}

/// One settings pane: a grouped Form with one row shape per section so the
/// system draws and insets every separator the same way.
struct SettingsPane: View {
  @EnvironmentObject var store: LinkUIStore
  var tab: SettingsTab
  @State private var peerDraft: String?
  @State private var cameraExpanded = false
  private var s: LinkUIState { store.state }

  var body: some View {
    Form {
      switch tab {
      case .general: general
      case .display: display
      case .sound: sound
      case .bluetooth: bluetooth
      case .permissions: permissions
      case .advanced: advanced
      }
    }
    .formStyle(.grouped)
  }

  @ViewBuilder private var general: some View {
    Section {
      Picker("This Mac", selection: store.binding(\.role, LinkIntent.setRole)) {
        Text("Sends").tag(LinkRole.sender)
        Text("Displays").tag(LinkRole.receiver)
      }
      Toggle("Open at login", isOn: store.binding(\.launchAtLogin, LinkIntent.setLaunchAtLogin))
      Toggle("Show in menu bar", isOn: store.binding(\.showMenuBar, LinkIntent.setShowMenuBar))
    }
    if s.role == .receiver {
      Section("Standby") {
        Toggle(isOn: store.binding(\.receiver.monitorOnly, LinkIntent.setMonitorOnly)) {
          InfoLabel("Dedicated monitor", info: "The iMac is a display, not a computer: without the MacBook it goes back to a black screen and sleeps.")
        }
        LabeledContent("Panel sleep") {
          if s.receiver.panelSleepConfigured { Text("Configured") }
          else { Button("Set Up…") { store.send(.openLockScreenSettings) } }
        }
        LabeledContent("Black screen") {
          Button("Now") { store.send(.blackScreenNow) }.disabled(s.phase.isLive)
        }
      }
    }
    Section("Connection") {
      LabeledContent("Status", value: s.status.headline)
      LabeledContent("Thunderbolt address") { Text(s.localAddress ?? "No Thunderbolt link").textSelection(.enabled) }
      if let name = s.peerName, let address = s.peerAddress {
        LabeledContent(name) { Text(address).textSelection(.enabled) }
      }
    }
  }

  @ViewBuilder private var display: some View {
    Section {
      Picker("Quality", selection: store.binding(\.sender.videoProfileID, LinkIntent.setVideoProfile)) {
        ForEach(s.videoProfiles, id: \.id) { Text($0.label).tag($0.id) }
      }
      .disabled(s.phase == .changingQuality)
      Toggle("Reduce tearing", isOn: store.binding(\.sender.reduceTearing, LinkIntent.setReduceTearing))
      Toggle("Sync Night Shift", isOn: store.binding(\.sender.syncNightShift, LinkIntent.setSyncNightShift))
      Toggle("Sync True Tone", isOn: store.binding(\.sender.syncTrueTone, LinkIntent.setSyncTrueTone))
    }
    Section("Brightness") {
      Slider(value: store.binding(\.sender.brightness, LinkIntent.setBrightness)) { Text("Brightness") }
        .disabled(!s.sender.brightnessAvailable || s.sender.autoBrightness)
      if s.sender.autoBrightnessAvailable {
        Toggle("Automatic brightness", isOn: store.binding(\.sender.autoBrightness, LinkIntent.setAutoBrightness))
      }
      Toggle("Brightness keys", isOn: store.binding(\.sender.brightnessKeys, LinkIntent.setBrightnessKeys))
      if s.sender.brightnessKeys && s.permission(.accessibility) != .granted {
        LabeledContent("Accessibility") {
          Button("Allow…") { store.send(.requestPermission(.accessibility)) }
        }
      }
    }
  }

  @ViewBuilder private var sound: some View {
    Section("Sound") {
      componentRow(.audioDriver)
      Toggle(isOn: store.binding(\.sender.shareSpeakers, LinkIntent.setShareSpeakers)) {
        InfoLabel("Play on iMac speakers", info: "The MacBook's sound plays through the iMac.")
      }
      Toggle(isOn: store.binding(\.sender.shareMicrophone, LinkIntent.setShareMicrophone)) {
        InfoLabel("Use iMac mic", info: "The iMac's microphone shows up as an input on the MacBook.")
      }
    }
    Section {
      VStack(spacing: 0) {
        Button { cameraExpanded.toggle() } label: {
          HStack {
            Text("Camera")
            Spacer()
            Image(systemName: cameraExpanded ? "chevron.down" : "chevron.right")
              .font(.system(size: 10, weight: .semibold))
              .foregroundStyle(.secondary)
              .frame(width: 16)
          }
          .frame(minHeight: 18)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Camera")
        .accessibilityValue(cameraExpanded ? "Expanded" : "Collapsed")
        DisclosureReveal(expanded: cameraExpanded, height: 83) {
          VStack(spacing: 0) {
            Divider().frame(height: 1)
            componentRow(.cameraProvider).frame(minHeight: 36)
            Divider().frame(height: 1)
            Toggle(isOn: store.binding(\.sender.shareCamera, LinkIntent.setShareCamera)) {
              InfoLabel("Use iMac camera", info: "The iMac's camera shows up on the MacBook through OBS Virtual Camera.")
            }
            .toggleStyle(.switch)
            .frame(minHeight: 36)
          }
          .padding(.top, 9)
        }
      }
    } footer: {
      if s.remoteCameraDenied { Text("Camera is off on the iMac.").foregroundStyle(.secondary) }
    }
  }

  @ViewBuilder private var bluetooth: some View {
    Section {
      componentRow(.bluetoothHelper)
      Toggle("Speaker", isOn: store.binding(\.bluetooth.phase.isOn, LinkIntent.setBluetoothSpeaker))
        .disabled(s.component(.bluetoothHelper).isBusy)
      LabeledContent("Pairing") {
        Button(s.bluetooth.discoverableSeconds == nil ? "Pair Phone" : "Stop \(s.discoverableText ?? "")") {
          store.send(.setBluetoothDiscoverable(s.bluetooth.discoverableSeconds == nil))
        }.disabled(!s.bluetooth.phase.isOn)
      }
      Toggle(isOn: store.binding(\.bluetooth.volumeSync, LinkIntent.setBluetoothVolumeSync)) {
        Text("Phone controls volume")
        Text("Beta")
      }
    } footer: {
      if !s.component(.bluetoothHelper).isInstalled { Text(ComponentKind.bluetoothHelper.consent).foregroundStyle(.secondary) }
    }
  }

  @ViewBuilder private var permissions: some View {
    Section {
      ForEach(s.permissionsShown) { kind in
        LabeledContent(kind.title) { StatusAccessory(permission: kind) }
      }
    } footer: {
      if s.permission(.screenRecording) == .waitingForUser && s.role == .sender {
        DragAppTile().frame(maxWidth: .infinity).padding(.top, 4)
      }
    }
    if !s.componentsShown.isEmpty {
      Section("Helpers") { ForEach(s.componentsShown) { componentRow($0) } }
    }
  }

  @ViewBuilder private var advanced: some View {
    if s.role == .sender {
      Section("Connection") {
        TextField("Peer address", text: Binding(get: { peerDraft ?? s.manualPeer }, set: { peerDraft = $0 }), prompt: Text("Automatic"))
          .onSubmit { store.send(.setManualPeer(peerDraft ?? s.manualPeer)); peerDraft = nil }
      }
    }
    Section("Diagnostics") {
      LabeledContent("Version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "–")
      LabeledContent("Logs") { Button("Show Logs") { store.send(.showLogs) } }
      LabeledContent("Setup assistant") { Button("Run Again…") { store.send(.restartSetup) } }
    }
  }

  private func componentRow(_ c: ComponentKind) -> some View {
    LabeledContent(c.title) {
      HStack(spacing: 8) {
        StatusAccessory(component: c)
        if c == .bluetoothHelper && s.component(c).isInstalled {
          Menu { Button("Uninstall…", role: .destructive) { store.send(.uninstall(c)) } } label: { Image(systemName: "ellipsis.circle") }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        }
      }
    }
  }
}
