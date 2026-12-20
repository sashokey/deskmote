import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Synchronization
import XCTest
@testable import FnCommand

final class FnCommandModuleTests: XCTestCase {
    func testInstalledTapCandidatesExcludeOtherProcessesLocationsOptionsAndOlderIDs() {
        var tap = CGEventTapInformation()
        tap.eventTapID = 1
        tap.tappingProcess = getpid()
        tap.tapPoint = .cgSessionEventTap
        tap.options = .listenOnly
        var rows = [tap]
        for id: UInt32 in 2...6 {
            var other = tap
            other.eventTapID = id
            switch id {
            case 2: other.tappingProcess = -1
            case 3: other.processBeingTapped = 2
            case 4: other.tapPoint = .cgAnnotatedSessionEventTap
            case 5: other.options = .defaultTap
            default: break
            }
            rows.append(other)
        }
        let matched = EventTapInventory.matching(rows, location: .cgSessionEventTap,
                                                 options: .listenOnly, excluding: [6])
        XCTAssertEqual(matched.map(\.eventTapID), [1])
    }

    func testTimeoutOnlyReactivatesTheDisabledHandlerAndVerifiesBoth() throws {
        let system = TapResources()
        let pair = FnCommandTapPair()
        XCTAssertTrue(pair.start(create: system.create))
        defer { pair.stop() }
        let pointer = try XCTUnwrap(system.resources.first)
        let keyboard = try XCTUnwrap(system.resources.last)
        XCTAssertNil(pair.timeoutRecovery(.keyboard))
        pointer.enabled = false
        let recovery = try XCTUnwrap(pair.timeoutRecovery(.pointer))
        XCTAssertFalse(recovery.enable { false })
        XCTAssertFalse(pointer.enabled)
        XCTAssertTrue(recovery.enable { true })
        XCTAssertTrue(recovery.verify())
        keyboard.enabled = false
        XCTAssertFalse(recovery.verify())
    }

    @MainActor
    func testTimeoutRecoveryHonorsUserDisablementWhileReactivating() async {
        let system = BlockingTapActivation()
        system.allowKeyboardActivationToFinish.signal()
        let tap = FnCommandTap(makeResource: system.makeResource)
        defer { tap.stop() }
        var failures = 0
        let started = await tap.start(onFailure: { failures += 1 })
        XCTAssertTrue(started)
        system.performOnWorker { system.disableKeyboard(.tapDisabledByTimeout) }
        XCTAssertEqual(system.recoveryStarted.wait(timeout: .now() + .seconds(2)), .success)
        system.performOnWorker {
            system.disableKeyboard(.tapDisabledByUserInput)
            system.allowKeyboardActivationToFinish.signal()
        }
        let deadline = ContinuousClock.now + .seconds(1)
        while (failures == 0 || system.retiredCount != 2) && .now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(failures, 1)
        XCTAssertEqual(system.retiredCount, 2)
        XCTAssertFalse(system.keyboardEnabled)
    }

    @MainActor
    func testUserDisablementAndFailedReactivationStopOnce() async {
        for reason in [CGEventType.tapDisabledByUserInput, .tapDisabledByTimeout] {
            let system = BlockingTapActivation()
            system.allowKeyboardActivationToFinish.signal()
            let tap = FnCommandTap(makeResource: system.makeResource)
            var failures = 0
            let started = await tap.start(onFailure: { failures += 1 })
            XCTAssertTrue(started)
            system.rejectRecovery()
            system.performOnWorker { system.disableKeyboard(reason) }
            XCTAssertEqual(system.allRetired.wait(timeout: .now() + .seconds(2)), .success)
            let deadline = ContinuousClock.now + .seconds(1)
            while failures == 0 && .now < deadline { await Task.yield() }
            XCTAssertEqual(failures, 1)
            XCTAssertEqual(system.attempts, reason == .tapDisabledByTimeout ? 2 : 1)
            XCTAssertEqual(system.retiredCount, 2)
            tap.stop()
        }
    }

    @MainActor
    func testStopDuringRecoveryRetiresBothTapsWithoutReportingFailure() async {
        let system = BlockingTapActivation()
        system.allowKeyboardActivationToFinish.signal()
        let tap = FnCommandTap(makeResource: system.makeResource)
        let started = await tap.start(onFailure: { XCTFail("Stop produced an interruption") })
        XCTAssertTrue(started)
        system.performOnWorker { system.disableKeyboard(.tapDisabledByTimeout) }
        XCTAssertEqual(system.recoveryStarted.wait(timeout: .now() + .seconds(2)), .success)
        tap.stop()
        system.allowKeyboardActivationToFinish.signal()
        XCTAssertEqual(system.allRetired.wait(timeout: .now() + .seconds(2)), .success)
        XCTAssertEqual(system.retiredCount, 2)
        XCTAssertFalse(system.keyboardEnabled)
    }

    @MainActor
    func testTimeoutRestoresSelectAllAndClearsInterruptedGesture() async {
        let system = BlockingTapActivation()
        system.allowKeyboardActivationToFinish.signal()
        let tap = FnCommandTap(makeResource: system.makeResource)
        defer { tap.stop() }
        let started = await tap.start(onFailure: { XCTFail("Recoverable timeout stopped the module") })
        XCTAssertTrue(started)
        system.allowKeyboardActivationToFinish.signal()
        let timeout = DispatchSemaphore(value: 0)
        system.performOnWorker {
            _ = system.deliverKeyboard(.flagsChanged, keyCode: kVK_Function, flags: .maskSecondaryFn)
            _ = system.deliverKeyboard(.flagsChanged, keyCode: kVK_Shift, flags: [.maskSecondaryFn, .maskShift])
            system.disableKeyboard(.tapDisabledByTimeout)
            timeout.signal()
        }
        XCTAssertEqual(timeout.wait(timeout: .now() + .seconds(2)), .success)
        let deadline = ContinuousClock.now + .seconds(2)
        while !system.keyboardEnabled && system.retiredCount == 0 && .now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        guard system.keyboardEnabled else {
            XCTFail("Fn+A no longer has a keyboard handler after a timeout")
            return
        }
        let delivered = DispatchSemaphore(value: 0)
        system.performOnWorker {
            let fn = system.deliverKeyboard(.flagsChanged, keyCode: kVK_Function, flags: .maskSecondaryFn)
            XCTAssertEqual(fn, .maskSecondaryFn)
            for _ in 0..<2 {
                XCTAssertEqual(system.deliverKeyboard(.keyDown, keyCode: kVK_ANSI_A, flags: .maskSecondaryFn), .maskCommand)
                XCTAssertEqual(system.deliverKeyboard(.keyUp, keyCode: kVK_ANSI_A, flags: .maskSecondaryFn), .maskCommand)
            }
            delivered.signal()
        }
        XCTAssertEqual(delivered.wait(timeout: .now() + .seconds(2)), .success)
        XCTAssertEqual(system.retiredCount, 0)
    }

    @MainActor
    func testPermissionDenialAndExplicitRetry() async {
        let system = TapSystem(authorized: false)
        let module = system.makeModule()
        let noPrompt = await module.start(requestPermission: false)
        XCTAssertEqual(noPrompt, .permissionRequired)
        XCTAssertEqual(system.requests, 0)
        XCTAssertTrue(system.sessions.isEmpty)

        let refusal = await module.start(requestPermission: true)
        XCTAssertEqual(refusal, .permissionRequired)
        XCTAssertEqual(system.requests, 1)
        XCTAssertTrue(system.sessions.isEmpty)

        system.grantOnRequest = true
        let granted = await module.start(requestPermission: true)
        XCTAssertEqual(granted, .running)
        XCTAssertEqual(system.requests, 2)
        XCTAssertEqual(system.sessions.count, 1)
        XCTAssertTrue(system.sessions.first?.running == true)
        module.stop()
        XCTAssertTrue(system.sessions.first?.running == false)
    }

    func testRegistrationMasksAndPartialFailure() {
        let keyboardMask = mask([.flagsChanged, .keyDown, .keyUp])
        let pointerMask = mask([
            .scrollWheel, .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
            .otherMouseDown, .otherMouseUp, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged
        ])
        let valid = TapResources()
        let pair = FnCommandTapPair()
        XCTAssertTrue(pair.start(create: valid.create))
        XCTAssertEqual(valid.registrations.map(\.kind), [.pointer, .keyboard])
        guard let pointer = valid.registrations.first, let keyboard = valid.registrations.last else { return }
        XCTAssertEqual(keyboard.mask, keyboardMask)
        XCTAssertEqual(pointer.mask, pointerMask)
        XCTAssertEqual(keyboard.options, .defaultTap)
        XCTAssertEqual(pointer.options, .listenOnly)
        XCTAssertEqual(keyboard.location, .cgSessionEventTap)
        XCTAssertEqual(pointer.location, .cgSessionEventTap)
        XCTAssertEqual(keyboard.placement, .headInsertEventTap)
        XCTAssertEqual(pointer.runLoopModes, [.default, FnCommandTapPair.pointerMode])
        XCTAssertEqual(keyboard.runLoopModes, [.default])

        XCTAssertFalse(pair.retireIfDisabled(.keyboard))
        XCTAssertTrue(valid.resources.allSatisfy(\.enabled))
        valid.resources.last?.enabled = false
        XCTAssertTrue(pair.retireIfDisabled(.keyboard))
        XCTAssertFalse(pair.retireIfDisabled(.keyboard))
        XCTAssertTrue(valid.resources.allSatisfy(\.retired))

        for kind in [FnCommandTapPair.Kind.keyboard, .pointer] {
            let partial = TapResources(partial: kind)
            XCTAssertFalse(pair.start(create: partial.create))
            XCTAssertEqual(partial.resources.count, 2)
            XCTAssertTrue(partial.resources.allSatisfy(\.retired))
            XCTAssertFalse(partial.resources.contains(where: \.wasEnabled))
        }
        let unregistered = TapResources(missing: .keyboard)
        XCTAssertFalse(pair.start(create: unregistered.create))
        XCTAssertEqual(unregistered.resources.count, 1)
        XCTAssertTrue(unregistered.resources.allSatisfy(\.retired))

        let unattached = TapResources(cannotEnable: .keyboard)
        XCTAssertFalse(pair.start(create: unattached.create))
        XCTAssertEqual(unattached.resources.count, 2)
        XCTAssertTrue(unattached.resources.allSatisfy(\.retired))
    }

    func testPointerPrioritySkipsStaleNotificationsAndStopsAtInputOrEmptyQueue() {
        let stale: [CGEventType] = [.tapDisabledByTimeout, .tapDisabledByUserInput]
        for input in [CGEventType?.none, .scrollWheel] {
            let pair = FnCommandTapPair()
            let resources = TapResources()
            XCTAssertTrue(pair.start(create: resources.create))
            defer { pair.stop() }

            var pending = (stale + (input.map { [$0, .leftMouseDown] } ?? [])).makeIterator()
            var delivered: [CGEventType?] = []
            pair.pollPointerBeforeKeyboard {
                let event = pending.next()
                delivered.append(event)
                if let event, stale.contains(event) { XCTAssertFalse(pair.retireIfDisabled(.pointer)) }
            }

            XCTAssertEqual(delivered, stale.map { Optional($0) } + [input])
            XCTAssertEqual(pending.next(), input == nil ? nil : .leftMouseDown)
            XCTAssertTrue(resources.resources.allSatisfy(\.enabled))
        }
    }

    func testPointerPriorityStopsAtGenuineDisablement() {
        let pair = FnCommandTapPair()
        let resources = TapResources()
        XCTAssertTrue(pair.start(create: resources.create))
        resources.resources.first?.enabled = false
        var pending: [CGEventType] = [.tapDisabledByTimeout, .scrollWheel]
        pair.pollPointerBeforeKeyboard {
            if pending.first == .tapDisabledByTimeout {
                pending.removeFirst()
                XCTAssertTrue(pair.retireIfDisabled(.pointer))
            } else {
                XCTFail("Pointer polling continued after disablement")
            }
        }

        XCTAssertEqual(pending, [.scrollWheel])
        XCTAssertTrue(resources.resources.allSatisfy(\.retired))
    }

    func testCancelledStartupDoesNotEnableTheKeyboardTap() {
        let pair = FnCommandTapPair()
        let resources = TapResources()
        XCTAssertFalse(pair.start(create: resources.create, mayEnable: {
            !resources.resources.contains(where: \.wasEnabled)
        }))
        XCTAssertEqual(resources.resources.count, 2)
        XCTAssertFalse(resources.resources.last?.wasEnabled ?? true)
        XCTAssertTrue(resources.resources.allSatisfy(\.retired))
    }

    @MainActor
    func testMainQueueCanDeliverInputWhileActivationIsPending() async {
        let system = BlockingTapActivation()
        let tap = FnCommandTap(makeResource: system.makeResource)
        defer { tap.stop() }
        DispatchQueue.main.async { system.allowKeyboardActivationToFinish.signal() }
        let started = await tap.start(onFailure: { XCTFail("Unexpected interruption during startup") })
        XCTAssertTrue(started)
    }

    @MainActor
    func testCancelledActivationDoesNotPublishSuccess() async {
        for stopDirectly in [false, true] {
            let system = BlockingTapActivation()
            let tap = FnCommandTap(makeResource: system.makeResource)
            let startup = Task {
                await tap.start(onFailure: { XCTFail("Cancelled startup reported an interruption") })
            }
            let deadline = ContinuousClock.now + .seconds(1)
            while !system.activationStarted && .now < deadline { await Task.yield() }
            XCTAssertTrue(system.activationStarted)
            if stopDirectly { tap.stop() } else { startup.cancel() }
            let started = await startup.value
            XCTAssertFalse(started)
            XCTAssertLessThan(ContinuousClock.now, deadline + .milliseconds(500))
            system.allowKeyboardActivationToFinish.signal()
            XCTAssertEqual(system.allRetired.wait(timeout: .now() + .seconds(2)), .success)
        }
    }

    @MainActor
    func testTimedOutActivationKeepsTheWorkerResponsiveUntilBothTapsRetire() async {
        let system = BlockingTapActivation()
        let tap = FnCommandTap(makeResource: system.makeResource, startupTimeout: .milliseconds(300))
        defer { system.allowKeyboardActivationToFinish.signal() }

        let started = await tap.start(onFailure: { XCTFail("Cancelled startup reported a runtime interruption") })
        XCTAssertFalse(started)
        XCTAssertTrue(system.activationStarted)
        let probe = DispatchSemaphore(value: 0)
        system.performOnWorker {
            let fn = system.deliverKeyboard(.flagsChanged, keyCode: kVK_Function, flags: .maskSecondaryFn)
            let shift = system.deliverKeyboard(.flagsChanged, keyCode: kVK_Shift, flags: [.maskSecondaryFn, .maskShift])
            XCTAssertEqual(fn, [.maskSecondaryFn])
            XCTAssertEqual(shift, [.maskSecondaryFn, .maskShift])
            probe.signal()
        }
        XCTAssertEqual(probe.wait(timeout: .now() + .seconds(1)), .success)
        XCTAssertEqual(system.retiredCount, 0)

        system.allowKeyboardActivationToFinish.signal()
        XCTAssertEqual(system.allRetired.wait(timeout: .now() + .seconds(2)), .success)
        XCTAssertEqual(system.retiredCount, 2)
    }

    @MainActor
    func testWorkerProcessesInputAndRetiresOnlyOnceOnRepeatedStop() async {
        let system = BlockingTapActivation()
        system.allowKeyboardActivationToFinish.signal()
        let tap = FnCommandTap(makeResource: system.makeResource)
        let started = await tap.start(onFailure: { XCTFail("Explicit stop reported an interruption") })
        XCTAssertTrue(started)
        let delivered = DispatchSemaphore(value: 0)
        system.performOnWorker {
            XCTAssertEqual(system.deliverKeyboard(.keyDown, keyCode: kVK_ANSI_A, flags: .maskSecondaryFn), .maskCommand)
            delivered.signal()
        }
        XCTAssertEqual(delivered.wait(timeout: .now() + 2), .success)
        tap.stop()
        tap.stop()
        XCTAssertEqual(system.allRetired.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(system.retiredCount, 2)
        XCTAssertTrue(system.retiredWhileRunLoopWasActive)
    }

    @MainActor
    func testStopReleasesWorkerAndCallbackOwner() async {
        weak var released: BlockingTapActivation?
        do {
            let system = BlockingTapActivation()
            released = system
            system.allowKeyboardActivationToFinish.signal()
            let tap = FnCommandTap(makeResource: system.makeResource)
            let started = await tap.start(onFailure: { XCTFail("Explicit stop reported an interruption") })
            XCTAssertTrue(started)
            tap.stop()
            XCTAssertEqual(system.allRetired.wait(timeout: .now() + 2), .success)
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while released != nil, .now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNil(released)
    }

    @MainActor
    func testActiveTapsRetireBeforeWorkerRunLoopExits() async {
        let system = BlockingTapActivation()
        system.allowKeyboardActivationToFinish.signal()
        let tap = FnCommandTap(makeResource: system.makeResource)

        let started = await tap.start(onFailure: { XCTFail("Explicit stop reported an interruption") })
        XCTAssertTrue(started)
        tap.stop()
        XCTAssertEqual(system.allRetired.wait(timeout: .now() + .seconds(2)), .success)
        XCTAssertTrue(system.retiredWhileRunLoopWasActive)
    }

    @MainActor
    func testActivationRechecksDisableNotificationsBeforeReportingReady() async {
        for remainsEnabled in [true, false] {
            let system = BlockingTapActivation(remainsEnabledAfterNotification: remainsEnabled)
            system.allowKeyboardActivationToFinish.signal()
            let tap = FnCommandTap(makeResource: system.makeResource)

            let started = await tap.start(onFailure: { XCTFail("Startup reported a runtime interruption") })
            XCTAssertEqual(started, remainsEnabled)
            XCTAssertEqual(system.keyboardVerificationCount, 2)
            tap.stop()
            XCTAssertEqual(system.allRetired.wait(timeout: .now() + .seconds(2)), .success)
        }
    }

    @MainActor
    func testSuspensionDuringStartupRetiresTheIncompleteSession() async {
        let prompting = TapSystem(authorized: false)
        let promptingModule = prompting.makeModule()
        prompting.grantOnRequest = true
        prompting.onRequest = { [weak prompting] in prompting?.notify(NSWorkspace.sessionDidResignActiveNotification) }
        let promptResult = await promptingModule.start(requestPermission: true)
        XCTAssertEqual(promptResult, .unavailable)
        XCTAssertTrue(prompting.sessions.isEmpty)

        let registering = TapSystem(authorized: true)
        let registeringModule = registering.makeModule()
        registering.onStart = { [weak registering] in registering?.notify(NSWorkspace.willSleepNotification) }
        let registrationResult = await registeringModule.start(requestPermission: false)
        XCTAssertEqual(registrationResult, .unavailable)
        XCTAssertEqual(registering.sessions.count, 1)
        XCTAssertTrue(registering.sessions.first?.running == false)
        registering.notify(NSWorkspace.didWakeNotification)
        XCTAssertEqual(registering.sessions.count, 1)
    }

    @MainActor
    func testAStoppedModuleCannotRetireTheNewSessionAfterLateCompletion() async {
        let system = TapSystem(authorized: true)
        let module = system.makeModule()
        var pending: CheckedContinuation<Bool, Never>?
        system.activation = { await withCheckedContinuation { pending = $0 } }
        let first = Task { await module.start(requestPermission: false) }
        let deadline = ContinuousClock.now + .seconds(1)
        while pending == nil && .now < deadline { await Task.yield() }
        guard let pending else { return XCTFail("No pending activation") }
        module.stop()
        system.activation = nil
        let result = await module.start(requestPermission: true)
        XCTAssertEqual(result, .running)
        pending.resume(returning: true)
        let initialResult = await first.value
        XCTAssertEqual(initialResult, .unavailable)
        XCTAssertTrue(system.sessions.last?.running == true)
        module.stop()
    }

    @MainActor
    func testSessionRetirementAndRecovery() async {
        let system = TapSystem(authorized: true)
        let module = system.makeModule()
        var interruptions: [FnCommandModule.StartResult] = []
        module.onInterruption = { interruptions.append($0) }
        let initial = await module.start(requestPermission: false)
        XCTAssertEqual(initial, .running)
        guard let first = system.sessions.first else { return }

        system.notify(NSWorkspace.sessionDidResignActiveNotification)
        XCTAssertFalse(first.running)
        system.notify(NSWorkspace.willSleepNotification)
        system.notify(NSWorkspace.sessionDidBecomeActiveNotification)
        XCTAssertEqual(system.sessions.count, 1)
        system.notify(NSWorkspace.didWakeNotification)
        system.notify(NSWorkspace.didWakeNotification)
        let activeDeadline = ContinuousClock.now + .seconds(1)
        while system.sessions.count < 2 && .now < activeDeadline { await Task.yield() }
        XCTAssertEqual(system.sessions.count, 2)
        XCTAssertEqual(system.requests, 0)
        guard let second = system.sessions.last else { return }
        XCTAssertTrue(second.running)
        first.deliverFailure()
        XCTAssertTrue(second.running)
        XCTAssertTrue(interruptions.isEmpty)

        system.authorized = false
        second.deliverFailure()
        second.deliverFailure()
        XCTAssertFalse(second.running)
        XCTAssertEqual(interruptions, [.permissionRequired])
        system.notify(NSWorkspace.sessionDidBecomeActiveNotification)
        XCTAssertEqual(system.sessions.count, 2)

        system.authorized = true
        let retry = await module.start(requestPermission: false)
        XCTAssertEqual(retry, .running)
        guard let third = system.sessions.last else { return }
        third.deliverFailure()
        XCTAssertFalse(third.running)
        XCTAssertEqual(interruptions, [.permissionRequired, .unavailable])

        system.canCreate = false
        let unavailable = await module.start(requestPermission: false)
        XCTAssertEqual(unavailable, .unavailable)
        XCTAssertTrue(system.sessions.last?.running == false)
        system.canCreate = true
        let restored = await module.start(requestPermission: false)
        XCTAssertEqual(restored, .running)
        guard let last = system.sessions.last else { return }
        system.notify(NSWorkspace.willSleepNotification)
        system.authorized = false
        system.notify(NSWorkspace.didWakeNotification)
        system.notify(NSWorkspace.didWakeNotification)
        let permissionDeadline = ContinuousClock.now + .seconds(1)
        while interruptions.count < 3 && .now < permissionDeadline { await Task.yield() }
        XCTAssertFalse(last.running)
        XCTAssertEqual(interruptions, [.permissionRequired, .unavailable, .permissionRequired])
        XCTAssertEqual(system.requests, 0)
        last.deliverFailure()
        XCTAssertEqual(interruptions.count, 3)
    }

    private func mask(_ events: [CGEventType]) -> CGEventMask {
        events.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
    }
}

@MainActor
private final class TapSystem {
    let notifications = NotificationCenter()
    var authorized: Bool
    var grantOnRequest = false
    var canCreate = true
    var onRequest: (() -> Void)?
    var onStart: (() -> Void)?
    var activation: (@MainActor () async -> Bool)?
    private(set) var requests = 0
    private(set) var sessions: [TestSession] = []

    init(authorized: Bool) { self.authorized = authorized }

    func makeModule() -> FnCommandModule {
        FnCommandModule(notifications: notifications, hasPermission: { self.authorized }, requestPermission: {
            self.requests += 1
            self.onRequest?()
            self.authorized = self.grantOnRequest
            return self.authorized
        }, makeTap: {
            let session = TestSession(canStart: self.canCreate, onStart: self.onStart)
            session.activation = self.activation
            self.sessions.append(session)
            return session
        })
    }

    func notify(_ name: Notification.Name) {
        notifications.post(name: name, object: nil)
    }
}

@MainActor
private final class TestSession: FnCommandTapSession {
    let canStart: Bool
    private let onStart: (() -> Void)?
    var activation: (@MainActor () async -> Bool)?
    private(set) var running = false
    private var failure: (@MainActor @Sendable () -> Void)?

    init(canStart: Bool, onStart: (() -> Void)?) {
        self.canStart = canStart
        self.onStart = onStart
    }

    func start(onFailure: @escaping @MainActor @Sendable () -> Void) async -> Bool {
        failure = onFailure
        running = canStart
        onStart?()
        if let activation { return await activation() }
        return running
    }

    func stop() { running = false }

    func deliverFailure() { failure?() }
}

private final class TapResources {
    typealias Kind = FnCommandTapPair.Kind
    private let partial: Kind?
    private let missing: Kind?
    private let cannotEnable: Kind?
    private(set) var registrations: [FnCommandTapPair.Registration] = []
    private(set) var resources: [Resource] = []

    init(partial: Kind? = nil, missing: Kind? = nil, cannotEnable: Kind? = nil) {
        self.partial = partial
        self.missing = missing
        self.cannotEnable = cannotEnable
    }

    func create(_ registration: FnCommandTapPair.Registration) -> FnCommandTapPair.Resource? {
        registrations.append(registration)
        guard registration.kind != missing else { return nil }
        let resource = Resource()
        resources.append(resource)
        let canEnable = registration.kind != cannotEnable
        return .init(installedMask: registration.kind == partial ? 0 : registration.mask, enable: {
            resource.enable(canEnable)
        }, isEnabled: { resource.enabled }, retire: resource.retire)
    }

    final class Resource: Sendable {
        private struct State {
            var enabled = false
            var wasEnabled = false
            var retired = false
        }

        private let state = Mutex(State())

        var enabled: Bool {
            get { state.withLock { $0.enabled } }
            set { state.withLock { $0.enabled = newValue } }
        }
        var wasEnabled: Bool { state.withLock { $0.wasEnabled } }
        var retired: Bool { state.withLock { $0.retired } }

        func enable(_ allowed: Bool) -> Bool {
            state.withLock {
                $0.wasEnabled = true
                $0.enabled = allowed
            }
            return allowed
        }

        func retire() {
            state.withLock {
                $0.enabled = false
                $0.retired = true
            }
        }
    }
}

private extension FnCommandTapPair {
    func start(create: (Registration) -> Resource?, mayEnable: () -> Bool = { true }) -> Bool {
        guard let activation = prepare(create: create), activation.enable(mayEnable), activation.verify() else {
            stop()
            return false
        }
        return true
    }
}

private final class BlockingTapActivation: Sendable {
    private struct State {
        var loop: CFRunLoop?
        var keyboardCallbacks: FnCommandTapPair.Callbacks?
        var keyboardVerificationCount = 0
        var attempts = 0
        var rejectRecovery = false
        var keyboardEnabled = false
        var pointerEnabled = false
        var retiredCount = 0
        var retiredWhileRunLoopWasActive = true
    }

    var activationStarted: Bool { attempts > 0 }
    var attempts: Int { state.withLock { $0.attempts } }
    let recoveryStarted = DispatchSemaphore(value: 0)
    func rejectRecovery() { state.withLock { $0.rejectRecovery = true } }
    var keyboardEnabled: Bool { state.withLock { $0.keyboardEnabled } }

    func disableKeyboard(_ reason: CGEventType) {
        state.withLock { $0.keyboardEnabled = false }
        _ = deliverKeyboard(reason)
    }
    let allowKeyboardActivationToFinish = DispatchSemaphore(value: 0)
    let allRetired = DispatchSemaphore(value: 0)
    private let state = Mutex(State())
    private let remainsEnabledAfterNotification: Bool?

    init(remainsEnabledAfterNotification: Bool? = nil) {
        self.remainsEnabledAfterNotification = remainsEnabledAfterNotification
    }

    var retiredCount: Int { state.withLock { $0.retiredCount } }
    var retiredWhileRunLoopWasActive: Bool { state.withLock { $0.retiredWhileRunLoopWasActive } }
    var keyboardVerificationCount: Int { state.withLock { $0.keyboardVerificationCount } }

    func makeResource(_ registration: FnCommandTapPair.Registration,
                      _ callbacks: FnCommandTapPair.Callbacks) -> FnCommandTapPair.Resource? {
        let keyboard = registration.kind == .keyboard
        state.withLock {
            $0.loop = CFRunLoopGetCurrent()
            if keyboard { $0.keyboardCallbacks = callbacks }
        }
        return .init(installedMask: registration.mask, enable: {
            if keyboard {
                self.state.withLock { $0.attempts += 1 }
                if self.attempts > 1 {
                    self.recoveryStarted.signal()
                    if self.state.withLock({ $0.rejectRecovery }) { return false }
                }
                guard self.allowKeyboardActivationToFinish.wait(timeout: .now() + .seconds(5)) == .success else {
                    return false
                }
            }
            self.state.withLock { state in
                if keyboard { state.keyboardEnabled = true } else { state.pointerEnabled = true }
            }
            return true
        }, isEnabled: {
            if keyboard { return self.verifyKeyboard() }
            return self.state.withLock { $0.pointerEnabled }
        }, retire: {
            let running = CFRunLoopCopyCurrentMode(CFRunLoopGetCurrent()) != nil
            let finished = self.state.withLock { state in
                state.retiredWhileRunLoopWasActive = state.retiredWhileRunLoopWasActive && running
                if keyboard {
                    state.keyboardEnabled = false
                    state.keyboardCallbacks = nil
                } else {
                    state.pointerEnabled = false
                }
                state.retiredCount += 1
                guard state.retiredCount == 2 else { return false }
                state.loop = nil
                return true
            }
            if finished { self.allRetired.signal() }
        })
    }

    private func verifyKeyboard() -> Bool {
        let snapshot = state.withLock {
            $0.keyboardVerificationCount += 1
            return ($0.keyboardEnabled, $0.keyboardVerificationCount == 1)
        }
        if snapshot.1, let remainsEnabledAfterNotification {
            let delivered = DispatchSemaphore(value: 0)
            performOnWorker {
                self.state.withLock { $0.keyboardEnabled = remainsEnabledAfterNotification }
                XCTAssertEqual(self.deliverKeyboard(.tapDisabledByTimeout), [])
                delivered.signal()
            }
            guard delivered.wait(timeout: .now() + .seconds(2)) == .success else { return false }
        }
        return snapshot.0
    }

    func deliverKeyboard(_ type: CGEventType, keyCode: Int = 0, flags: CGEventFlags = []) -> CGEventFlags? {
        guard let callbacks = state.withLock({ $0.keyboardCallbacks }), let event = CGEvent(source: nil) else { return nil }
        event.flags = flags
        event.setIntegerValueField(.keyboardEventKeycode, value: Int64(keyCode))
        guard let proxy = unsafe OpaquePointer(bitPattern: 1) else {
            XCTFail("Could not create event tap proxy")
            return nil
        }
        let result = unsafe callbacks.event(proxy, type, event, callbacks.context)
        return unsafe result?.takeUnretainedValue().flags
    }

    func performOnWorker(_ action: @escaping @Sendable () -> Void) {
        state.withLock {
            guard let loop = $0.loop else { return }
            CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue, action)
            CFRunLoopWakeUp(loop)
        }
    }
}
