import CoreGraphics

struct ScreenTopologySnapshot: Equatable {
    let physicalDisplayCount: Int
    let identifiedDisplayUUIDs: [String]
    let attributionTable: WindowDisplayAttribution.Table
    let uuidByDisplayID: [CGDirectDisplayID: String]

    init(
        physicalDisplayCount: Int,
        identifiedDisplayUUIDs: [String],
        attributionTable: WindowDisplayAttribution.Table,
        uuidByDisplayID: [CGDirectDisplayID: String] = [:]
    ) {
        self.physicalDisplayCount = physicalDisplayCount
        self.identifiedDisplayUUIDs = identifiedDisplayUUIDs
        self.attributionTable = attributionTable
        self.uuidByDisplayID = uuidByDisplayID
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.physicalDisplayCount == rhs.physicalDisplayCount
            && lhs.identifiedDisplayUUIDs == rhs.identifiedDisplayUUIDs
            && lhs.attributionTable == rhs.attributionTable
    }

    var needsUUIDRetry: Bool {
        physicalDisplayCount >= 2 && identifiedDisplayUUIDs.count < physicalDisplayCount
    }
}
