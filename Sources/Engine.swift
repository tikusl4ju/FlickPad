import AppKit
import CoreGraphics
import ApplicationServices
import IOKit
import IOKit.hid

// Redirects pointer events from the SiS touch controller (which macOS maps
// onto the main display) to the same relative position on the target display,
// and turns them into iPad-style gestures.

let touchVendorID = 0x457
let touchProductID = 0x819
let senderIDField = CGEventField(rawValue: 87)!
let selfTestTag: Int64 = 0x7655
let syntheticTag: Int64 = 0x7656
let tapSlop: CGFloat = 8
let minMomentumSpeed: CGFloat = 60

var prefs: Prefs { Prefs.shared }

func log(_ s: String) {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
    print("[\(f.string(from: Date()))] \(s)")
    fflush(stdout)
}

// launchd restarts us until we are trusted, so each permission prompt is shown
// only once per build. Returns true the first time it is asked for `name`.
func firstPromptThisBuild(_ name: String) -> Bool {
    let exePath = Bundle.main.executablePath ?? CommandLine.arguments[0]
    let buildStamp = ((try? FileManager.default.attributesOfItem(atPath: exePath))?[.modificationDate] as? Date)
        .map { "\($0.timeIntervalSince1970)" } ?? ""
    let marker = "/tmp/flickpad.prompted-\(name)"
    if (try? String(contentsOfFile: marker, encoding: .utf8)) == buildStamp { return false }
    try? buildStamp.write(toFile: marker, atomically: true, encoding: .utf8)
    return true
}

// MARK: - Devices and displays

var touchSenderIDs = Set<UInt64>()

func refreshTouchSenderIDs() {
    var ids = Set<UInt64>()
    let match = IOServiceMatching("IOHIDEventService") as NSMutableDictionary
    match[kIOHIDVendorIDKey] = touchVendorID
    match[kIOHIDProductIDKey] = touchProductID
    var iter: io_iterator_t = 0
    if IOServiceGetMatchingServices(kIOMainPortDefault, match, &iter) == KERN_SUCCESS {
        var service = IOIteratorNext(iter)
        while service != 0 {
            var id: UInt64 = 0
            if IORegistryEntryGetRegistryEntryID(service, &id) == KERN_SUCCESS { ids.insert(id) }
            IOObjectRelease(service)
            service = IOIteratorNext(iter)
        }
        IOObjectRelease(iter)
    }
    touchSenderIDs = ids
    log("touch sender ids: \(ids.map { "0x" + String($0, radix: 16) })")
}

struct DisplayInfo: Identifiable, Hashable {
    let id: CGDirectDisplayID
    let uuid: String
    let name: String
    let bounds: CGRect
    var isMain: Bool { id == CGMainDisplayID() }
}

func activeDisplays() -> [DisplayInfo] {
    var count: UInt32 = 0
    CGGetActiveDisplayList(0, nil, &count)
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
    CGGetActiveDisplayList(count, &ids, &count)
    let names = Dictionary(NSScreen.screens.compactMap { s -> (CGDirectDisplayID, String)? in
        guard let n = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
        return (n.uint32Value, s.localizedName)
    }, uniquingKeysWith: { a, _ in a })
    return ids.compactMap { d in
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(d)?.takeRetainedValue(),
              let str = CFUUIDCreateString(nil, uuid) as String? else { return nil }
        return DisplayInfo(id: d, uuid: str, name: names[d] ?? "Display \(d)", bounds: CGDisplayBounds(d))
    }
}

var mainBounds = CGRect.zero
var targetDisplay: DisplayInfo?
var targetBounds: CGRect? { targetDisplay?.bounds }

func refreshDisplays() {
    mainBounds = CGDisplayBounds(CGMainDisplayID())
    targetDisplay = activeDisplays().first {
        $0.uuid.caseInsensitiveCompare(prefs.targetDisplayUUID) == .orderedSame && !$0.isMain
    }
    log("main=\(mainBounds) target=\(targetBounds.map { "\($0)" } ?? "not connected")")
}

func remap(_ p: CGPoint) -> CGPoint? {
    guard let t = targetBounds, mainBounds.width > 0, mainBounds.height > 0 else { return nil }
    // Button events reuse the cursor position, which an earlier move already redirected.
    if t.contains(p) { return nil }
    let rx = Double((p.x - mainBounds.minX) / mainBounds.width)
    let ry = Double((p.y - mainBounds.minY) / mainBounds.height)
    let (fx, fy) = prefs.calibration.apply(rx, ry)
    return CGPoint(x: t.minX + CGFloat(min(max(fx, 0), 1)) * (t.width - 1),
                   y: t.minY + CGFloat(min(max(fy, 0), 1)) * (t.height - 1))
}

// MARK: - Gestures
// A one-finger drag scrolls (with momentum on release), a tap clicks,
// and press-and-hold falls back to a normal mouse drag.

enum Gesture { case idle, pending, scrolling, dragging }
var gesture = Gesture.idle
var downEvent: CGEvent?
var startPoint = CGPoint.zero
var lastPoint = CGPoint.zero
var lockedAxis: (x: Bool, y: Bool) = (true, true)
var samples: [(t: TimeInterval, p: CGPoint)] = []
var tapStopsMomentum = false
var longPressTimer: Timer?
var momentumTimer: Timer?
var velocity = CGVector.zero
var scrollRemainder = CGVector.zero

// While a control in one of our own windows tracks a synthesized press, the main
// run loop runs in event-tracking mode; touch input and timers must keep running
// there or the release never arrives.
func commonTimer(_ interval: TimeInterval, repeats: Bool, _ block: @escaping (Timer) -> Void) -> Timer {
    let t = Timer(timeInterval: interval, repeats: repeats, block: block)
    RunLoop.main.add(t, forMode: .common)
    return t
}

// Web pages see these deltas as movementX/Y, and some video players drag their
// seek bar by them instead of by the pointer position.
var lastPostedMouse: CGPoint?

func post(_ e: CGEvent) {
    e.setIntegerValueField(.eventSourceUserData, value: syntheticTag)
    switch e.type {
    case .mouseMoved, .leftMouseDragged, .rightMouseDragged:
        if let last = lastPostedMouse {
            e.setIntegerValueField(.mouseEventDeltaX, value: Int64((e.location.x - last.x).rounded()))
            e.setIntegerValueField(.mouseEventDeltaY, value: Int64((e.location.y - last.y).rounded()))
        }
        lastPostedMouse = e.location
    case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp:
        lastPostedMouse = e.location
    default:
        break
    }
    e.post(tap: .cghidEventTap)
}

func postScroll(_ delta: CGVector, phase: Int64, momentum: Int64) {
    let fx = delta.dx + scrollRemainder.dx, fy = delta.dy + scrollRemainder.dy
    let dx = fx.rounded(), dy = fy.rounded()
    scrollRemainder = CGVector(dx: fx - dx, dy: fy - dy)
    guard let e = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                          wheel1: Int32(dy), wheel2: Int32(dx), wheel3: 0) else { return }
    e.location = startPoint
    e.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
    e.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(dy))
    e.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: Int64(dx))
    e.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: Double(dy))
    e.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: Double(dx))
    e.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
    e.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum)
    post(e)
}

func stopMomentum() {
    guard let t = momentumTimer else { return }
    t.invalidate()
    momentumTimer = nil
    postScroll(.zero, phase: 0, momentum: 3)
}

func startMomentum() {
    let speed = hypot(velocity.dx, velocity.dy)
    guard prefs.momentumEnabled, speed >= minMomentumSpeed else { return }
    let frame: TimeInterval = 1.0 / 60
    let decay = CGFloat(pow(prefs.deceleration, frame * 1000))
    var first = true
    momentumTimer = commonTimer(frame, repeats: true) { _ in
        postScroll(CGVector(dx: velocity.dx * frame, dy: velocity.dy * frame),
                   phase: 0, momentum: first ? 1 : 2)
        first = false
        velocity.dx *= decay
        velocity.dy *= decay
        if hypot(velocity.dx, velocity.dy) < minMomentumSpeed / 3 { stopMomentum() }
    }
}

func recordSample(_ p: CGPoint) {
    let now = ProcessInfo.processInfo.systemUptime
    samples.append((now, p))
    samples.removeAll { now - $0.t > 0.1 }
}

func releaseVelocity() -> CGVector {
    let now = ProcessInfo.processInfo.systemUptime
    guard let first = samples.first, let last = samples.last,
          now - last.t < 0.05, last.t - first.t > 0.01 else { return .zero }
    let dt = CGFloat(last.t - first.t)
    return CGVector(dx: lockedAxis.x ? (last.p.x - first.p.x) / dt : 0,
                    dy: lockedAxis.y ? (last.p.y - first.p.y) / dt : 0)
}

// Title bars and toolbars do not scroll, so a drag there should move the window
// (or a tab) like a mouse drag.
let windowDragAreaHeight: CGFloat = 52

func isWindowDragArea(_ p: CGPoint) -> Bool {
    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] else { return false }
    for w in list {
        guard let b = w[kCGWindowBounds as String] as? [String: CGFloat],
              let x = b["X"], let y = b["Y"], let width = b["Width"], let height = b["Height"],
              (w[kCGWindowAlpha as String] as? Double ?? 1) > 0 else { continue }
        let frame = CGRect(x: x, y: y, width: width, height: height)
        guard frame.contains(p) else { continue }
        // The frontmost window under the finger decides; menus, the Dock, and panels sit above layer 0.
        guard (w[kCGWindowLayer as String] as? Int) == 0 else { return false }
        return p.y - frame.minY < windowDragAreaHeight && frame.height > windowDragAreaHeight * 2
    }
    return false
}

// The close, minimise and zoom buttons are smaller than a fingertip, so a touch
// this close to one lands on its centre.
let titleButtonSnapRadius: CGFloat = 16
var titleButtonSnap: CGPoint?

func titleBarButton(near p: CGPoint) -> CGPoint? {
    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] else { return nil }
    for w in list {
        guard let b = w[kCGWindowBounds as String] as? NSDictionary,
              let frame = CGRect(dictionaryRepresentation: b), frame.contains(p),
              (w[kCGWindowAlpha as String] as? Double ?? 1) > 0 else { continue }
        guard (w[kCGWindowLayer as String] as? Int) == 0,
              let pid = w[kCGWindowOwnerPID as String] as? pid_t,
              let number = w[kCGWindowNumber as String] as? Int else { return nil }
        let centers = pid == ProcessInfo.processInfo.processIdentifier
            ? ownTitleButtonCenters(windowNumber: number)
            : axTitleButtonCenters(pid: pid, windowFrame: frame)
        return centers.filter { hypot($0.x - p.x, $0.y - p.y) < titleButtonSnapRadius }
            .min { hypot($0.x - p.x, $0.y - p.y) < hypot($1.x - p.x, $1.y - p.y) }
    }
    return nil
}

// Our own windows are read through AppKit; accessibility queries to ourselves
// would deadlock on the main thread.
func ownTitleButtonCenters(windowNumber: Int) -> [CGPoint] {
    guard let window = NSApp.window(withWindowNumber: windowNumber),
          let screenHeight = NSScreen.screens.first?.frame.height else { return [] }
    return [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].compactMap { type in
        guard let button = window.standardWindowButton(type), !button.isHidden else { return nil }
        let r = window.convertToScreen(button.convert(button.bounds, to: nil))
        return CGPoint(x: r.midX, y: screenHeight - r.midY)
    }
}

func axTitleButtonCenters(pid: pid_t, windowFrame: CGRect) -> [CGPoint] {
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 0.05)
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
          let windows = value as? [AXUIElement],
          let window = windows.first(where: { axFrame($0) == windowFrame }) else { return [] }
    return [kAXCloseButtonAttribute, kAXMinimizeButtonAttribute, kAXZoomButtonAttribute].compactMap { attr in
        var button: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, attr as CFString, &button) == .success,
              let button, CFGetTypeID(button) == AXUIElementGetTypeID(),
              let r = axFrame(button as! AXUIElement) else { return nil }
        return CGPoint(x: r.midX, y: r.midY)
    }
}

// Sliders, scroll bars, and dividers should follow the finger straight away, as
// on an iPad, instead of scrolling. Accessibility hit-testing blocks on the target
// app (and would deadlock on our own windows from the main thread), so it runs in
// the background while the touch is pending.
let draggableRoles: Set<String> = ["AXSlider", "AXScrollBar", "AXValueIndicator", "AXSplitter", "AXHandle"]
let controlCheckTimeout: TimeInterval = 0.15
// Chrome answers the first accessibility query after a quiet spell with a
// flattened tree, so a miss is checked again after this delay. A scroll that
// started meanwhile turns into a mouse drag if it is younger than lateControlDragWindow.
let controlRecheckDelay: TimeInterval = 0.15
let lateControlDragWindow: TimeInterval = 0.5
// Web sliders such as a video's seek bar can be only a few points thick, so
// sliders (not scroll bars or dividers) also count when they are this close.
let sliderTouchSlop: CGFloat = 6
// Some web video players (Prime Video) expose no accessible seek bar at all, so
// a horizontal drag along the bottom strip of a player becomes a mouse drag.
let seekStripMinHeight: CGFloat = 200
let seekStripFraction: CGFloat = 0.2
var touchSerial = 0
var controlCheckPending = false
var touchInSeekStrip = false
var touchOnCanvas = false
var lastTouchWasTap = false
var canvasTap: (t: TimeInterval, p: CGPoint, count: Int)?
var canvasPid: pid_t = 0
var canvasTapUndoAllowed = true
var immediateCanvasTouch = false
let canvasTapMaxDuration: TimeInterval = 0.3
// The document area of the last canvas a drawing tool was on. A touch inside it
// draws at once, without waiting for the accessibility check, so short strokes
// such as a signature keep up with the pen.
var canvasFrame: CGRect?
let canvasStrokeSlop: CGFloat = 4

func topWindowPid(at p: CGPoint) -> pid_t? {
    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                kCGNullWindowID) as? [[String: Any]] else { return nil }
    let me = ProcessInfo.processInfo.processIdentifier
    for w in list {
        guard let pid = w[kCGWindowOwnerPID as String] as? pid_t, pid != me,
              (w[kCGWindowAlpha as String] as? Double ?? 1) > 0,
              let b = w[kCGWindowBounds as String] as? NSDictionary,
              let r = CGRect(dictionaryRepresentation: b), r.contains(p) else { continue }
        return pid
    }
    return nil
}

func touchStartsOnKnownCanvas(_ p: CGPoint) -> Bool {
    guard drawingActive, let f = canvasFrame, f.contains(p) else { return false }
    return topWindowPid(at: p) == canvasPid
}
let canvasMultiTapSlop: CGFloat = 40
// Three taps undo and four redo, so the undo waits until a fourth tap can no
// longer follow.
let canvasUndoTaps = 3
let canvasRedoTaps = 4
var canvasUndoTimer: Timer?
// Set by the last accessibility check: a drawing tool is on in the window touched.
var drawingActive = false

// The app under the finger is often not the active one, so a typed Cmd-Z would
// go elsewhere. Its Undo/Redo menu item (found by its shortcut, so any language
// works) is pressed directly; an inactive app's menu items read as disabled until
// it is brought to the front, so then it is activated and sent the shortcut instead.
let undoKey: CGKeyCode = 6  // Z
let activateBeforeUndoDelay: TimeInterval = 0.15
let menuShiftModifier = 1  // kAXMenuItemModifierShift; Command is implied

func pressUndo(in pid: pid_t, redo: Bool = false) {
    if pid == getpid() {
        DispatchQueue.main.async { redo ? Whiteboard.shared.canvas.redo() : Whiteboard.shared.canvas.undo() }
        return
    }
    focusQueue.async {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        let wantedMods = redo ? menuShiftModifier : 0
        func activateAndType() {
            AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
            DispatchQueue.main.asyncAfter(deadline: .now() + activateBeforeUndoDelay) {
                postKey(undoKey, flags: redo ? [.maskCommand, .maskShift] : .maskCommand)
            }
        }
        func children(_ e: AXUIElement) -> [AXUIElement] {
            var kids: CFTypeRef?
            AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &kids)
            return (kids as? [AXUIElement]) ?? []
        }
        var bar: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXMenuBarAttribute as CFString, &bar) == .success,
              let bar, CFGetTypeID(bar) == AXUIElementGetTypeID() else { return activateAndType() }
        for menu in children(bar as! AXUIElement).flatMap(children) {
            for item in children(menu) {
                var key: CFTypeRef?, mods: CFTypeRef?, enabled: CFTypeRef?
                AXUIElementCopyAttributeValue(item, kAXMenuItemCmdCharAttribute as CFString, &key)
                AXUIElementCopyAttributeValue(item, kAXMenuItemCmdModifiersAttribute as CFString, &mods)
                guard (key as? String)?.uppercased() == "Z", (mods as? Int) == wantedMods else { continue }
                AXUIElementCopyAttributeValue(item, kAXEnabledAttribute as CFString, &enabled)
                if (enabled as? Bool) == false { return activateAndType() }
                AXUIElementPerformAction(item, kAXPressAction as CFString)
                return
            }
        }
        activateAndType()
    }
}
var pendingSince: TimeInterval = 0
var pendingPoint = CGPoint.zero
// Points seen before the touch became a mouse drag (at most lateControlDragWindow's worth).
var touchPath: [CGPoint] = []
let maxTouchPath = 120

func recordTouchPath(_ p: CGPoint) {
    guard touchPath.count < maxTouchPath else { return }
    touchPath.append(p)
}

struct ControlCheck {
    var grab: CGPoint?
    var seekStrip = false
    var canvas = false
    var pid: pid_t = 0
    var toolOn: Bool?
    var canvasFrame: CGRect?
}

func draggableRole(at p: CGPoint, in system: AXUIElement) -> String? {
    var element: AXUIElement?
    guard AXUIElementCopyElementAtPosition(system, Float(p.x), Float(p.y), &element) == .success else { return nil }
    for _ in 0..<3 {
        guard let e = element else { return nil }
        var role: CFTypeRef?
        AXUIElementCopyAttributeValue(e, kAXRoleAttribute as CFString, &role)
        if let r = role as? String, draggableRoles.contains(r) { return r }
        var parent: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, kAXParentAttribute as CFString, &parent) == .success,
              let parent, CFGetTypeID(parent) == AXUIElementGetTypeID() else { return nil }
        element = (parent as! AXUIElement)
    }
    return nil
}

// Others (sooka) expose nothing about their player, so a page whose Chrome tab
// has been marked as playing audio recently counts as one player. Chrome only
// puts the marker in the tab's accessible name (English UI).
let playingSoundMarker = "Audio playing"
let recentSoundWindow: TimeInterval = 600
var soundSeen: [String: TimeInterval] = [:]  // page title -> last seen; focusQueue only

func tabIsPlayingSound(in window: AXUIElement, pageTitle: String) -> Bool {
    var queue = [window], visited = 0
    while !queue.isEmpty && visited < 400 {
        let e = queue.removeFirst()
        visited += 1
        var role: CFTypeRef?, title: CFTypeRef?, kids: CFTypeRef?
        AXUIElementCopyAttributeValue(e, kAXRoleAttribute as CFString, &role)
        if (role as? String) == "AXWebArea" { continue }
        if (role as? String) == "AXRadioButton" {
            AXUIElementCopyAttributeValue(e, kAXTitleAttribute as CFString, &title)
            if let t = title as? String, t.hasPrefix(pageTitle), t.contains(playingSoundMarker) { return true }
            continue
        }
        AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &kids)
        queue += (kids as? [AXUIElement]) ?? []
    }
    return false
}

func isInSeekStrip(_ p: CGPoint, of frame: CGRect) -> Bool {
    let strip = min(max(seekStripMinHeight, frame.height * seekStripFraction), frame.height / 2)
    return frame.contains(p) && p.y >= frame.maxY - strip
}

func isInPlayerSeekStrip(_ p: CGPoint, in system: AXUIElement) -> Bool {
    var element: AXUIElement?
    guard AXUIElementCopyElementAtPosition(system, Float(p.x), Float(p.y), &element) == .success else { return false }
    var webArea: (frame: CGRect, title: String)?
    for _ in 0..<40 {
        guard let e = element else { return false }
        var role: CFTypeRef?, desc: CFTypeRef?
        AXUIElementCopyAttributeValue(e, kAXRoleAttribute as CFString, &role)
        switch role as? String {
        case "AXWebArea":
            var title: CFTypeRef?
            AXUIElementCopyAttributeValue(e, kAXTitleAttribute as CFString, &title)
            if webArea == nil, let frame = axFrame(e), let t = title as? String, !t.isEmpty { webArea = (frame, t) }
        case "AXWindow":
            guard let page = webArea else { return false }
            let now = ProcessInfo.processInfo.systemUptime
            if tabIsPlayingSound(in: e, pageTitle: page.title) { soundSeen[page.title] = now }
            soundSeen = soundSeen.filter { now - $0.value < recentSoundWindow }
            return soundSeen[page.title] != nil && isInSeekStrip(p, of: page.frame)
        default:
            if webArea == nil {
                AXUIElementCopyAttributeValue(e, kAXDescriptionAttribute as CFString, &desc)
                if (desc as? String)?.lowercased().contains("player") == true, let frame = axFrame(e) {
                    return isInSeekStrip(p, of: frame)
                }
            }
        }
        var parent: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, kAXParentAttribute as CFString, &parent) == .success,
              let parent, CFGetTypeID(parent) == AXUIElementGetTypeID() else { return false }
        element = (parent as! AXUIElement)
    }
    return false
}

func axFrame(_ e: AXUIElement) -> CGRect? {
    var pos: CFTypeRef?, size: CFTypeRef?
    guard AXUIElementCopyAttributeValue(e, kAXPositionAttribute as CFString, &pos) == .success,
          AXUIElementCopyAttributeValue(e, kAXSizeAttribute as CFString, &size) == .success,
          let pos, let size else { return nil }
    var origin = CGPoint.zero, extent = CGSize.zero
    AXValueGetValue(pos as! AXValue, .cgPoint, &origin)
    AXValueGetValue(size as! AXValue, .cgSize, &extent)
    return CGRect(origin: origin, size: extent)
}

// While a markup tool that draws or selects by dragging is on (Preview, Quick
// Look, Freeform), a one-finger drag on the document draws; two fingers still scroll.
let drawingTools: Set<String> = ["Draw", "Sketch", "Redact", "Rectangular Selection", "Drawing Tools"]
let nonCanvasRoles: Set<String> = ["AXToolbar", "AXOutline", "AXList", "AXTable", "AXButton"]

struct DrawingState {
    var toolOn: Bool
    var onCanvas: Bool
    var pid: pid_t
    var frame: CGRect?
}

// Whether a drawing tool is on in the window under p, and whether p is on its document.
func drawingState(at p: CGPoint, in system: AXUIElement) -> DrawingState? {
    var element: AXUIElement?
    guard AXUIElementCopyElementAtPosition(system, Float(p.x), Float(p.y), &element) == .success,
          let hit = element else { return nil }
    var pid: pid_t = 0
    AXUIElementGetPid(hit, &pid)
    var onCanvas = true
    var window: AXUIElement?
    var frame: CGRect?
    for _ in 0..<20 {
        guard let e = element else { return nil }
        var role: CFTypeRef?
        AXUIElementCopyAttributeValue(e, kAXRoleAttribute as CFString, &role)
        let r = role as? String ?? ""
        if r == "AXWebArea" { return DrawingState(toolOn: false, onCanvas: false, pid: pid) }
        if nonCanvasRoles.contains(r) { onCanvas = false }
        if r == "AXScrollArea" && frame == nil { frame = axFrame(e) }
        if r == "AXWindow" { window = e; break }
        var parent: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, kAXParentAttribute as CFString, &parent) == .success,
              let parent, CFGetTypeID(parent) == AXUIElementGetTypeID() else { return nil }
        element = (parent as! AXUIElement)
    }
    guard let window else { return nil }
    return DrawingState(toolOn: isDrawingToolOn(in: window), onCanvas: onCanvas, pid: pid,
                        frame: onCanvas ? frame : nil)
}

func isDrawingToolOn(in window: AXUIElement) -> Bool {
    // The tools live in toolbars; document content is skipped to keep this cheap.
    var queue = [window], visited = 0
    while !queue.isEmpty && visited < 300 {
        let e = queue.removeFirst()
        visited += 1
        var role: CFTypeRef?, desc: CFTypeRef?, value: CFTypeRef?, kids: CFTypeRef?
        AXUIElementCopyAttributeValue(e, kAXRoleAttribute as CFString, &role)
        switch role as? String {
        case "AXScrollArea", "AXSplitGroup", "AXWebArea":
            continue
        case "AXCheckBox":
            AXUIElementCopyAttributeValue(e, kAXDescriptionAttribute as CFString, &desc)
            AXUIElementCopyAttributeValue(e, kAXValueAttribute as CFString, &value)
            if let d = desc as? String, drawingTools.contains(d), (value as? Int) == 1 { return true }
            continue
        default:
            AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &kids)
            queue += (kids as? [AXUIElement]) ?? []
        }
    }
    return false
}

func checkControl(near p: CGPoint) -> ControlCheck {
    let system = AXUIElementCreateSystemWide()
    AXUIElementSetMessagingTimeout(system, Float(controlCheckTimeout))
    if draggableRole(at: p, in: system) != nil { return ControlCheck(grab: p) }
    let drawing = drawingState(at: p, in: system)
    if let d = drawing, d.toolOn && d.onCanvas {
        return ControlCheck(canvas: true, pid: d.pid, toolOn: true, canvasFrame: d.frame)
    }
    let s = sliderTouchSlop
    for d in [CGVector(dx: 0, dy: -s), CGVector(dx: 0, dy: s), CGVector(dx: -s, dy: 0), CGVector(dx: s, dy: 0)] {
        let q = CGPoint(x: p.x + d.dx, y: p.y + d.dy)
        if draggableRole(at: q, in: system) == "AXSlider" { return ControlCheck(grab: q, toolOn: drawing?.toolOn) }
    }
    return ControlCheck(seekStrip: isInPlayerSeekStrip(p, in: system), toolOn: drawing?.toolOn)
}

// Multi-finger touches skip the per-touch check, so this keeps palm rejection
// informed when the hand and the pen land together.
func refreshDrawingState(at p: CGPoint) {
    if Whiteboard.shared.isCanvas(at: p) {
        drawingActive = true
        canvasPid = getpid()
        return
    }
    focusQueue.async {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, Float(controlCheckTimeout))
        guard let d = drawingState(at: p, in: system) else { return }
        DispatchQueue.main.async {
            drawingActive = d.toolOn
            if d.toolOn { canvasPid = d.pid }
            if !d.toolOn { canvasFrame = nil } else if let f = d.frame { canvasFrame = f }
        }
    }
}

// Returns false when nothing draggable was found.
func applyControlCheck(_ r: ControlCheck) -> Bool {
    if let on = r.toolOn {
        drawingActive = on
        if !on { canvasFrame = nil }
    }
    if let grab = r.grab {
        startControlDrag(at: grab)
        return true
    }
    if r.canvas {
        touchOnCanvas = true
        canvasPid = r.pid
        if let f = r.canvasFrame { canvasFrame = f }
        switch gesture {
        case .scrolling: startControlDrag(at: startPoint)
        case .idle where lastTouchWasTap && canvasTap == nil: canvasTap = (ProcessInfo.processInfo.systemUptime, startPoint, 1)
        default: break
        }
        return true
    }
    guard r.seekStrip else { return false }
    touchInSeekStrip = true
    if gesture == .scrolling && lockedAxis.x && !lockedAxis.y { startControlDrag(at: startPoint) }
    return true
}

func checkDraggableControl(at p: CGPoint) {
    touchSerial += 1
    let serial = touchSerial
    controlCheckPending = true
    touchInSeekStrip = false
    touchOnCanvas = false
    focusQueue.async {
        let t0 = ProcessInfo.processInfo.systemUptime
        let first = checkControl(near: p)
        if prefs.verbose {
            let ms = Int((ProcessInfo.processInfo.systemUptime - t0) * 1000)
            log("  control check \(ms)ms: grab=\(first.grab != nil) strip=\(first.seekStrip) canvas=\(first.canvas) tool=\(first.toolOn.map(String.init) ?? "?")")
        }
        DispatchQueue.main.async {
            guard serial == touchSerial else { return }
            controlCheckPending = false
            if applyControlCheck(first) { return }
            focusQueue.asyncAfter(deadline: .now() + controlRecheckDelay) {
                let late = checkControl(near: p)
                DispatchQueue.main.async {
                    if serial == touchSerial { _ = applyControlCheck(late) }
                }
            }
        }
    }
}

func startControlDrag(at grab: CGPoint) {
    guard let down = downEvent else { return }
    let current: CGPoint
    switch gesture {
    case .pending:
        current = pendingPoint
    case .scrolling where ProcessInfo.processInfo.systemUptime - pendingSince < lateControlDragWindow:
        postScroll(.zero, phase: 4, momentum: 0)
        current = lastPoint
    default:
        return
    }
    if prefs.verbose { log("  draggable control under finger: mouse drag") }
    longPressTimer?.invalidate()
    gesture = .dragging
    down.location = grab
    post(down)
    // Replay the path so far, so a pen stroke keeps its shape while the check ran.
    for q in touchPath + [current] where q != grab {
        if let drag = mouseEvent(.leftMouseDragged, q) { post(drag) }
    }
    touchPath.removeAll()
}

// Counts a tap on a drawing canvas toward undo (three) or redo (four). Returns
// true when the tap was taken for that and should not click.
func countCanvasTap() -> Bool {
    let now = ProcessInfo.processInfo.systemUptime
    var taps = touchOnCanvas && canvasTapUndoAllowed ? 1 : 0
    if let prev = canvasTap, now - prev.t < NSEvent.doubleClickInterval,
       hypot(startPoint.x - prev.p.x, startPoint.y - prev.p.y) < canvasMultiTapSlop {
        taps = prev.count + 1
    }
    if taps >= canvasRedoTaps {
        canvasUndoTimer?.invalidate()
        canvasTap = nil
        if prefs.verbose { log("  four taps on drawing canvas: redo") }
        pressUndo(in: canvasPid, redo: true)
        return true
    }
    if taps == canvasUndoTaps {
        canvasTap = (now, startPoint, taps)
        let pid = canvasPid
        canvasUndoTimer?.invalidate()
        canvasUndoTimer = commonTimer(NSEvent.doubleClickInterval, repeats: false) { _ in
            if prefs.verbose { log("  triple tap on drawing canvas: undo") }
            pressUndo(in: pid)
        }
        return true
    }
    canvasTap = taps > 0 ? (now, startPoint, taps) : nil
    return false
}

// Returns true when the event was consumed by the gesture.
func handleGesture(_ type: CGEventType, _ event: CGEvent, at p: CGPoint) -> Bool {
    switch (type, gesture) {
    case (.leftMouseDown, _) where isWindowDragArea(p):
        stopMomentum()
        longPressTimer?.invalidate()
        gesture = .dragging
        startPoint = p
        titleButtonSnap = titleBarButton(near: p)
        if let snap = titleButtonSnap {
            if prefs.verbose { log("  title bar button near touch: snapped to \(snap)") }
            event.location = snap
        }
        return false

    case (.leftMouseDown, _):
        tapStopsMomentum = momentumTimer != nil
        titleButtonSnap = nil
        stopMomentum()
        gesture = .pending
        lastTouchWasTap = false
        downEvent = event.copy()
        startPoint = p
        lastPoint = p
        samples = [(ProcessInfo.processInfo.systemUptime, p)]
        scrollRemainder = .zero
        longPressTimer?.invalidate()
        longPressTimer = commonTimer(prefs.longPressDelay, repeats: false) { _ in
            guard gesture == .pending, let down = downEvent else { return }
            gesture = .dragging
            post(down)
        }
        pendingSince = ProcessInfo.processInfo.systemUptime
        pendingPoint = p
        touchPath.removeAll()
        canvasTapUndoAllowed = true
        let onWhiteboard = Whiteboard.shared.isCanvas(at: p)
        if onWhiteboard {
            // Our own whiteboard: every tool works by dragging, and no
            // accessibility check is needed (or possible from the main thread).
            touchSerial += 1
            controlCheckPending = false
            touchInSeekStrip = false
            touchOnCanvas = true
            drawingActive = true
            canvasPid = getpid()
            canvasTapUndoAllowed = Whiteboard.shared.canvas.allowsTapUndo
        } else {
            checkDraggableControl(at: p)
            if touchStartsOnKnownCanvas(p) { touchOnCanvas = true }
        }
        // On a canvas everything is drawing, so once the pen is known (a hand is
        // resting, or it is our whiteboard) the stroke starts as it touches down;
        // waiting to tell a tap from a drag loses short strokes.
        immediateCanvasTouch = touchOnCanvas && (handResting || onWhiteboard)
        if immediateCanvasTouch {
            longPressTimer?.invalidate()
            gesture = .dragging
            return false
        }
        return true

    case (.leftMouseDragged, .pending):
        pendingPoint = p
        recordTouchPath(p)
        let slop = touchOnCanvas ? canvasStrokeSlop : tapSlop
        guard hypot(p.x - startPoint.x, p.y - startPoint.y) > slop else { return true }
        // With no hand resting yet, this touch may be the first part of a landing
        // hand; the path is replayed once it proves to be the pen.
        if touchOnCanvas && drawingActive && !handResting
            && ProcessInfo.processInfo.systemUptime - pendingSince < penConfirmDelay { return true }
        if !touchOnCanvas && controlCheckPending
            && ProcessInfo.processInfo.systemUptime - pendingSince < controlCheckTimeout { return true }
        let dx = abs(p.x - startPoint.x), dy = abs(p.y - startPoint.y)
        canvasTap = nil
        if touchOnCanvas || (touchInSeekStrip && dx > dy * 2) {
            startControlDrag(at: startPoint)
            return true
        }
        longPressTimer?.invalidate()
        gesture = .scrolling
        lockedAxis = (x: dx * 2 > dy, y: dy * 2 > dx)
        postScroll(.zero, phase: 1, momentum: 0)
        fallthrough

    case (.leftMouseDragged, .scrolling):
        let d = CGVector(dx: lockedAxis.x ? p.x - lastPoint.x : 0,
                         dy: lockedAxis.y ? p.y - lastPoint.y : 0)
        lastPoint = p
        recordTouchPath(p)
        CGWarpMouseCursorPosition(p)
        recordSample(p)
        postScroll(d, phase: 2, momentum: 0)
        return true

    case (.leftMouseUp, .pending):
        longPressTimer?.invalidate()
        gesture = .idle
        lastTouchWasTap = true
        if countCanvasTap() { return true }
        if !tapStopsMomentum, let down = downEvent, let up = event.copy() {
            post(down)
            post(up)
            OnScreenKeyboard.shared.touchTapped()
        }
        return true

    case (.leftMouseUp, .scrolling):
        gesture = .idle
        velocity = releaseVelocity()
        postScroll(.zero, phase: 4, momentum: 0)
        startMomentum()
        return true

    case (.leftMouseDragged, .dragging) where titleButtonSnap != nil:
        if hypot(p.x - startPoint.x, p.y - startPoint.y) > tapSlop { titleButtonSnap = nil } else { event.location = titleButtonSnap! }
        return false

    case (.leftMouseUp, .dragging):
        gesture = .idle
        if let snap = titleButtonSnap { event.location = snap }
        titleButtonSnap = nil
        if immediateCanvasTouch {
            immediateCanvasTouch = false
            let short = ProcessInfo.processInfo.systemUptime - pendingSince < canvasTapMaxDuration
            if short && hypot(p.x - startPoint.x, p.y - startPoint.y) <= tapSlop {
                lastTouchWasTap = true
                _ = countCanvasTap()
            } else {
                canvasTap = nil
            }
        }
        return false

    default:
        return false
    }
}

// MARK: - Calibration capture

// While set, touches are swallowed and each touch-down reports the raw touch
// position (0...1 across the main display) to this handler.
var calibrationHandler: ((Double, Double) -> Void)?

func rawFraction(of p: CGPoint) -> (Double, Double)? {
    // During calibration the mapping is the identity, so a point already
    // redirected to the target maps back to the same fraction.
    let area = targetBounds.map { $0.contains(p) ? $0 : mainBounds } ?? mainBounds
    guard area.width > 0, area.height > 0 else { return nil }
    return (Double((p.x - area.minX) / area.width), Double((p.y - area.minY) / area.height))
}

// MARK: - Event tap

let pointerTypes: [CGEventType] = [
    .mouseMoved, .leftMouseDown, .leftMouseUp, .leftMouseDragged,
    .rightMouseDown, .rightMouseUp, .rightMouseDragged,
    .otherMouseDown, .otherMouseUp, .otherMouseDragged,
    .flagsChanged,
]
let mask = pointerTypes.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }

var tap: CFMachPort?
var keyboardHasMouse = false

let callback: CGEventTapCallBack = { _, type, event, _ in
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
        return Unmanaged.passUnretained(event)
    }
    if type == .flagsChanged {
        TrackpadControl.note(flags: event.flags)
        return Unmanaged.passUnretained(event)
    }
    if event.getIntegerValueField(.eventSourceUserData) == syntheticTag {
        return Unmanaged.passUnretained(event)
    }
    let sender = UInt64(bitPattern: event.getIntegerValueField(senderIDField))
    let isTouch = touchSenderIDs.contains(sender)
        || event.getIntegerValueField(.eventSourceUserData) == selfTestTag
    let verbose = prefs.verbose
    if verbose && type != .mouseMoved && type != .leftMouseDragged {
        log("type=\(type.rawValue) loc=\(event.location) sender=0x\(String(sender, radix: 16)) touch=\(isTouch)")
    }
    // A swipe on the MacBook trackpad's edge. Swallow the pointer only after it
    // engages, so a tap on that edge still clicks.
    if !isTouch {
        if TrackpadControl.shouldSuppressPointer {
            return nil
        }
        TrackpadControl.notePointer(type)
    }
    guard isTouch, targetBounds != nil else { return Unmanaged.passUnretained(event) }
    if let p = remap(event.location) {
        event.location = p
        CGWarpMouseCursorPosition(p)
        if verbose && type != .mouseMoved { log("  -> \(p)") }
    }
    if let handler = calibrationHandler {
        guard type != .mouseMoved else { return Unmanaged.passUnretained(event) }
        if type == .leftMouseDown, let raw = rawFraction(of: event.location) {
            DispatchQueue.main.async { handler(raw.0, raw.1) }
        }
        return nil
    }
    let kb = OnScreenKeyboard.shared
    switch type {
    case .leftMouseDown where kb.contains(event.location):
        keyboardHasMouse = true
        kb.press(0, event.location)
        return nil
    case .leftMouseDragged where keyboardHasMouse:
        kb.move(0, event.location)
        return nil
    case .leftMouseUp where keyboardHasMouse:
        keyboardHasMouse = false
        kb.release(0)
        return nil
    case .leftMouseUp where !prefs.scrollEnabled:
        kb.touchTapped()
    default:
        break
    }
    if let decision = TrackpadControl.pointerEvent(type, at: event.location) {
        if decision.tookOver {
            longPressTimer?.invalidate()
            if gesture == .scrolling { postScroll(.zero, phase: 4, momentum: 0) }
            // The press was already delivered when scrolling is off, or a hold already posted it.
            if gesture == .dragging || !prefs.scrollEnabled,
               let up = mouseEvent(.leftMouseUp, event.location) { post(up) }
            gesture = .idle
            downEvent = nil
        }
        if decision.swallow { return nil }
    }
    if prefs.scrollEnabled, handleGesture(type, event, at: event.location) {
        if verbose && type != .leftMouseDragged { log("  gesture=\(gesture)") }
        return nil
    }
    return Unmanaged.passUnretained(event)
}

func startEventTap() -> Bool {
    guard tap == nil else { return true }
    guard let t = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap,
                                    eventsOfInterest: mask, callback: callback, userInfo: nil) else { return false }
    tap = t
    CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(kCFAllocatorDefault, t, 0), .commonModes)
    CGEvent.tapEnable(tap: t, enable: true)
    log("running")
    return true
}

var hidManager: IOHIDManager?

func startWatchingDevices() {
    CGDisplayRegisterReconfigurationCallback({ _, flags, _ in
        if !flags.contains(.beginConfigurationFlag) { refreshDisplays() }
    }, nil)
    // Re-read sender ids whenever the touch controller is plugged in again.
    let hid = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
    IOHIDManagerSetDeviceMatching(hid, [kIOHIDVendorIDKey: touchVendorID, kIOHIDProductIDKey: touchProductID] as CFDictionary)
    IOHIDManagerRegisterDeviceMatchingCallback(hid, { _, _, _, _ in
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { refreshTouchSenderIDs() }
    }, nil)
    IOHIDManagerRegisterDeviceRemovalCallback(hid, { _, _, _, _ in
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { refreshTouchSenderIDs() }
    }, nil)
    IOHIDManagerScheduleWithRunLoop(hid, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
    hidManager = hid
}
