import AppKit

// Full-screen overlay on the target display that asks for taps on four
// crosshairs and fits a new touch-to-display mapping from them.
final class CalibrationController {
    static let shared = CalibrationController()

    private let targets: [(Double, Double)] = [(0.1, 0.1), (0.9, 0.1), (0.9, 0.9), (0.1, 0.9), (0.5, 0.5)]
    private var raw: [(Double, Double)] = []
    private var previous = Calibration.identity
    private var window: NSWindow?
    private var view: CalibrationView?
    var onFinish: ((String) -> Void)?

    var isRunning: Bool { window != nil }

    func start() {
        guard !isRunning else { return }
        guard let target = targetDisplay,
              let screen = NSScreen.screens.first(where: {
                  ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == target.id
              }) else {
            onFinish?("The touch display is not connected.")
            return
        }
        previous = prefs.calibration
        prefs.calibration = .identity
        raw = []

        let w = KeyWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        w.level = .screenSaver
        w.isOpaque = true
        w.backgroundColor = .black
        w.hidesOnDeactivate = false
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        let v = CalibrationView(frame: NSRect(origin: .zero, size: screen.frame.size))
        v.onCancel = { [weak self] in self?.finish(nil) }
        w.contentView = v
        w.setFrame(screen.frame, display: true)
        w.makeKeyAndOrderFront(nil)
        w.makeFirstResponder(v)
        NSApp.activate(ignoringOtherApps: true)
        window = w
        view = v
        update()

        calibrationHandler = { [weak self] x, y in self?.record(x, y) }

        // Never leave touches swallowed behind an overlay nobody can see.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self, weak w] in
            guard let self, let w, self.window === w else { return }
            let onScreen = (CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(w.windowNumber))
                as? [[String: Any]])?.first?[kCGWindowIsOnscreen as String] as? Bool ?? false
            if !onScreen {
                log("calibration overlay is not on screen; cancelling")
                self.finish(nil, message: "Could not show the calibration screen. Exit full screen on the touch display and try again.")
            }
        }
    }

    private func record(_ x: Double, _ y: Double) {
        raw.append((x, y))
        log("calibration point \(raw.count): raw=(\(x), \(y))")
        if raw.count == targets.count {
            finish(Calibration.fit(raw: raw, target: targets))
        } else {
            update()
        }
    }

    private func update() {
        view?.target = targets[raw.count]
        view?.step = (raw.count + 1, targets.count)
        view?.needsDisplay = true
    }

    private func finish(_ result: Calibration?, message: String? = nil) {
        calibrationHandler = nil
        window?.orderOut(nil)
        window = nil
        view = nil
        if let result {
            prefs.calibration = result
            log("calibration saved: \(result.array)")
            onFinish?("Calibration saved.")
        } else {
            prefs.calibration = previous
            onFinish?(message ?? (raw.count == targets.count
                ? "Those taps were too far apart from the targets. The old calibration was kept."
                : "Calibration cancelled."))
        }
    }
}

private final class KeyWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}

private final class CalibrationView: NSView {
    var target = (0.5, 0.5)
    var step = (1, 1)
    var onCancel: (() -> Void)?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { onCancel?() } // Esc
    }

    // Touches never reach the window, so any click here comes from a mouse or trackpad.
    override func mouseDown(with event: NSEvent) { onCancel?() }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.setFill()
        bounds.fill()
        let c = NSPoint(x: target.0 * bounds.width, y: target.1 * bounds.height)

        let accent = NSColor(calibratedRed: 0.37, green: 0.76, blue: 0.66, alpha: 1)
        accent.withAlphaComponent(0.25).setFill()
        NSBezierPath(ovalIn: NSRect(x: c.x - 36, y: c.y - 36, width: 72, height: 72)).fill()
        let cross = NSBezierPath()
        cross.move(to: NSPoint(x: c.x - 30, y: c.y)); cross.line(to: NSPoint(x: c.x + 30, y: c.y))
        cross.move(to: NSPoint(x: c.x, y: c.y - 30)); cross.line(to: NSPoint(x: c.x, y: c.y + 30))
        cross.lineWidth = 2
        NSColor.white.setStroke()
        cross.stroke()

        let text = "Tap the center of the cross (\(step.0) of \(step.1))\nPress Esc or click with the mouse to cancel"
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 22, weight: .medium),
            .foregroundColor: NSColor.white,
            .paragraphStyle: style,
        ]
        let size = (text as NSString).boundingRect(with: NSSize(width: bounds.width, height: 200),
                                                   options: .usesLineFragmentOrigin, attributes: attrs).size
        let y = target.1 < 0.5 ? bounds.height * 0.7 : bounds.height * 0.3 - size.height
        (text as NSString).draw(in: NSRect(x: 0, y: y, width: bounds.width, height: size.height), withAttributes: attrs)
    }
}
