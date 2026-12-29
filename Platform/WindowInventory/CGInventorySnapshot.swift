import CoreGraphics
import Foundation
import Synchronization

struct OnScreenWindow: Equatable, Sendable {
    let windowID: CGWindowID
    let pid: pid_t
    let layer: Int?
    let bounds: CGRect?
    var alpha: Double? = nil
}

struct OnScreenWindowSnapshot: Sendable {
    let windows: [OnScreenWindow]

    static func capture() -> Self? {
        parse(CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID))
    }

    static func parse(_ raw: CFArray?) -> Self? {
        guard let rows = WindowDescription.decode(raw) else { return nil }
        let windows = rows.compactMap { row -> OnScreenWindow? in
            guard let id = row.id, id != 0, let pid = row.ownerPID, pid > 0 else { return nil }
            return OnScreenWindow(windowID: id, pid: pid, layer: row.layer, bounds: row.bounds, alpha: row.alpha)
        }
        return Self(windows: windows)
    }

    func inventory(capturedAt: ContinuousClock.Instant,
                   parents: (Set<CGWindowID>) -> [CGWindowID: CGWindowID]) -> AppTrackerCGWindowSnapshot {
        var ids: Set<CGWindowID> = []
        var idsByPID: [pid_t: Set<CGWindowID>] = [:]
        var bounds: [CGWindowID: CGRect] = [:]
        var alpha: [CGWindowID: Double] = [:]
        for window in windows where window.layer == 0 {
            ids.insert(window.windowID)
            idsByPID[window.pid, default: []].insert(window.windowID)
            bounds[window.windowID] = window.bounds
            alpha[window.windowID] = window.alpha
        }
        return AppTrackerCGWindowSnapshot(allWindowIDs: ids, onScreenWindowIDs: ids, windowIDsByPID: idsByPID,
            alphaByWindowID: alpha, boundsByWindowID: bounds, parentWindowIDs: parents(ids), capturedAt: capturedAt)
    }
}

@MainActor
final class OnScreenWindowPoller {
    typealias Schedule = @Sendable (DispatchQueue, @escaping @Sendable () -> Void) -> @Sendable () -> Void

    struct Sample: Sendable {
        let capturedAt: ContinuousClock.Instant
        let windows: OnScreenWindowSnapshot?
        let inventory: AppTrackerCGWindowSnapshot
    }

    private final class Run: Sendable {
        let isActive = Mutex(true)
    }

    private let queue = DispatchQueue(label: "io.github.sashokey.deskmote.window-snapshot", qos: .utility)
    private let capture: @Sendable () -> OnScreenWindowSnapshot?
    private let parents: @Sendable (Set<CGWindowID>) -> [CGWindowID: CGWindowID]
    private let readWindow: @Sendable (CGWindowID) -> [WindowDescription]?
    private let schedule: Schedule
    private var run: Run?
    private var cancel: (@Sendable () -> Void)?

    init(capture: @escaping @Sendable () -> OnScreenWindowSnapshot? = OnScreenWindowSnapshot.capture,
         parents: @escaping @Sendable (Set<CGWindowID>) -> [CGWindowID: CGWindowID] = NativeWindowParentReader.parents,
         readWindow: @escaping @Sendable (CGWindowID) -> [WindowDescription]? = { NativeWindowSystem().windowDescriptions(for: [$0]) },
         schedule: @escaping Schedule = OnScreenWindowPoller.scheduleTicks) {
        self.capture = capture
        self.parents = parents
        self.readWindow = readWindow
        self.schedule = schedule
    }

    func start(receive: @escaping @Sendable (Sample) -> Void) {
        startPolling { [capture, parents] capturedAt in
            let windows = capture()
            let inventory = windows?.inventory(capturedAt: capturedAt, parents: parents) ?? .failed
            return Sample(capturedAt: capturedAt, windows: windows, inventory: inventory)
        } receive: { sample, _ in receive(sample) }
    }

    func watchWindow(_ id: CGWindowID, pid: pid_t, frame: CGRect,
                     onChange: @escaping @Sendable (CGRect?, ContinuousClock.Instant) -> Void) {
        startPolling { [readWindow] _ -> CGRect? in
            guard let rows = readWindow(id), rows.count <= 1 else { return frame }
            guard let row = rows.first else { return nil }
            guard row.id == id, let owner = row.ownerPID,
                  let layer = row.layer else { return frame }
            guard owner == pid, layer == 0, row.isOnScreen != false,
                  row.alpha != 0 else { return nil }
            guard let current = row.bounds, WindowFrameMatchPolicy.isValid(current)
            else { return frame }
            return current
        } receive: { current, capturedAt in
            if current != frame { onChange(current, capturedAt) }
        }
    }

    private func startPolling<Value: Sendable>(capture: @escaping @Sendable (ContinuousClock.Instant) -> Value,
                                               receive: @escaping @Sendable (Value, ContinuousClock.Instant) -> Void) {
        guard cancel == nil else { return }
        let run = Run()
        self.run = run
        cancel = schedule(queue) {
            guard run.isActive.withLock({ $0 }) else { return }
            let capturedAt = ContinuousClock.now
            let value = capture(capturedAt)
            guard run.isActive.withLock({ $0 }) else { return }
            receive(value, capturedAt)
        }
    }

    func stop() {
        run?.isActive.withLock { $0 = false }
        run = nil
        cancel?()
        cancel = nil
    }

    isolated deinit { stop() }

    nonisolated private static func scheduleTicks(queue: DispatchQueue, tick: @escaping @Sendable () -> Void) -> @Sendable () -> Void {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let interval = DispatchTimeInterval.milliseconds(200)
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler(handler: tick)
        timer.resume()
        return { timer.cancel() }
    }
}

struct AppTrackerCGWindowSnapshot: Equatable {
    let allWindowIDs: Set<CGWindowID>
    let onScreenWindowIDs: Set<CGWindowID>
    let windowIDsByPID: [pid_t: Set<CGWindowID>]
    let ownerPIDByWindowID: [CGWindowID: pid_t]
    private(set) var alphaByWindowID: [CGWindowID: Double]
    let boundsByWindowID: [CGWindowID: CGRect]
    let belowNormalLayerWindowIDs: Set<CGWindowID>
    let captureFailed: Bool
    fileprivate(set) var parentWindowIDs: [CGWindowID: CGWindowID]
    fileprivate(set) var capturedAt: ContinuousClock.Instant?

    init(
        allWindowIDs: Set<CGWindowID>,
        onScreenWindowIDs: Set<CGWindowID>,
        windowIDsByPID: [pid_t: Set<CGWindowID>],
        alphaByWindowID: [CGWindowID: Double],
        boundsByWindowID: [CGWindowID: CGRect] = [:],
        belowNormalLayerWindowIDs: Set<CGWindowID> = [],
        captureFailed: Bool = false,
        parentWindowIDs: [CGWindowID: CGWindowID] = [:],
        capturedAt: ContinuousClock.Instant? = nil
    ) {
        self.allWindowIDs = allWindowIDs
        self.onScreenWindowIDs = onScreenWindowIDs
        self.windowIDsByPID = windowIDsByPID
        var owners: [CGWindowID: pid_t] = [:]
        var conflictingIDs = Set<CGWindowID>()
        for (pid, ids) in windowIDsByPID where pid > 0 {
            for id in ids {
                if owners.updateValue(pid, forKey: id) != nil { conflictingIDs.insert(id) }
            }
        }
        for id in conflictingIDs { owners.removeValue(forKey: id) }
        ownerPIDByWindowID = owners
        self.alphaByWindowID = alphaByWindowID
        self.boundsByWindowID = boundsByWindowID
        self.belowNormalLayerWindowIDs = belowNormalLayerWindowIDs
        self.captureFailed = captureFailed
        self.parentWindowIDs = parentWindowIDs
        self.capturedAt = capturedAt
    }

    static var failed: AppTrackerCGWindowSnapshot {
        AppTrackerCGWindowSnapshot(
            allWindowIDs: [],
            onScreenWindowIDs: [],
            windowIDsByPID: [:],
            alphaByWindowID: [:],
            boundsByWindowID: [:],
            captureFailed: true
        )
    }

    func updatingAlpha(for pid: pid_t, from poll: Self?) -> Self {
        guard let poll, !poll.captureFailed, !captureFailed,
              let capturedAt, let pollTime = poll.capturedAt, pollTime > capturedAt,
              let ids = poll.windowIDsByPID[pid] else { return self }
        var updated = self
        for id in ids {
            guard poll.onScreenWindowIDs.contains(id), poll.ownerPIDByWindowID[id] == pid,
                  ownerPIDByWindowID[id] == pid, let alpha = poll.alphaByWindowID[id],
                  alphaByWindowID[id] != alpha else { continue }
            updated.alphaByWindowID[id] = alpha
        }
        return updated
    }

    func isNormalRoot(windowID: CGWindowID, pid: pid_t) -> Bool {
        !captureFailed && windowIDsByPID[pid]?.contains(windowID) == true && parentWindowIDs[windowID] == 0
    }
}

enum CGWindowCapture {
    static func timedCapture(_ capture: () -> AppTrackerCGWindowSnapshot) -> AppTrackerCGWindowSnapshot {
        let capturedAt = ContinuousClock.now
        var snapshot = capture()
        if snapshot.capturedAt == nil { snapshot.capturedAt = capturedAt }
        return snapshot
    }

    static func capture() -> AppTrackerCGWindowSnapshot {
        let info = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID)
        guard let windowInfo = WindowDescription.decode(info) else { return .failed }
        let ids = Set(windowInfo.compactMap(layerZeroWindowID(in:)))
        guard !ids.isEmpty else { return parse(windowInfo) }
        let parents = NativeWindowParentReader.parents(for: ids)
        return parse(windowInfo, parentWindowIDs: parents)
    }

    static func captureRootCandidate(windowID: CGWindowID) -> AppTrackerCGWindowSnapshot {
        var snapshot = capture(windowID: windowID, system: NativeWindowSystem())
        guard snapshot.onScreenWindowIDs.contains(windowID) else { return snapshot }
        snapshot.parentWindowIDs = NativeWindowParentReader.parents(for: [windowID])
        return snapshot
    }

    static func capture(windowID: CGWindowID, system: any WindowSystemAccess) -> AppTrackerCGWindowSnapshot {
        capture(windowID: windowID, system: system, descriptions: system.windowDescriptions(for: [windowID]))
    }

    static func capture(windowID: CGWindowID, system: any WindowSystemAccess,
                        descriptions: [WindowDescription]?) -> AppTrackerCGWindowSnapshot {
        guard let descriptions, descriptions.count == 1,
              descriptions[0].id == windowID else { return .failed }
        let snapshot = parse(descriptions)
        guard descriptions[0].isOnScreen == nil, let owner = snapshot.ownerPIDByWindowID[windowID] else { return snapshot }
        let visible = system.windowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        guard let visible else { return snapshot }
        let matches = visible.filter { $0.id == windowID }
        guard matches.count == 1, var match = matches.first else { return snapshot }
        if match.isOnScreen == nil { match.isOnScreen = true }
        let current = parse([match])
        guard current.ownerPIDByWindowID[windowID] == owner, current.onScreenWindowIDs.contains(windowID) else {
            return snapshot
        }
        return current
    }

    static func captureOnScreenWindowIDs() -> Set<CGWindowID>? {
        let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        guard let windowInfo = WindowDescription.decode(info) else { return nil }
        return layerZeroWindowIDs(in: windowInfo)
    }

    static func parse(_ windowInfo: [WindowDescription], parentWindowIDs: [CGWindowID: CGWindowID] = [:]) -> AppTrackerCGWindowSnapshot {
        var allWindowIDs: Set<CGWindowID> = []
        var onScreenWindowIDs: Set<CGWindowID> = []
        var windowIDsByPID: [pid_t: Set<CGWindowID>] = [:]
        var alphaByWindowID: [CGWindowID: Double] = [:]
        var boundsByWindowID: [CGWindowID: CGRect] = [:]
        var belowNormalLayerWindowIDs: Set<CGWindowID> = []

        for info in windowInfo {
            if let layer = info.layer, layer < 0 {
                if let windowID = info.id {
                    belowNormalLayerWindowIDs.insert(windowID)
                }
                continue
            }
            guard let windowID = layerZeroWindowID(in: info) else { continue }
            allWindowIDs.insert(windowID)
            if info.isOnScreen == true {
                onScreenWindowIDs.insert(windowID)
            }
            if let ownerPID = info.ownerPID {
                windowIDsByPID[ownerPID, default: []].insert(windowID)
            }
            if let alpha = info.alpha {
                alphaByWindowID[windowID] = alpha
            }
            if let rect = info.bounds {
                boundsByWindowID[windowID] = rect
            }
        }

        return AppTrackerCGWindowSnapshot(
            allWindowIDs: allWindowIDs,
            onScreenWindowIDs: onScreenWindowIDs,
            windowIDsByPID: windowIDsByPID,
            alphaByWindowID: alphaByWindowID,
            boundsByWindowID: boundsByWindowID,
            belowNormalLayerWindowIDs: belowNormalLayerWindowIDs,
            parentWindowIDs: parentWindowIDs.filter { allWindowIDs.contains($0.key) }
        )
    }

    private static func layerZeroWindowIDs(in windowInfo: [WindowDescription]) -> Set<CGWindowID> {
        Set(windowInfo.compactMap(layerZeroWindowID(in:)))
    }

    private static func layerZeroWindowID(in info: WindowDescription) -> CGWindowID? {
        guard info.layer == 0 else { return nil }
        return info.id
    }
}

enum NativeWindowParentReader {
    private typealias Connection = @convention(c) () -> UInt32
    private typealias Query = @convention(c) (UInt32, CFArray, Int32) -> Unmanaged<CFTypeRef>?
    private typealias CopyWindows = @convention(c) (CFTypeRef) -> Unmanaged<CFTypeRef>?
    private typealias Advance = @convention(c) (CFTypeRef) -> Bool
    private typealias WindowID = @convention(c) (CFTypeRef) -> UInt32

    private static let functions: (Connection, Query, CopyWindows, Advance, WindowID, WindowID)? = {
        guard WindowPlatformABI.isValidated, let library = unsafe dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY) else { return nil }
        guard let connection = unsafe dlsym(library, "SLSMainConnectionID"),
              let query = unsafe dlsym(library, "SLSWindowQueryWindows"),
              let copy = unsafe dlsym(library, "SLSWindowQueryResultCopyWindows"),
              let advance = unsafe dlsym(library, "SLSWindowIteratorAdvance"),
              let windowID = unsafe dlsym(library, "SLSWindowIteratorGetWindowID"),
              let parentID = unsafe dlsym(library, "SLSWindowIteratorGetParentID") else {
            unsafe dlclose(library)
            return nil
        }
        return unsafe (unsafeBitCast(connection, to: Connection.self), unsafeBitCast(query, to: Query.self),
                unsafeBitCast(copy, to: CopyWindows.self), unsafeBitCast(advance, to: Advance.self),
                unsafeBitCast(windowID, to: WindowID.self), unsafeBitCast(parentID, to: WindowID.self))
    }()

    static func parents(for ids: Set<CGWindowID>) -> [CGWindowID: CGWindowID] {
        guard !ids.isEmpty, let (connection, query, copy, advance, windowID, parentID) = unsafe functions else { return [:] }
        let ordered = ids.sorted()
        var parents: [CGWindowID: CGWindowID] = [:]
        for start in stride(from: 0, to: ordered.count, by: 1024) {
            let batch = Array(ordered[start..<min(start + 1024, ordered.count)])
            guard let result = unsafe query(connection(), batch.map { NSNumber(value: $0) } as CFArray, Int32(batch.count))?.takeRetainedValue(),
                  let iterator = unsafe copy(result)?.takeRetainedValue() else { continue }
            var count = 0
            while count < batch.count, advance(iterator) {
                count += 1
                let id = windowID(iterator)
                if ids.contains(id) { parents[id] = parentID(iterator) }
            }
        }
        return parents
    }
}
