import Foundation
import CoreGraphics

struct WindowDescription: Sendable {
    let id: CGWindowID?
    let ownerPID: pid_t?
    let layer: Int?
    var isOnScreen: Bool?
    let alpha: Double?
    let bounds: CGRect?

    static func decode(_ raw: CFArray?) -> [Self]? {
        (raw as? [[String: Any]])?.map(decodeRow)
    }

    private static func decodeRow(_ row: [String: Any]) -> Self {
        func number(_ key: CFString) -> NSNumber? {
            guard let value = row[key as String] as? NSNumber,
                  CFGetTypeID(value) == CFNumberGetTypeID() else { return nil }
            return value
        }

        let visibility = kCGWindowIsOnscreen as String
        let visible: Bool?
        if let flag = row[visibility] as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() {
            visible = flag.boolValue
        } else {
            visible = row[visibility] == nil ? nil : false
        }
        let bounds = (row[kCGWindowBounds as String] as? NSDictionary).flatMap(CGRect.init(dictionaryRepresentation:))
        return Self(id: number(kCGWindowNumber).flatMap(windowID),
                    ownerPID: number(kCGWindowOwnerPID) as? pid_t, layer: number(kCGWindowLayer) as? Int,
                    isOnScreen: visible, alpha: number(kCGWindowAlpha)?.doubleValue, bounds: bounds)
    }

    private static func windowID(_ number: NSNumber) -> CGWindowID? {
        if let id = number as? CGWindowID { return id }
        return (number as? Int32).map(CGWindowID.init(bitPattern:))
    }
}

struct ProcessGeneration: Hashable, Sendable {
    let seconds: Int64
    let microseconds: Int32

    init(_ time: timeval) {
        seconds = Int64(time.tv_sec)
        microseconds = time.tv_usec
    }
}

struct ApplicationOrigin: Hashable, Sendable {
    let bundlePath: String

    init?(bundleURL: URL?) {
        guard let bundleURL, bundleURL.isFileURL else { return nil }
        bundlePath = bundleURL.standardizedFileURL.resolvingSymlinksInPath().path
    }
}

struct ApplicationIdentity: Hashable, Sendable {
    static let properWMIdentifier = "io.github.sashokey.deskmote"

    static func isDeskMote(_ bundleIdentifier: String?) -> Bool {
        bundleIdentifier == properWMIdentifier
    }

    let pid: Int32
    let bundleIdentifier: String
    let origin: ApplicationOrigin
    let generation: ProcessGeneration
}

struct WindowActionIdentity: Hashable, Sendable {
    let windowID: WindowID
    let pid: Int32
    let processGeneration: ProcessGeneration?
    let cgWindowID: CGWindowID?
    let groupID: String
    let targetID: UUID?

    func representsSameTarget(as other: WindowActionIdentity) -> Bool {
        targetID != nil && targetID == other.targetID && groupID == other.groupID
            && pid == other.pid && processGeneration != nil && processGeneration == other.processGeneration
    }
}

struct WindowActionTarget: Hashable, Sendable {
    let id = UUID()
    let element: AXElementKey
}

struct WindowRecord: Hashable, Sendable {
    let id: WindowID
    let appID: AppID
    let pid: Int32
    let bundleIdentifier: String?
    var applicationOrigin: ApplicationOrigin?
    var processGeneration: ProcessGeneration?
    var owningApplication: ApplicationIdentity?
    let actionTarget: WindowActionTarget?
    var title: String
    var bounds: CGRect?
    var status: WindowStatus
    var cgWindowID: CGWindowID?
    var isOnDesktop: Bool
    var groupID: String
    var displayUUID: String?
    var borderlessFullscreenFrame: CGRect?
    var displayOverlap: WindowDisplayOverlap?
    var isRecheckingDisplayOverlap: Bool

    var actionIdentity: WindowActionIdentity {
        WindowActionIdentity(windowID: id, pid: pid, processGeneration: processGeneration,
                             cgWindowID: cgWindowID, groupID: groupID, targetID: actionTarget?.id)
    }

    init(
        id: WindowID,
        appID: AppID,
        pid: Int32,
        bundleIdentifier: String?,
        title: String,
        bounds: CGRect?,
        status: WindowStatus,
        cgWindowID: CGWindowID? = nil,
        isOnDesktop: Bool = false,
        groupID: String = "",
        displayUUID: String? = nil,
        applicationOrigin: ApplicationOrigin? = nil,
        processGeneration: ProcessGeneration? = nil,
        owningApplication: ApplicationIdentity? = nil,
        actionTarget: WindowActionTarget? = nil,
        borderlessFullscreenFrame: CGRect? = nil,
        displayOverlap: WindowDisplayOverlap? = nil,
        isRecheckingDisplayOverlap: Bool = false
    ) {
        self.id = id
        self.appID = appID
        self.pid = pid
        self.bundleIdentifier = bundleIdentifier
        self.applicationOrigin = applicationOrigin
        self.processGeneration = processGeneration
        self.owningApplication = owningApplication
        self.actionTarget = actionTarget
        self.title = title
        self.bounds = bounds
        self.status = status
        self.cgWindowID = cgWindowID
        self.isOnDesktop = isOnDesktop
        self.groupID = groupID.isEmpty ? id.rawValue : groupID
        self.displayUUID = displayUUID
        self.borderlessFullscreenFrame = borderlessFullscreenFrame
        self.displayOverlap = displayOverlap
        self.isRecheckingDisplayOverlap = isRecheckingDisplayOverlap
    }
}

enum WindowStatus: String, Hashable, Codable, Sendable {
    case active
    case inactive
    case minimized
    case hidden
    case closedPending
    case disappeared

    var isParked: Bool { self == .minimized || self == .hidden }
}
