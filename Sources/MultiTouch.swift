import AppKit
import IOKit.hid

// Multi-touch mode. By default the controller runs in mouse mode (input mode 0)
// and macOS turns it into a single pointer. In multi-touch mode (input mode 2)
// it sends per-finger reports instead and macOS stops generating pointer
// events, so every move, click, scroll, and gesture is synthesized here.

let inputModeReportID: CFIndex = 7
let mouseInputMode: UInt8 = 0
let multiTouchInputMode: UInt8 = 2
let touchMaxCoordinate = 4095.0

struct Contact {
    let id: UInt8
    let raw: (x: Double, y: Double) // 0...1 across the panel
    let p: CGPoint                  // global display coordinates on the target
    var size = (w: 0, h: 0)         // contact size in panel units, as reported
}

final class MultiTouch {
    static let shared = MultiTouch()

    private var manager: IOHIDManager?
    private var opened = false
    private var device: IOHIDDevice?
    private let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 256)
    private var lastReapply = Date.distantPast
    private var lastContactCount = -1
    private var reportCounts: [UInt32: Int] = [:]
    private var frameContacts: [Contact] = []
    private var frameSlotsLeft = 0
    private var lastFrameCount = 0
    private(set) var isActive = false
    private let recognizer = TouchRecognizer()

    var hasInputMonitoring: Bool { IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted }

    var stateText: String {
        if !prefs.multitouchEnabled { return "Off" }
        if !hasInputMonitoring { return "Needs Input Monitoring" }
        if isActive { return "Active" }
        if device == nil { return "Touch controller not found" }
        return tap == nil ? "Needs Accessibility" : "Starting"
    }

    func start() {
        let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatching(m, [kIOHIDVendorIDKey: touchVendorID, kIOHIDProductIDKey: touchProductID] as CFDictionary)
        IOHIDManagerRegisterDeviceMatchingCallback(m, { _, _, _, dev in MultiTouch.shared.attach(dev) }, nil)
        IOHIDManagerRegisterDeviceRemovalCallback(m, { _, _, _, dev in MultiTouch.shared.detach(dev) }, nil)
        IOHIDManagerScheduleWithRunLoop(m, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        manager = m
        startSimulationListener()

        if prefs.multitouchEnabled && !hasInputMonitoring && firstPromptThisBuild("input-monitoring") {
            _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
        }
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in MultiTouch.shared.update() }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            MultiTouch.shared.isActive = false
            MultiTouch.shared.update()
        }
        update()
    }

    // Switches the controller into or out of multi-touch mode to match the settings.
    func update() {
        let want = prefs.multitouchEnabled && tap != nil && hasInputMonitoring && targetDisplay != nil
        if want && !opened, let manager {
            opened = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess
            if !opened { log("multi-touch: cannot open the touch controller") }
        }
        if want && opened && !isActive && device != nil {
            setMode(multiTouchInputMode)
        } else if !want && isActive {
            restoreMouseMode()
        }
    }

    // Debugging aid (only with "Log every touch" on): replays a one-finger touch
    // through the recognizer, as if it came from the panel. Commands, posted as the
    // object of a "com.local.flickpad.simulate" distributed notification:
    //   tap X Y              touch for 0.1 s
    //   hold X Y X2 Y2       hold 0.8 s, then move to X2 Y2 over 0.5 s
    //   drag X Y X2 Y2       move straight away to X2 Y2 over 0.5 s
    func startSimulationListener() {
        DistributedNotificationCenter.default().addObserver(forName: .init("com.local.flickpad.simulate"),
                                                            object: nil, queue: .main) { n in
            guard prefs.verbose, let cmd = n.object as? String else { return }
            MultiTouch.shared.simulate(cmd)
        }
    }

    private func simulate(_ cmd: String) {
        let parts = cmd.split(separator: " ")
        let nums = parts.dropFirst().compactMap { Double($0) }.map { CGFloat($0) }
        guard let kind = parts.first, nums.count >= 2 else { return }
        let a = CGPoint(x: nums[0], y: nums[1])
        let b = nums.count >= 4 ? CGPoint(x: nums[2], y: nums[3]) : a
        var frames: [CGPoint?] = []
        let hold = kind == "hold" ? 80 : kind == "tap" ? 10 : 2
        frames += Array(repeating: a, count: hold)
        if kind != "tap" {
            frames += (1...50).map { i in
                let t = CGFloat(i) / 50
                return CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
            }
            frames += Array(repeating: b, count: 10)
        }
        frames.append(nil)
        log("simulate \(cmd) (\(frames.count) frames)")
        var i = 0
        _ = commonTimer(0.01, repeats: true) { t in
            let p = frames[i]
            self.recognizer.update(p.map { [Contact(id: 0, raw: (0, 0), p: $0)] } ?? [])
            i += 1
            if i == frames.count { t.invalidate() }
        }
    }

    func restoreMouseMode() {
        guard isActive else { return }
        recognizer.reset()
        setMode(mouseInputMode)
    }

    private func setMode(_ mode: UInt8) {
        guard let device else { return }
        let report: [UInt8] = [UInt8(inputModeReportID), mode, 0]
        let r = IOHIDDeviceSetReport(device, kIOHIDReportTypeFeature, inputModeReportID, report, report.count)
        isActive = mode == multiTouchInputMode && r == kIOReturnSuccess
        lastReapply = Date()
        log("multi-touch: input mode \(mode) result=0x\(String(UInt32(bitPattern: r), radix: 16))")
    }

    private func attach(_ dev: IOHIDDevice) {
        device = dev
        isActive = false
        IOHIDDeviceRegisterInputReportCallback(dev, buffer, 256, { _, _, _, _, reportID, report, length in
            MultiTouch.shared.handle(reportID: reportID, report: report, length: length)
        }, nil)
        // The controller starts in mouse mode after it is plugged in.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { MultiTouch.shared.update() }
    }

    private func detach(_ dev: IOHIDDevice) {
        guard dev == device else { return }
        device = nil
        isActive = false
        recognizer.reset()
    }

    private func handle(reportID: UInt32, report: UnsafeMutablePointer<UInt8>, length: CFIndex) {
        if prefs.verbose {
            reportCounts[reportID, default: 0] += 1
            if reportCounts[reportID] == 1 { log("multi-touch: first report id=\(reportID) len=\(length) active=\(isActive)") }
        }
        guard isActive else { return }
        // Mouse reports mean the controller fell back to mouse mode (for example after sleep).
        if reportID == 3 {
            if Date().timeIntervalSince(lastReapply) > 1 { setMode(multiTouchInputMode) }
            return
        }
        // Report 0x91 (what this controller sends) and the standard report 1 share the
        // layout: 10-byte finger slots (flags, id, x, y, width, height), then a count.
        guard reportID == 0x91 || reportID == 1, length >= 14, let t = targetBounds else { return }
        let slots = (length - 4) / 10
        // Hybrid mode: with more contacts than slots, a frame spans several reports.
        // After the slots come the contact count (0 in continuation reports) and a
        // 2-byte scan time.
        var count = Int(report[length - 3])
        if count > maxFrameContacts { count = 0; frameSlotsLeft = 0 }
        if count > 0 {
            if prefs.verbose && count > slots && count != lastFrameCount { log("multi-touch: frame of \(count) contacts spans reports") }
            lastFrameCount = count
            frameContacts = []
            frameSlotsLeft = count
        } else if frameSlotsLeft == 0 {
            frameContacts = []
        }
        frameSlotsLeft = max(frameSlotsLeft - slots, 0)
        var contacts = frameContacts
        defer { frameContacts = contacts }
        for i in 0..<slots {
            let o = 1 + i * 10
            guard report[o] & 1 == 1 else { continue }
            let rx = Double(Int(report[o + 2]) | Int(report[o + 3]) << 8) / touchMaxCoordinate
            let ry = Double(Int(report[o + 4]) | Int(report[o + 5]) << 8) / touchMaxCoordinate
            let (fx, fy) = prefs.calibration.apply(rx, ry)
            let p = CGPoint(x: t.minX + CGFloat(min(max(fx, 0), 1)) * (t.width - 1),
                            y: t.minY + CGFloat(min(max(fy, 0), 1)) * (t.height - 1))
            let w = Int(report[o + 6]) | Int(report[o + 7]) << 8
            let h = Int(report[o + 8]) | Int(report[o + 9]) << 8
            contacts.append(Contact(id: report[o + 1], raw: (rx, ry), p: p, size: (w, h)))
        }
        guard frameSlotsLeft == 0 else { return }
        if prefs.verbose && contacts.count != lastContactCount {
            log("multi-touch: \(contacts.count) finger(s) \(contacts.map { "#\($0.id)(\(Int($0.p.x)),\(Int($0.p.y)) \($0.size.w)x\($0.size.h))" }.joined(separator: " "))")
        }
        lastContactCount = contacts.count
        recognizer.update(contacts.sorted { $0.id < $1.id })
    }
}

// MARK: - Gesture recognition from raw contacts

func mouseEvent(_ type: CGEventType, _ p: CGPoint, button: CGMouseButton = .left, clicks: Int64 = 1) -> CGEvent? {
    let e = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: button)
    e?.setIntegerValueField(.mouseEventClickState, value: clicks)
    return e
}

// NSEvent gesture events, which CoreGraphics has no public constructor for.
let gestureEventType = CGEventType(rawValue: 29)!
let gestureSubtypeField = CGEventField(rawValue: 110)!
let gestureMagnificationField = CGEventField(rawValue: 113)!
let gestureRotationField = CGEventField(rawValue: 114)!
let gesturePhaseField = CGEventField(rawValue: 132)!
let gestureSubtypeRotate: Int64 = 5
let gestureSubtypeMagnify: Int64 = 8
let gesturePhaseBegan: Int64 = 1, gesturePhaseChanged: Int64 = 2, gesturePhaseEnded: Int64 = 4

func postGesture(_ subtype: Int64, phase: Int64, value: Double, at p: CGPoint) {
    guard let e = CGEvent(source: nil) else { return }
    e.type = gestureEventType
    e.location = p
    e.setIntegerValueField(gestureSubtypeField, value: subtype)
    e.setIntegerValueField(gesturePhaseField, value: phase)
    e.setDoubleValueField(subtype == gestureSubtypeMagnify ? gestureMagnificationField : gestureRotationField, value: value)
    post(e)
}

// Magnify and rotate gestures only reach the active app, so bring the window
// under the fingers to the front. AX calls block on the target app, so run them
// off the main thread (which also services the event tap).
let focusQueue = DispatchQueue(label: "flickpad.focus")

func focusWindow(at p: CGPoint) {
    focusQueue.async {
        var element: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(p.x), Float(p.y), &element) == .success,
              let element else { return }
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        guard pid != getpid() else { return }
        var window: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXWindowAttribute as CFString, &window) == .success,
           let window, CFGetTypeID(window) == AXUIElementGetTypeID() {
            let w = window as! AXUIElement
            AXUIElementSetAttributeValue(w, kAXMainAttribute as CFString, kCFBooleanTrue)
            AXUIElementPerformAction(w, kAXRaiseAction as CFString)
        }
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != pid {
            AXUIElementSetAttributeValue(AXUIElementCreateApplication(pid), kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        }
    }
}

func postKey(_ code: CGKeyCode, flags: CGEventFlags) {
    for down in [true, false] {
        guard let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down) else { continue }
        e.flags = flags
        post(e)
    }
}

let maxFrameContacts = 10
let handLandingWindow: TimeInterval = 0.05
// With no hand resting yet, a new touch waits this long before drawing, so a palm
// that lands first can show its size.
let penConfirmDelay: TimeInterval = 0.15
let penGapTimeout: TimeInterval = 0.15
let penGapNear: CGFloat = 20
let penGapMinSpeed: CGFloat = 80
let penGapMaxTurnCos: CGFloat = 0.64  // about 50 degrees
// Set while a resting hand has been recognised, so the pen is known and can draw at once.
var handResting = false

final class TouchRecognizer {
    private enum Phase { case none, one, two, three, waitLift, keyboard, penGap }
    private var keyboardIDs = Set<UInt8>()
    private enum TwoFinger { case undecided, pinch, rotate, scroll }

    private var phase = Phase.none
    private var pinchingBoard = false
    private var trackpad: TrackpadControl.Session?

    // One finger
    private var oneID: UInt8?
    private var palmIDs = Set<UInt8>()
    private var sizedPalmIDs = Set<UInt8>()
    private var bigIDs = Set<UInt8>()
    private var firstSeen: [UInt8: TimeInterval] = [:]
    private var gapTimer: Timer?
    private var onePoint = CGPoint.zero
    private var oneStart = CGPoint.zero
    private var oneButtonDown = false
    private var oneMoveTime: TimeInterval = 0
    private var oneVelocity = CGVector.zero
    private var gapStart: TimeInterval = 0
    private var clicks: Int64 = 1
    private var lastTap: (t: TimeInterval, p: CGPoint, clicks: Int64)?

    // Two fingers
    private var twoMode = TwoFinger.undecided
    private var twoStartTime: TimeInterval = 0
    private var c0 = CGPoint.zero, cPrev = CGPoint.zero
    private var d0: CGFloat = 0, dPrev: CGFloat = 0
    private var a0: CGFloat = 0, aPrev: CGFloat = 0
    private var twoMoved: CGFloat = 0

    // Three fingers
    private var threeStart = CGPoint.zero
    private var threeFired = false

    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    func reset() {
        switch phase {
        case .one: cancelOne()
        case .two: endTwo(tapAllowed: false)
        case .penGap: finishPenGap()
        default: break
        }
        phase = .none
    }

    func update(_ cs: [Contact]) {
        if let handler = calibrationHandler {
            if phase == .none, let c = cs.first {
                handler(c.raw.x, c.raw.y)
                phase = .waitLift
            } else if cs.isEmpty {
                phase = .none
            }
            return
        }
        let kb = OnScreenKeyboard.shared
        if phase == .keyboard || (phase == .none && cs.first.map { kb.contains($0.p) } == true) {
            phase = .keyboard
            let ids = Set(cs.map(\.id))
            for id in keyboardIDs.subtracting(ids) { kb.release(id) }
            for c in cs {
                if keyboardIDs.contains(c.id) { kb.move(c.id, c.p) } else if kb.contains(c.p) { kb.press(c.id, c.p) }
            }
            keyboardIDs = ids.filter { id in keyboardIDs.contains(id) || cs.contains { $0.id == id && kb.contains($0.p) } }
            if cs.isEmpty { phase = .none }
            return
        }
        let all = cs
        let cs = rejectPalms(cs)
        // Palm rejection can switch on mid-gesture (the drawing-tool check is
        // asynchronous); drop the multi-finger gesture and follow the pen.
        if cs.count < all.count && (phase == .two || phase == .three || phase == .waitLift) {
            if phase == .two { endTwo(tapAllowed: false) }
            phase = .none
        }
        if phase == .one, let id = oneID, palmIDs.contains(id) {
            cancelOne()
            phase = .none
        }
        let n = cs.count
        switch phase {
        case .none:
            begin(cs)
        case .one:
            if n == 1 && cs[0].id != oneID {
                cancelOne()
                begin(cs)
            } else if n == 1 {
                moveOne(cs[0].p)
            } else if n == 0 && drawingActive && (gesture == .dragging || touchOnCanvas) {
                startPenGap()
            } else if n == 0 {
                endOne()
                phase = .none
            } else {
                cancelOne()
                begin(cs)
            }
        case .two:
            if n == 2 {
                moveTwo(cs)
            } else if n > 2 {
                endTwo(tapAllowed: false)
                begin(cs)
            } else {
                endTwo(tapAllowed: true)
                phase = n == 0 ? .none : .waitLift
            }
        case .three:
            if n >= 3 { moveThree(cs) } else { phase = n == 0 ? .none : .waitLift }
        case .waitLift:
            if n == 0 { phase = .none }
        case .keyboard:
            break
        case .penGap:
            // A skip comes back where the pen was heading; a deliberate lift (the
            // next bar of an E) lands somewhere else.
            if let c = cs.first(where: { continuesStroke($0.p) }) {
                gapTimer?.invalidate()
                if prefs.verbose { log("multi-touch: pen skip bridged (\(Int((now - gapStart) * 1000))ms)") }
                oneID = c.id
                phase = .one
                moveOne(c.p)
            } else if n > 0 {
                if prefs.verbose { log("multi-touch: new stroke after lift") }
                finishPenGap()
                begin(cs)
            }
        }
    }

    // A passive stylus skips for a few frames mid-stroke; the stroke stays open
    // that long and continues if the pen comes back close to where it left.
    private func startPenGap() {
        phase = .penGap
        gapStart = now
        gapTimer?.invalidate()
        gapTimer = commonTimer(penGapTimeout, repeats: false) { [weak self] _ in
            guard let self, self.phase == .penGap else { return }
            self.finishPenGap()
        }
    }

    // A skip comes back very close, or further along the way the pen was moving.
    // A deliberate lift to start the next stroke (the next bar of an E, back to
    // the top of a B) jumps back against the direction of travel.
    private func continuesStroke(_ p: CGPoint) -> Bool {
        let d = CGVector(dx: p.x - onePoint.x, dy: p.y - onePoint.y)
        let dist = hypot(d.dx, d.dy)
        if dist < penGapNear { return true }
        let speed = hypot(oneVelocity.dx, oneVelocity.dy)
        guard speed > penGapMinSpeed else { return false }
        let cosAngle = (d.dx * oneVelocity.dx + d.dy * oneVelocity.dy) / (dist * speed)
        let reach = speed * CGFloat(now - gapStart + 0.05) * 1.6 + penGapNear
        return cosAngle > penGapMaxTurnCos && dist < reach
    }

    private func finishPenGap() {
        gapTimer?.invalidate()
        endOne()
        phase = .none
    }

    // While a drawing tool is on, a resting hand is ignored until it lifts. The
    // pen tip always reads 1x1, while a palm or finger reads larger in at least
    // some frames, so anything that ever reads larger is hand. Among the small
    // contacts, the one already drawing stays the pen; otherwise the newest is,
    // since fingers settle first and the pen comes down last. Contacts landing
    // together with nothing resting yet are a hand coming down.
    private func rejectPalms(_ cs: [Contact]) -> [Contact] {
        let ids = Set(cs.map(\.id))
        palmIDs.formIntersection(ids)
        sizedPalmIDs.formIntersection(ids)
        firstSeen = firstSeen.filter { ids.contains($0.key) }
        for c in cs where firstSeen[c.id] == nil { firstSeen[c.id] = now }
        defer { handResting = !sizedPalmIDs.isEmpty }
        guard drawingActive else {
            palmIDs.removeAll()
            sizedPalmIDs.removeAll()
            return cs
        }
        // A finger drawing on its own may read large too, so size only counts once
        // something else is touching.
        let drawingID = phase == .one && gesture == .dragging ? oneID : nil
        bigIDs.formIntersection(ids)
        for c in cs where c.size.w * c.size.h >= (c.id == drawingID ? 4 : 2) { bigIDs.insert(c.id) }
        if cs.count > 1 {
            sizedPalmIDs.formUnion(bigIDs)
            palmIDs.formUnion(bigIDs)
        }
        let live = cs.filter { !palmIDs.contains($0.id) }
        // Two fingertips on the whiteboard are a pinch. A fingertip sometimes reads 2x2,
        // so only a really large contact is still the hand.
        let fingers = cs.filter { $0.size.w * $0.size.h < 12 && Whiteboard.shared.canvasContainsTouch($0.p) }
        if fingers.count == 2 && cs.filter({ Whiteboard.shared.canvasContainsTouch($0.p) }).count == 2 {
            palmIDs.subtract(fingers.map(\.id))
            sizedPalmIDs.subtract(fingers.map(\.id))
            return fingers
        }
        if palmIDs.isEmpty && live.count > 1 {
            let times = live.compactMap { firstSeen[$0.id] }
            if let first = times.min(), let last = times.max(), last - first < handLandingWindow {
                palmIDs.formUnion(live.map(\.id))
                if prefs.verbose { log("multi-touch: hand landed, \(live.count) contacts rejected") }
                return []
            }
        }
        guard live.count > 1 else { return live }
        let pen = live.first { $0.id == drawingID }
            ?? live.max { (firstSeen[$0.id] ?? 0) < (firstSeen[$1.id] ?? 0) }!
        for c in live where c.id != pen.id { palmIDs.insert(c.id) }
        if prefs.verbose { log("multi-touch: palm rejected, pen is #\(pen.id)") }
        return [pen]
    }

    private func begin(_ cs: [Contact]) {
        oneID = cs.count == 1 ? cs[0].id : nil
        if cs.count > 1, let top = cs.min(by: { $0.p.y < $1.p.y }) { refreshDrawingState(at: top.p) }
        switch cs.count {
        case 0: phase = .none
        case 1: beginOne(cs[0].p)
        case 2: beginTwo(cs)
        default: beginThree(cs)
        }
    }

    // MARK: One finger: tap, drag to scroll, hold to drag

    private func send(_ type: CGEventType, _ p: CGPoint) {
        guard let e = mouseEvent(type, p, clicks: clicks) else { return }
        if prefs.scrollEnabled && handleGesture(type, e, at: p) { return }
        post(e)
    }

    private func beginOne(_ p: CGPoint) {
        phase = .one
        onePoint = p
        oneStart = p
        oneVelocity = .zero
        oneMoveTime = now
        if let last = lastTap, now - last.t < NSEvent.doubleClickInterval,
           hypot(p.x - last.p.x, p.y - last.p.y) < 24 {
            clicks = last.clicks + 1
        } else {
            clicks = 1
        }
        trackpad = TrackpadControl.arm(at: p)
        CGWarpMouseCursorPosition(p)
        if let move = mouseEvent(.mouseMoved, p) { post(move) }
        oneButtonDown = !prefs.scrollEnabled
        send(.leftMouseDown, p)
    }

    private func moveOne(_ p: CGPoint) {
        if var session = trackpad {
            let tookOver = TrackpadControl.update(&session, to: p)
            trackpad = session
            if session.engaged {
                if tookOver { abandonPointer() }
                onePoint = p
                return
            }
        }
        guard p != onePoint else { return }
        // Spans pen skips too, so the direction survives them.
        let dt = now - oneMoveTime
        if dt > 0.002 && dt < 0.25 {
            let v = CGVector(dx: (p.x - onePoint.x) / dt, dy: (p.y - onePoint.y) / dt)
            oneVelocity = CGVector(dx: (oneVelocity.dx + v.dx) / 2, dy: (oneVelocity.dy + v.dy) / 2)
        } else {
            oneVelocity = .zero
        }
        oneMoveTime = now
        onePoint = p
        send(.leftMouseDragged, p)
    }

    private func endOne() {
        if let session = trackpad {
            trackpad = nil
            if session.engaged {
                TrackpadControl.finish(session)
                return
            }
        }
        let moved = hypot(onePoint.x - oneStart.x, onePoint.y - oneStart.y)
        let wasTap = moved <= tapSlop
        lastTap = wasTap ? (now, oneStart, clicks) : nil
        if prefs.verbose { log("multi-touch: one-finger end gesture=\(gesture) moved=\(Int(moved))px") }
        if wasTap && !prefs.scrollEnabled { OnScreenKeyboard.shared.touchTapped() }
        send(.leftMouseUp, onePoint)
    }

    // The edge swipe took over, so the click or scroll that had started must stop.
    private func abandonPointer() {
        longPressTimer?.invalidate()
        switch gesture {
        case .scrolling:
            postScroll(.zero, phase: 4, momentum: 0)
        case .dragging:
            if let up = mouseEvent(.leftMouseUp, onePoint, clicks: clicks) { post(up) }
        default:
            if oneButtonDown, let up = mouseEvent(.leftMouseUp, onePoint, clicks: clicks) { post(up) }
        }
        gesture = .idle
        downEvent = nil
        oneButtonDown = false
        immediateCanvasTouch = false
    }

    private func cancelOne() {
        if let session = trackpad {
            trackpad = nil
            if session.engaged { TrackpadControl.finish(session) }
        }
        switch gesture {
        case .pending:
            longPressTimer?.invalidate()
        case .scrolling:
            postScroll(.zero, phase: 4, momentum: 0)
        case .dragging:
            oneButtonDown = true
            if immediateCanvasTouch { Whiteboard.shared.canvas.cancelStroke() }
        case .idle:
            break
        }
        gesture = .idle
        immediateCanvasTouch = false
        if oneButtonDown, let up = mouseEvent(.leftMouseUp, onePoint, clicks: clicks) { post(up) }
        oneButtonDown = false
        lastTap = nil
    }

    // MARK: Two fingers: pinch, rotate, scroll, tap for right-click

    private func metrics(_ cs: [Contact]) -> (c: CGPoint, d: CGFloat, a: CGFloat) {
        let a = cs[0].p, b = cs[1].p
        return (CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2), hypot(b.x - a.x, b.y - a.y), atan2(b.y - a.y, b.x - a.x))
    }

    private func angleDelta(_ a: CGFloat, _ b: CGFloat) -> CGFloat {
        var d = a - b
        while d > .pi { d -= 2 * .pi }
        while d < -.pi { d += 2 * .pi }
        return d
    }

    private func beginTwo(_ cs: [Contact]) {
        phase = .two
        twoMode = .undecided
        twoStartTime = now
        twoMoved = 0
        (c0, d0, a0) = metrics(cs)
        (cPrev, dPrev, aPrev) = (c0, d0, a0)
        pinchingBoard = false
        stopMomentum()
        CGWarpMouseCursorPosition(c0)
        if let move = mouseEvent(.mouseMoved, c0) { post(move) }
        focusWindow(at: c0)
    }

    private func moveTwo(_ cs: [Contact]) {
        let (c, d, a) = metrics(cs)
        twoMoved = max(twoMoved, hypot(c.x - c0.x, c.y - c0.y), abs(d - d0))
        if twoMode == .undecided {
            defer { if prefs.verbose && twoMode != .undecided { log("multi-touch: two-finger \(twoMode)") } }
            // With one finger held still, a pinch also moves the midpoint by half the
            // distance change, so compare the two instead of racing fixed thresholds.
            let spread = abs(d - d0), pan = hypot(c.x - c0.x, c.y - c0.y)
            if spread > 16 && spread > pan {
                twoMode = .pinch
                pinchingBoard = Whiteboard.shared.canvasContainsTouch(c0)
                if !pinchingBoard { postGesture(gestureSubtypeMagnify, phase: gesturePhaseBegan, value: 0, at: c0) }
            } else if prefs.rotateEnabled && abs(angleDelta(a, a0)) > 15 * .pi / 180 {
                twoMode = .rotate
                postGesture(gestureSubtypeRotate, phase: gesturePhaseBegan, value: 0, at: c0)
            } else if pan > 16 && spread < pan / 2 {
                twoMode = .scroll
                startPoint = c0
                scrollRemainder = .zero
                samples = []
                let dx = abs(c.x - c0.x), dy = abs(c.y - c0.y)
                lockedAxis = (x: dx * 2 > dy, y: dy * 2 > dx)
                postScroll(.zero, phase: 1, momentum: 0)
            }
        }
        switch twoMode {
        case .undecided:
            break
        case .pinch:
            if pinchingBoard {
                let scale = d0 > 0 ? d / d0 : 1
                let at = c0
                DispatchQueue.main.async { Whiteboard.shared.applyPinch(scale: scale, at: at) }
            } else if dPrev > 0 {
                postGesture(gestureSubtypeMagnify, phase: gesturePhaseChanged, value: Double(d / dPrev - 1), at: c0)
            }
        case .rotate:
            // Screen y points down, so a clockwise turn has a positive angle; macOS wants counterclockwise positive.
            postGesture(gestureSubtypeRotate, phase: gesturePhaseChanged,
                        value: Double(-angleDelta(a, aPrev) * 180 / .pi), at: c0)
        case .scroll:
            recordSample(c)
            postScroll(CGVector(dx: lockedAxis.x ? c.x - cPrev.x : 0, dy: lockedAxis.y ? c.y - cPrev.y : 0),
                       phase: 2, momentum: 0)
        }
        (cPrev, dPrev, aPrev) = (c, d, a)
    }

    private func endTwo(tapAllowed: Bool) {
        switch twoMode {
        case .undecided:
            if tapAllowed && now - twoStartTime < 0.35 && twoMoved < 12 {
                if let down = mouseEvent(.rightMouseDown, c0, button: .right),
                   let up = mouseEvent(.rightMouseUp, c0, button: .right) {
                    post(down)
                    post(up)
                }
            }
        case .pinch:
            if pinchingBoard {
                DispatchQueue.main.async { Whiteboard.shared.endPinch() }
            } else {
                postGesture(gestureSubtypeMagnify, phase: gesturePhaseEnded, value: 0, at: c0)
            }
            pinchingBoard = false
        case .rotate:
            postGesture(gestureSubtypeRotate, phase: gesturePhaseEnded, value: 0, at: c0)
        case .scroll:
            velocity = releaseVelocity()
            postScroll(.zero, phase: 4, momentum: 0)
            startMomentum()
        }
        twoMode = .undecided
    }

    // MARK: Three fingers: swipe to switch Spaces, Mission Control, App Exposé

    private func centroid(_ cs: [Contact]) -> CGPoint {
        let n = CGFloat(cs.count)
        return CGPoint(x: cs.reduce(0) { $0 + $1.p.x } / n, y: cs.reduce(0) { $0 + $1.p.y } / n)
    }

    private func beginThree(_ cs: [Contact]) {
        phase = .three
        threeStart = centroid(cs)
        threeFired = false
        stopMomentum()
    }

    private func moveThree(_ cs: [Contact]) {
        guard prefs.threeFingerSwipeEnabled, !threeFired else { return }
        let c = centroid(cs)
        let dx = c.x - threeStart.x, dy = c.y - threeStart.y
        guard max(abs(dx), abs(dy)) > 100 else { return }
        threeFired = true
        let flags: CGEventFlags = [.maskControl, .maskSecondaryFn, .maskNumericPad]
        if abs(dx) > abs(dy) {
            // Like the trackpad: swiping left reveals the Space on the right.
            postKey(dx < 0 ? 124 : 123, flags: flags)
        } else {
            postKey(dy < 0 ? 126 : 125, flags: flags) // up: Mission Control, down: App Exposé
        }
    }
}
