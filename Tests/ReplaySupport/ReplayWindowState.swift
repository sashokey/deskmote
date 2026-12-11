@MainActor
final class DockState {
    private(set) var snapshot: DockSnapshot = .empty

    func commit(windowID: WindowID, windowRecord: WindowRecord?, orderedWindowIDs: [WindowID]) {
        snapshot.windows[windowRecord?.id ?? windowID] = windowRecord
        snapshot.orderedWindowIDs = orderedWindowIDs
    }
}
