import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Synchronization
import XCTest
@testable import FnCommand

final class FnCommandModuleTests: XCTestCase {
    @MainActor
    func testPermissionDenialAndExplicitRetry() {
        let system = TapSystem(authorized: false)
        let module = system.makeModule()
        XCTAssertEqual(module.start(requestPermission: false), .permissionRequired)
        XCTAssertEqual(system.requests, 0)
        XCTAssertTrue(system.sessions.isEmpty)

        XCTAssertEqual(module.start(requestPermission: true), .permissionRequired)
        XCTAssertEqual(system.requests, 1)
        XCTAssertTrue(system.sessions.isEmpty)

        system.grantOnRequest = true
        XCTAssertEqual(module.start(requestPermission: true), .running)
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
    func testTimedOutActivationKeepsTheWorkerResponsiveUntilBothTapsRetire() {
        let system = BlockingTapActivation()
        let tap = FnCommandTap(makeResource: system.makeResource, waitForStartup: { _ in
            XCTAssertEqual(system.keyboardActivationStarted.wait(timeout: .now() + .seconds(2)), .success)
            return false
        })
        defer { system.allowKeyboardActivationToFinish.signal() }

        XCTAssertFalse(tap.start(onFailure: { XCTFail("Cancelled startup reported a runtime interruption") }))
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
    func testActiveTapsRetireBeforeWorkerRunLoopExits() {
        let system = BlockingTapActivation()
        system.allowKeyboardActivationToFinish.signal()
        let tap = FnCommandTap(makeResource: system.makeResource)

        XCTAssertTrue(tap.start(onFailure: { XCTFail("Explicit stop reported an interruption") }))
        tap.stop()
        XCTAssertEqual(system.allRetired.wait(timeout: .now() + .seconds(2)), .success)
        XCTAssertTrue(system.retiredWhileRunLoopWasActive)
    }

    @MainActor
    func testActivationRechecksDisableNotificationsBeforeReportingReady() {
        for remainsEnabled in [true, false] {
            let system = BlockingTapActivation(remainsEnabledAfterNotification: remainsEnabled)
            system.allowKeyboardActivationToFinish.signal()
            let tap = FnCommandTap(makeResource: system.makeResource)

            XCTAssertEqual(tap.start(onFailure: { XCTFail("Startup reported a runtime interruption") }), remainsEnabled)
            XCTAssertEqual(system.keyboardVerificationCount, 2)
            tap.stop()
            XCTAssertEqual(system.allRetired.wait(timeout: .now() + .seconds(2)), .success)
        }
    }

    @MainActor
    func testSuspensionDuringStartupRetiresTheIncompleteSession() {
        let prompting = TapSystem(authorized: false)
        let promptingModule = prompting.makeModule()
        prompting.grantOnRequest = true
        prompting.onRequest = { [weak prompting] in prompting?.notify(NSWorkspace.sessionDidResignActiveNotification) }
        XCTAssertEqual(promptingModule.start(requestPermission: true), .unavailable)
        XCTAssertTrue(prompting.sessions.isEmpty)

        let registering = TapSystem(authorized: true)
        let registeringModule = registering.makeModule()
        registering.onStart = { [weak registering] in registering?.notify(NSWorkspace.willSleepNotification) }
        XCTAssertEqual(registeringModule.start(requestPermission: false), .unavailable)
        XCTAssertEqual(registering.sessions.count, 1)
        XCTAssertTrue(registering.sessions.first?.running == false)
        registering.notify(NSWorkspace.didWakeNotification)
        XCTAssertEqual(registering.sessions.count, 1)
    }

    @MainActor
    func testSessionRetirementAndRecovery() {
        let system = TapSystem(authorized: true)
        let module = system.makeModule()
        var interruptions: [FnCommandModule.StartResult] = []
        module.onInterruption = { interruptions.append($0) }
        XCTAssertEqual(module.start(requestPermission: false), .running)
        guard let first = system.sessions.first else { return }

        system.notify(NSWorkspace.sessionDidResignActiveNotification)
        XCTAssertFalse(first.running)
        system.notify(NSWorkspace.willSleepNotification)
        system.notify(NSWorkspace.sessionDidBecomeActiveNotification)
        XCTAssertEqual(system.sessions.count, 1)
        system.notify(NSWorkspace.didWakeNotification)
        system.notify(NSWorkspace.didWakeNotification)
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
        XCTAssertEqual(module.start(requestPermission: false), .running)
        guard let third = system.sessions.last else { return }
        third.deliverFailure()
        XCTAssertFalse(third.running)
        XCTAssertEqual(interruptions, [.permissionRequired, .unavailable])

        system.canCreate = false
        XCTAssertEqual(module.start(requestPermission: false), .unavailable)
        XCTAssertTrue(system.sessions.last?.running == false)
        system.canCreate = true
        XCTAssertEqual(module.start(requestPermission: false), .running)
        guard let last = system.sessions.last else { return }
        system.notify(NSWorkspace.willSleepNotification)
        system.authorized = false
        system.notify(NSWorkspace.didWakeNotification)
        system.notify(NSWorkspace.didWakeNotification)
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
    private(set) var running = false
    private var failure: (@MainActor @Sendable () -> Void)?

    init(canStart: Bool, onStart: (() -> Void)?) {
        self.canStart = canStart
        self.onStart = onStart
    }

    func start(onFailure: @escaping @MainActor @Sendable () -> Void) -> Bool {
        failure = onFailure
        running = canStart
        onStart?()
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
            resource.wasEnabled = true
            resource.enabled = canEnable
            return canEnable
        }, isEnabled: { resource.enabled }, retire: {
            resource.enabled = false
            resource.retired = true
        })
    }

    final class Resource: @unchecked Sendable {
        var enabled = false
        var wasEnabled = false
        var retired = false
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
    private struct State: @unchecked Sendable {
        var loop: CFRunLoop?
        var keyboardCallbacks: FnCommandTapPair.Callbacks?
        var keyboardVerificationCount = 0
        var keyboardEnabled = false
        var pointerEnabled = false
        var retiredCount = 0
        var retiredWhileRunLoopWasActive = true
    }

    let keyboardActivationStarted = DispatchSemaphore(value: 0)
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

    func makeResource(_ registration: FnCommandTapPair.Registration, _ loop: CFRunLoop,
                      _ callbacks: FnCommandTapPair.Callbacks) -> FnCommandTapPair.Resource? {
        let keyboard = registration.kind == .keyboard
        state.withLock {
            $0.loop = loop
            if keyboard { $0.keyboardCallbacks = callbacks }
        }
        return .init(installedMask: registration.mask, enable: {
            if keyboard {
                self.keyboardActivationStarted.signal()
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
                if keyboard { state.keyboardEnabled = false } else { state.pointerEnabled = false }
                state.retiredCount += 1
                return state.retiredCount == 2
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
        let result = callbacks.event(OpaquePointer(bitPattern: 1)!, type, event, callbacks.context)
        return result?.takeUnretainedValue().flags
    }

    func performOnWorker(_ action: @escaping @Sendable () -> Void) {
        state.withLock {
            guard let loop = $0.loop else { return }
            CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue, action)
            CFRunLoopWakeUp(loop)
        }
    }
}
