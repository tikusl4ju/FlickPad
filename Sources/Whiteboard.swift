import AppKit

// A plain whiteboard for sketching a flow during a call: pen, eraser, text,
// shapes and arrows, on as many boards as you need. A picture or screenshot
// dropped on a board stays on that board. Boards live until FlickPad quits;
// Save writes a PNG to the Desktop.

struct BoardItem {
    enum Kind { case stroke, box, ellipse, arrow, text, triangle, diamond, image }
    var id = UUID()
    var kind: Kind
    // stroke: the path; shapes and arrows: two corners or ends; text: top-left; image: the frame.
    var points: [CGPoint]
    var color: NSColor
    var width: CGFloat = 8
    var text = ""
    var dashed = false
    var highlight = false
    var image: NSImage?

    var isClosedShape: Bool {
        switch kind {
        case .box, .ellipse, .triangle, .diamond: return true
        default: return false
        }
    }
    var isLabelled: Bool { isClosedShape || kind == .text }
    var canResize: Bool { isClosedShape || kind == .image }
    var acceptsDash: Bool { isClosedShape || kind == .arrow }
}

final class WhiteboardCanvas: NSView, NSTextFieldDelegate {
    enum Tool: Int, CaseIterable {
        case select, pen, highlighter, eraser, text, box, ellipse, triangle, diamond, arrow
    }

    var tool = Tool.pen {
        didSet { if tool != .select { selectedID = nil; needsDisplay = true } }
    }
    var color = NSColor.black
    var penWidth: CGFloat = 8
    // Drawn onto the next square, round shape, arrow, triangle or diamond.
    var dashed = false
    var boardName = "Board 1"

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([
            .fileURL, .png, .tiff,
            NSPasteboard.PasteboardType("public.jpeg"),
            NSPasteboard.PasteboardType("public.image"),
        ])
    }

    required init?(coder: NSCoder) { nil }

    private var items: [BoardItem] = [] {
        didSet { inkCache.removeAll() }
    }
    // Finished strokes keep their ink outline; it is rebuilt when anything changes.
    private var inkCache: [UUID: NSBezierPath] = [:]
    private var history: [[BoardItem]] = []
    private var future: [[BoardItem]] = []
    private var draft: BoardItem?
    private var pendingDot: BoardItem?
    private var dotTimer: Timer?
    private var lastTap: (t: TimeInterval, dot: BoardItem)?
    private let dotSize: CGFloat = 4
    private var selectedID: UUID?
    private var editingID: UUID?
    private var newTextID: UUID?
    private var editor: NSTextField?

    private enum Drag {
        case none, draw, shape, resize
        case move(last: CGPoint, moved: Bool, wasSelected: Bool)
        case erase(started: Bool)
    }
    private var drag = Drag.none

    private let lineWidth: CGFloat = 3
    private let labelFont = NSFont.systemFont(ofSize: 20, weight: .medium)
    private let textFont = NSFont.systemFont(ofSize: 24, weight: .regular)
    private let hitSlop: CGFloat = 10
    private let maxHistory = 200

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncTouchFrame()
    }

    override func layout() {
        super.layout()
        syncTouchFrame()
    }

    // Touch points are in display coordinates (top-left, y downward). The frame is what lets a
    // pinch be recognised on the touch thread, so it has to be in that same space.
    func syncTouchFrame() {
        guard let window, window.isVisible, let screen = window.screen,
              let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return }
        let viewScreen = window.convertToScreen(convert(bounds, to: nil))
        guard viewScreen.width > 1, viewScreen.height > 1 else { return }
        let display = CGDisplayBounds(number.uint32Value)
        let localX = viewScreen.minX - screen.frame.minX
        let localTop = screen.frame.height - (viewScreen.maxY - screen.frame.minY)
        Whiteboard.shared.setCanvasTouchFrame(CGRect(x: display.minX + localX, y: display.minY + localTop,
                                                      width: viewScreen.width, height: viewScreen.height))
    }

    func viewPoint(fromTouch p: CGPoint) -> CGPoint? {
        guard let window, let screen = window.screen,
              let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
        let display = CGDisplayBounds(number.uint32Value)
        let screenPoint = NSPoint(x: screen.frame.minX + (p.x - display.minX),
                                   y: screen.frame.maxY - (p.y - display.minY))
        return convert(window.convertPoint(fromScreen: screenPoint), from: nil)
    }

    // Repeated taps select and edit, so only the pen and eraser take a triple tap as undo.
    var allowsTapUndo: Bool { tool == .pen || tool == .highlighter || tool == .eraser }

    // MARK: Geometry

    private func rect(_ it: BoardItem) -> CGRect {
        let a = it.points[0], b = it.points.count > 1 ? it.points[1] : it.points[0]
        return CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }

    private func textAttributes(_ it: BoardItem) -> [NSAttributedString.Key: Any] {
        [.font: textFont, .foregroundColor: it.color]
    }

    private func bounds(of it: BoardItem) -> CGRect {
        switch it.kind {
        case .stroke:
            let xs = it.points.map(\.x), ys = it.points.map(\.y)
            return CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
        case .box, .ellipse, .arrow, .triangle, .diamond, .image:
            return rect(it)
        case .text:
            let size = (it.text.isEmpty ? " " : it.text as NSString).size(withAttributes: textAttributes(it))
            return CGRect(origin: it.points[0], size: CGSize(width: max(size.width, 20), height: size.height))
        }
    }

    private func distance(_ p: CGPoint, toSegment a: CGPoint, _ b: CGPoint) -> CGFloat {
        let dx = b.x - a.x, dy = b.y - a.y
        let len2 = dx * dx + dy * dy
        let t = len2 == 0 ? 0 : max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / len2))
        return hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy))
    }

    private func hits(_ it: BoardItem, _ p: CGPoint) -> Bool {
        switch it.kind {
        case .stroke:
            if it.points.count == 1 { return hypot(p.x - it.points[0].x, p.y - it.points[0].y) < hitSlop }
            return zip(it.points, it.points.dropFirst()).contains { distance(p, toSegment: $0, $1) < hitSlop }
        case .arrow:
            return distance(p, toSegment: it.points[0], it.points[1]) < hitSlop + 2
        case .text, .image:
            return bounds(of: it).insetBy(dx: -hitSlop / 2, dy: -hitSlop / 2).contains(p)
        default:
            return it.isClosedShape && bounds(of: it).insetBy(dx: -hitSlop / 2, dy: -hitSlop / 2).contains(p)
        }
    }

    private func item(at p: CGPoint) -> BoardItem? { items.last { hits($0, p) } }

    private var selected: BoardItem? { items.first { $0.id == selectedID } }
    var hasSelection: Bool { selected != nil }

    private func handleRect(_ it: BoardItem) -> CGRect {
        let r = rect(it)
        return CGRect(x: r.maxX - 12, y: r.maxY - 12, width: 24, height: 24)
    }

    private func update(_ id: UUID?, _ change: (inout BoardItem) -> Void) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        change(&items[i])
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        NSColor.white.setFill()
        dirtyRect.fill()
        for it in items { draw(it) }
        if let d = pendingDot { draw(d) }
        if let d = draft { draw(d) }
        if let s = selected {
            NSColor.systemBlue.setStroke()
            let outline = NSBezierPath(rect: bounds(of: s).insetBy(dx: -8, dy: -8))
            outline.lineWidth = 1.5
            outline.setLineDash([6, 4], count: 2, phase: 0)
            outline.stroke()
            if s.canResize {
                NSColor.systemBlue.setFill()
                NSBezierPath(ovalIn: handleRect(s)).fill()
            }
        }
    }

    private func draw(_ it: BoardItem) {
        it.color.setStroke()
        switch it.kind {
        case .stroke:
            (it.highlight ? it.color.withAlphaComponent(0.45) : it.color).setFill()
            ink(it).fill()
        case .box, .ellipse, .triangle, .diamond:
            let r = rect(it)
            let path = shapePath(it, in: r)
            it.color.withAlphaComponent(0.08).setFill()
            path.fill()
            it.color.setStroke()
            path.lineWidth = lineWidth
            if it.dashed { path.setLineDash([8, 6], count: 2, phase: 0) }
            path.stroke()
            if editingID != it.id && !it.text.isEmpty { drawLabel(it.text, in: r) }
        case .arrow:
            let path = arrowPath(from: it.points[0], to: it.points[1])
            if it.dashed { path.setLineDash([8, 6], count: 2, phase: 0) }
            path.stroke()
            arrowHead(from: it.points[0], to: it.points[1]).stroke()
        case .image:
            draw(it.image, in: rect(it))
        case .text:
            if editingID != it.id { (it.text as NSString).draw(at: it.points[0], withAttributes: textAttributes(it)) }
        }
    }

    private func shapePath(_ it: BoardItem, in r: CGRect) -> NSBezierPath {
        switch it.kind {
        case .box:
            return NSBezierPath(roundedRect: r, xRadius: 10, yRadius: 10)
        case .ellipse:
            return NSBezierPath(ovalIn: r)
        case .triangle:
            let path = NSBezierPath()
            path.move(to: CGPoint(x: r.midX, y: r.minY))
            path.line(to: CGPoint(x: r.maxX, y: r.maxY))
            path.line(to: CGPoint(x: r.minX, y: r.maxY))
            path.close()
            return path
        case .diamond:
            let path = NSBezierPath()
            path.move(to: CGPoint(x: r.midX, y: r.minY))
            path.line(to: CGPoint(x: r.maxX, y: r.midY))
            path.line(to: CGPoint(x: r.midX, y: r.maxY))
            path.line(to: CGPoint(x: r.minX, y: r.midY))
            path.close()
            return path
        default:
            return NSBezierPath(rect: r)
        }
    }

    private func draw(_ image: NSImage?, in r: CGRect) {
        guard let image, r.width > 1, r.height > 1 else { return }
        // draw(in:) keeps the picture upright in this flipped view. The other draw
        // method ignores that and turns a screenshot upside down.
        image.draw(in: r)
    }

    private func styled(_ path: NSBezierPath) -> NSBezierPath {
        path.lineWidth = lineWidth
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        return path
    }

    // Touch reports no pressure, so the width follows simulated pressure: thinner
    // where the pen moves fast, fuller where it slows, like ink.
    private func inkOptions(_ it: BoardItem, finished: Bool) -> FreehandOptions {
        var o = FreehandOptions()
        o.last = finished
        if it.highlight {
            o.size = 32
            o.thinning = 0
            o.smoothing = 0.6
            o.streamline = 0.5
            o.simulatePressure = false
        } else {
            o.size = it.width
            o.thinning = 0.5
            o.smoothing = 0.5
            o.streamline = 0.4
        }
        return o
    }

    private func ink(_ it: BoardItem) -> NSBezierPath {
        let finished = it.id != draft?.id
        if finished, let cached = inkCache[it.id] { return cached }
        let path = Freehand.path(it.points, inkOptions(it, finished: finished))
        if finished { inkCache[it.id] = path }
        return path
    }

    private func arrowPath(from a: CGPoint, to b: CGPoint) -> NSBezierPath {
        let path = styled(NSBezierPath())
        path.move(to: a)
        path.line(to: b)
        return path
    }

    private func arrowHead(from a: CGPoint, to b: CGPoint) -> NSBezierPath {
        let path = styled(NSBezierPath())
        let angle = atan2(b.y - a.y, b.x - a.x), head: CGFloat = 18, spread = CGFloat.pi / 7
        for side in [-spread, spread] {
            path.move(to: b)
            path.line(to: CGPoint(x: b.x - head * cos(angle + side), y: b.y - head * sin(angle + side)))
        }
        return path
    }

    private func drawLabel(_ s: String, in r: CGRect) {
        let para = NSMutableParagraphStyle()
        para.alignment = .center
        let attrs: [NSAttributedString.Key: Any] = [.font: labelFont, .foregroundColor: NSColor.black, .paragraphStyle: para]
        let inner = r.insetBy(dx: 8, dy: 6)
        let h = min((s as NSString).boundingRect(with: inner.size, options: .usesLineFragmentOrigin, attributes: attrs).height, inner.height)
        (s as NSString).draw(with: CGRect(x: inner.minX, y: inner.midY - h / 2, width: inner.width, height: h),
                             options: .usesLineFragmentOrigin, attributes: attrs)
    }

    // MARK: Mouse

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        window?.makeFirstResponder(self)
        drag = .none
        switch tool {
        case .pen, .highlighter:
            draft = BoardItem(kind: .stroke, points: [p], color: color, width: penWidth, highlight: tool == .highlighter)
            drag = .draw
        case .box, .ellipse, .arrow, .triangle, .diamond:
            draft = BoardItem(kind: shapeKind(tool), points: [p, p], color: color, dashed: dashed)
            drag = .shape
        case .eraser:
            drag = .erase(started: false)
            erase(at: p)
        case .text:
            if let hit = item(at: p), hit.isLabelled {
                beginEditing(hit.id)
            } else {
                let it = BoardItem(kind: .text, points: [CGPoint(x: p.x, y: p.y - 14)], color: color)
                items.append(it)
                newTextID = it.id
                beginEditing(it.id)
            }
        case .select:
            if let s = selected, s.canResize, handleRect(s).insetBy(dx: -10, dy: -10).contains(p) {
                pushUndo()
                let r = rect(s)
                update(s.id) { $0.points = [r.origin, CGPoint(x: r.maxX, y: r.maxY)] }
                drag = .resize
            } else if let hit = item(at: p) {
                drag = .move(last: p, moved: false, wasSelected: hit.id == selectedID)
                selectedID = hit.id
            } else {
                selectedID = nil
            }
        }
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        switch drag {
        case .draw:
            draft?.points.append(p)
        case .shape:
            draft?.points[1] = p
        case .erase:
            erase(at: p)
        case .move(let last, let moved, let wasSelected):
            if !moved { pushUndo() }
            let dx = p.x - last.x, dy = p.y - last.y
            update(selectedID) { $0.points = $0.points.map { CGPoint(x: $0.x + dx, y: $0.y + dy) } }
            drag = .move(last: p, moved: true, wasSelected: wasSelected)
        case .resize:
            update(selectedID) {
                let o = $0.points[0]
                $0.points[1] = CGPoint(x: max(p.x, o.x + 40), y: max(p.y, o.y + 30))
            }
        case .none:
            break
        }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        switch drag {
        case .draw:
            guard let d = draft else { break }
            if bounds(of: d).width > dotSize || bounds(of: d).height > dotSize {
                flushDot()
                commit(d)
            } else {
                tapped(d)
            }
        case .shape:
            guard var d = draft else { break }
            let r = rect(d)
            if d.kind == .arrow {
                if hypot(r.width, r.height) > 12 { commit(d) }
            } else {
                // A tap places a default-sized shape, ready for its label.
                if r.width < 12 && r.height < 12 {
                    d.points = [CGPoint(x: p.x - 90, y: p.y - 45), CGPoint(x: p.x + 90, y: p.y + 45)]
                }
                commit(d)
                beginEditing(d.id)
            }
        case .move(_, let moved, let wasSelected):
            if !moved && wasSelected, let s = selected, s.isLabelled { beginEditing(s.id) }
        default:
            break
        }
        draft = nil
        drag = .none
        needsDisplay = true
    }

    // A pen tap leaves a dot, but three or four quick taps are undo and redo,
    // so a dot waits until no further tap can follow, and repeated taps leave none.
    private func tapped(_ dot: BoardItem) {
        let now = ProcessInfo.processInfo.systemUptime
        let interval = NSEvent.doubleClickInterval
        let near = { (a: BoardItem) in hypot(a.points[0].x - dot.points[0].x, a.points[0].y - dot.points[0].y) < 40 }
        defer { lastTap = (now, dot) }
        if let last = lastTap, now - last.t < interval, near(last.dot) {
            pendingDot = nil
            dotTimer?.invalidate()
            needsDisplay = true
            return
        }
        flushDot()
        pendingDot = dot
        dotTimer = Timer.scheduledTimer(withTimeInterval: interval + 0.05, repeats: false) { [weak self] _ in self?.flushDot() }
    }

    private func flushDot() {
        dotTimer?.invalidate()
        guard let d = pendingDot else { return }
        pendingDot = nil
        commit(d)
        needsDisplay = true
    }

    // The touch turned out to be a resting hand: drop what it was drawing.
    func cancelStroke() {
        switch drag {
        case .draw, .shape:
            draft = nil
            drag = .none
            needsDisplay = true
        default:
            break
        }
    }

    private func erase(at p: CGPoint) {
        guard let i = items.lastIndex(where: { hits($0, p) }) else { return }
        if case .erase(false) = drag {
            pushUndo()
            drag = .erase(started: true)
        }
        items.remove(at: i)
        needsDisplay = true
    }

    // MARK: Text editing

    private func beginEditing(_ id: UUID) {
        guard let it = items.first(where: { $0.id == id }) else { return }
        endEditing(commit: true)
        editingID = id
        let f = NSTextField(string: it.text)
        f.isBezeled = false
        f.drawsBackground = true
        f.backgroundColor = NSColor(white: 1, alpha: 0.95)
        f.focusRingType = .none
        f.delegate = self
        if it.kind == .text {
            f.font = textFont
            f.textColor = it.color
            let width = max(260, bounds(of: it).width + 60)
            f.frame = CGRect(x: it.points[0].x - 2, y: it.points[0].y - 2, width: width, height: 34)
        } else {
            let r = rect(it)
            f.font = labelFont
            f.textColor = .black
            f.alignment = .center
            f.frame = CGRect(x: r.minX + 8, y: r.midY - 16, width: max(r.width - 16, 80), height: 32)
        }
        addSubview(f)
        window?.makeFirstResponder(f)
        editor = f
        if prefs.keyboardEnabled && targetDisplay != nil { OnScreenKeyboard.shared.show() }
        needsDisplay = true
    }

    private func endEditing(commit: Bool) {
        guard let f = editor, let id = editingID else { return }
        editor = nil
        editingID = nil
        f.delegate = nil
        f.removeFromSuperview()
        let isNew = id == newTextID
        newTextID = nil
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        let text = f.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if isNew {
            var it = items.remove(at: i)
            if commit && !text.isEmpty {
                pushUndo()
                it.text = text
                items.append(it)
            }
        } else if commit && text != items[i].text {
            pushUndo()
            if items[i].kind == .text && text.isEmpty { items.remove(at: i) } else { items[i].text = text }
        }
        needsDisplay = true
    }

    func controlTextDidEndEditing(_ obj: Notification) { endEditing(commit: true) }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard selector == #selector(insertNewline(_:)) || selector == #selector(cancelOperation(_:)) else { return false }
        window?.makeFirstResponder(self)
        return true
    }

    // MARK: Commands

    private func pushUndo() {
        history.append(items)
        if history.count > maxHistory { history.removeFirst() }
        future.removeAll()
    }

    private func commit(_ it: BoardItem) {
        pushUndo()
        items.append(it)
    }

    func undo() {
        endEditing(commit: true)
        guard let last = history.popLast() else { return }
        future.append(items)
        items = last
        selectedID = nil
        needsDisplay = true
    }

    func redo() {
        endEditing(commit: true)
        guard let next = future.popLast() else { return }
        history.append(items)
        items = next
        selectedID = nil
        needsDisplay = true
    }

    func clear() {
        endEditing(commit: true)
        dotTimer?.invalidate()
        pendingDot = nil
        guard !items.isEmpty else { return }
        pushUndo()
        items.removeAll()
        selectedID = nil
        needsDisplay = true
    }

    // MARK: Pinch

    private struct Pinch {
        let id: UUID
        let points: [CGPoint]
        let center: CGPoint
        let minScale: CGFloat
        let maxScale: CGFloat
    }
    private var pinch: Pinch?
    private var pinchMissed = false

    // Scales the picture or shape under the fingers, around its own center.
    func applyPinch(scale: CGFloat, at p: CGPoint) {
        if pinch == nil {
            guard !pinchMissed else { return }
            guard beginPinch(at: p) else { pinchMissed = true; return }
        }
        guard let pinch else { return }
        let s = min(max(scale, pinch.minScale), pinch.maxScale)
        update(pinch.id) { item in
            item.points = pinch.points.map {
                CGPoint(x: pinch.center.x + ($0.x - pinch.center.x) * s,
                        y: pinch.center.y + ($0.y - pinch.center.y) * s)
            }
        }
        needsDisplay = true
    }

    func endPinch() {
        pinch = nil
        pinchMissed = false
    }

    private func beginPinch(at p: CGPoint) -> Bool {
        let hit = item(at: p) ?? items.last {
            $0.kind != .text && bounds(of: $0).insetBy(dx: -28, dy: -28).contains(p)
        }
        guard let hit, hit.kind != .text else { return false }
        endEditing(commit: true)
        pushUndo()
        let b = bounds(of: hit)
        let short = max(min(b.width, b.height), 1)
        let long = max(b.width, b.height, 1)
        pinch = Pinch(id: hit.id, points: hit.points, center: CGPoint(x: b.midX, y: b.midY),
                      minScale: min(1, 24 / short), maxScale: max(1, 2400 / long))
        selectedID = hit.id
        needsDisplay = true
        return true
    }

    // Duplicates the selection, or the last thing drawn when nothing is selected,
    // and leaves the copy just below and to the right so it can be dragged.
    func copySelected() {
        guard var it = selected ?? items.last else { return }
        endEditing(commit: true)
        pushUndo()
        it.id = UUID()
        it.points = it.points.map { CGPoint(x: $0.x + 28, y: $0.y + 28) }
        items.append(it)
        selectedID = it.id
        needsDisplay = true
    }

    private func shapeKind(_ tool: Tool) -> BoardItem.Kind {
        switch tool {
        case .ellipse: return .ellipse
        case .arrow: return .arrow
        case .triangle: return .triangle
        case .diamond: return .diamond
        default: return .box
        }
    }

    // The dotted button is the style for the next shape. With a shape selected, it restyles that one too.
    func setDashed(_ on: Bool) {
        dashed = on
        guard tool == .select, let s = selected, s.acceptsDash, s.dashed != on else { return }
        pushUndo()
        update(s.id) { $0.dashed = on }
        needsDisplay = true
    }

    func prepareToHide() {
        flushDot()
        endEditing(commit: true)
    }

    func addImages(_ images: [NSImage], at p: CGPoint) {
        let fitted = images.compactMap { picture($0, at: p) }
        guard !fitted.isEmpty else { return }
        pushUndo()
        for (i, var it) in fitted.enumerated() {
            let shift = CGFloat(i) * 28
            it.points = it.points.map { CGPoint(x: $0.x + shift, y: $0.y + shift) }
            items.append(it)
        }
        selectedID = items.last?.id
        needsDisplay = true
        Whiteboard.shared.chooseCursor()
    }

    private func picture(_ image: NSImage, at p: CGPoint) -> BoardItem? {
        var size = image.size
        if size.width < 2 || size.height < 2 { return nil }
        let maxW = bounds.width > 80 ? bounds.width * 0.7 : 960
        let maxH = bounds.height > 80 ? bounds.height * 0.7 : 600
        let scale = min(1, maxW / size.width, maxH / size.height)
        size = CGSize(width: size.width * scale, height: size.height * scale)
        let origin = CGPoint(x: p.x - size.width / 2, y: p.y - size.height / 2)
        return BoardItem(kind: .image, points: [origin, CGPoint(x: origin.x + size.width, y: origin.y + size.height)],
                          color: .black, image: image)
    }

    private func pasteboardHasImage(_ pasteboard: NSPasteboard) -> Bool {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        let types = ["png", "jpg", "jpeg", "gif", "tif", "tiff", "heic", "bmp", "webp"]
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL],
           urls.contains(where: { types.contains($0.pathExtension.lowercased()) }) {
            return true
        }
        let offered = pasteboard.types ?? []
        return offered.contains(.png) || offered.contains(.tiff)
            || offered.contains(NSPasteboard.PasteboardType("public.jpeg"))
            || offered.contains(NSPasteboard.PasteboardType("public.image"))
    }

    private func images(from pasteboard: NSPasteboard) -> [NSImage] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL] {
            let files = urls.compactMap { NSImage(contentsOf: $0) }
            if !files.isEmpty { return files }
        }
        if let image = NSImage(pasteboard: pasteboard), image.size.width > 1 { return [image] }
        return []
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        pasteboardHasImage(sender.draggingPasteboard) ? .copy : []
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { draggingEntered(sender) }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let found = images(from: sender.draggingPasteboard)
        guard !found.isEmpty else { return false }
        addImages(found, at: convert(sender.draggingLocation, from: nil))
        return true
    }

    private func pasteImage() {
        let found = images(from: .general)
        guard !found.isEmpty else { return }
        addImages(found, at: CGPoint(x: bounds.midX, y: bounds.midY))
    }

    func deleteSelected() {
        guard let id = selectedID else { return }
        pushUndo()
        items.removeAll { $0.id == id }
        selectedID = nil
        needsDisplay = true
    }

    func savePNG() -> URL? {
        endEditing(commit: true)
        let keep = selectedID
        selectedID = nil
        defer { selectedID = keep; needsDisplay = true }
        guard let rep = bitmapImageRepForCachingDisplay(in: bounds) else { return nil }
        cacheDisplay(in: bounds, to: rep)
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Desktop/\(boardName) \(f.string(from: Date())).png")
        guard let data = rep.representation(using: .png, properties: [:]), (try? data.write(to: url)) != nil else { return nil }
        return url
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 51, 117: deleteSelected()
        case 53: selectedID = nil; needsDisplay = true
        default: super.keyDown(with: event)
        }
    }

    // The app has no menu bar of its own, so ⌘Z is handled here.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard editor == nil, event.modifierFlags.contains(.command),
              let key = event.charactersIgnoringModifiers?.lowercased() else { return super.performKeyEquivalent(with: event) }
        switch key {
        case "z":
            event.modifierFlags.contains(.shift) ? redo() : undo()
        case "v":
            pasteImage()
        default:
            return super.performKeyEquivalent(with: event)
        }
        return true
    }
}

// Tabs on top, tools under them, the drawing filling whatever is left. Frames are set in
// layout so a flexible canvas cannot stretch up and paint over the chrome.
private final class BoardChrome: NSView {
    let tabBar = NSView()
    let toolBar = NSView()
    let host = NSView()
    private let tabHeight: CGFloat = 46
    private let toolHeight: CGFloat = 60

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        autoresizingMask = [.width, .height]
        host.wantsLayer = true
        host.layer?.masksToBounds = true
        for band in [host, toolBar, tabBar] {
            band.autoresizingMask = [.width]
            addSubview(band)
        }
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        tabBar.frame = CGRect(x: 0, y: h - tabHeight, width: w, height: tabHeight)
        toolBar.frame = CGRect(x: 0, y: h - tabHeight - toolHeight, width: w, height: toolHeight)
        host.frame = CGRect(x: 0, y: 0, width: w, height: max(0, h - tabHeight - toolHeight))
        for band in [tabBar, toolBar] {
            band.subviews.forEach { $0.frame = band.bounds }
        }
    }
}

// One browser-style tab: the title selects the board, a double click renames it, the cross closes it.
private final class BoardTab: NSView, NSTextFieldDelegate {
    var onSelect: (() -> Void)?
    var onClose: (() -> Void)?
    var onRename: ((String) -> Void)?
    private let titleButton = NSButton()
    private var editor: NSTextField?

    init(title: String, selected: Bool, showsClose: Bool) {
        super.init(frame: .zero)

        let weight: NSFont.Weight = selected ? .semibold : .regular
        let color: NSColor = selected ? .labelColor : .secondaryLabelColor
        titleButton.attributedTitle = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: weight),
            .foregroundColor: color,
        ])
        titleButton.bezelStyle = .inline
        titleButton.isBordered = false
        titleButton.font = .systemFont(ofSize: 13, weight: weight)
        titleButton.alignment = .left
        titleButton.lineBreakMode = .byTruncatingTail
        titleButton.target = self
        titleButton.action = #selector(clicked)
        titleButton.translatesAutoresizingMaskIntoConstraints = false
        titleButton.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let close = NSButton(image: NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close board") ?? NSImage(),
                              target: self, action: #selector(closeTab))
        close.bezelStyle = .inline
        close.isBordered = false
        close.toolTip = "Close board"
        close.isHidden = !showsClose
        close.translatesAutoresizingMaskIntoConstraints = false

        addSubview(titleButton)
        addSubview(close)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 34),
            widthAnchor.constraint(equalToConstant: 150),
            titleButton.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            titleButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            close.leadingAnchor.constraint(equalTo: titleButton.trailingAnchor, constant: 2),
            close.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            close.centerYAnchor.constraint(equalTo: centerYAnchor),
            close.widthAnchor.constraint(equalToConstant: 26),
            close.heightAnchor.constraint(equalToConstant: 26),
        ])

        // The current board is the darker title and a thin line, not a white chip.
        guard selected else { return }
        let mark = NSView()
        mark.wantsLayer = true
        mark.layer?.backgroundColor = NSColor.labelColor.cgColor
        mark.translatesAutoresizingMaskIntoConstraints = false
        addSubview(mark)
        NSLayoutConstraint.activate([
            mark.heightAnchor.constraint(equalToConstant: 2),
            mark.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            mark.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            mark.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { nil }

    @objc private func clicked() {
        if NSApp.currentEvent?.clickCount == 2 { beginRename() } else { onSelect?() }
    }

    @objc private func closeTab() { onClose?() }

    private func beginRename() {
        guard editor == nil else { return }
        let field = NSTextField(string: titleButton.title)
        field.font = titleButton.font
        field.isBezeled = false
        field.drawsBackground = true
        field.backgroundColor = .white
        field.focusRingType = .none
        field.delegate = self
        field.translatesAutoresizingMaskIntoConstraints = false
        addSubview(field)
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: titleButton.leadingAnchor),
            field.trailingAnchor.constraint(equalTo: titleButton.trailingAnchor),
            field.centerYAnchor.constraint(equalTo: centerYAnchor),
            field.heightAnchor.constraint(equalToConstant: 22),
        ])
        titleButton.isHidden = true
        editor = field
        window?.makeFirstResponder(field)
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        let name = editor?.stringValue ?? ""
        editor?.removeFromSuperview()
        editor = nil
        titleButton.isHidden = false
        onRename?(name)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard selector == #selector(insertNewline(_:)) || selector == #selector(cancelOperation(_:)) else { return false }
        window?.makeFirstResponder(nil)
        return true
    }
}

final class Whiteboard: NSObject, NSWindowDelegate {
    static let shared = Whiteboard()
    private var window: NSWindow?
    private let touchFrameLock = NSLock()
    private var canvasTouchFrame: CGRect = .null

    func setCanvasTouchFrame(_ frame: CGRect) {
        touchFrameLock.lock()
        let changed = frame != canvasTouchFrame
        canvasTouchFrame = frame
        touchFrameLock.unlock()
        if changed { log("whiteboard: touch frame \(frame)") }
    }

    func canvasContainsTouch(_ p: CGPoint) -> Bool {
        touchFrameLock.lock()
        defer { touchFrameLock.unlock() }
        return canvasTouchFrame.contains(p)
    }

    func applyPinch(scale: CGFloat, at touch: CGPoint) {
        guard let p = canvas.viewPoint(fromTouch: touch) else { return }
        canvas.applyPinch(scale: scale, at: p)
    }

    func endPinch() { canvas.endPinch() }

    func chooseCursor() {
        activeTool = .select
        canvas.tool = .select
        toolControl?.selectedSegment = WhiteboardCanvas.Tool.select.rawValue
    }
    private var boards: [(title: String, canvas: WhiteboardCanvas)] = [("Board 1", WhiteboardCanvas())]
    private var currentBoard = 0
    private var boardCount = 1
    var canvas: WhiteboardCanvas { boards[currentBoard].canvas }
    private var canvasHost: NSView?
    private var tabStack: NSStackView?
    private var toolControl: NSSegmentedControl?
    private var dottedButton: NSButton?
    private var activeTool = WhiteboardCanvas.Tool.pen
    private var activeColor = NSColor.black
    private var activeWidth: CGFloat = 8
    private var dotted = false
    private let colors: [(String, NSColor)] = [
        ("Black", .black), ("Red", .systemRed), ("Blue", .systemBlue), ("Green", .systemGreen), ("Orange", .systemOrange),
    ]
    private let widths: [(String, CGFloat)] = [("Fine pen", 5), ("Medium pen", 8), ("Marker", 14)]

    func show() {
        if window == nil { build() }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        canvas.syncTouchFrame()
    }

    func windowDidResize(_ notification: Notification) { canvas.syncTouchFrame() }
    func windowDidMove(_ notification: Notification) { canvas.syncTouchFrame() }

    func windowWillClose(_ notification: Notification) {
        setCanvasTouchFrame(.null)
    }

    // Whether a touch at p (global top-left coordinates) lands on the visible canvas.
    func isCanvas(at p: CGPoint) -> Bool {
        guard Thread.isMainThread, let w = window, w.isVisible,
              let primaryHeight = NSScreen.screens.first?.frame.height else { return false }
        let screenPoint = NSPoint(x: p.x, y: primaryHeight - p.y)
        guard NSWindow.windowNumber(at: screenPoint, belowWindowWithWindowNumber: 0) == w.windowNumber else { return false }
        return canvas.bounds.contains(canvas.convert(w.convertPoint(fromScreen: screenPoint), from: nil))
    }

    private func touchScreen() -> NSScreen? {
        guard let target = targetDisplay else { return nil }
        return NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == target.id
        }
    }

    private func build() {
        let screen = touchScreen() ?? NSScreen.main ?? NSScreen.screens[0]
        let w = NSWindow(contentRect: screen.visibleFrame, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                         backing: .buffered, defer: false)
        w.title = "Whiteboard"
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.setFrame(screen.visibleFrame, display: false)

        let chrome = BoardChrome()
        canvasHost = chrome.host
        chrome.tabBar.addSubview(fitted(tabStrip()))
        chrome.toolBar.addSubview(fitted(toolbar()))
        w.contentView = chrome
        window = w
        showCurrentBoard()
    }

    // A child that always fills its band, so the canvas cannot cover the tabs or tools.
    private func fitted(_ child: NSView) -> NSView {
        child.autoresizingMask = [.width, .height]
        return child
    }

    private func tabStrip() -> NSView {
        let bar = NSVisualEffectView()
        bar.material = .titlebar
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: bar.trailingAnchor, constant: -10),
            stack.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
        ])
        tabStack = stack
        reloadTabs()
        return bar
    }

    private func reloadTabs() {
        guard let stack = tabStack else { return }
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for (i, board) in boards.enumerated() {
            let tab = BoardTab(title: board.title, selected: i == currentBoard, showsClose: boards.count > 1)
            tab.onSelect = { [weak self] in self?.selectBoard(i) }
            tab.onClose = { [weak self] in self?.closeBoard(i) }
            tab.onRename = { [weak self] name in self?.renameBoard(i, name) }
            stack.addArrangedSubview(tab)
        }
        let add = NSButton(image: symbol("plus", "New board"), target: self, action: #selector(addBoard))
        add.bezelStyle = .texturedRounded
        add.controlSize = .large
        add.toolTip = "New board"
        add.widthAnchor.constraint(equalToConstant: 40).isActive = true
        stack.addArrangedSubview(add)
    }

    private func showCurrentBoard() {
        guard let host = canvasHost else { return }
        host.subviews.forEach { $0.removeFromSuperview() }
        let board = canvas
        board.translatesAutoresizingMaskIntoConstraints = true
        board.autoresizingMask = [.width, .height]
        board.frame = host.bounds
        host.addSubview(board)
        board.tool = activeTool
        board.color = activeColor
        board.penWidth = activeWidth
        board.dashed = dotted
        board.boardName = boards[currentBoard].title
        window?.title = boards[currentBoard].title
        window?.makeFirstResponder(board)
        toolControl?.selectedSegment = activeTool.rawValue
    }

    private func selectBoard(_ index: Int) {
        guard index != currentBoard, boards.indices.contains(index) else { return }
        canvas.prepareToHide()
        currentBoard = index
        showCurrentBoard()
        reloadTabs()
    }

    @objc private func addBoard() {
        canvas.prepareToHide()
        boardCount += 1
        boards.append(("Board \(boardCount)", WhiteboardCanvas()))
        currentBoard = boards.count - 1
        showCurrentBoard()
        reloadTabs()
    }

    private func closeBoard(_ index: Int) {
        guard boards.indices.contains(index) else { return }
        if boards.count == 1 {
            canvas.clear()
            return
        }
        if index == currentBoard { canvas.prepareToHide() }
        boards.remove(at: index)
        if currentBoard >= boards.count { currentBoard = boards.count - 1 }
        else if index < currentBoard { currentBoard -= 1 }
        showCurrentBoard()
        reloadTabs()
    }

    private func renameBoard(_ index: Int, _ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard boards.indices.contains(index), !trimmed.isEmpty else { reloadTabs(); return }
        boards[index].title = trimmed
        boards[index].canvas.boardName = trimmed
        if index == currentBoard { window?.title = trimmed }
        DispatchQueue.main.async { [weak self] in self?.reloadTabs() }
    }

    private func toolbar() -> NSView {
        let tools: [(WhiteboardCanvas.Tool, String, String)] = [
            (.select, "cursorarrow", "Select and move"), (.pen, "pencil.tip", "Pen"), (.highlighter, "highlighter", "Highlighter"),
            (.eraser, "eraser", "Eraser"), (.text, "textformat", "Text"), (.box, "rectangle", "Square"),
            (.ellipse, "oval", "Round"), (.triangle, "triangle", "Triangle"), (.diamond, "diamond", "Diamond"),
            (.arrow, "arrow.up.right", "Arrow"),
        ]
        let toolControl = NSSegmentedControl(images: tools.map { symbol($0.1, $0.2) }, trackingMode: .selectOne,
                                             target: self, action: #selector(toolChanged(_:)))
        for (i, t) in tools.enumerated() {
            toolControl.setWidth(46, forSegment: i)
            toolControl.setToolTip(t.2, forSegment: i)
        }
        toolControl.controlSize = .large
        toolControl.selectedSegment = activeTool.rawValue
        self.toolControl = toolControl

        let dottedButton = button("square.dashed", "Dotted outline for the square, round, arrow, triangle and diamond", #selector(dottedChanged(_:)))
        dottedButton.setButtonType(.pushOnPushOff)
        self.dottedButton = dottedButton

        let colorControl = NSSegmentedControl(images: colors.map { swatch($0.1) }, trackingMode: .selectOne,
                                              target: self, action: #selector(colorChanged(_:)))
        for (i, c) in colors.enumerated() {
            colorControl.setWidth(44, forSegment: i)
            colorControl.setToolTip(c.0, forSegment: i)
        }
        colorControl.controlSize = .large
        colorControl.selectedSegment = 0

        let widthControl = NSSegmentedControl(images: widths.map { widthImage($0.1) }, trackingMode: .selectOne,
                                              target: self, action: #selector(widthChanged(_:)))
        for (i, w) in widths.enumerated() {
            widthControl.setWidth(44, forSegment: i)
            widthControl.setToolTip(w.0, forSegment: i)
        }
        widthControl.controlSize = .large
        widthControl.selectedSegment = widths.firstIndex { $0.1 == canvas.penWidth } ?? 1

        let actions = [
            button("doc.on.doc", "Copy the selected item, or the last thing drawn", #selector(copyItem)),
            button("arrow.uturn.backward", "Undo (triple tap)", #selector(undo)),
            button("arrow.uturn.forward", "Redo (four taps)", #selector(redo)),
            button("trash", "Delete the selected item, or clear the board", #selector(deleteOrClear)),
            button("square.and.arrow.down", "Save as image on the Desktop", #selector(save)),
        ]

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.spacing = 16
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 16, bottom: 0, right: 16)
        stack.setViews([toolControl, dottedButton, colorControl, widthControl], in: .leading)
        stack.setViews(actions, in: .trailing)

        let bar = NSVisualEffectView()
        bar.material = .titlebar
        stack.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: bar.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
            stack.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
        ])
        return bar
    }

    private func symbol(_ name: String, _ label: String) -> NSImage {
        let config = NSImage.SymbolConfiguration(pointSize: 18, weight: .regular)
        return NSImage(systemSymbolName: name, accessibilityDescription: label)?.withSymbolConfiguration(config) ?? NSImage()
    }

    private func swatch(_ color: NSColor) -> NSImage {
        NSImage(size: NSSize(width: 20, height: 20), flipped: false) { r in
            color.setFill()
            NSBezierPath(ovalIn: r.insetBy(dx: 1, dy: 1)).fill()
            return true
        }
    }

    private func widthImage(_ width: CGFloat) -> NSImage {
        let image = NSImage(size: NSSize(width: 22, height: 22), flipped: false) { r in
            NSColor.black.setFill()
            let d = min(width * 0.9, r.width - 2)
            NSBezierPath(ovalIn: CGRect(x: r.midX - d / 2, y: r.midY - d / 2, width: d, height: d)).fill()
            return true
        }
        image.isTemplate = true
        return image
    }

    private func button(_ name: String, _ label: String, _ action: Selector) -> NSButton {
        let b = NSButton(image: symbol(name, label), target: self, action: action)
        b.bezelStyle = .texturedRounded
        b.controlSize = .large
        b.toolTip = label
        b.widthAnchor.constraint(equalToConstant: 48).isActive = true
        return b
    }

    @objc private func toolChanged(_ sender: NSSegmentedControl) {
        activeTool = WhiteboardCanvas.Tool(rawValue: sender.selectedSegment) ?? .pen
        canvas.tool = activeTool
    }

    @objc private func dottedChanged(_ sender: NSButton) {
        dotted = sender.state == .on
        canvas.setDashed(dotted)
    }

    @objc private func colorChanged(_ sender: NSSegmentedControl) {
        activeColor = colors[max(sender.selectedSegment, 0)].1
        canvas.color = activeColor
    }

    @objc private func widthChanged(_ sender: NSSegmentedControl) {
        activeWidth = widths[max(sender.selectedSegment, 0)].1
        canvas.penWidth = activeWidth
    }

    @objc private func copyItem() {
        canvas.copySelected()
        activeTool = .select
        canvas.tool = .select
        toolControl?.selectedSegment = WhiteboardCanvas.Tool.select.rawValue
    }

    @objc private func undo() { canvas.undo() }
    @objc private func redo() { canvas.redo() }
    @objc private func deleteOrClear() { canvas.hasSelection ? canvas.deleteSelected() : canvas.clear() }

    @objc private func save() {
        guard let url = canvas.savePNG() else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}
