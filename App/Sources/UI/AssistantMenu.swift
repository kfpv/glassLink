import SwiftUI

/// Control Center–style menu bar panel. Rows are 34 pt with 12 pt insets.
struct AssistantMenuView: View {
  @EnvironmentObject var store: LinkUIStore
  @State private var showDetails = false
  private var s: LinkUIState { store.state }
  private let inset: CGFloat = 12

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      header.padding(.horizontal, inset).padding(.top, 4).padding(.bottom, 2)
      if !s.setupCompleted {
        group { row { Text("Setup"); Spacer(); link("Continue") { store.send(.restartSetup) } } }
      }
      if s.role == .sender { senderBody } else { receiverBody }
      footer.padding(.horizontal, inset).padding(.top, 2)
    }
    .padding(12)
    .frame(width: 320)
  }

  // MARK: Building blocks

  private func group<C: View>(@ViewBuilder _ content: () -> C) -> some View {
    VStack(spacing: 0, content: content).surface(10)
  }
  private func row<C: View>(@ViewBuilder _ content: () -> C) -> some View {
    HStack(spacing: 8, content: content).font(.system(size: 13)).padding(.horizontal, inset).frame(height: 34)
  }
  private var separator: some View { Divider().padding(.leading, inset) }
  private func toggle(_ binding: Binding<Bool>) -> some View {
    Toggle("", isOn: binding).labelsHidden().toggleStyle(.switch).controlSize(.mini)
  }
  private func link(_ title: String, _ action: @escaping () -> Void) -> some View {
    Button(title, action: action).buttonStyle(.link).font(.system(size: 12))
  }

  private var header: some View {
    let st = s.status
    return HStack(spacing: 8) {
      PulseDot(tone: st.tone)
      Text(st.headline).font(.system(size: 13, weight: .semibold))
      Spacer(minLength: 0)
      if let action = st.action {
        Button(action.title) { store.send(action.intent) }.controlSize(.small)
      } else if let d = s.sessionDuration {
        Text(d).font(.system(size: 12)).monospacedDigit().foregroundStyle(.secondary)
      } else if !st.detail.isEmpty {
        Text(st.detail).font(.system(size: 12)).foregroundStyle(.secondary)
      }
    }
  }

  // MARK: Sender

  @ViewBuilder private var senderBody: some View {
    group {
      row {
        Text("Quality")
        Spacer()
        Picker("", selection: store.binding(\.sender.videoProfileID, LinkIntent.setVideoProfile)) {
          ForEach(s.videoProfiles, id: \.id) { Text($0.label).tag($0.id) }
        }
        .labelsHidden().pickerStyle(.menu).controlSize(.small).fixedSize()
        .disabled(s.phase == .changingQuality)
      }
      separator
      row { Text("Reduce tearing"); Spacer(); toggle(store.binding(\.sender.reduceTearing, LinkIntent.setReduceTearing)) }
      separator
      row {
        Image(systemName: "sun.min").foregroundStyle(.secondary)
        Slider(value: store.binding(\.sender.brightness, LinkIntent.setBrightness)).controlSize(.mini)
          .disabled(!s.sender.brightnessAvailable || s.sender.autoBrightness)
        Image(systemName: "sun.max").foregroundStyle(.secondary)
      }
    }
    HStack(spacing: 8) {
      tile("Sound", "speaker.wave.2.fill", on: s.sender.shareSpeakers, sub: subtitle(.audioDriver, s.sender.shareSpeakers, "iMac")) {
        store.send(.setShareSpeakers(!s.sender.shareSpeakers))
      }
      tile("iMac Mic", "mic.fill", on: s.sender.shareMicrophone,
           sub: subtitle(.audioDriver, s.sender.shareMicrophone, s.sender.microphoneInUse ? "In use" : "On")) {
        store.send(.setShareMicrophone(!s.sender.shareMicrophone))
      }
      tile("iMac Cam", "video.fill", on: s.sender.shareCamera,
           sub: subtitle(.cameraProvider, s.sender.shareCamera, s.sender.cameraInUse ? "In use" : "On")) {
        store.send(.setShareCamera(!s.sender.shareCamera))
      }
    }
    if s.phase == .connected { performance }
  }

  private func subtitle(_ c: ComponentKind, _ on: Bool, _ onText: String) -> String {
    switch s.component(c) {
    case .installed: on ? onText : "Off"
    case .working: "Installing…"
    case .attention: "Finish setup"
    default: "Set up"
    }
  }

  private func metric(_ key: String) -> Double { s.metrics[key] ?? 0 }

  private var performance: some View {
    group {
      Button { showDetails.toggle() } label: {
        row {
          Text(String(format: "%.0f ms", metric("median_ms"))).monospacedDigit()
          Text(String(format: "%.0f fps", metric("update_fps"))).monospacedDigit().foregroundStyle(.secondary)
          Spacer()
          Sparkline(values: s.latencyHistory, fill: false).frame(width: 64, height: 14)
          Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(.tertiary)
            .rotationEffect(.degrees(showDetails ? 90 : 0))
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityValue(showDetails ? "Expanded" : "Collapsed")
      DisclosureReveal(expanded: showDetails, height: 87) {
        VStack(spacing: 0) {
          separator.frame(height: 1)
          VStack(alignment: .leading, spacing: 8) {
            Sparkline(values: s.latencyHistory).frame(height: 40)
            HStack(spacing: 16) {
              ForEach([("p95", "p95_ms"), ("p99", "p99_ms"), ("max", "max_ms")], id: \.0) { label, key in
                HStack(spacing: 4) {
                  Text(label).foregroundStyle(.secondary)
                  Text(String(format: "%.0f ms", metric(key))).monospacedDigit()
                }.font(.system(size: 11))
              }
            }
            .frame(height: 14)
          }
          .padding(inset)
        }
      }
    }
  }

  // MARK: Receiver

  @ViewBuilder private var receiverBody: some View {
    group {
      row { InfoLabel("Dedicated monitor", info: "The iMac is a display, not a computer: without the MacBook it goes back to a black screen and sleeps."); Spacer(); toggle(store.binding(\.receiver.monitorOnly, LinkIntent.setMonitorOnly)) }
      DisclosureReveal(expanded: s.receiver.monitorOnly && !s.receiver.panelSleepConfigured, height: 35) {
        VStack(spacing: 0) {
          separator.frame(height: 1)
          row { Text("Panel sleep"); Spacer(); link("Set Up") { store.send(.openLockScreenSettings) } }
        }
      }
      separator
      row { Text("Black screen"); Spacer(); link("Now") { store.send(.blackScreenNow) }.disabled(s.phase.isLive) }
    }
    if s.bluetooth.supported { bluetoothGroup }
  }

  private var bluetoothGroup: some View {
    let bt = s.bluetooth, helper = s.component(.bluetoothHelper)
    return group {
      row {
        Text("Bluetooth speaker")
        Spacer()
        Text(bluetoothSubtitle).foregroundStyle(.secondary).font(.system(size: 12)).lineLimit(1)
        if helper.isBusy { ProgressView().controlSize(.mini) }
        else { toggle(store.binding(\.bluetooth.phase.isOn, LinkIntent.setBluetoothSpeaker)) }
      }
      if !helper.isInstalled && !helper.isBusy {
        Text(ComponentKind.bluetoothHelper.consent).font(.system(size: 11)).foregroundStyle(.secondary)
          .padding(.horizontal, inset).padding(.bottom, 8).frame(maxWidth: .infinity, alignment: .leading)
      }
      DisclosureReveal(expanded: bt.phase.isOn, height: 35) {
        VStack(spacing: 0) {
          separator.frame(height: 1)
          row {
            Text("Pair phone")
            Spacer()
            link(bt.discoverableSeconds == nil ? "Start" : "Stop \(s.discoverableText ?? "")") {
              store.send(.setBluetoothDiscoverable(bt.discoverableSeconds == nil))
            }.monospacedDigit()
          }
        }
      }
    }
  }
  private var bluetoothSubtitle: String {
    switch s.component(.bluetoothHelper) {
    case .working(let text), .attention(let text): return text
    default: break
    }
    switch s.bluetooth.phase {
    case .waiting: return "Waiting…"
    case .failed: return "Failed"
    default: return ""
    }
  }

  // MARK: Pieces

  private var footer: some View {
    HStack {
      Button { store.send(.openSettings) } label: { HStack(spacing: 6) { Text("Settings"); KeyCap("⌘,") } }
        .buttonStyle(.plain).keyboardShortcut(",", modifiers: .command)
      Spacer()
      Button { store.send(.quit) } label: { HStack(spacing: 6) { Text("Quit"); KeyCap("⌘Q") } }
        .buttonStyle(.plain).keyboardShortcut("q", modifiers: .command)
    }
    .font(.system(size: 12)).foregroundStyle(.secondary)
  }

  /// Control Center tile: a round glyph that fills when on.
  private func tile(_ title: String, _ symbol: String, on: Bool, sub: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      VStack(alignment: .leading, spacing: 8) {
        Image(systemName: symbol).font(.system(size: 13, weight: .medium))
          .foregroundStyle(on ? Color(nsColor: .alternateSelectedControlTextColor) : .primary)
          .frame(width: 28, height: 28)
          .background(Circle().fill(on ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.quaternary)))
        VStack(alignment: .leading, spacing: 1) {
          Text(title).font(.system(size: 12, weight: .medium))
          Text(sub).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
        }
      }
      .padding(inset)
      .frame(maxWidth: .infinity, alignment: .leading)
      .surface(10)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
  }
}
