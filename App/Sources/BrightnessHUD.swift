import AppKit

// Brightness pop-up on the iMac's virtual display, so it is captured and streamed with the desktop.
// macOS 13-15: the system OSD via OSD.framework's private OSDManager (same call MonitorControl uses).
// macOS 26+: OSDManager draws nothing and OSDUIHelper only draws the old centred square, while the
// keys show a glass pill top-right under the menu bar; draw that pill ourselves.
enum BrightnessHUD {
  private static let glassInset: CGFloat = 16
  private static var panel: NSPanel?
  private static var bar: Bar?
  private static var fade: DispatchWorkItem?

  static func show(_ level: Double) {
    guard let screen = NSScreen.screens.first(where: { $0.localizedName == "glassLink" }) else { return }
    let level = min(1, max(0, level))
    if ProcessInfo.processInfo.operatingSystemVersion.majorVersion < 26 {
      guard let display = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32,
        dlopen("/System/Library/PrivateFrameworks/OSD.framework/OSD", RTLD_LAZY) != nil,
        let type = NSClassFromString("OSDManager") as? NSObject.Type,
        let manager = type.perform(NSSelectorFromString("sharedManager"))?.takeUnretainedValue() else { return }
      typealias Show = @convention(c) (AnyObject, Selector, Int64, UInt32, UInt32, UInt32, UInt32, UInt32, Bool) -> Void
      let selector = NSSelectorFromString("showImage:onDisplayID:priority:msecUntilFade:filledChiclets:totalChiclets:locked:")
      guard let method = class_getMethodImplementation(object_getClass(manager), selector) else { return }
      unsafeBitCast(method, to: Show.self)(manager, selector, 1, display, 0x1F4, 1000, UInt32((level * 16).rounded()), 16, false)
      return
    }
    let panel = self.panel ?? makePanel()
    bar?.level = level
    let size = panel.frame.size
    panel.setFrameOrigin(NSPoint(x: screen.frame.maxX - size.width - 10 + glassInset,
                                 y: screen.visibleFrame.maxY - size.height - 11 + glassInset))
    fade?.cancel()
    panel.alphaValue = 1
    panel.orderFrontRegardless()
    let work = DispatchWorkItem {
      NSAnimationContext.runAnimationGroup({ $0.duration = 0.35; panel.animator().alphaValue = 0 },
        completionHandler: { if panel.alphaValue == 0 { panel.orderOut(nil) } })
    }
    fade = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
  }

  private static func makePanel() -> NSPanel {
    let frame = NSRect(x: 0, y: 0, width: 308, height: 64)
    let glassFrame = frame.offsetBy(dx: glassInset, dy: glassInset)
    let panelFrame = glassFrame.insetBy(dx: -glassInset, dy: -glassInset)
    let panel = NSPanel(contentRect: panelFrame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    panel.level = .screenSaver
    panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = false
    panel.ignoresMouseEvents = true; panel.isReleasedWhenClosed = false
    panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
    panel.appearance = NSAppearance(named: .darkAqua)
    let content = NSView(frame: frame)
    let icon = NSImageView(frame: NSRect(x: 19, y: 15, width: 34, height: 34))
    icon.image = NSImage(systemSymbolName: "sun.max.fill", accessibilityDescription: nil)?
      .withSymbolConfiguration(.init(pointSize: 24, weight: .semibold))
    icon.contentTintColor = .white
    let bar = Bar(frame: NSRect(x: 63, y: 30.5, width: 214, height: 3))
    content.addSubview(icon); content.addSubview(bar)
    if #available(macOS 26.0, *) {
      let glass = NSGlassEffectView(frame: glassFrame)
      glass.cornerRadius = frame.height / 2
      glass.contentView = content
      let canvas = NSView(frame: panelFrame)
      canvas.addSubview(glass)
      panel.contentView = canvas
    }
    self.panel = panel; self.bar = bar
    return panel
  }

  private final class Bar: NSView {
    var level = 0.0 { didSet { needsDisplay = true } }
    override func draw(_ dirtyRect: NSRect) {
      let gap: CGFloat = 1, count = 16
      let width = (bounds.width - gap * CGFloat(count - 1)) / CGFloat(count)
      for index in 0..<count {
        let cell = NSRect(x: CGFloat(index) * (width + gap), y: 0, width: width, height: bounds.height)
        NSColor.white.withAlphaComponent(Double(index) < (level * 16).rounded() ? 1 : 0.35).setFill()
        NSBezierPath(roundedRect: cell, xRadius: 1, yRadius: 1).fill()
      }
    }
  }
}
