import Foundation

enum CanvasZoom {
    static func scale(base: CGFloat, magnification: CGFloat, limit: CGFloat) -> CGFloat {
        guard magnification.isFinite, magnification > 0 else { return min(max(base, 0.6), limit) }
        var z = base * magnification
        if z < 1 { z = 1 - (1 - z) * 0.5 }
        // Finger replacement / tiny initial separation can yield a very
        // large scale. A rubber band must stay bounded while fingers remain
        // down, rather than relying on onEnded to repair an enormous frame.
        if z > limit { z = min(limit + (z - limit) * 0.35, limit * 1.15) }
        return max(z, 0.6)
    }

    /// Where `scale`'s rubber band stops moving: below it a pinch or a scroll changes nothing more.
    static let bandLow: CGFloat = 0.2            // 1 − (1 − z)·0.5 reaches 0.6 at z = 0.2
    static func bandHigh(limit: CGFloat) -> CGFloat { limit / 0.7 }   // limit + (z − limit)·0.35 reaches 1.15·limit

    /// A scroll session's travel, less what it has spent past the band's stops (2026-11-05): a wheel
    /// spun on past the largest zoom kept adding travel, and a turn back did nothing until it had all
    /// been paid back — 189 clicks in a measured case. The travel past a stop is dropped as it comes,
    /// so the first click the other way answers. `origin` is the session's dropped travel so far
    /// (0 at its start); `perPoint` the travel's exponent (`exp(travel · perPoint)` is the magnification).
    static func heldTravel(_ travel: CGFloat, origin: CGFloat, base: CGFloat, limit: CGFloat,
                           perPoint: CGFloat = 0.006) -> (travel: CGFloat, origin: CGFloat) {
        guard base > 0, base.isFinite, travel.isFinite, origin.isFinite else { return (travel - origin, origin) }
        let t = travel - origin
        let raw = base * exp(t * perPoint)
        if raw > bandHigh(limit: limit) {
            let kept = log(bandHigh(limit: limit) / base) / perPoint
            return (kept, travel - kept)
        }
        if raw < bandLow {
            let kept = log(bandLow / base) / perPoint
            return (kept, travel - kept)
        }
        return (t, origin)
    }

    // MARK: the stops

    /// The zooms a person can name, as shares of the original's pixels on the screen's: 25, 33, 50, 67, 100, 200 %.
    static let stops: [CGFloat] = [0.25, 1.0 / 3, 0.5, 2.0 / 3, 1, 2]

    /// The largest zoom: 200 % (the owner, 2026-12-23), a multiple of the fit where one of the original's pixels is one of
    /// the screen's at `own`. It was three times the fit or 100 %, whichever was more: 100 % for a large photograph and
    /// anything up to 1,000 % for a small one. Never under the fit: a picture past 200 % there does not zoom.
    static let most: CGFloat = 2
    static func top(own: CGFloat) -> CGFloat { max(1, most * own) }

    /// Zoom In and Zoom Out: the next stop from `z` (a multiple of the fit), where one of the original's pixels is one of
    /// the screen's at `own`. The fit is the lowest; a stop within 4 % of it is not one of its own, nor one past `top`.
    /// A picture with no stop above its fit goes to `top`.
    static func next(from z: CGFloat, up: Bool, own: CGFloat, top: CGFloat) -> CGFloat {
        var at = stops.map { $0 * own }.filter { $0 > 1.04 && $0 <= top * 1.001 }.map { min($0, top) }
        if at.isEmpty, top > 1.04 { at = [top] }
        return up ? (at.first { $0 > z * 1.02 } ?? max(z, at.last ?? 1)) : (at.last { $0 < z * 0.98 } ?? 1)
    }

    /// Actual Size: `own`, where the canvas is not already past it at the fit; else half as large again as the fit, so a
    /// double click always goes somewhere.
    static func actual(own: CGFloat) -> CGFloat { own >= 1.05 ? own : 1.5 }
}
