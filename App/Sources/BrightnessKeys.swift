import AppKit
import ApplicationServices

// Route native brightness keys to the iMac when the pointer is on its virtual display.
// A CGVirtualDisplay has no supported backlight interface for the macOS Displays slider.
final class BrightnessKeys {
  private var tap: CFMachPort?
  private var source: CFRunLoopSource?
  var onStep: ((Double) -> Void)?
  var connected = false
  private(set) var available = false
  func start(requestPermission: Bool = false) {
    guard tap == nil else { return }
    if requestPermission {
      let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
      _ = AXIsProcessTrustedWithOptions(options)
    }
    guard AXIsProcessTrusted() else { available = false; return }
    let type = CGEventType(rawValue: 14)!
    tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
      eventsOfInterest: CGEventMask(1) << type.rawValue, callback: { _, type, event, refcon in
        guard let refcon else { return Unmanaged.passUnretained(event) }
        let instance = Unmanaged<BrightnessKeys>.fromOpaque(refcon).takeUnretainedValue()
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
          if let tap = instance.tap { CGEvent.tapEnable(tap: tap, enable: true) }; return Unmanaged.passUnretained(event)
        }
        guard instance.connected, let native = NSEvent(cgEvent: event), native.type == .systemDefined, native.subtype.rawValue == 8 else { return Unmanaged.passUnretained(event) }
        let key = (native.data1 >> 16) & 0xffff
        guard key == 2 || key == 3, NSScreen.screens.contains(where: { $0.localizedName == "glassLink" && NSMouseInRect(NSEvent.mouseLocation,$0.frame,false) }) else { return Unmanaged.passUnretained(event) }
        if (native.data1 >> 8) & 0xff == 0xA { instance.onStep?(key == 2 ? 1.0/16 : -1.0/16) }
        return nil
      }, userInfo: Unmanaged.passUnretained(self).toOpaque())
    guard let tap else { available = false; return }
    source = CFMachPortCreateRunLoopSource(nil,tap,0)
    if let source { CFRunLoopAddSource(CFRunLoopGetMain(),source,.commonModes) }
    CGEvent.tapEnable(tap: tap,enable: true); available = true
  }
  func stop() {
    if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(),source,.commonModes) }
    source = nil
    if let tap { CGEvent.tapEnable(tap: tap,enable: false); CFMachPortInvalidate(tap) }
    tap = nil; available = false; connected = false
  }
}
