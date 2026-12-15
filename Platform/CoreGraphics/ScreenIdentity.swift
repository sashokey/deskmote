import AppKit

enum DisplayIdentity {
    struct ScreenReading {
        let id: CGDirectDisplayID?
        let frame: CGRect
        let visibleFrame: CGRect
    }

    static func topologySnapshot(screens: [ScreenReading], resolveUUID: (CGDirectDisplayID) -> String?) -> ScreenTopologySnapshot {
        let primaryHeight = screens.first?.frame.maxY ?? 0
        var primaryUUID: String?
        var displays: [WindowDisplayAttribution.Display] = []
        var uuidByDisplayID: [CGDirectDisplayID: String] = [:]
        var conflictingIDs: Set<CGDirectDisplayID> = []
        for (index, screen) in screens.enumerated() {
            guard let id = screen.id, let uuid = resolveUUID(id) else { continue }
            if index == 0 { primaryUUID = uuid }
            displays.append(attributionDisplay(uuid: uuid, frame: screen.frame, visibleFrame: screen.visibleFrame,
                                               primaryHeight: primaryHeight))
            if let previous = uuidByDisplayID.updateValue(uuid, forKey: id), previous != uuid {
                conflictingIDs.insert(id)
            }
        }
        for id in conflictingIDs { uuidByDisplayID.removeValue(forKey: id) }
        let table = WindowDisplayAttribution.Table(displays: displays, primaryUUID: primaryUUID)
        return ScreenTopologySnapshot(
            physicalDisplayCount: screens.count,
            identifiedDisplayUUIDs: table.orderedUUIDs,
            attributionTable: table,
            uuidByDisplayID: uuidByDisplayID
        )
    }

    @MainActor
    static func displayID(for screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    @MainActor
    static func uuidString(for screen: NSScreen) -> String? {
        displayID(for: screen).flatMap(uuidString(forDisplayID:))
    }

    static func uuidString(forDisplayID id: CGDirectDisplayID) -> String? {
        guard let uuid = unsafe CGDisplayCreateUUIDFromDisplayID(id) else { return nil }
        return unsafe CFUUIDCreateString(nil, uuid.takeRetainedValue()) as String?
    }

    @MainActor
    static func screenReading(for screen: NSScreen) -> ScreenReading {
        ScreenReading(id: displayID(for: screen), frame: screen.frame, visibleFrame: screen.visibleFrame)
    }

    @MainActor
    static func attributionTable() -> WindowDisplayAttribution.Table {
        attributionTable(screens: NSScreen.screens)
    }

    @MainActor
    static func attributionTable(screens: [NSScreen]) -> WindowDisplayAttribution.Table {
        let primaryHeight = screens.first?.frame.maxY ?? 0
        var primaryUUID: String?
        let displays: [WindowDisplayAttribution.Display] = screens.enumerated().compactMap { index, screen in
            guard let uuid = uuidString(for: screen) else { return nil }
            if index == 0 { primaryUUID = uuid }
            return attributionDisplay(uuid: uuid, frame: screen.frame, visibleFrame: screen.visibleFrame,
                                      primaryHeight: primaryHeight)
        }
        return WindowDisplayAttribution.Table(
            displays: displays,
            primaryUUID: primaryUUID
        )
    }

    static func windowServerFrame(fromAppKit frame: CGRect, primaryDisplayHeight: CGFloat) -> CGRect {
        CGRect(x: frame.minX, y: primaryDisplayHeight - frame.maxY, width: frame.width, height: frame.height)
    }

    @MainActor
    static func topologySnapshot() -> ScreenTopologySnapshot {
        topologySnapshot(screens: NSScreen.screens.map(screenReading(for:)), resolveUUID: uuidString(forDisplayID:))
    }

    private static func attributionDisplay(
        uuid: String, frame: CGRect, visibleFrame: CGRect, primaryHeight: CGFloat
    ) -> WindowDisplayAttribution.Display {
        WindowDisplayAttribution.Display(
            uuid: uuid,
            cgFrame: windowServerFrame(fromAppKit: frame, primaryDisplayHeight: primaryHeight),
            usableWindowServerFrame: windowServerFrame(fromAppKit: visibleFrame, primaryDisplayHeight: primaryHeight)
        )
    }
}
