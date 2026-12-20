import CoreGraphics
import Foundation

struct WindowFrameMatchPolicy {
    static let tolerance: CGFloat = 24

    private struct IntegralFrame {
        let x: Int
        let y: Int
        let width: Int
        let height: Int

        init?(_ bounds: CGRect) {
            func rounded(_ value: CGFloat) -> Int? {
                value.isFinite ? Int(exactly: value.rounded()) : nil
            }

            guard bounds.size.width > 0, bounds.size.height > 0,
                  let x = rounded(bounds.origin.x), let y = rounded(bounds.origin.y),
                  let width = rounded(bounds.size.width), let height = rounded(bounds.size.height),
                  rounded(bounds.maxX) != nil, rounded(bounds.maxY) != nil else { return nil }
            self.x = x
            self.y = y
            self.width = width
            self.height = height
        }
    }

    static func integralComponents(for bounds: CGRect) -> [Int]? {
        guard let frame = IntegralFrame(bounds) else { return nil }
        return [frame.x, frame.y, frame.width, frame.height]
    }

    static func isValid(_ bounds: CGRect) -> Bool {
        IntegralFrame(bounds) != nil
    }

    static func areClose(
        _ lhs: CGRect,
        _ rhs: CGRect,
        tolerance: CGFloat = Self.tolerance
    ) -> Bool {
        isValid(lhs) && isValid(rhs) && tolerance.isFinite && tolerance >= 0
            && abs(lhs.origin.x - rhs.origin.x) <= tolerance
            && abs(lhs.origin.y - rhs.origin.y) <= tolerance
            && abs(lhs.width - rhs.width) <= tolerance
            && abs(lhs.height - rhs.height) <= tolerance
    }

    static func score(_ lhs: CGRect, _ rhs: CGRect) -> Int {
        guard isValid(lhs), isValid(rhs) else { return .max }
        let distance = abs(lhs.origin.x - rhs.origin.x)
                + abs(lhs.origin.y - rhs.origin.y)
                + abs(lhs.width - rhs.width)
                + abs(lhs.height - rhs.height)
        return Int(exactly: distance.rounded(.towardZero)) ?? .max
    }

    static func signature(for bounds: CGRect?) -> String {
        guard let bounds, let frame = IntegralFrame(bounds) else { return "no-frame" }
        return "\(frame.x):\(frame.y):\(frame.width):\(frame.height)"
    }
}
