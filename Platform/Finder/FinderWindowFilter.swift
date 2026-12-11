import ApplicationServices
import CoreGraphics

enum FinderWindowRules {
    static let bundleIdentifier = "com.apple.finder"

    static func isFinder(bundleIdentifier: String?) -> Bool {
        bundleIdentifier == Self.bundleIdentifier
    }

    static func isTrackable(
        title: String?,
        role: String?,
        subrole: String?,
        bounds: CGRect?,
        applicationName: String? = nil,
        isModal: Bool? = nil,
        isTopLevel: Bool? = nil,
        isNativeRoot: Bool = false,
        matchesCommonWindowRules: Bool? = nil
    ) -> Bool {
        guard isModal != true, isTopLevel != false,
              matchesCommonWindowRules ?? AXTaskbarWindowRules.isMainWindow(role: role, subrole: subrole,
                bounds: bounds, isModal: isModal, isTopLevel: isTopLevel),
              let bounds, WindowFrameMatchPolicy.isValid(bounds), bounds.width >= 40, bounds.height >= 40,
              let normalized = normalizedWindowTitle(title) else {
            return false
        }

        if isNativeRoot, subrole == kAXStandardWindowSubrole as String { return true }
        return normalized != "finder" && normalized != normalizedWindowTitle(applicationName)
    }
}
