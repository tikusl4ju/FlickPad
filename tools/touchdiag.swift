// Logs raw HID values from the touch controller next to the mouse events
// macOS generates, for N seconds (default 60). Usage: touchdiag [seconds]
import Foundation
import IOKit.hid
import CoreGraphics

let duration: TimeInterval = Double(CommandLine.arguments.dropFirst().first ?? "60") ?? 60
var hidValues = 0
var mouseEvents = 0
var lastLog = Date()

func log(_ s: String) {
    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss.SSS"
    print("[\(f.string(from: Date()))] \(s)")
    fflush(stdout)
}

let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
let match: [String: Any] = [kIOHIDVendorIDKey: 0x457, kIOHIDProductIDKey: 0x819]
IOHIDManagerSetDeviceMatching(manager, match as CFDictionary)

IOHIDManagerRegisterInputValueCallback(manager, { _, _, _, value in
    let el = IOHIDValueGetElement(value)
    let page = IOHIDElementGetUsagePage(el)
    let usage = IOHIDElementGetUsage(el)
    let v = IOHIDValueGetIntegerValue(value)
    hidValues += 1
    if (page == 0x01 && (usage == 0x30 || usage == 0x31)) || (page == 0x0D && usage == 0x42) {
        log("HID page=0x\(String(page, radix: 16)) usage=0x\(String(usage, radix: 16)) value=\(v)")
    }
}, nil)

IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
let openResult = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
log("IOHIDManagerOpen result=0x\(String(UInt32(bitPattern: openResult), radix: 16))")
if let devices = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice> {
    log("matched devices=\(devices.count)")
}

let mask: CGEventMask =
    (1 << CGEventType.leftMouseDown.rawValue) |
    (1 << CGEventType.leftMouseUp.rawValue) |
    (1 << CGEventType.leftMouseDragged.rawValue) |
    (1 << CGEventType.mouseMoved.rawValue)

let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                            eventsOfInterest: mask, callback: { _, type, event, _ in
    mouseEvents += 1
    let loc = event.location
    let pid = event.getIntegerValueField(.eventSourceUnixProcessID)
    let src = String(UInt64(bitPattern: event.getIntegerValueField(CGEventField(rawValue: 87)!)), radix: 16)
    if type != .mouseMoved || Date().timeIntervalSince(lastLog) > 0.25 {
        lastLog = Date()
        log("CG \(type.rawValue) loc=(\(Int(loc.x)),\(Int(loc.y))) srcPID=\(pid) sender=0x\(src)")
    }
    return Unmanaged.passUnretained(event)
}, userInfo: nil)

if let tap {
    let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
    CFRunLoopAddSource(CFRunLoopGetCurrent(), src, .commonModes)
    CGEvent.tapEnable(tap: tap, enable: true)
    log("event tap ok")
} else {
    log("event tap FAILED (no Accessibility/Input Monitoring for this process)")
}

log("listening for \(Int(duration))s - tap the Verbatim now")
CFRunLoopRunInMode(.defaultMode, duration, false)
log("done hidValues=\(hidValues) mouseEvents=\(mouseEvents)")
