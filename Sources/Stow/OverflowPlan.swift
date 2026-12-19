import Foundation

enum OverflowPlan {
    static func cap(for screens: [CGFloat]) -> CGFloat {
        let widths = screens.filter { $0.isFinite && $0 > 0 }
        guard let smallest = widths.min() else { return 0 }
        return min(9_900, max(1, floor(smallest / 2) - 32))
    }

    static func maxPartCount(for screens: [CGFloat]) -> Int {
        let widths = screens.filter { $0.isFinite && $0 > 0 }
        guard let smallest = widths.min(), let largest = widths.max() else { return 2 }
        let partCap = min(9_900, max(1, floor(smallest / 2) - 32))
        // Menu titles and the clock already occupy the remaining 64 points.
        return min(7, max(2, Int(ceil((largest - 64) / partCap))))
    }

    static func widths(for screens: [CGFloat]) -> [CGFloat] {
        let partCap = cap(for: screens)
        guard partCap > 0 else { return [0, 0] }
        return Array(repeating: partCap, count: maxPartCount(for: screens))
    }

    /// 按需非对称分配宽度给 `[separatorItem] + fillers`：
    /// - 若 `neededWidth <= cap`，仅主片占 `neededWidth`，其余分片保持 `inactiveWidth`（最小宽度）。
    /// - 若 `neededWidth > cap`，主片占 `cap`，后续辅助片仅补齐余量，未使用的分片保持 `inactiveWidth`。
    static func widths(
        for screens: [CGFloat],
        neededWidth: CGFloat?,
        slotCount: Int,
        inactiveWidth: CGFloat = 0
    ) -> [CGFloat] {
        guard slotCount > 0 else { return [] }
        let partCap = cap(for: screens)
        guard partCap > 0 else { return Array(repeating: inactiveWidth, count: slotCount) }

        let targetTotal: CGFloat
        if let neededWidth, neededWidth.isFinite, neededWidth > 0 {
            targetTotal = ceil(neededWidth)
        } else {
            let validWidths = screens.filter { $0.isFinite && $0 > 0 }
            let largest = validWidths.max() ?? partCap
            targetTotal = max(partCap, ceil(largest - 64))
        }

        var result = Array(repeating: inactiveWidth, count: slotCount)
        if targetTotal <= partCap {
            result[0] = targetTotal
            return result
        }

        var remaining = targetTotal
        for index in 0..<slotCount {
            if remaining <= 0 {
                result[index] = inactiveWidth
            } else {
                let width = min(partCap, remaining)
                result[index] = index == 0 ? width : max(inactiveWidth, width)
                remaining -= result[index]
            }
        }
        return result
    }
}
