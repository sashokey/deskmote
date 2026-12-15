import AppKit

@MainActor
extension NSView {
    var attachedWindow: NSWindow? { unsafe window }
    var parentView: NSView? { unsafe superview }
}
