import Foundation

struct ButtonPress {
    private(set) var origin: CGPoint?
    private(set) var isDragging = false
    var isPressed: Bool { origin != nil && !isDragging }

    mutating func begin(at point: CGPoint) {
        origin = point
        isDragging = false
    }

    mutating func drag(to point: CGPoint) -> Bool {
        guard let origin else { return false }
        if !isDragging {
            guard hypot(point.x - origin.x, point.y - origin.y) >= 4 else { return false }
            isDragging = true
        }
        return true
    }

    mutating func end() {
        origin = nil
        isDragging = false
    }
}
