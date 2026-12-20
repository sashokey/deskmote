import AppKit
import Combine
import Foundation

@MainActor
final class TaskbarHeightContext {
    enum HeightIdentitySource {
        case appliedTopology
        case native
    }

    private let runtime: AppRuntime
    private let displayTopologyStore: DisplayTopologyStore
    private let spaceStore: TaskbarSpaceStore
    var windowAdjustmentAllowed: () -> Bool = { true }
    private let windowAdjustmentDisplays: (() -> [WindowAdjustmentDisplay])?
    private let panels: TaskbarPanelSet
    var isRunning = false

    init(runtime: AppRuntime, panels: TaskbarPanelSet, displayTopologyStore: DisplayTopologyStore,
         spaceStore: TaskbarSpaceStore, displays: (() -> [WindowAdjustmentDisplay])?) {
        self.runtime = runtime
        self.panels = panels
        self.displayTopologyStore = displayTopologyStore
        self.spaceStore = spaceStore
        windowAdjustmentDisplays = displays
    }

    func makeFallback(accessibility: any AccessibilityOperations,
                      makeHeightFallback: ((@escaping @Sendable () -> WindowHeightFallbackContext?) -> WindowHeightFallback)?)
        -> WindowHeightFallback {
        let context: @Sendable () -> WindowHeightFallbackContext? = { [weak self] in
            DispatchQueue.main.sync { self?.heightFallbackContext(identity: .appliedTopology) }
        }
        if let makeHeightFallback {
            return makeHeightFallback(context)
        }
        let system = NativeWindowSystem()
        let reader = AXWindowGeometry(accessibility: accessibility)
        let resolver = NativeHeightFallbackResolver(accessibility: accessibility, system: system,
            inventory: { [weak self] key in
                DispatchQueue.main.sync { self?.runtime.heightFallbackInventory(for: key) ?? .unknown }
            }, confirmedDesktop: { [weak self] key, element, display, desktop in
                DispatchQueue.main.sync {
                    self?.heightFallbackDesktop(key, element: element, display: display, desktop: desktop)
                        ?? HeightFallbackMembership(confirmed: false)
                }
            })
        return WindowHeightFallback(
            readFrame: { reader.heightAdjustmentFrame(of: $0.e) },
            write: { action, element in
                switch action {
                case .size(let size): reader.writeWindowSize(size, to: element.e)
                case .position(let point): reader.writeWindowPosition(point, to: element.e)
                }
            },
            context: context,
            finalContext: { [weak self] in
                DispatchQueue.main.sync { self?.heightFallbackContext(identity: .native) }
            },
            resolve: resolver.resolve, isCurrent: resolver.isCurrent,
            isCurrentPosition: resolver.isCurrentPosition, membership: resolver.membership,
            readNativeDesktop: resolver.readNativeDesktop)
    }

    private func heightFallbackContext(identity: HeightIdentitySource) -> WindowHeightFallbackContext? {
        guard isRunning, windowAdjustmentAllowed(),
              let revision = spaceStore.heightFallbackLayoutEpoch else { return nil }
        let displays = currentAdjustmentDisplays(identity: identity)
        var desktops: [String: Int] = [:]
        for display in displays {
            guard let uuid = display.displayUUID, display.panelFrame != nil,
                  let desktop = spaceStore.heightFallbackDesktop(on: uuid) else { continue }
            desktops[uuid] = desktop
        }
        guard !desktops.isEmpty else { return nil }
        return WindowHeightFallbackContext(epoch: revision, displays: displays, desktopIDs: desktops)
    }

    private func heightFallbackDesktop(_ key: HeightWriteKey, element: AXElementKey, display: String,
                                       desktop: Int) -> HeightFallbackMembership {
        guard spaceStore.heightFallbackDesktop(on: display) == desktop else {
            return HeightFallbackMembership(confirmed: false)
        }
        switch runtime.heightFallbackInventory(for: key) {
        case .unknown:
            return HeightFallbackMembership(confirmed: nil)
        case .excluded, .unavailable:
            return HeightFallbackMembership(confirmed: false)
        case let .ordinary(identity, currentElement):
            guard currentElement == element else { return HeightFallbackMembership(confirmed: false) }
            return spaceStore.heightMembership(for: identity, on: display)
        }
    }

    private func currentAdjustmentDisplays(identity: HeightIdentitySource) -> [WindowAdjustmentDisplay] {
        if let windowAdjustmentDisplays { return windowAdjustmentDisplays() }
        let panelFrames = panels.units.compactMap { $0.coordinator.visibleTaskbarFrame }
        return Self.adjustmentDisplays(
            screens: NSScreen.screens.lazy.map(DisplayIdentity.screenReading(for:)), panelFrames: panelFrames,
            topology: displayTopologyStore, identity: identity, resolveNativeUUID: DisplayIdentity.uuidString(forDisplayID:)
        )
    }

    static func adjustmentDisplays<S: Collection>(
        screens: S,
        panelFrames: [CGRect],
        topology: DisplayTopologyStore,
        identity: HeightIdentitySource,
        resolveNativeUUID: (CGDirectDisplayID) -> String?
    ) -> [WindowAdjustmentDisplay] where S.Element == DisplayIdentity.ScreenReading {
        var readings = screens.makeIterator()
        guard let primary = readings.next() else { return [] }
        let primaryHeight = primary.frame.maxY
        func adjustmentDisplay(for screen: DisplayIdentity.ScreenReading) -> WindowAdjustmentDisplay {
            let panel = panelFrames.first { screen.frame.contains(CGPoint(x: $0.midX, y: $0.midY)) }
            let uuid = screen.id.flatMap { id in
                switch identity {
                case .appliedTopology: topology.uuid(forDisplayID: id, resolve: resolveNativeUUID)
                case .native: resolveNativeUUID(id)
                }
            }
            return WindowAdjustmentDisplay(
                frame: DisplayIdentity.windowServerFrame(fromAppKit: screen.frame, primaryDisplayHeight: primaryHeight),
                visibleFrame: DisplayIdentity.windowServerFrame(fromAppKit: screen.visibleFrame, primaryDisplayHeight: primaryHeight),
                panelFrame: panel.map { DisplayIdentity.windowServerFrame(fromAppKit: $0, primaryDisplayHeight: primaryHeight) },
                displayUUID: uuid
            )
        }
        var displays = [adjustmentDisplay(for: primary)]
        while let screen = readings.next() {
            displays.append(adjustmentDisplay(for: screen))
        }
        return displays
    }
}
