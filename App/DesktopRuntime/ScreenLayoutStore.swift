import Combine
import CoreGraphics

@MainActor
final class DisplayTopologyStore: ObservableObject {
    @Published private(set) var table: WindowDisplayAttribution.Table
    @Published private(set) var physicalDisplayCount: Int
    private var uuidByDisplayID: [CGDirectDisplayID: String]

    init(initialSnapshot snapshot: ScreenTopologySnapshot) {
        uuidByDisplayID = snapshot.uuidByDisplayID
        table = snapshot.attributionTable
        physicalDisplayCount = snapshot.physicalDisplayCount
    }

    func uuid(forDisplayID id: CGDirectDisplayID, resolve: (CGDirectDisplayID) -> String?) -> String? {
        uuidByDisplayID[id] ?? resolve(id)
    }

    func apply(_ snapshot: ScreenTopologySnapshot) {
        uuidByDisplayID = snapshot.uuidByDisplayID
        if physicalDisplayCount != snapshot.physicalDisplayCount {
            physicalDisplayCount = snapshot.physicalDisplayCount
        }
        if snapshot.attributionTable != table {
            table = snapshot.attributionTable
        }
    }
}
