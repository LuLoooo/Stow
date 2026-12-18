import Foundation

enum OverflowPlan {
    static func widths(for screens: [CGFloat]) -> [CGFloat] {
        let widths = screens.filter { $0.isFinite && $0 > 0 }
        guard let smallest = widths.min(), let largest = widths.max() else { return [0, 0] }
        let cap = min(9_900, max(1, floor(smallest / 2) - 32))
        // Menu titles and the clock already occupy the remaining 64 points.
        let count = min(7, max(2, Int(ceil((largest - 64) / cap))))
        return Array(repeating: cap, count: count)
    }
}
