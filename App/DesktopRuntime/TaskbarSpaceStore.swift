import AppKit
import Combine
import Synchronization

@MainActor
final class TaskbarSpaceStore: ObservableObject {
    typealias Layouts = [String: SpaceLayoutSnapshot]
    typealias LayoutRead = @Sendable () -> Result<Layouts, SpaceReadFailure>
    typealias MembershipRead = @Sendable ([WindowSpaceRequest], Layouts, OperationCancellation)
        -> Result<SpaceMembershipRead, SpaceReadFailure>

    private enum LayoutTrigger: String {
        case start
        #if DESKMOTE_TEST
        case explicitRefresh = "explicit-refresh"
        #endif
        case activeSpace = "active-space-notification"
        case applicationActivated = "application-activated"
        case windowEvent = "window-event"
        case interfaceTopology = "display-topology"
        case windowInventory = "window-inventory"

        var corroboratesLayout: Bool {
            switch self {
            case .start, .activeSpace, .windowInventory: false
            case .applicationActivated, .windowEvent, .interfaceTopology: true
            #if DESKMOTE_TEST
            case .explicitRefresh: true
            #endif
            }
        }
    }

    private typealias MembershipSample = Result<(WindowSpaceSnapshot?, [SpaceReadFailure]), SpaceReadFailure>

    private final class TransferAdmission: Sendable {
        private enum State { case reserved, entered, withdrawn }
        private let state = Mutex(State.reserved)

        func enter() -> Bool { transition(to: .entered) }
        func withdraw() -> Bool { transition(to: .withdrawn) }
        var hasEntered: Bool { state.withLock { $0 == .entered } }

        private func transition(to next: State) -> Bool {
            state.withLock {
                guard $0 == .reserved else { return false }
                $0 = next
                return true
            }
        }
    }

    private enum TransferAttempt: Sendable {
        case initial
        case followUp(after: ContinuousClock.Instant, priorMembership: Set<Int>?, priorOverlap: WindowDisplayOverlap?)
    }

    private struct TransferEntry: Sendable {
        let request: WindowSpaceRequest
        let admission = TransferAdmission()
    }

    private enum TransferPhase {
        case ready(TransferAttempt)
        case reading(batch: UInt64, admission: TransferAdmission, attempt: TransferAttempt)
        case exhausted
    }

    private struct TransferRead {
        let request: WindowSpaceRequest
        var phase: TransferPhase

        var batch: UInt64? {
            guard case let .reading(batch, _, _) = phase else { return nil }
            return batch
        }
    }

    @Published private(set) var activeLayouts: Layouts = [:]
    @Published private(set) var snapshot = WindowSpaceSnapshot()
    @Published private(set) var confirmedSpaceRevision: UInt64 = 0
    private(set) var isAwaitingPanelLayout = false
    private let activeSpaceChange = PassthroughSubject<Void, Never>()
    private let panelLayoutConfirmation = PassthroughSubject<Layouts, Never>()
    private let desktopReturn = PassthroughSubject<Set<String>, Never>()
    var desktopReturns: AnyPublisher<Set<String>, Never> { desktopReturn.eraseToAnyPublisher() }
    var activeSpaceChanges: AnyPublisher<Void, Never> { activeSpaceChange.eraseToAnyPublisher() }
    var panelLayoutConfirmations: AnyPublisher<Layouts, Never> { panelLayoutConfirmation.eraseToAnyPublisher() }
    var onCompatibilityFailure: ((String, String) -> Void)?

    private let readLayouts: LayoutRead?
    private let readMemberships: MembershipRead?
    private let readSnapshot: (@Sendable ([WindowSpaceRequest]) -> WindowSpaceSnapshot?)?
    private let notifications: NotificationCenter
    private let layoutQueue = DispatchQueue(label: "io.github.sashokey.deskmote.space-layout", qos: .userInitiated)
    private let membershipQueue = DispatchQueue(label: "io.github.sashokey.deskmote.window-spaces", qos: .utility)
    private let work = AsyncWorkScope()
    private var subscriptions = Set<AnyCancellable>()
    private var spaceObserver: (any NSObjectProtocol)?
    private var requests: [WindowSpaceRequest] = []
    private var spaceRevision: UInt64 = 0
    private var minimumProjectionRevision: UInt64 = 0
    private var layoutRevision: UInt64 = 0
    private var verifiedHeightFallbackLayout: UInt64?
    private var membershipRevision: UInt64 = 0
    private var transferRevision: UInt64 = 0
    private var observedLayoutsRevision: UInt64 = 0
    private var transferReads: [UInt64: Task<Void, Never>] = [:]
    private var activeTransfers: [WindowSpaceIdentity: TransferRead] = [:]
    private var pendingTransferEvents: Set<WindowSpaceIdentity> = []
    private var nextWindowRevision: UInt64 = 0
    private var windowRevisions: [WindowSpaceIdentity: UInt64] = [:]
    private var corroboratedSpaceRevision: UInt64?
    private var invalidatedDisplays: Set<String> = []
    private var layoutInFlight = false
    private var isAwaitingTopologyLayout = false
    private var invalidatedOverlapProofs: [WindowSpaceIdentity: WindowDisplayOverlap] = [:]
    private var nextLayoutSource: LayoutTrigger?
    private var membershipInFlight = false
    private var pendingMemberships: Set<WindowSpaceIdentity> = []
    private var pendingRetries: Set<WindowSpaceIdentity> = []
    private var needsMembershipRead = false
    private var isRunning = false
    private var receivedInventory = false
    private var attachedDisplays: Set<String>?
    private var screenTopology: ScreenTopologySnapshot?
    private var reportedFailures = Set<String>()

    init(read: (@Sendable ([WindowSpaceRequest]) -> WindowSpaceSnapshot?)? = nil,
         notifications: NotificationCenter = NSWorkspace.shared.notificationCenter,
         readLayouts: LayoutRead? = nil, readMemberships: MembershipRead? = nil) {
        readSnapshot = read
        if let readLayouts { self.readLayouts = readLayouts }
        else if read == nil { self.readLayouts = { ManagedSpaceLayoutReader.read() } }
        else { self.readLayouts = nil }
        if let readMemberships { self.readMemberships = readMemberships }
        else if read == nil {
            self.readMemberships = { requests, layouts, cancellation in
                WindowSpaceObservation.readMemberships(requests, cancellation: cancellation)
            }
        } else { self.readMemberships = nil }
        self.notifications = notifications
    }

    func start(snapshots: AnyPublisher<DockSnapshot, Never>,
               windowInvalidations: AnyPublisher<CGWindowID, Never> = Empty().eraseToAnyPublisher()) {
        guard !isRunning else { return }
        isRunning = true
        work.restart()
        var initial = snapshot.clearingConfirmedTransfers()
        initial.revokeOverlapMemberships()
        publish(initial)
        let generation = work.generation
        spaceObserver = notifications.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.work.isCurrent(generation) else { return }
                self.activeSpaceChanged()
            }
        }
        notifications.publisher(for: NSWorkspace.didActivateApplicationNotification)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in
                guard let self, self.work.isCurrent(generation),
                      self.confirmedSpaceRevision != self.spaceRevision || self.activeLayouts.isEmpty else { return }
                self.requestLayout(source: .applicationActivated)
            }.store(in: &subscriptions)
        snapshots.receive(on: DispatchQueue.main).sink { [weak self] value in
            guard let self, self.work.isCurrent(generation) else { return }
            self.updateWindows(from: value)
        }.store(in: &subscriptions)
        windowInvalidations.receive(on: DispatchQueue.main).sink { [weak self] id in
            guard let self, self.work.isCurrent(generation) else { return }
            self.windowChanged(id)
        }.store(in: &subscriptions)
        requestLayout(source: .start)
    }

    func stop() {
        if isRunning {
            spaceRevision &+= 1
            minimumProjectionRevision = spaceRevision
        }
        isRunning = false
        isAwaitingPanelLayout = false
        verifiedHeightFallbackLayout = nil
        work.stop()
        if let spaceObserver { notifications.removeObserver(spaceObserver) }
        spaceObserver = nil
        subscriptions.removeAll()
        layoutInFlight = false
        isAwaitingTopologyLayout = false
        invalidatedOverlapProofs.removeAll()
        nextLayoutSource = nil
        cancelTransfers()
        windowRevisions.removeAll()
        revokeHeightMemberships()
        membershipInFlight = false
        pendingMemberships.removeAll()
        pendingRetries.removeAll()
        needsMembershipRead = false
        receivedInventory = false
        if !activeLayouts.isEmpty { activeLayouts = [:] }
    }

    #if DESKMOTE_TEST
    func refresh() {
        guard isRunning else { return }
        membershipRevision &+= 1
        requestLayout(source: .explicitRefresh)
        if readLayouts != nil { requestMembership(Set(requests.map(\.identity))) }
    }
    #endif

    func heightMembership(for identity: WindowSpaceIdentity, on displayUUID: String) -> HeightFallbackMembership {
        HeightFallbackMembership(confirmed: confirmedDesktopMembership(for: identity, on: displayUUID),
                                 revision: windowRevisions[identity])
    }

    func confirmedDesktopMembership(for identity: WindowSpaceIdentity, on displayUUID: String) -> Bool? {
        confirmedDesktopMembership(for: identity, on: displayUUID, sample: snapshot,
                                   confirmedRevision: confirmedSpaceRevision)
    }

    func confirmedDesktopMembership(for identity: WindowSpaceIdentity, on displayUUID: String,
                                    sample: WindowSpaceSnapshot, confirmedRevision: UInt64) -> Bool? {
        guard confirmedRevision == spaceRevision, confirmedRevision >= minimumProjectionRevision,
              let stamp = sample.heightMembershipStamps[identity], stamp.spaceRevision == spaceRevision,
              stamp.layoutRevision == layoutRevision, stamp.windowRevision == windowRevisions[identity],
              let layout = activeLayouts[displayUUID] ?? (activeLayouts.count == 1 ? activeLayouts["Main"] : nil),
              sample.permitsProjection(on: displayUUID) else { return nil }
        return sample.confirmedMembership(for: identity, on: displayUUID, active: layout)
    }

    private func revokeHeightMemberships() {
        var next = snapshot
        next.heightMembershipStamps.removeAll()
        publish(next)
    }

    private func recordHeightMemberships(
        _ relevant: WindowSpaceSnapshot, requested: [WindowSpaceRequest], windowRevision: UInt64,
        layoutRevision: UInt64, into next: inout WindowSpaceSnapshot
    ) {
        for request in requested where windowRevisions[request.identity] == windowRevision {
            next.heightMembershipStamps[request.identity] = nil
            guard !request.isParked, request.isOnDesktop, let display = request.displayUUID,
                  let layout = Self.effectiveLayout(for: request, in: relevant.layouts),
                  let row = relevant.memberships[request.identity], !row.isEmpty else { continue }
            next.heightMembershipStamps[request.identity] = HeightMembershipStamp(displayUUID: display,
                spaceRevision: spaceRevision, layoutRevision: layoutRevision, windowRevision: windowRevision,
                spaceID: layout.currentSpaceID, isMember: row.contains(layout.currentSpaceID))
        }
    }

    func canUseProjection(on displayUUID: String?, renderedSpaceRevision: UInt64,
                          includePendingTransfers: Bool = false) -> Bool {
        guard !isAwaitingTopologyLayout, renderedSpaceRevision >= minimumProjectionRevision,
              confirmedSpaceRevision >= minimumProjectionRevision,
              snapshot.permitsProjection(on: displayUUID) else { return false }
        if readLayouts != nil {
            guard !activeLayouts.isEmpty, !snapshot.layouts.isEmpty,
                  requests.isEmpty || snapshot.hasProjectionMembership ||
                    (includePendingTransfers && snapshot.hasRetainedTransferPlacement) else { return false }
            if let displayUUID {
                guard let active = activeLayouts[displayUUID] ?? activeLayouts["Main"],
                      active == (snapshot.layouts[displayUUID] ?? snapshot.layouts["Main"]) else { return false }
            } else if activeLayouts != snapshot.layouts { return false }
        }
        if renderedSpaceRevision == spaceRevision { return true }
        guard let displayUUID else { return invalidatedDisplays.isEmpty }
        return !invalidatedDisplays.contains(displayUUID) && !invalidatedDisplays.contains("Main")
    }

    private var pendingPresenterRefreshes: [@MainActor () -> Void] = []

    func schedulePresenterRefresh(_ refresh: @escaping @MainActor () -> Void) {
        pendingPresenterRefreshes.append(refresh)
        guard pendingPresenterRefreshes.count == 1 else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let refreshes = self.pendingPresenterRefreshes
            self.pendingPresenterRefreshes.removeAll()
            refreshes.forEach { $0() }
        }
    }

    var heightFallbackLayoutEpoch: UInt64? {
        guard isRunning, verifiedHeightFallbackLayout == layoutRevision else { return nil }
        return verifiedHeightFallbackLayout
    }

    func heightFallbackDesktop(on display: String) -> Int? {
        guard heightFallbackLayoutEpoch != nil, attachedDisplays?.contains(display) != false,
              let layout = activeLayouts[display] ?? (activeLayouts.count == 1 ? activeLayouts["Main"] : nil),
              layout.orderedSpaceIDs.contains(layout.currentSpaceID),
              !layout.fullscreenSpaceIDs.contains(layout.currentSpaceID) else { return nil }
        return layout.currentSpaceID
    }

    private func activeSpaceChanged() {
        isAwaitingPanelLayout = true
        invalidateOverlapInputs()
        invalidatedDisplays = Set(snapshot.layouts.keys)
        spaceRevision &+= 1
        layoutRevision &+= 1
        membershipRevision &+= 1
        invalidateTransfersForSpaceChange()
        activeSpaceChange.send()
        revokeHeightMemberships()
        publish(snapshot.updating(with: nil, requests: requests, afterSpaceChange: true))
        requestLayout(source: .activeSpace)
    }

    func updateTopology(_ snapshot: ScreenTopologySnapshot) {
        guard screenTopology != snapshot else { return }
        screenTopology = snapshot
        isAwaitingTopologyLayout = readLayouts != nil
        invalidateOverlapInputs()
        layoutRevision &+= 1
        membershipRevision &+= 1
        replaceReservedTransfers()
        revokeHeightMemberships()
        var updated = self.snapshot.clearingConfirmedTransfers()
        updated.revokeOverlapMemberships()
        publish(updated)
        let identifiers = Set(snapshot.identifiedDisplayUUIDs)
        attachedDisplays = snapshot.physicalDisplayCount > 0 &&
            identifiers.count == snapshot.physicalDisplayCount ? identifiers : nil
        requestLayout(source: .interfaceTopology)
    }

    private func invalidateOverlapInputs() {
        for request in requests {
            if let proof = request.displayOverlap { invalidatedOverlapProofs[request.identity] = proof }
        }
    }

    private func hasCurrentOverlap(_ request: WindowSpaceRequest) -> Bool {
        guard let proof = request.displayOverlap else { return false }
        return proof != invalidatedOverlapProofs[request.identity]
    }

    private func updateWindows(from source: DockSnapshot) {
        let next = StripItem.openWindows(from: source).compactMap { item -> WindowSpaceRequest? in
            guard let identity = item.spaceIdentity else { return nil }
            return WindowSpaceRequest(identity: identity,
                isParked: item.status.isParked,
                isOnDesktop: item.isOnDesktop, displayUUID: item.displayUUID,
                displayOverlap: item.displayOverlap, isRecheckingDisplayOverlap: item.isRecheckingDisplayOverlap)
        }
        guard !receivedInventory || next != requests else { return }
        let previous = Dictionary(requests.map { ($0.identity, $0) }, uniquingKeysWith: { first, _ in first })
        let current = Dictionary(next.map { ($0.identity, $0) }, uniquingKeysWith: { first, _ in first })
        let changedRequests = next.filter { previous[$0.identity] != $0 }
        if !invalidatedOverlapProofs.isEmpty {
            invalidatedOverlapProofs = invalidatedOverlapProofs.filter { current[$0.key]?.displayOverlap == $0.value }
        }
        windowRevisions = windowRevisions.filter { current[$0.key] != nil }
        let revisedRequests = changedRequests.filter { request in
            guard let transfer = activeTransfers[request.identity] else { return true }
            return !request.matchesTransferIntent(of: transfer.request)
        }
        revise(revisedRequests.map(\.identity))
        discardTransfers { previous in
            current[previous.identity]?.matchesTransferIntent(of: previous) != true
        }
        receivedInventory = true
        requests = next
        let priorSnapshot = snapshot
        let updated = priorSnapshot.updating(with: nil, requests: next,
                                             afterSpaceChange: confirmedSpaceRevision != spaceRevision)
        publish(updated)
        let transfers = updated.transfers(in: next, attachedDisplays: attachedDisplays)
        requestTransfers(transfers)
        let transferring = Set(transfers.map(\.identity))
        let changed = changedRequests.filter { request in
            guard !transferring.contains(request.identity) else { return false }
            return request.displayOverlap != nil || priorSnapshot.retainsOverlapPlacement(for: request.identity)
                || previous[request.identity].map {
                $0.displayOverlap == nil || $0.displayUUID != request.displayUUID || $0.isParked != request.isParked
                    || $0.isOnDesktop != request.isOnDesktop
            } != false
        }
        if readLayouts == nil {
            if !changed.isEmpty || !needsMembershipRead && snapshot.layouts.isEmpty && transfers.isEmpty {
                requestMembership(Set(next.lazy.map(\.identity).filter { !transferring.contains($0) }))
            } else {
                beginMembership()
            }
        } else {
            if activeLayouts.isEmpty && !layoutInFlight || confirmedSpaceRevision != spaceRevision {
                requestLayout(source: .windowInventory)
            }
            if !changed.isEmpty { requestMembership(Set(changed.map(\.identity))) }
            beginMembership()
        }
    }

    private func windowChanged(_ id: CGWindowID) {
        if confirmedSpaceRevision != spaceRevision || activeLayouts.isEmpty { requestLayout(source: .windowEvent) }
        let matching = requests.filter { $0.identity.windowID == id }
        var next = snapshot
        for request in matching {
            next.heightMembershipStamps[request.identity] = nil
            if request.displayOverlap != nil { next.recordOverlapMembership(for: request, spaces: nil) }
        }
        revise(matching.map(\.identity))
        let revision = nextWindowRevision
        publish(next)
        refreshExactMemberships(matching, revision: revision)
    }

    private func refreshExactMemberships(_ matching: [WindowSpaceRequest], revision: UInt64) {
        let transfers = snapshot.transfers(in: matching, attachedDisplays: attachedDisplays)
        var withdrawn: [UInt64] = []
        for request in transfers {
            let identity = request.identity
            if case let .reading(batch, admission, _) = activeTransfers[identity]?.phase {
                guard admission.withdraw() else {
                    pendingTransferEvents.insert(identity)
                    continue
                }
                withdrawn.append(batch)
            }
            activeTransfers[identity] = nil
        }
        cancelUnusedTransferBatches(withdrawn)
        requestTransfers(transfers)
        let transferring = Set(transfers.map(\.identity))
        let ordinary = Set(matching.lazy.map(\.identity).filter { !transferring.contains($0) })
        guard !ordinary.isEmpty else { return }
        let generation = work.generation
        DispatchQueue.main.async { [weak self] in
            guard let self, self.work.isCurrent(generation) else { return }
            let unchanged = ordinary.filter { self.windowRevisions[$0] == revision }
            if !unchanged.isEmpty { self.requestMembership(unchanged) }
        }
    }

    private func revise(_ identities: [WindowSpaceIdentity]) {
        guard !identities.isEmpty else { return }
        nextWindowRevision &+= 1
        for identity in identities { windowRevisions[identity] = nextWindowRevision }
    }

    private func beginWindowRead(_ requested: [WindowSpaceRequest]) -> UInt64 {
        revise(requested.map(\.identity))
        var next = snapshot
        for request in requested { next.heightMembershipStamps[request.identity] = nil }
        publish(next)
        return nextWindowRevision
    }

    private func currentIdentities(_ sampled: [WindowSpaceRequest], windowRevision: UInt64) -> Set<WindowSpaceIdentity> {
        let current = Dictionary(requests.map { ($0.identity, $0) }, uniquingKeysWith: { first, _ in first })
        return Set(sampled.lazy.filter {
            current[$0.identity] == $0 && self.windowRevisions[$0.identity] == windowRevision
        }.map(\.identity))
    }

    private nonisolated static func sampleMemberships(_ requested: [WindowSpaceRequest], layouts: Layouts,
        cancellation: OperationCancellation, readMemberships: MembershipRead?,
        readSnapshot: (@Sendable ([WindowSpaceRequest]) -> WindowSpaceSnapshot?)?) -> MembershipSample {
        if let readMemberships {
            if requested.isEmpty { return .success((WindowSpaceSnapshot(layouts: layouts), [])) }
            return readMemberships(requested, layouts, cancellation).map {
                (WindowSpaceSnapshot(layouts: layouts, memberships: $0.memberships), $0.failures)
            }
        }
        return .success((readSnapshot?(requested), []))
    }

    private func acceptSample(_ sample: MembershipSample?, source: String) -> WindowSpaceSnapshot? {
        guard let sample else { return nil }
        switch sample {
        case let .failure(failure):
            report(failure, source: source, reportToUser: true)
            return nil
        case let .success((observation, failures)):
            for failure in failures {
                let incompatible: Bool
                switch failure.reason {
                case .libraryUnavailable, .symbolUnavailable, .connectionUnavailable, .invalidType, .untestedSystemVersion:
                    incompatible = true
                default: incompatible = false
                }
                report(failure, source: source, reportToUser: incompatible)
            }
            return observation
        }
    }

    private func cancelTransfers() {
        for transfer in activeTransfers.values {
            if case let .reading(_, admission, _) = transfer.phase { _ = admission.withdraw() }
        }
        transferReads.values.forEach { $0.cancel() }
        transferReads.removeAll()
        activeTransfers.removeAll()
        pendingTransferEvents.removeAll()
    }

    private func invalidateTransfersForSpaceChange() {
        var withdrawn: [UInt64] = []
        for (identity, transfer) in activeTransfers {
            switch transfer.phase {
            case .ready(.followUp):
                activeTransfers[identity]?.phase = .exhausted
            case let .reading(batch, admission, attempt) where admission.withdraw():
                switch attempt {
                case .initial: activeTransfers[identity]?.phase = .ready(.initial)
                case .followUp: activeTransfers[identity]?.phase = .exhausted
                }
                withdrawn.append(batch)
            default:
                break
            }
        }
        pendingTransferEvents.removeAll()
        cancelUnusedTransferBatches(withdrawn)
    }

    private func discardTransfers(where invalid: (WindowSpaceRequest) -> Bool) {
        let obsolete = activeTransfers.filter { invalid($0.value.request) }
        guard !obsolete.isEmpty else { return }
        for (identity, transfer) in obsolete {
            if case let .reading(_, admission, _) = transfer.phase { _ = admission.withdraw() }
            activeTransfers.removeValue(forKey: identity)
            pendingTransferEvents.remove(identity)
        }
        cancelUnusedTransferBatches(obsolete.values.compactMap(\.batch))
    }

    private func cancelUnusedTransferBatches(_ candidates: [UInt64]) {
        let remaining = Set(activeTransfers.values.compactMap(\.batch))
        for batch in Set(candidates).subtracting(remaining) {
            transferReads.removeValue(forKey: batch)?.cancel()
        }
    }

    private func replaceReservedTransfers() {
        var replaced: [UInt64] = []
        for (identity, transfer) in activeTransfers {
            guard case let .reading(batch, admission, attempt) = transfer.phase,
                  admission.withdraw() else { continue }
            activeTransfers[identity]?.phase = .ready(attempt)
            replaced.append(batch)
        }
        cancelUnusedTransferBatches(replaced)
    }

    private func requestTransfers(_ candidates: [WindowSpaceRequest]) {
        guard !isAwaitingTopologyLayout, confirmedSpaceRevision == spaceRevision,
              readLayouts == nil || !activeLayouts.isEmpty else { return }
        var initial: [WindowSpaceRequest] = []
        for request in candidates {
            let identity = request.identity
            if activeTransfers[identity] == nil {
                activeTransfers[identity] = .init(request: request, phase: .ready(.initial))
            }
            guard case let .ready(attempt) = activeTransfers[identity]?.phase else { continue }
            switch attempt {
            case .initial:
                initial.append(request)
            case .followUp:
                if destinationLayout(for: request, in: activeLayouts) != nil {
                    beginTransferRead([request], attempt: attempt)
                }
            }
        }
        if !initial.isEmpty { beginTransferRead(initial, attempt: .initial) }
    }

    private func beginTransferRead(_ transfers: [WindowSpaceRequest], attempt: TransferAttempt) {
        transferRevision &+= 1
        let batch = transferRevision
        let entries = transfers.map { TransferEntry(request: $0) }
        for entry in entries {
            activeTransfers[entry.request.identity]?.phase = .reading(batch: batch, admission: entry.admission, attempt: attempt)
        }
        let windowRevision = beginWindowRead(transfers)
        let layouts = activeLayouts
        let requestedLayout = layoutRevision
        let requestedSpace = spaceRevision
        let observedLayoutsRevision = observedLayoutsRevision
        let readMemberships = readMemberships
        let readSnapshot = readSnapshot
        let cancellation = OperationCancellation()
        transferReads[batch] = work.launch(priority: .userInitiated) { [weak self] generation in
            if case let .followUp(start, _, _) = attempt {
                do { try await Task.sleep(until: start, clock: .continuous) }
                catch { return }
            }
            let sample = await AsyncWorkScope.performBlocking(cancellation: cancellation) { () -> MembershipSample? in
                let admitted = entries.filter { $0.admission.enter() }.map(\.request)
                guard !admitted.isEmpty else { return nil }
                return Self.sampleMemberships(admitted, layouts: layouts, cancellation: cancellation,
                                              readMemberships: readMemberships, readSnapshot: readSnapshot)
            } ?? nil
            await MainActor.run { [weak self] in
                guard let self, self.work.isCurrent(generation),
                      self.transferReads.removeValue(forKey: batch) != nil else { return }
                self.completeTransferRead(sample, entries: entries.filter { $0.admission.hasEntered }, batch: batch,
                    attempt: attempt, windowRevision: windowRevision, layoutRevision: requestedLayout,
                    spaceRevision: requestedSpace, observedLayoutsRevision: observedLayoutsRevision,
                    wasCancelled: cancellation.isCancelled)
            }
        }
    }

    private func completeTransferRead(_ sample: MembershipSample?, entries: [TransferEntry], batch: UInt64,
                                      attempt: TransferAttempt, windowRevision: UInt64, layoutRevision: UInt64,
                                      spaceRevision: UInt64, observedLayoutsRevision: UInt64, wasCancelled: Bool) {
        let completed = entries.map(\.request).filter { activeTransfers[$0.identity]?.batch == batch }
        guard !completed.isEmpty else { return }
        let observation = acceptSample(sample, source: "display-transfer")
        let current = Dictionary(requests.map { ($0.identity, $0) }, uniquingKeysWith: { first, _ in first })
        let liveLayouts = activeLayouts.isEmpty ? observation?.layouts ?? [:] : activeLayouts
        let layoutIsCurrent = layoutRevision == self.layoutRevision &&
            observedLayoutsRevision == self.observedLayoutsRevision && observation?.layouts == liveLayouts
        let validSpace = spaceRevision == self.spaceRevision && !wasCancelled
        var accepted: [WindowSpaceIdentity: Set<Int>] = [:]
        var corroborated: [WindowSpaceIdentity: Set<Int>] = [:]
        let nextAttempt = ContinuousClock.now + .milliseconds(100)
        for request in completed {
            let identity = request.identity
            activeTransfers[identity]?.phase = .exhausted
            if pendingTransferEvents.remove(identity) != nil {
                activeTransfers[identity] = nil
                continue
            }
            guard validSpace, windowRevisions[identity] == windowRevision, let live = current[identity],
                  request.matchesTransferIntent(of: live) else { continue }
            let overlap = hasCurrentOverlap(live) && request.displayOverlap == live.displayOverlap ? live.displayOverlap : nil
            let row = observation?.memberships[identity]
            if layoutIsCurrent, let row, let destination = destinationLayout(for: request, in: liveLayouts),
               !row.isDisjoint(with: destination.orderedSpaceIDs) {
                activeTransfers[identity] = nil
                accepted[identity] = row
            } else if permitsTransferRetry(sample, row: row) {
                switch attempt {
                case .initial:
                    activeTransfers[identity]?.phase = .ready(.followUp(after: nextAttempt, priorMembership: row,
                                                                       priorOverlap: overlap))
                case let .followUp(_, priorMembership, priorOverlap):
                    if layoutIsCurrent, let overlap, overlap == priorOverlap, let row, !row.isEmpty, row == priorMembership {
                        corroborated[identity] = row
                    }
                }
            }
        }
        let hasNewEvidence = !accepted.isEmpty || !corroborated.isEmpty
        if hasNewEvidence, readLayouts == nil { acceptLayouts(liveLayouts) }
        var updated = snapshot
        if hasNewEvidence {
            let observed = WindowSpaceSnapshot(layouts: liveLayouts, memberships: accepted)
            updated = snapshot.updating(with: observed, requests: requests,
                afterSpaceChange: readLayouts != nil && snapshot.layouts.isEmpty,
                attachedDisplays: attachedDisplays, targetedTransferRead: true)
            let landed = completed.compactMap { current[$0.identity] }
            recordHeightMemberships(observed, requested: landed.filter { accepted[$0.identity] != nil },
                                    windowRevision: windowRevision, layoutRevision: layoutRevision, into: &updated)
            for request in landed where hasCurrentOverlap(request) {
                updated.recordOverlapMembership(for: request, spaces: corroborated[request.identity],
                                                attachedDisplays: attachedDisplays)
                if corroborated[request.identity] != nil, let attachedDisplays,
                   updated.resolveAlternateTransfer(for: request, attachedDisplays: attachedDisplays) {
                    activeTransfers[request.identity] = nil
                }
            }
        }
        for request in completed {
            if case .exhausted = activeTransfers[request.identity]?.phase {
                updated.releaseUnconfirmedTransferPlacement(for: request.identity)
            }
        }
        publish(updated)
        requestTransfers(snapshot.transfers(in: requests, attachedDisplays: attachedDisplays))
    }

    private func permitsTransferRetry(_ sample: MembershipSample?, row: Set<Int>?) -> Bool {
        guard case let .success((observation, failures))? = sample, observation != nil,
              !failures.contains(where: \.isInterruption) else { return false }
        return row != nil || failures.allSatisfy { $0.reason == .nullResponse }
    }

    private func destinationLayout(for request: WindowSpaceRequest, in layouts: Layouts) -> SpaceLayoutSnapshot? {
        guard let display = request.displayUUID, display != "Main", attachedDisplays?.contains(display) != false,
              let layout = layouts[display], layout.orderedSpaceIDs.contains(layout.currentSpaceID) else { return nil }
        return layout
    }

    private static func effectiveLayout(for request: WindowSpaceRequest, in layouts: Layouts) -> SpaceLayoutSnapshot? {
        request.displayUUID.flatMap { layouts[$0] } ?? layouts["Main"]
    }

    private func requestLayout(source: LayoutTrigger) {
        guard isRunning else { return }
        guard let readLayouts else {
            requestMembership(Set(requests.map(\.identity)))
            return
        }
        if layoutInFlight {
            if nextLayoutSource?.corroboratesLayout != true || source.corroboratesLayout {
                nextLayoutSource = source
            }
            return
        }
        layoutInFlight = true
        let requestedRevision = layoutRevision
        let queue = layoutQueue
        work.launch(priority: .userInitiated) { [weak self] generation in
            let result = await AsyncWorkScope.performBlocking(on: queue) {
                readLayouts()
            }
            await MainActor.run { [weak self] in
                guard let self, self.work.isCurrent(generation), self.isRunning else { return }
                self.layoutInFlight = false
                if requestedRevision == self.layoutRevision, let result {
                    self.applyLayoutResult(result, source: source)
                }
                if let pending = self.nextLayoutSource {
                    self.nextLayoutSource = nil
                    self.requestLayout(source: pending)
                }
            }
        }
    }

    private func applyLayoutResult(_ result: Result<Layouts, SpaceReadFailure>, source: LayoutTrigger) {
        switch result {
        case let .failure(failure):
            verifiedHeightFallbackLayout = nil
            if !activeLayouts.isEmpty {
                spaceRevision &+= 1
                minimumProjectionRevision = spaceRevision
                membershipRevision &+= 1
                invalidatedDisplays = Set(snapshot.layouts.keys)
                invalidateTransfersForSpaceChange()
                activeSpaceChange.send()
                revokeHeightMemberships()
                activeLayouts = [:]
            }
            report(failure, source: source.rawValue, reportToUser: true)
        case let .success(layouts):
            let observedRevision = layoutRevision
            let confirmedTopology = isAwaitingTopologyLayout && !layouts.isEmpty
            if confirmedTopology { isAwaitingTopologyLayout = false }
            let prior = activeLayouts
            if source.corroboratesLayout {
                corroboratedSpaceRevision = spaceRevision
            }
            let changed = Set(prior.keys).union(layouts.keys).filter { prior[$0] != layouts[$0] }
            if !layouts.isEmpty && (!changed.isEmpty || source.corroboratesLayout) {
                verifiedHeightFallbackLayout = layoutRevision
            }
            if !changed.isEmpty {
                membershipRevision &+= 1
                if confirmedSpaceRevision != spaceRevision, confirmedSpaceRevision >= minimumProjectionRevision {
                    invalidatedDisplays = changed
                }
                acceptLayouts(layouts)
            } else if confirmedTopology {
                activeLayouts = layouts
            }
            if !changed.isEmpty || confirmedSpaceRevision != spaceRevision {
                let relevant = requests.filter { request in
                    if request.displayOverlap != nil { return true }
                    return request.displayUUID.map { changed.isEmpty || changed.contains($0) || changed.contains("Main") } ?? true
                }
                requestMembership(Set(relevant.map(\.identity)))
            }
            requestTransfers(snapshot.transfers(in: requests, attachedDisplays: attachedDisplays))
            if needsMembershipRead { beginMembership() }
            confirmPanelLayout(for: observedRevision)
        }
    }

    private func confirmPanelLayout(for revision: UInt64) {
        guard isAwaitingPanelLayout, layoutRevision == revision, !activeLayouts.isEmpty else { return }
        isAwaitingPanelLayout = false
        panelLayoutConfirmation.send(activeLayouts)
    }

    private func acceptLayouts(_ layouts: Layouts) {
        let prior = activeLayouts
        guard prior != layouts else { return }
        var next = snapshot
        next.revokeOverlapMemberships()
        for request in requests where Self.effectiveLayout(for: request, in: prior)
            != Self.effectiveLayout(for: request, in: layouts) {
            next.heightMembershipStamps[request.identity] = nil
        }
        publish(next)
        if !prior.isEmpty { observedLayoutsRevision &+= 1 }
        activeLayouts = layouts
        if !prior.isEmpty { replaceReservedTransfers() }
        let returned = Set(layouts.compactMap { display, current in
            guard let previous = prior[display], previous.fullscreenSpaceIDs.contains(previous.currentSpaceID),
                  !current.fullscreenSpaceIDs.contains(current.currentSpaceID) else { return nil as String? }
            return display
        })
        if !returned.isEmpty { desktopReturn.send(returned) }
    }

    private func requestMembership(_ identities: Set<WindowSpaceIdentity>) {
        guard isRunning else { return }
        pendingRetries.subtract(identities)
        pendingMemberships.formUnion(identities)
        needsMembershipRead = true
        beginMembership()
    }

    private func retryMissingMemberships(_ sample: MembershipSample?, requested: [WindowSpaceRequest],
                                         windowRevision: UInt64, retries: Set<WindowSpaceIdentity>) {
        let failed: [WindowSpaceRequest]
        switch sample {
        case let .success((observation, failures)) where !failures.isEmpty && failures.allSatisfy({ $0.reason == .nullResponse }):
            failed = requested.filter { observation?.memberships[$0.identity] == nil }
        case let .failure(error) where error.reason == .deadlineExceeded || error.reason == .nullResponse:
            failed = requested
        default:
            return
        }
        let missing = failed.filter { !retries.contains($0.identity) }
        guard !missing.isEmpty else { return }
        let revision = membershipRevision
        work.launch(after: 0.15) { [weak self] generation in
            await MainActor.run { [weak self] in
                guard let self, self.work.isCurrent(generation), self.membershipRevision == revision else { return }
                let current = self.currentIdentities(missing, windowRevision: windowRevision)
                    .subtracting(self.pendingMemberships)
                guard !current.isEmpty else { return }
                self.pendingMemberships.formUnion(current)
                self.pendingRetries.formUnion(current)
                self.needsMembershipRead = true
                self.beginMembership()
            }
        }
    }

    private func beginMembership() {
        guard !isAwaitingTopologyLayout, needsMembershipRead, !membershipInFlight, receivedInventory,
              readLayouts == nil || !activeLayouts.isEmpty else { return }
        membershipInFlight = true
        needsMembershipRead = false
        let unresolved = Set(snapshot.transfers(in: requests).map(\.identity))
        let requested = requests.filter { pendingMemberships.contains($0.identity) && !unresolved.contains($0.identity) }
        let windowRevision = beginWindowRead(requested)
        let expectedLayouts = activeLayouts
        let requestedRevision = membershipRevision
        let requestedLayout = layoutRevision
        let eventRevision = spaceRevision
        let readMemberships = readMemberships
        let readSnapshot = readSnapshot
        let queue = membershipQueue
        let retries = pendingRetries
        pendingRetries.removeAll()
        pendingMemberships.removeAll()
        let cancellation = OperationCancellation()
        work.launch { [weak self] generation in
            let sampled = await AsyncWorkScope.performBlocking(on: queue, cancellation: cancellation) {
                Self.sampleMemberships(requested, layouts: expectedLayouts, cancellation: cancellation,
                                       readMemberships: readMemberships, readSnapshot: readSnapshot)
            }
            await MainActor.run { [weak self] in
                guard let self, self.work.isCurrent(generation), self.isRunning else { return }
                self.membershipInFlight = false
                if self.membershipRevision == requestedRevision {
                    let observation = self.acceptSample(sampled, source: "window-membership")
                    self.applyMembership(observation, requested: requested, windowRevision: windowRevision,
                                         eventRevision: eventRevision, requestedLayout: requestedLayout)
                    self.retryMissingMemberships(sampled, requested: requested, windowRevision: windowRevision,
                                                 retries: retries)
                } else {
                    self.pendingMemberships.formUnion(requested.lazy.map(\.identity))
                    self.needsMembershipRead = true
                }
                self.beginMembership()
            }
        }
    }

    private func applyMembership(_ observation: WindowSpaceSnapshot?, requested: [WindowSpaceRequest], windowRevision: UInt64,
                                 eventRevision: UInt64, requestedLayout: UInt64) {
        guard let observation, !observation.layouts.isEmpty else { return }
        let changed = confirmedSpaceRevision != eventRevision
        let priorLayouts = snapshot.layouts
        if changed, invalidatedDisplays.isEmpty { invalidatedDisplays = Set(observation.layouts.keys) }
        let unchangedWithoutEvidence = changed && observation.layouts == priorLayouts &&
            confirmedSpaceRevision >= minimumProjectionRevision && corroboratedSpaceRevision != eventRevision
        let stillCurrent = currentIdentities(requested, windowRevision: windowRevision).subtracting(pendingMemberships)
        let relevant = WindowSpaceSnapshot(layouts: observation.layouts,
            memberships: observation.memberships.filter { stillCurrent.contains($0.key) })
        if readLayouts == nil {
            if !unchangedWithoutEvidence, requestedLayout == layoutRevision, eventRevision == spaceRevision {
                verifiedHeightFallbackLayout = requestedLayout
            }
            acceptLayouts(observation.layouts)
        }
        var updated = snapshot.updating(with: relevant, requests: requests,
            afterSpaceChange: changed || (readLayouts != nil && priorLayouts.isEmpty), attachedDisplays: attachedDisplays)
        if requestedLayout == layoutRevision && eventRevision == spaceRevision {
            let current = requested.filter { stillCurrent.contains($0.identity) }
            recordHeightMemberships(relevant, requested: current, windowRevision: windowRevision,
                                    layoutRevision: requestedLayout, into: &updated)
            for request in current where hasCurrentOverlap(request) {
                updated.recordOverlapMembership(for: request, spaces: relevant.memberships[request.identity],
                                                attachedDisplays: attachedDisplays)
            }
        }
        publish(updated)
        if changed && !unchangedWithoutEvidence {
            confirmedSpaceRevision = eventRevision
            requestTransfers(snapshot.transfers(in: requests, attachedDisplays: attachedDisplays))
        }
        if readLayouts == nil, eventRevision == spaceRevision { confirmPanelLayout(for: requestedLayout) }
    }

    private func report(_ failure: SpaceReadFailure, source: String, reportToUser: Bool) {
        guard !failure.isInterruption else {
            return
        }
        let detail = failure.description
        let code = failure.diagnosticCode
        if reportToUser, reportedFailures.insert(code).inserted {
            onCompatibilityFailure?(code, "\(detail) [\(source), revision=\(spaceRevision)]")
        }
    }

    private func publish(_ next: WindowSpaceSnapshot) {
        guard snapshot != next else { return }
        snapshot = next
    }

    #if DESKMOTE_TEST
    var pendingWorkForTesting: [Task<Void, Never>] { work.pendingForTesting }
    #endif

    isolated deinit { stop() }
}
