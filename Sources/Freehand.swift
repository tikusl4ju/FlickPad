import AppKit

// A Swift port of perfect-freehand's getStroke (MIT License, Copyright (c) 2021
// Stephen Ruiz Ltd, https://github.com/steveruizok/perfect-freehand). It turns
// the raw points of a stroke into the outline of a variable-width ink shape:
// the points are streamlined, the width follows the (simulated) pressure, and
// the ends are capped or tapered.

struct FreehandOptions {
    var size: CGFloat = 16
    var thinning: CGFloat = 0.5
    var smoothing: CGFloat = 0.5
    var streamline: CGFloat = 0.5
    var simulatePressure = true
    var taperStart: CGFloat = 0
    var taperEnd: CGFloat = 0
    var capStart = true
    var capEnd = true
    // Whether the stroke is complete, so its last point is used as is.
    var last = false
}

enum Freehand {
    private struct StrokePoint {
        var point: CGPoint
        var pressure: CGFloat
        var vector: CGPoint
        var distance: CGFloat
        var runningLength: CGFloat
    }

    private static let rateOfPressureChange: CGFloat = 0.275
    private static let fixedPi = CGFloat.pi + 0.0001
    private static let startCapSegments: CGFloat = 13
    private static let endCapSegments: CGFloat = 29
    private static let cornerCapSegments: CGFloat = 13
    private static let endNoiseThreshold: CGFloat = 3
    private static let minStreamlineT: CGFloat = 0.15
    private static let streamlineTRange: CGFloat = 0.85
    private static let minRadius: CGFloat = 0.01
    private static let firstPressure: CGFloat = 0.25
    private static let defaultPressure: CGFloat = 0.5

    // MARK: Vectors

    private static func add(_ a: CGPoint, _ b: CGPoint) -> CGPoint { CGPoint(x: a.x + b.x, y: a.y + b.y) }
    private static func sub(_ a: CGPoint, _ b: CGPoint) -> CGPoint { CGPoint(x: a.x - b.x, y: a.y - b.y) }
    private static func mul(_ a: CGPoint, _ n: CGFloat) -> CGPoint { CGPoint(x: a.x * n, y: a.y * n) }
    private static func per(_ a: CGPoint) -> CGPoint { CGPoint(x: a.y, y: -a.x) }
    private static func neg(_ a: CGPoint) -> CGPoint { CGPoint(x: -a.x, y: -a.y) }
    private static func dpr(_ a: CGPoint, _ b: CGPoint) -> CGFloat { a.x * b.x + a.y * b.y }
    private static func len(_ a: CGPoint) -> CGFloat { hypot(a.x, a.y) }
    private static func dist(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }
    private static func dist2(_ a: CGPoint, _ b: CGPoint) -> CGFloat { (a.x - b.x) * (a.x - b.x) + (a.y - b.y) * (a.y - b.y) }
    private static func uni(_ a: CGPoint) -> CGPoint { let l = len(a); return l == 0 ? a : mul(a, 1 / l) }
    private static func lrp(_ a: CGPoint, _ b: CGPoint, _ t: CGFloat) -> CGPoint { add(a, mul(sub(b, a), t)) }
    private static func prj(_ a: CGPoint, _ b: CGPoint, _ c: CGFloat) -> CGPoint { add(a, mul(b, c)) }

    private static func rotAround(_ a: CGPoint, _ c: CGPoint, _ r: CGFloat) -> CGPoint {
        let s = sin(r), co = cos(r)
        let px = a.x - c.x, py = a.y - c.y
        return CGPoint(x: px * co - py * s + c.x, y: px * s + py * co + c.y)
    }

    // MARK: Stroke points

    private static func strokePoints(_ input: [CGPoint], _ o: FreehandOptions) -> [StrokePoint] {
        guard !input.isEmpty else { return [] }
        let t = minStreamlineT + (1 - o.streamline) * streamlineTRange
        var pts = input
        if pts.count == 2 {
            let last = pts[1]
            pts = [pts[0]] + (1..<5).map { lrp(pts[0], last, CGFloat($0) / 4) }
        }
        if pts.count == 1 { pts.append(add(pts[0], CGPoint(x: 1, y: 1))) }

        var result = [StrokePoint(point: pts[0], pressure: firstPressure, vector: CGPoint(x: 1, y: 1),
                                  distance: 0, runningLength: 0)]
        var reachedMinimumLength = false
        var runningLength: CGFloat = 0
        var prev = result[0]
        let max = pts.count - 1
        for i in 1..<pts.count {
            let point = o.last && i == max ? pts[i] : lrp(prev.point, pts[i], t)
            if point == prev.point { continue }
            let distance = dist(point, prev.point)
            runningLength += distance
            // Points near the start are skipped until the line has some length, to avoid noise.
            if i < max && !reachedMinimumLength {
                if runningLength < o.size { continue }
                reachedMinimumLength = true
            }
            prev = StrokePoint(point: point, pressure: defaultPressure, vector: uni(sub(prev.point, point)),
                               distance: distance, runningLength: runningLength)
            result.append(prev)
        }
        result[0].vector = result.count > 1 ? result[1].vector : .zero
        return result
    }

    private static func simulatePressure(_ prev: CGFloat, _ distance: CGFloat, _ size: CGFloat) -> CGFloat {
        let sp = min(1, distance / size)
        let rp = min(1, 1 - sp)
        return min(1, prev + (rp - prev) * (sp * rateOfPressureChange))
    }

    private static func radius(_ size: CGFloat, _ thinning: CGFloat, _ pressure: CGFloat) -> CGFloat {
        size * (0.5 - thinning * (0.5 - pressure))
    }

    // MARK: Outline

    static func outline(_ input: [CGPoint], _ o: FreehandOptions) -> [CGPoint] {
        let points = strokePoints(input, o)
        guard !points.isEmpty, o.size > 0 else { return [] }
        let totalLength = points[points.count - 1].runningLength
        let taperStart = o.taperStart, taperEnd = o.taperEnd
        let minDistance = pow(o.size * o.smoothing, 2)

        var left: [CGPoint] = [], right: [CGPoint] = []
        // Averaging the first pressures avoids fat starts, since lines almost always start slow.
        var prevPressure = points.prefix(10).reduce(points[0].pressure) { acc, p in
            (acc + (o.simulatePressure ? simulatePressure(acc, p.distance, o.size) : p.pressure)) / 2
        }
        var r = radius(o.size, o.thinning, points[points.count - 1].pressure)
        var firstRadius: CGFloat?
        var prevVector = points[0].vector
        var prevLeft = points[0].point, prevRight = prevLeft
        var tempLeft = prevLeft, tempRight = prevRight
        var prevSharpCorner = false

        for i in 0..<points.count {
            var pressure = points[i].pressure
            let p = points[i]
            let isLast = i == points.count - 1
            if !isLast && totalLength - p.runningLength < endNoiseThreshold { continue }

            if o.thinning != 0 {
                if o.simulatePressure { pressure = simulatePressure(prevPressure, p.distance, o.size) }
                r = radius(o.size, o.thinning, pressure)
            } else {
                r = o.size / 2
            }
            if firstRadius == nil { firstRadius = r }

            let startStrength: CGFloat = p.runningLength < taperStart
                ? { let t = p.runningLength / taperStart; return t * (2 - t) }() : 1
            let endStrength: CGFloat = totalLength - p.runningLength < taperEnd
                ? { let t = (totalLength - p.runningLength) / taperEnd - 1; return t * t * t + 1 }() : 1
            r = Swift.max(minRadius, r * min(startStrength, endStrength))

            let nextVector = (isLast ? p : points[i + 1]).vector
            let nextDpr = isLast ? 1 : dpr(p.vector, nextVector)
            let prevDpr = dpr(p.vector, prevVector)
            let sharp = prevDpr < 0 && !prevSharpCorner
            let nextSharp = nextDpr < 0

            if sharp || nextSharp {
                // A sharp corner gets a rounded cap.
                let offset = mul(per(prevVector), r)
                var t: CGFloat = 0
                while t <= 1 {
                    tempLeft = rotAround(sub(p.point, offset), p.point, fixedPi * t)
                    left.append(tempLeft)
                    tempRight = rotAround(add(p.point, offset), p.point, fixedPi * -t)
                    right.append(tempRight)
                    t += 1 / cornerCapSegments
                }
                prevLeft = tempLeft
                prevRight = tempRight
                if nextSharp { prevSharpCorner = true }
                continue
            }
            prevSharpCorner = false

            if isLast {
                let offset = mul(per(p.vector), r)
                left.append(sub(p.point, offset))
                right.append(add(p.point, offset))
                continue
            }

            let offset = mul(per(lrp(nextVector, p.vector, nextDpr)), r)
            tempLeft = sub(p.point, offset)
            if i <= 1 || dist2(prevLeft, tempLeft) > minDistance {
                left.append(tempLeft)
                prevLeft = tempLeft
            }
            tempRight = add(p.point, offset)
            if i <= 1 || dist2(prevRight, tempRight) > minDistance {
                right.append(tempRight)
                prevRight = tempRight
            }
            prevPressure = pressure
            prevVector = p.vector
        }

        let firstPoint = points[0].point
        let lastPoint = points.count > 1 ? points[points.count - 1].point : add(points[0].point, CGPoint(x: 1, y: 1))
        var startCap: [CGPoint] = [], endCap: [CGPoint] = []

        if points.count == 1 {
            if taperStart == 0 && taperEnd == 0 || o.last {
                let start = prj(firstPoint, uni(per(sub(firstPoint, add(firstPoint, CGPoint(x: 1, y: 1))))), -(firstRadius ?? r))
                return stride(from: 1 / startCapSegments, through: 1, by: 1 / startCapSegments).map {
                    rotAround(start, firstPoint, fixedPi * 2 * $0)
                }
            }
        } else {
            if taperStart == 0, let first = right.first {
                if o.capStart {
                    var t = 1 / startCapSegments
                    while t <= 1 {
                        startCap.append(rotAround(first, firstPoint, fixedPi * t))
                        t += 1 / startCapSegments
                    }
                } else if let l = left.first {
                    let corners = sub(l, first)
                    startCap = [sub(firstPoint, mul(corners, 0.5)), sub(firstPoint, mul(corners, 0.51)),
                                add(firstPoint, mul(corners, 0.51)), add(firstPoint, mul(corners, 0.5))]
                }
            }
            let direction = per(neg(points[points.count - 1].vector))
            if taperEnd != 0 {
                endCap.append(lastPoint)
            } else if o.capEnd {
                let start = prj(lastPoint, direction, r)
                var t = 1 / endCapSegments
                while t < 1 {
                    endCap.append(rotAround(start, lastPoint, fixedPi * 3 * t))
                    t += 1 / endCapSegments
                }
            } else {
                endCap = [add(lastPoint, mul(direction, r)), add(lastPoint, mul(direction, r * 0.99)),
                          sub(lastPoint, mul(direction, r * 0.99)), sub(lastPoint, mul(direction, r))]
            }
        }
        return left + endCap + right.reversed() + startCap
    }

    // The outline as a closed path, with quadratic curves through the midpoints
    // of its points (getSvgPathFromStroke in perfect-freehand's examples).
    static func path(_ input: [CGPoint], _ o: FreehandOptions) -> NSBezierPath {
        let pts = outline(input, o)
        let path = NSBezierPath()
        guard pts.count > 2 else { return path }
        func mid(_ a: CGPoint, _ b: CGPoint) -> CGPoint { CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2) }
        var current = mid(pts[0], pts[1])
        path.move(to: current)
        for i in 1...pts.count {
            let control = pts[i % pts.count]
            let end = mid(control, pts[(i + 1) % pts.count])
            path.curve(to: end,
                       controlPoint1: CGPoint(x: current.x + 2 / 3 * (control.x - current.x), y: current.y + 2 / 3 * (control.y - current.y)),
                       controlPoint2: CGPoint(x: end.x + 2 / 3 * (control.x - end.x), y: end.y + 2 / 3 * (control.y - end.y)))
            current = end
        }
        path.close()
        return path
    }
}
