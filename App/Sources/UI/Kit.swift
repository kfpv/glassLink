import AppKit
import SwiftUI

// Small design kit: SF only, system semantic colours and the user’s accent colour.

extension Animation { static let uiSpring = Animation.spring(response: 0.38, dampingFraction: 0.86) }

/// Lays out each intermediate height so the containing Form or popover grows
/// with the content as it is revealed.
struct DisclosureReveal<Content: View>: View {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var visibleHeight: CGFloat
  var expanded: Bool
  var height: CGFloat
  @ViewBuilder var content: () -> Content

  init(expanded: Bool, height: CGFloat, @ViewBuilder content: @escaping () -> Content) {
    self.expanded = expanded
    self.height = height
    self.content = content
    _visibleHeight = State(initialValue: expanded ? height : 0)
  }

  var body: some View {
    content()
      .fixedSize(horizontal: false, vertical: true)
      .frame(height: visibleHeight, alignment: .top)
      .clipped()
      .allowsHitTesting(expanded && visibleHeight == height)
      .accessibilityHidden(!expanded || visibleHeight < height)
      .task(id: expanded) { @MainActor in
        let target = expanded ? height : 0
        let initial = visibleHeight
        guard initial != target else { return }
        guard !reduceMotion else { visibleHeight = target; return }
        let start = ProcessInfo.processInfo.systemUptime
        let duration = 0.2 * Double(abs(target - initial) / height)
        while !Task.isCancelled {
          let progress = min(1, (ProcessInfo.processInfo.systemUptime - start) / duration)
          let eased = progress * progress * (3 - 2 * progress)
          visibleHeight = progress == 1 ? target : initial + (target - initial) * eased
          guard progress < 1 else { return }
          try? await Task.sleep(nanoseconds: 16_666_667)
        }
      }
  }
}

struct SurfaceModifier: ViewModifier {
  var radius: CGFloat
  func body(content: Content) -> some View {
    content
      .background(RoundedRectangle(cornerRadius: radius, style: .continuous).fill(Color(nsColor: .controlBackgroundColor)))
      .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5))
  }
}

extension View {
  func surface(_ radius: CGFloat = 12) -> some View { modifier(SurfaceModifier(radius: radius)) }
}

struct KeyCap: View {
  var text: String
  init(_ text: String) { self.text = text }
  var body: some View {
    Text(text)
      .font(.system(size: 10, weight: .semibold))
      .padding(.horizontal, 5).frame(minWidth: 18, minHeight: 17)
      .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(.quaternary))
      .foregroundStyle(.secondary)
  }
}

struct GlyphTile: View {
  var symbol: String
  var size: CGFloat = 28
  init(_ symbol: String, size: CGFloat = 28) { self.symbol = symbol; self.size = size }
  var body: some View {
    RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
      .fill(Color.accentColor.opacity(0.15))
      .overlay(Image(systemName: symbol).font(.system(size: size * 0.46)).foregroundStyle(Color.accentColor))
      .frame(width: size, height: size)
  }
}

/// Icon tile + title + trailing control.
struct KitRow<Trailing: View>: View {
  var title: String
  var symbol: String
  var trailing: Trailing
  @State private var hover = false
  var info: String?
  init(_ title: String, symbol: String, info: String? = nil, @ViewBuilder trailing: () -> Trailing) {
    self.title = title; self.symbol = symbol; self.info = info; self.trailing = trailing()
  }
  var body: some View {
    HStack(spacing: 11) {
      GlyphTile(symbol, size: 24)
      InfoLabel(title, info: info).font(.system(size: 13, weight: .medium)).lineLimit(1).fixedSize()
      Spacer(minLength: 8)
      trailing
    }
    .padding(.horizontal, 10).frame(height: 40)
    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(hover ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear)))
    .onHover { hover = $0 }
  }
}

/// A title with a faint dotted underline; hovering it shows a one-line explanation.
struct InfoLabel: View {
  var title: String
  var info: String?
  @State private var hovering = false
  @State private var shown = false
  init(_ title: String, info: String?) { self.title = title; self.info = info }
  var body: some View {
    if let info {
      Text(title)
        .underline(true, pattern: .dot, color: Color.secondary.opacity(0.35))
        .onHover { inside in
          hovering = inside
          if inside { DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { if hovering { shown = true } } }
          else { shown = false }
        }
        .onTapGesture { shown.toggle() }
        // Opens to the side so it never covers the row under the pointer. The text
        // height is measured up front: macOS 13 popovers otherwise size to one line.
        .popover(isPresented: $shown, arrowEdge: .trailing) {
          Text(info).font(.system(size: 12)).frame(width: 230, height: Self.height(info, width: 230), alignment: .topLeading).padding(12)
        }
        .accessibilityHint(info)
    } else {
      Text(title)
    }
  }
}

extension InfoLabel {
  static func height(_ text: String, width: CGFloat) -> CGFloat {
    let rect = (text as NSString).boundingRect(with: NSSize(width: width, height: 1000), options: [.usesLineFragmentOrigin, .usesFontLeading],
                                               attributes: [.font: NSFont.systemFont(ofSize: 12)])
    return ceil(rect.height) + 2
  }
}

/// Green check in a soft halo: pops in, and the outer ring ripples out once.
struct ConnectedSeal: View {
  @State private var shown = false
  var body: some View {
    ZStack {
      Circle().fill(Color.green.opacity(0.12)).frame(width: 112, height: 112)
        .scaleEffect(shown ? 1 : 0.6)
      Circle().strokeBorder(Color.green.opacity(0.35), lineWidth: 1).frame(width: 112, height: 112)
        .scaleEffect(shown ? 1.35 : 1).opacity(shown ? 0 : 1)
        .animation(.easeOut(duration: 1.1).delay(0.2), value: shown)
      Image(systemName: "checkmark.circle.fill").font(.system(size: 60))
        .foregroundStyle(.white, .green)
        .scaleEffect(shown ? 1 : 0.3).opacity(shown ? 1 : 0)
    }
    .frame(width: 140, height: 140)
    .animation(.spring(response: 0.45, dampingFraction: 0.6), value: shown)
    .onAppear { shown = true }
  }
}

struct PulseDot: View {
  var tone: StatusTone
  @State private var on = false
  var body: some View {
    let pulsing = on && tone == .progress
    Circle().fill(tone.color).frame(width: 7, height: 7)
      .background(Circle().fill(tone.color.opacity(0.35)).scaleEffect(pulsing ? 2.2 : 1).opacity(pulsing ? 0 : 1))
      .onAppear { withAnimation(.easeOut(duration: 1.2).repeatForever(autoreverses: false)) { on = true } }
  }
}

struct Sparkline: View {
  var values: [Double]
  var fill = true
  var body: some View {
    GeometryReader { geo in
      let lo = (values.min() ?? 0) - 2, hi = (values.max() ?? 1) + 2
      let points = values.enumerated().map { i, v in
        CGPoint(x: geo.size.width * CGFloat(i) / CGFloat(max(1, values.count - 1)),
                y: geo.size.height * (1 - CGFloat((v - lo) / max(0.001, hi - lo))))
      }
      ZStack {
        if fill, let first = points.first, let last = points.last {
          Path { p in
            p.move(to: CGPoint(x: first.x, y: geo.size.height)); points.forEach { p.addLine(to: $0) }
            p.addLine(to: CGPoint(x: last.x, y: geo.size.height))
          }.fill(LinearGradient(colors: [Color.accentColor.opacity(0.28), Color.accentColor.opacity(0)], startPoint: .top, endPoint: .bottom))
        }
        Path { p in
          guard let first = points.first else { return }
          p.move(to: first); points.dropFirst().forEach { p.addLine(to: $0) }
        }.stroke(Color.accentColor, style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
      }
    }
  }
}

/// Status of a permission or component plus the button that resolves it.
struct StatusAccessory: View {
  @EnvironmentObject var store: LinkUIStore
  var permission: PermissionKind?
  var component: ComponentKind?
  private var s: LinkUIState { store.state }
  var body: some View {
    if let permission {
      switch s.permission(permission) {
      case .granted: check
      case .waitingForUser: ProgressView().controlSize(.small)
      case .denied: button(permission == .screenRecording ? "Open Settings" : "Settings", .requestPermission(permission))
      case .notDetermined: button("Allow", .requestPermission(permission))
      }
    } else if let component {
      switch s.component(component) {
      case .installed: check
      case .working(let text): HStack(spacing: 6) { ProgressView().controlSize(.small); note(text) }
      case .attention(let text): note(text); button(component == .cameraProvider ? "Open OBS" : "Retry", .install(component))
      case .unsupported(let text): note(text)
      case .notInstalled: button(component == .cameraProvider ? "Set Up" : "Install", .install(component))
      }
    }
  }
  private var check: some View {
    Image(systemName: "checkmark.circle.fill").font(.system(size: 15)).foregroundStyle(Color.accentColor)
  }
  private func note(_ text: String) -> some View { Text(text).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1) }
  private func button(_ title: String, _ intent: LinkIntent) -> some View {
    Button(title) { store.send(intent) }.controlSize(.small)
  }
}

/// The real app icon, draggable into System Settings → Screen Recording.
struct DragAppTile: View {
  var body: some View {
    HStack(spacing: 12) {
      DraggableAppIcon().frame(width: 40, height: 40)
      VStack(alignment: .leading, spacing: 3) {
        Text("glassLink").font(.system(size: 13, weight: .medium))
        Text("Drag into the list").font(.system(size: 11)).foregroundStyle(.secondary)
      }
      Spacer(minLength: 0)
      Image(systemName: "hand.draw.fill").foregroundStyle(.secondary)
    }
    .padding(12)
    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
      .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [4, 3])).foregroundStyle(.secondary.opacity(0.5)))
    .frame(maxWidth: 300)
  }
}

private struct DraggableAppIcon: NSViewRepresentable {
  final class View: NSImageView, NSDraggingSource {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func mouseDown(with event: NSEvent) {}
    override func mouseDragged(with event: NSEvent) {
      let item = NSDraggingItem(pasteboardWriter: Bundle.main.bundleURL as NSURL)
      item.setDraggingFrame(bounds, contents: image)
      beginDraggingSession(with: [item], event: event, source: self).animatesToStartingPositionsOnCancelOrFail = true
    }
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }
  }
  func makeNSView(context: Context) -> View {
    let view = View()
    view.image = NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath)
    view.imageScaling = .scaleProportionallyUpOrDown
    view.setAccessibilityLabel("Drag glassLink into Screen Recording")
    return view
  }
  func updateNSView(_ view: View, context: Context) {}
}

// MARK: Devices

enum CableState { case absent, idle, faulty, streaming }

/// MacBook — link — iMac, drawn with thin SF Symbols and a hairline.
struct LinkDiagram: View {
  var cable: CableState
  var body: some View {
    HStack(alignment: .bottom, spacing: 18) {
      glyph("laptopcomputer", 44)
      TimelineView(.animation(minimumInterval: 1 / 30, paused: cable != .streaming)) { context in
        let t = context.date.timeIntervalSinceReferenceDate
        Canvas { g, size in
          let y = size.height / 2
          var line = Path(); line.move(to: CGPoint(x: 0, y: y)); line.addLine(to: CGPoint(x: size.width, y: y))
          switch cable {
          case .absent: g.stroke(line, with: .color(Color(nsColor: .tertiaryLabelColor)), style: StrokeStyle(lineWidth: 1, lineCap: .round, dash: [1, 4]))
          case .faulty: g.stroke(line, with: .color(StatusTone.critical.color), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
          case .idle, .streaming: g.stroke(line, with: .color(Color(nsColor: .separatorColor)), lineWidth: 1)
          }
          if cable == .streaming {
            let x = size.width * CGFloat((t * 0.6).truncatingRemainder(dividingBy: 1))
            g.fill(Path(ellipseIn: CGRect(x: x - 2.5, y: y - 2.5, width: 5, height: 5)), with: .color(.accentColor))
          }
        }
      }
      .frame(width: 90, height: 6).padding(.bottom, 4)
      glyph("desktopcomputer", 52)
    }
  }
  private func glyph(_ symbol: String, _ size: CGFloat) -> some View {
    Image(systemName: symbol).font(.system(size: size, weight: .thin)).foregroundStyle(.primary)
  }
}
