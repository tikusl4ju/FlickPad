import Foundation

// User settings, persisted in UserDefaults (com.local.flickpad).
final class Prefs: ObservableObject {
    static let shared = Prefs()
    private let d = UserDefaults.standard

    static let defaultTargetDisplayUUID = "64FE7655-9EF2-469A-93A6-1B093F6FA65B"

    @Published var targetDisplayUUID: String { didSet { d.set(targetDisplayUUID, forKey: "targetDisplayUUID") } }
    @Published var scrollEnabled: Bool { didSet { d.set(scrollEnabled, forKey: "scrollEnabled") } }
    @Published var momentumEnabled: Bool { didSet { d.set(momentumEnabled, forKey: "momentumEnabled") } }
    @Published var deceleration: Double { didSet { d.set(deceleration, forKey: "deceleration") } }
    @Published var longPressDelay: Double { didSet { d.set(longPressDelay, forKey: "longPressDelay") } }
    @Published var verbose: Bool { didSet { d.set(verbose, forKey: "verbose") } }
    @Published var multitouchEnabled: Bool {
        didSet { d.set(multitouchEnabled, forKey: "multitouchEnabled"); MultiTouch.shared.update() }
    }
    @Published var keyboardEnabled: Bool {
        didSet { d.set(keyboardEnabled, forKey: "keyboardEnabled"); if !keyboardEnabled { OnScreenKeyboard.shared.hide() } }
    }
    @Published var rotateEnabled: Bool { didSet { d.set(rotateEnabled, forKey: "rotateEnabled") } }
    @Published var threeFingerSwipeEnabled: Bool { didSet { d.set(threeFingerSwipeEnabled, forKey: "threeFingerSwipeEnabled") } }
    @Published var trackpadControlEnabled: Bool { didSet { d.set(trackpadControlEnabled, forKey: "trackpadControlEnabled") } }
    // "function" or "option": which key must be held while swiping an edge.
    @Published var trackpadModifier: String { didSet { d.set(trackpadModifier, forKey: "trackpadModifier") } }
    // Maps the touch position on the main display (0...1) to the target display (0...1):
    // target = scale * raw + offset, per axis.
    @Published var calibration: Calibration { didSet { d.set(calibration.array, forKey: "calibration") } }

    private init() {
        d.register(defaults: [
            "targetDisplayUUID": Prefs.defaultTargetDisplayUUID,
            "scrollEnabled": true,
            "momentumEnabled": true,
            "deceleration": 0.998,
            "longPressDelay": 0.5,
            "verbose": false,
            "multitouchEnabled": true,
            "rotateEnabled": true,
            "keyboardEnabled": true,
            "threeFingerSwipeEnabled": true,
            "trackpadControlEnabled": true,
            "trackpadModifier": "none",
        ])
        targetDisplayUUID = d.string(forKey: "targetDisplayUUID") ?? Prefs.defaultTargetDisplayUUID
        scrollEnabled = d.bool(forKey: "scrollEnabled")
        momentumEnabled = d.bool(forKey: "momentumEnabled")
        deceleration = d.double(forKey: "deceleration")
        longPressDelay = d.double(forKey: "longPressDelay")
        verbose = d.bool(forKey: "verbose") || CommandLine.arguments.contains("--verbose")
        multitouchEnabled = d.bool(forKey: "multitouchEnabled")
        rotateEnabled = d.bool(forKey: "rotateEnabled")
        keyboardEnabled = d.bool(forKey: "keyboardEnabled")
        threeFingerSwipeEnabled = d.bool(forKey: "threeFingerSwipeEnabled")
        trackpadControlEnabled = d.bool(forKey: "trackpadControlEnabled")
        trackpadModifier = d.string(forKey: "trackpadModifier") ?? "none"
        calibration = Calibration(array: d.array(forKey: "calibration") as? [Double]) ?? .identity
    }
}

struct Calibration: Equatable {
    var scaleX = 1.0, offsetX = 0.0, scaleY = 1.0, offsetY = 0.0
    static let identity = Calibration()

    init() {}
    init(scaleX: Double, offsetX: Double, scaleY: Double, offsetY: Double) {
        (self.scaleX, self.offsetX, self.scaleY, self.offsetY) = (scaleX, offsetX, scaleY, offsetY)
    }
    init?(array: [Double]?) {
        guard let a = array, a.count == 4 else { return nil }
        self.init(scaleX: a[0], offsetX: a[1], scaleY: a[2], offsetY: a[3])
    }
    var array: [Double] { [scaleX, offsetX, scaleY, offsetY] }

    func apply(_ x: Double, _ y: Double) -> (Double, Double) {
        (scaleX * x + offsetX, scaleY * y + offsetY)
    }

    // Least-squares fit of target = scale * raw + offset on each axis.
    static func fit(raw: [(Double, Double)], target: [(Double, Double)]) -> Calibration? {
        func axis(_ r: [Double], _ t: [Double]) -> (Double, Double)? {
            let n = Double(r.count)
            let mr = r.reduce(0, +) / n, mt = t.reduce(0, +) / n
            let varR = r.reduce(0) { $0 + ($1 - mr) * ($1 - mr) }
            guard varR > 1e-6 else { return nil }
            let cov = zip(r, t).reduce(0) { $0 + ($1.0 - mr) * ($1.1 - mt) }
            let scale = cov / varR
            guard (0.5...2).contains(scale) else { return nil }
            return (scale, mt - scale * mr)
        }
        guard let x = axis(raw.map(\.0), target.map(\.0)),
              let y = axis(raw.map(\.1), target.map(\.1)) else { return nil }
        return Calibration(scaleX: x.0, offsetX: x.1, scaleY: y.0, offsetY: y.1)
    }
}
