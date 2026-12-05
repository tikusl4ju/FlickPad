import AppKit

// iPad-style on-screen keyboard. It appears at the bottom of the touch display
// when a touch tap focuses a text input, and types into the focused app without
// taking focus: touches on it are handled here and never become mouse events.

private enum KeyAction: Equatable {
    case text(String), backspace, enter, shift, page(Int), hide, space
}

private struct Key {
    let label: String
    let action: KeyAction
    let width: CGFloat // in key units; every row is 11.5 units wide
}

private func keys(_ s: String) -> [Key] { s.map { Key(label: String($0), action: .text(String($0)), width: 1) } }
private func pad(_ w: CGFloat) -> Key { Key(label: "", action: .text(""), width: w) }

private let pages: [[[Key]]] = [
    [
        keys("qwertyuiop") + [Key(label: "⌫", action: .backspace, width: 1.5)],
        [pad(0.5)] + keys("asdfghjkl") + [Key(label: "return", action: .enter, width: 2)],
        [Key(label: "⇧", action: .shift, width: 1.25)] + keys("zxcvbnm,.") + [Key(label: "⇧", action: .shift, width: 1.25)],
        [Key(label: "123", action: .page(1), width: 1.5), Key(label: "", action: .space, width: 8.5),
         Key(label: "⌨︎↓", action: .hide, width: 1.5)],
    ],
    [
        keys("1234567890") + [Key(label: "⌫", action: .backspace, width: 1.5)],
        [pad(0.5)] + keys("-/:;()$&@") + [Key(label: "return", action: .enter, width: 2)],
        [Key(label: "#+=", action: .page(2), width: 1.25)] + keys(".,?!'\"+=*") + [Key(label: "#+=", action: .page(2), width: 1.25)],
        [Key(label: "ABC", action: .page(0), width: 1.5), Key(label: "", action: .space, width: 8.5),
         Key(label: "⌨︎↓", action: .hide, width: 1.5)],
    ],
    [
        keys("[]{}#%^*+=") + [Key(label: "⌫", action: .backspace, width: 1.5)],
        [pad(0.5)] + keys("_\\|~<>€£¥") + [Key(label: "return", action: .enter, width: 2)],
        [Key(label: "123", action: .page(1), width: 1.25)] + keys(".,?!'`•…%") + [Key(label: "123", action: .page(1), width: 1.25)],
        [Key(label: "ABC", action: .page(0), width: 1.5), Key(label: "", action: .space, width: 8.5),
         Key(label: "⌨︎↓", action: .hide, width: 1.5)],
    ],
]

let textInputRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]

final class OnScreenKeyboard {
    static let shared = OnScreenKeyboard()

    private var panel: NSPanel?
    private var view: KeyboardView?
    private(set) var frameCG = CGRect.null // global display coordinates (top-left origin)
    private var pressed: [UInt8: CGPoint] = [:]
    private var repeatTimer: Timer?
    private var lastShiftTap: TimeInterval = 0
    var isVisible: Bool { panel?.isVisible == true }

    func contains(_ p: CGPoint) -> Bool { isVisible && frameCG.contains(p) }

    // MARK: Showing and hiding

    func show() {
        guard let target = targetDisplay,
              let screen = NSScreen.screens.first(where: {
                  ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == target.id
              }) else { return }
        let height = min(320, screen.frame.height * 0.3)
        let frame = NSRect(x: screen.frame.minX, y: screen.frame.minY, width: screen.frame.width, height: height)
        frameCG = CGRect(x: target.bounds.minX, y: target.bounds.maxY - height, width: target.bounds.width, height: height)
        if panel == nil {
            let p = KeyboardPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            p.level = .statusBar
            p.isFloatingPanel = true
            p.hidesOnDeactivate = false
            p.becomesKeyOnlyIfNeeded = true
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            p.backgroundColor = .clear
            p.isOpaque = false
            p.hasShadow = true
            let v = KeyboardView(frame: NSRect(origin: .zero, size: frame.size))
            v.onMouseKey = { [weak self] point, down in
                guard let self else { return }
                let global = CGPoint(x: self.frameCG.minX + point.x, y: self.frameCG.minY + point.y)
                if down { self.press(255, global) } else { self.release(255) }
            }
            p.contentView = v
            panel = p
            view = v
        }
        panel?.setFrame(frame, display: true)
        view?.frame = NSRect(origin: .zero, size: frame.size)
        guard !isVisible else { return }
        if prefs.verbose { log("keyboard: show") }
        panel?.orderFrontRegardless()
    }

    func hide() {
        guard isVisible else { return }
        if prefs.verbose { log("keyboard: hide") }
        releaseAll()
        panel?.orderOut(nil)
        frameCG = .null
        view?.page = 0
        view?.shift = .off
    }

    // Called after a touch tap was delivered: show the keyboard when the tap
    // focused a text input, hide it when it focused something else.
    func touchTapped() {
        guard prefs.keyboardEnabled else { return }
        check(after: 0.2, attemptsLeft: 4)
    }

    private func check(after delay: TimeInterval, attemptsLeft: Int) {
        focusQueue.asyncAfter(deadline: .now() + delay) {
            let editing = self.focusedTextInput()
            if editing == nil, attemptsLeft > 1 {
                // Chromium rebuilds its accessibility tree after being asked, which takes a moment.
                self.check(after: 0.25, attemptsLeft: attemptsLeft - 1)
                return
            }
            DispatchQueue.main.async { editing == true ? self.show() : self.hide() }
        }
    }

    /// nil when the focused element can't be read yet.
    private func focusedTextInput() -> Bool? {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)
        // Chromium and Electron apps only expose web content while asked, and
        // Chrome switches it off again after a period without requests.
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        var focused: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &focused)
        guard err == .success, let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else {
            if prefs.verbose { log("keyboard: no focused element (\(err.rawValue))") }
            return nil
        }
        let e = focused as! AXUIElement
        var role: CFTypeRef?
        AXUIElementCopyAttributeValue(e, kAXRoleAttribute as CFString, &role)
        if prefs.verbose { log("keyboard: focused role=\(role as? String ?? "?")") }
        if let r = role as? String, textInputRoles.contains(r) { return true }
        // Web content: contenteditable regions and inputs inside an editable ancestor.
        var editable: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, "AXEditableAncestor" as CFString, &editable) == .success && editable != nil
    }

    // MARK: Touches (id 255 is the mouse)

    func press(_ id: UInt8, _ p: CGPoint) {
        pressed[id] = p
        updateHighlight()
        if keyAt(p)?.action == .backspace {
            typeBackspace()
            repeatTimer?.invalidate()
            repeatTimer = commonTimer(0.5, repeats: false) { [weak self] _ in
                self?.repeatTimer = commonTimer(0.08, repeats: true) { _ in self?.typeBackspace() }
            }
        }
    }

    func move(_ id: UInt8, _ p: CGPoint) {
        guard pressed[id] != nil else { return }
        pressed[id] = p
        updateHighlight()
    }

    func release(_ id: UInt8) {
        guard let p = pressed.removeValue(forKey: id) else { return }
        updateHighlight()
        guard let key = keyAt(p) else { return }
        if key.action == .backspace {
            repeatTimer?.invalidate()
            repeatTimer = nil
            return
        }
        perform(key)
    }

    func releaseAll() {
        pressed.removeAll()
        repeatTimer?.invalidate()
        repeatTimer = nil
        updateHighlight()
    }

    private func keyAt(_ p: CGPoint) -> Key? {
        guard let view else { return nil }
        return view.key(at: CGPoint(x: p.x - frameCG.minX, y: p.y - frameCG.minY))
    }

    private func updateHighlight() {
        view?.highlighted = Set(pressed.values.compactMap { p in
            view?.keyIndex(at: CGPoint(x: p.x - frameCG.minX, y: p.y - frameCG.minY))
        })
    }

    // MARK: Typing

    private func perform(_ key: Key) {
        guard let view else { return }
        switch key.action {
        case .text(let s) where !s.isEmpty:
            typeText(view.shift == .off ? s : s.uppercased())
            if view.shift == .once { view.shift = .off }
        case .text:
            break
        case .space:
            typeText(" ")
        case .enter:
            postKeyCode(36)
        case .backspace:
            break
        case .shift:
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastShiftTap < 0.35 {
                view.shift = .locked
            } else {
                view.shift = view.shift == .off ? .once : .off
            }
            lastShiftTap = now
        case .page(let n):
            view.page = n
        case .hide:
            hide()
        }
    }

    private func typeBackspace() { postKeyCode(51) }

    private func postKeyCode(_ code: CGKeyCode) {
        for down in [true, false] {
            if let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down) { post(e) }
        }
    }

    private func typeText(_ s: String) {
        let chars = Array(s.utf16)
        for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down) else { continue }
            e.keyboardSetUnicodeString(stringLength: chars.count, unicodeString: chars)
            post(e)
        }
    }
}

private final class KeyboardPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class KeyboardView: NSView {
    enum Shift { case off, once, locked }

    var page = 0 { didSet { layoutKeys(); needsDisplay = true } }
    var shift = Shift.off { didSet { needsDisplay = true } }
    var highlighted = Set<Int>() { didSet { if highlighted != oldValue { needsDisplay = true } } }
    var onMouseKey: ((CGPoint, Bool) -> Void)?

    private var rects: [(rect: CGRect, key: Key)] = []

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        layoutKeys()
    }

    private func layoutKeys() {
        rects = []
        let rows = pages[page]
        let margin: CGFloat = 6, gap: CGFloat = 8
        let rowHeight = (bounds.height - margin * 2) / CGFloat(rows.count)
        let unit = (bounds.width - margin * 2) / 11.5
        for (r, row) in rows.enumerated() {
            var x = margin
            for key in row {
                let w = key.width * unit
                if !(key.action == .text("") && key.label.isEmpty) {
                    rects.append((CGRect(x: x + gap / 2, y: margin + CGFloat(r) * rowHeight + gap / 2,
                                         width: w - gap, height: rowHeight - gap), key))
                }
                x += w
            }
        }
    }

    func keyIndex(at p: CGPoint) -> Int? {
        // Nearest key, so taps in the gaps still land somewhere sensible.
        guard bounds.contains(p) else { return nil }
        return rects.indices.min { a, b in
            distance(p, rects[a].rect) < distance(p, rects[b].rect)
        }
    }

    func key(at p: CGPoint) -> Key? { keyIndex(at: p).map { rects[$0].key } }

    private func distance(_ p: CGPoint, _ r: CGRect) -> CGFloat {
        let dx = max(r.minX - p.x, 0, p.x - r.maxX), dy = max(r.minY - p.y, 0, p.y - r.maxY)
        return hypot(dx, dy)
    }

    override func mouseDown(with event: NSEvent) { onMouseKey?(convert(event.locationInWindow, from: nil), true) }
    override func mouseUp(with event: NSEvent) { onMouseKey?(convert(event.locationInWindow, from: nil), false) }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(calibratedWhite: 0.12, alpha: 0.96).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 14, yRadius: 14).fill()
        for (i, item) in rects.enumerated() {
            let special: Bool
            switch item.key.action {
            case .text, .space: special = false
            default: special = true
            }
            let active = item.key.action == .shift && shift != .off
            let base = special ? NSColor(calibratedWhite: 0.27, alpha: 1) : NSColor(calibratedWhite: 0.42, alpha: 1)
            (highlighted.contains(i) ? NSColor(calibratedWhite: 0.65, alpha: 1) : active ? NSColor.white : base).setFill()
            NSBezierPath(roundedRect: item.rect, xRadius: 7, yRadius: 7).fill()

            var label = item.key.label
            if case .text = item.key.action, shift != .off { label = label.uppercased() }
            if item.key.action == .shift && shift == .locked { label = "⇪" }
            let size: CGFloat = label.count > 1 && !label.hasPrefix("⌨") ? 17 : 24
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: size, weight: .regular),
                .foregroundColor: active ? NSColor.black : NSColor.white,
            ]
            let s = label as NSString
            let ts = s.size(withAttributes: attrs)
            s.draw(at: CGPoint(x: item.rect.midX - ts.width / 2, y: item.rect.midY - ts.height / 2), withAttributes: attrs)
        }
    }
}
