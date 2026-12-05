import AppKit
import ApplicationServices
import CoreGraphics
import Darwin

// Edge swipes on the touch display. Just swipe, or hold Fn or Option if that is chosen.
// Right edge: volume. Left edge: screen brightness. Top edge: keyboard brightness.
// Bottom edge: the frontmost app's video position, by how far along the edge the finger is.
enum TrackpadControl {
    enum Edge { case left, right, top, bottom }

    struct Session {
        var edge: Edge
        var origin: CGPoint
        var last: CGPoint
        var engaged = false
        var bank: CGFloat = 0
        fileprivate var seekStarted = false
    }

    private static let band: CGFloat = 96
    private static let engageDistance: CGFloat = 16
    private static let pointsPerStep: CGFloat = 24

    private static let soundUp = 0
    private static let soundDown = 1
    private static let brightnessUp = 2
    private static let brightnessDown = 3
    private static let illuminationUp = 21
    private static let illuminationDown = 22

    static func arm(at p: CGPoint) -> Session? {
        guard prefs.trackpadControlEnabled, modifierHeld(), let edge = edge(at: p) else { return nil }
        if prefs.verbose { log("trackpad: armed \(edge)") }
        return Session(edge: edge, origin: p, last: p)
    }

    static func start() {
        note(flags: CGEventSource.flagsState(.hidSystemState))
        startBuiltInTrackpad()
    }

    // The event tap reports Fn and Option here. Mouse events often omit them, so only flag changes update this.
    static func note(flags: CGEventFlags) {
        flagLock.lock()
        fnLatched = flags.contains(.maskSecondaryFn)
        optionLatched = flags.contains(.maskAlternate)
        flagLock.unlock()
    }

    // Mouse-mode touches (multi-touch off). Nil means this event is not an edge swipe.
    struct PointerDecision {
        var swallow = false
        var tookOver = false
    }

    static func pointerEvent(_ type: CGEventType, at p: CGPoint) -> PointerDecision? {
        guard !MultiTouch.shared.isActive else { return nil }
        switch type {
        case .leftMouseDown:
            pointer = arm(at: p)
            return pointer == nil ? nil : PointerDecision()
        case .leftMouseDragged:
            guard var session = pointer else { return nil }
            let tookOver = update(&session, to: p)
            pointer = session
            return PointerDecision(swallow: session.engaged, tookOver: tookOver)
        case .leftMouseUp:
            guard let session = pointer else { return nil }
            pointer = nil
            if session.engaged { finish(session) }
            return PointerDecision(swallow: session.engaged)
        default:
            return nil
        }
    }

    // True on the move that first takes the touch over from the pointer.
    static func update(_ s: inout Session, to p: CGPoint) -> Bool {
        var tookOver = false
        if !s.engaged {
            let dx = p.x - s.origin.x
            let dy = p.y - s.origin.y
            let along: CGFloat
            let across: CGFloat
            switch s.edge {
            case .left, .right:
                along = abs(dy)
                across = abs(dx)
            case .top, .bottom:
                along = abs(dx)
                across = abs(dy)
            }
            guard along >= engageDistance, along > across else { return false }
            s.engaged = true
            tookOver = true
            log("trackpad: \(s.edge) swipe")
            if s.edge != .bottom { s.last = s.origin }
        }
        if s.edge == .bottom {
            let starting = !s.seekStarted
            s.seekStarted = true
            s.last = p
            enqueueSeek(fraction(p), starting: starting, ending: false)
        } else {
            applyMedia(&s, to: p)
        }
        return tookOver
    }

    static func finish(_ s: Session) {
        guard s.engaged, s.edge == .bottom else { return }
        enqueueSeek(fraction(s.last), starting: false, ending: true)
    }

    // MARK: Modifier and edge

    private static let flagLock = NSLock()
    private static var fnLatched = false
    private static var optionLatched = false
    private static var pointer: Session?

    private static func modifierHeld() -> Bool {
        switch prefs.trackpadModifier {
        case "none":
            return true
        case "option":
            return latchedOption || flagDown(.maskAlternate)
        default:
            return latchedFn || flagDown(.maskSecondaryFn)
        }
    }

    private static var latchedFn: Bool {
        flagLock.lock(); defer { flagLock.unlock() }
        return fnLatched
    }

    private static var latchedOption: Bool {
        flagLock.lock(); defer { flagLock.unlock() }
        return optionLatched
    }

    private static func flagDown(_ flag: CGEventFlags) -> Bool {
        CGEventSource.flagsState(.hidSystemState).contains(flag)
            || CGEventSource.flagsState(.combinedSessionState).contains(flag)
    }

    private static func edge(at p: CGPoint) -> Edge? {
        guard let bounds = targetBounds, bounds.insetBy(dx: -4, dy: -4).contains(p) else { return nil }
        if Whiteboard.shared.canvasContainsTouch(p) { return nil }
        if OnScreenKeyboard.shared.frameCG.contains(p) { return nil }
        let distances: [(Edge, CGFloat)] = [
            (.left, p.x - bounds.minX),
            (.right, bounds.maxX - p.x),
            (.top, p.y - bounds.minY),
            (.bottom, bounds.maxY - p.y),
        ]
        guard let nearest = distances.min(by: { $0.1 < $1.1 }), nearest.1 <= band else { return nil }
        return nearest.0
    }

    // MARK: Volume, brightness, keyboard backlight

    // Finger moving up (left and right edges) or right (top edge) raises the level.
    private static func applyMedia(_ s: inout Session, to p: CGPoint) {
        let delta: CGFloat
        let raise: Int
        let lower: Int
        switch s.edge {
        case .right:
            delta = s.last.y - p.y
            raise = soundUp
            lower = soundDown
        case .left:
            delta = s.last.y - p.y
            raise = brightnessUp
            lower = brightnessDown
        case .top:
            delta = p.x - s.last.x
            raise = illuminationUp
            lower = illuminationDown
        case .bottom:
            return
        }
        s.last = p
        s.bank += delta
        while s.bank >= pointsPerStep {
            s.bank -= pointsPerStep
            tapKey(raise)
            if prefs.verbose { log("trackpad: key \(raise)") }
        }
        while s.bank <= -pointsPerStep {
            s.bank += pointsPerStep
            tapKey(lower)
            if prefs.verbose { log("trackpad: key \(lower)") }
        }
    }

    private static func fraction(_ p: CGPoint) -> CGFloat {
        guard let bounds = targetBounds, bounds.width > 1 else { return 0 }
        return min(1, max(0, (p.x - bounds.minX) / bounds.width))
    }

    private static func tapKey(_ code: Int) {
        for down in [true, false] {
            let flag = down ? 0xA00 : 0xB00
            guard let event = NSEvent.otherEvent(
                with: .systemDefined,
                location: .zero,
                modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(flag)),
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                subtype: 8,
                data1: (code << 16) | flag,
                data2: -1
            )?.cgEvent else { continue }
            post(event)
        }
    }

    // MARK: Video position

    private struct SeekState {
        var slider: AXUIElement?
        var frame: CGRect?
        var label = ""
        var useKeys = false
        var lastDigit = -1
        var lastSet: TimeInterval = 0
    }

    private static var seek = SeekState()
    // ANSI key codes for 0...9. YouTube jumps to that tenth of the video.
    private static let digitKey: [CGKeyCode] = [29, 18, 19, 20, 21, 23, 22, 26, 28, 25]
    private static let browserNames = ["Google Chrome", "Safari", "Firefox", "Arc", "Microsoft Edge", "Brave Browser", "Chromium", "Opera", "Vivaldi", "Orion", "Dia"]

    private static func enqueueSeek(_ fraction: CGFloat, starting: Bool, ending: Bool) {
        focusQueue.async { performSeek(fraction, starting: starting, ending: ending) }
    }

    private static func performSeek(_ fraction: CGFloat, starting: Bool, ending: Bool) {
        let clamped = min(1, max(0, fraction))
        if starting {
            seek = SeekState()
            if let found = findSeekTarget() {
                seek.slider = found.slider
                seek.frame = found.frame
                seek.label = found.label
                log("trackpad: seek slider \(found.label) \(found.frame)")
            } else if frontIsBrowser() {
                seek.useKeys = true
                log("trackpad: seek with number keys")
            } else {
                log("trackpad: no YouTube video to seek")
            }
        }
        if seek.slider != nil, let frame = seek.frame {
            // Writing the slider value reports success and then YouTube ignores it.
            // A click on the bar is what actually jumps the video.
            let now = ProcessInfo.processInfo.systemUptime
            if now - seek.lastSet > 0.08 || ending {
                seek.lastSet = now
                clickFraction(clamped, in: frame)
            }
            return
        }
        guard seek.useKeys else { return }
        if clamped >= 0.97 {
            guard seek.lastDigit != 10 else { return }
            seek.lastDigit = 10
            postKey(119, flags: [])
            return
        }
        let digit = min(9, Int(clamped * 10))
        guard digit != seek.lastDigit else { return }
        seek.lastDigit = digit
        postKey(digitKey[digit], flags: [])
    }

    private struct SeekTarget {
        var slider: AXUIElement?
        var frame: CGRect
        var label: String
    }

    private static func findSeekTarget() -> SeekTarget? {
        for app in seekApplications() {
            let application = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(application, 1)
            enableWebAccessibility(application)
            var windowsValue: CFTypeRef?
            guard AXUIElementCopyAttributeValue(application, kAXWindowsAttribute as CFString, &windowsValue) == .success,
                  let windows = windowsValue as? [AXUIElement], !windows.isEmpty else { continue }
            let ordered = windows.sorted {
                axString($0, kAXTitleAttribute).localizedCaseInsensitiveContains("youtube")
                    && !axString($1, kAXTitleAttribute).localizedCaseInsensitiveContains("youtube")
            }
            for window in ordered {
                if let found = sliderByHitTest(window) ?? sliderBySearch(window) { return found }
            }
        }
        return nil
    }

    private static func seekApplications() -> [NSRunningApplication] {
        var apps: [NSRunningApplication] = []
        if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != getpid() {
            apps.append(front)
        }
        for app in NSWorkspace.shared.runningApplications {
            guard app.processIdentifier != getpid(),
                  browserNames.contains(app.localizedName ?? ""),
                  !apps.contains(where: { $0.processIdentifier == app.processIdentifier }) else { continue }
            apps.append(app)
        }
        return apps
    }

    private static func frontIsBrowser() -> Bool {
        guard let name = NSWorkspace.shared.frontmostApplication?.localizedName else { return false }
        return browserNames.contains(name)
    }

    // Chrome hides the page from accessibility until this is set, so the seek bar does not exist yet.
    private static func enableWebAccessibility(_ application: AXUIElement) {
        AXUIElementSetAttributeValue(application, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(application, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    }

    private static func sliderByHitTest(_ window: AXUIElement) -> SeekTarget? {
        guard let frame = axFrame(window), frame.width > 40, frame.height > 40 else { return nil }
        let system = AXUIElementCreateSystemWide()
        let probes = [
            CGPoint(x: frame.midX, y: frame.minY + frame.height * 0.38),
            CGPoint(x: frame.midX, y: frame.minY + frame.height * 0.55),
            CGPoint(x: frame.midX, y: frame.maxY - 70),
        ]
        for probe in probes {
            var hit: AXUIElement?
            guard AXUIElementCopyElementAtPosition(system, Float(probe.x), Float(probe.y), &hit) == .success,
                  var element = hit else { continue }
            for _ in 0..<28 {
                let nearby = [element] + axChildren(element) + axChildren(element).flatMap(axChildren)
                if let found = bestSlider(in: nearby) { return found }
                var parent: CFTypeRef?
                guard AXUIElementCopyAttributeValue(element, kAXParentAttribute as CFString, &parent) == .success,
                      let parent, CFGetTypeID(parent) == AXUIElementGetTypeID() else { break }
                element = parent as! AXUIElement
            }
        }
        return nil
    }

    private static func sliderBySearch(_ window: AXUIElement) -> SeekTarget? {
        let skip: Set = ["AXMenuBar", "AXMenu", "AXMenuItem", "AXList", "AXTable", "AXOutline", "AXStaticText", "AXImage", "AXButton"]
        var queue = [window]
        var seen = 0
        var best: SeekTarget?
        var bestScore = 0
        while !queue.isEmpty && seen < 1200 {
            let element = queue.removeFirst()
            seen += 1
            let role = axString(element, kAXRoleAttribute)
            if role == "AXSlider", let candidate = sliderTarget(element), candidate.score > bestScore {
                bestScore = candidate.score
                best = candidate.target
                if bestScore >= 5 { break }
            }
            if skip.contains(role) { continue }
            queue.append(contentsOf: axChildren(element))
        }
        return best
    }

    private static func bestSlider(in elements: [AXUIElement]) -> SeekTarget? {
        var best: SeekTarget?
        var bestScore = 0
        for element in elements {
            guard axString(element, kAXRoleAttribute) == "AXSlider",
                  let candidate = sliderTarget(element), candidate.score > bestScore else { continue }
            bestScore = candidate.score
            best = candidate.target
        }
        return best
    }

    private static func sliderTarget(_ element: AXUIElement) -> (target: SeekTarget, score: Int)? {
        guard let frame = axFrame(element), frame.width > 160, frame.width > frame.height * 4 else { return nil }
        let label = (axString(element, kAXDescriptionAttribute) + " " + axString(element, kAXTitleAttribute))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let lowered = label.lowercased()
        var score = 1
        if lowered.contains("seek") || lowered.contains("progress") || lowered.contains("timeline")
            || lowered.contains("scrub") || lowered.contains("playback") { score = 5 }
        return (SeekTarget(slider: element, frame: frame, label: label.isEmpty ? "slider" : label), score)
    }

    // Press the bar when the browser will not take a written value. Put the pointer back afterwards.
    private static func clickFraction(_ fraction: CGFloat, in frame: CGRect) {
        let point = CGPoint(x: frame.minX + min(1, max(0, fraction)) * frame.width, y: frame.midY)
        let back = CGEvent(source: nil)?.location
        CGWarpMouseCursorPosition(point)
        if let down = mouseEvent(.leftMouseDown, point) { post(down) }
        if let up = mouseEvent(.leftMouseUp, point) { post(up) }
        if let back { CGWarpMouseCursorPosition(back) }
    }

    @discardableResult
    private static func setSlider(_ element: AXUIElement, fraction: CGFloat) -> Bool {
        var settable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable) == .success,
              settable.boolValue else { return false }
        var minValue: CFTypeRef?, maxValue: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXMinValueAttribute as CFString, &minValue)
        AXUIElementCopyAttributeValue(element, kAXMaxValueAttribute as CFString, &maxValue)
        let lo = (minValue as? NSNumber)?.doubleValue ?? 0
        let hi = (maxValue as? NSNumber)?.doubleValue ?? 1
        guard hi > lo else { return false }
        let value = lo + Double(fraction) * (hi - lo)
        return AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, NSNumber(value: value)) == .success
    }

    private static func axChildren(_ element: AXUIElement) -> [AXUIElement] {
        var kids: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &kids)
        return (kids as? [AXUIElement]) ?? []
    }

    private static func axString(_ element: AXUIElement, _ attribute: String) -> String {
        var value: CFTypeRef?
        AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        return (value as? String) ?? ""
    }

    // MARK: MacBook trackpad

    // The touch display is a different device. These swipes use the finger's place
    // on the built-in trackpad, which mouse events do not report.
    private static let padBand: CGFloat = 0.15
    private static let padEngage: CGFloat = 0.045
    private static let padStep: CGFloat = 0.06
    private static let padLock = NSLock()
    private static var pad: PadSwipe?
    private static var padSuppress = false
    private static var padCursor: CGPoint?
    private static var padButtonDown = false
    private static var ignoredFinger: Int32?
    private static var padLibrary: UnsafeMutableRawPointer?
    private static var loggedBadFinger = false

    private struct PadFinger {
        var id: Int32
        var state: Int32
        var x: CGFloat
        var y: CGFloat
    }

    private struct PadSwipe {
        var id: Int32
        var edge: Edge
        var originX: CGFloat
        var originY: CGFloat
        var lastX: CGFloat
        var lastY: CGFloat
        var engaged = false
        var bank: CGFloat = 0
        var seekStarted = false
    }

    static var shouldSuppressPointer: Bool {
        padLock.lock()
        defer { padLock.unlock() }
        return padSuppress
    }

    static func notePointer(_ type: CGEventType) {
        guard type == .leftMouseDown || type == .leftMouseUp else { return }
        padLock.lock()
        padButtonDown = type == .leftMouseDown
        padLock.unlock()
    }

    fileprivate static func ingestBuiltIn(_ raw: UnsafeMutableRawPointer?, count: Int32) {
        guard prefs.trackpadControlEnabled else {
            endPad()
            return
        }
        let active = padFingers(raw, count: Int(count)).filter { (1...6).contains($0.state) && $0.state != 2 }
        guard active.count == 1, let finger = active.first else {
            endPad()
            return
        }
        guard finger.x >= -0.05, finger.x <= 1.05, finger.y >= -0.05, finger.y <= 1.05 else {
            if !loggedBadFinger {
                loggedBadFinger = true
                log("trackpad: unexpected finger state=\(finger.state) x=\(finger.x) y=\(finger.y)")
            }
            return
        }
        let x = min(1, max(0, finger.x))
        let y = min(1, max(0, finger.y))
        var keys: [(Int)] = []
        var seek: (CGFloat, Bool)?
        var justEngaged = false
        var restore: (CGPoint, Bool)?

        padLock.lock()
        if pad == nil {
            if ignoredFinger == finger.id {
                padLock.unlock()
                return
            }
            if modifierHeld(), let edge = padEdge(x: x, y: y) {
                padCursor = CGEvent(source: nil)?.location
                pad = PadSwipe(id: finger.id, edge: edge, originX: x, originY: y, lastX: x, lastY: y)
                if prefs.verbose { log("trackpad: armed \(edge) finger \(String(format: "%.2f,%.2f", x, y))") }
            } else {
                ignoredFinger = finger.id
                padLock.unlock()
                return
            }
        }
        guard var swipe = pad, swipe.id == finger.id else {
            padLock.unlock()
            return
        }
        if !swipe.engaged {
            let dx = x - swipe.originX
            let dy = y - swipe.originY
            let along: CGFloat
            let across: CGFloat
            switch swipe.edge {
            case .left, .right:
                along = abs(dy)
                across = abs(dx)
            case .top, .bottom:
                along = abs(dx)
                across = abs(dy)
            }
            if along < padEngage || along <= across {
                pad = swipe
                padLock.unlock()
                return
            }
            swipe.engaged = true
            swipe.lastX = swipe.originX
            swipe.lastY = swipe.originY
            padSuppress = true
            justEngaged = true
            if let cursor = padCursor { restore = (cursor, padButtonDown) }
            padButtonDown = false
        }
        if swipe.edge == .bottom {
            seek = (x, !swipe.seekStarted)
            swipe.seekStarted = true
            swipe.lastX = x
            swipe.lastY = y
        } else {
            keys = padSteps(&swipe, x: x, y: y)
        }
        pad = swipe
        padLock.unlock()

        if justEngaged, let swipe = padLockedEdge() { log("trackpad: \(swipe) swipe") }
        if let restore {
            DispatchQueue.main.async {
                CGWarpMouseCursorPosition(restore.0)
                if restore.1, let up = mouseEvent(.leftMouseUp, restore.0) { post(up) }
            }
        }
        for code in keys { tapKey(code) }
        if let seek { enqueueSeek(seek.0, starting: seek.1, ending: false) }
    }

    private static func padLockedEdge() -> Edge? {
        padLock.lock()
        defer { padLock.unlock() }
        return pad?.edge
    }

    private static func endPad() {
        padLock.lock()
        let swipe = pad
        pad = nil
        padSuppress = false
        ignoredFinger = nil
        padLock.unlock()
        guard let swipe, swipe.engaged, swipe.edge == .bottom else { return }
        enqueueSeek(swipe.lastX, starting: false, ending: true)
    }

    // y grows toward the keyboard. Moving that way on the left or right edge raises the level.
    // Returns the media-key codes to post after the lock is released.
    private static func padSteps(_ swipe: inout PadSwipe, x: CGFloat, y: CGFloat) -> [Int] {
        let delta: CGFloat
        let raise: Int
        let lower: Int
        switch swipe.edge {
        case .right:
            delta = y - swipe.lastY
            raise = soundUp
            lower = soundDown
        case .left:
            delta = y - swipe.lastY
            raise = brightnessUp
            lower = brightnessDown
        case .top:
            delta = x - swipe.lastX
            raise = illuminationUp
            lower = illuminationDown
        case .bottom:
            return []
        }
        swipe.lastX = x
        swipe.lastY = y
        swipe.bank += delta
        var codes: [Int] = []
        while swipe.bank >= padStep {
            swipe.bank -= padStep
            codes.append(raise)
        }
        while swipe.bank <= -padStep {
            swipe.bank += padStep
            codes.append(lower)
        }
        return codes
    }

    private static func padEdge(x: CGFloat, y: CGFloat) -> Edge? {
        let distances: [(Edge, CGFloat)] = [
            (.left, x),
            (.right, 1 - x),
            (.top, 1 - y),
            (.bottom, y),
        ]
        guard let nearest = distances.min(by: { $0.1 < $1.1 }), nearest.1 <= padBand else { return nil }
        return nearest.0
    }

    private static func padFingers(_ raw: UnsafeMutableRawPointer?, count: Int) -> [PadFinger] {
        guard let raw, count > 0, count <= 12 else { return [] }
        let stride = 96
        var fingers: [PadFinger] = []
        for index in 0..<count {
            let base = raw.advanced(by: index * stride)
            fingers.append(PadFinger(
                id: base.load(fromByteOffset: 16, as: Int32.self),
                state: base.load(fromByteOffset: 20, as: Int32.self),
                x: CGFloat(base.load(fromByteOffset: 32, as: Float.self)),
                y: CGFloat(base.load(fromByteOffset: 36, as: Float.self))
            ))
        }
        return fingers
    }

    private static func startBuiltInTrackpad() {
        let path = "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport"
        guard let library = dlopen(path, RTLD_LAZY) else {
            log("trackpad: cannot open the trackpad")
            return
        }
        padLibrary = library
        guard let createSymbol = dlsym(library, "MTDeviceCreateDefault"),
              let registerSymbol = dlsym(library, "MTRegisterContactFrameCallback"),
              let startSymbol = dlsym(library, "MTDeviceStart") else {
            log("trackpad: trackpad symbols missing")
            return
        }
        let create = unsafeBitCast(createSymbol, to: (@convention(c) () -> UnsafeMutableRawPointer?).self)
        let register = unsafeBitCast(registerSymbol, to: (@convention(c) (
            UnsafeMutableRawPointer,
            @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, Int32, Double, Int32) -> Void
        ) -> Void).self)
        let begin = unsafeBitCast(startSymbol, to: (@convention(c) (UnsafeMutableRawPointer, Int32) -> Void).self)
        guard let device = create() else {
            log("trackpad: no built-in trackpad")
            return
        }
        register(device, builtInTrackpadFrame)
        begin(device, 0)
        log("trackpad: built-in listening")
    }
}

private func builtInTrackpadFrame(
    _ device: UnsafeMutableRawPointer?,
    _ touches: UnsafeMutableRawPointer?,
    _ count: Int32,
    _ timestamp: Double,
    _ frame: Int32
) {
    TrackpadControl.ingestBuiltIn(touches, count: count)
}
