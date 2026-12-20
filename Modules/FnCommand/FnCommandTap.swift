import CoreGraphics
import Foundation
import Synchronization

@MainActor
protocol FnCommandTapSession: AnyObject {
    func start(onFailure: @escaping @MainActor @Sendable () -> Void) async -> Bool
    func stop()
}

final class FnCommandTapPair: Sendable {
    enum Kind { case keyboard, pointer }

    struct Registration {
        let kind: Kind
        let location: CGEventTapLocation
        let placement: CGEventTapPlacement
        let options: CGEventTapOptions
        let mask: CGEventMask
        let runLoopModes: [RunLoop.Mode]
    }

    @safe struct Callbacks: Sendable {
        let event: CGEventTapCallBack
        fileprivate let owner: Worker
        var context: UnsafeMutableRawPointer { unsafe Unmanaged.passUnretained(owner).toOpaque() }
        let mayRegister: @Sendable () -> Bool
        let onInvalidation: @Sendable () -> Void
    }

    typealias ResourceFactory = @Sendable (Registration, Callbacks) -> Resource?

    struct Resource: Sendable {
        let installedMask: CGEventMask
        let enable: @Sendable () -> Bool
        let isEnabled: @Sendable () -> Bool
        let retire: @Sendable () -> Void
    }

    struct Activation: Sendable {
        let enable: @Sendable (() -> Bool) -> Bool
        let verify: @Sendable () -> Bool
    }

    static let pointerMode = RunLoop.Mode("DeskMote.FnCommand.Pointer")
    private static let keyboardMask = mask([.flagsChanged, .keyDown, .keyUp])
    private static let pointerMask = mask([
        .scrollWheel, .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
        .otherMouseDown, .otherMouseUp, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged
    ])
    private static let keyboard = Registration(
        kind: .keyboard, location: .cgSessionEventTap, placement: .headInsertEventTap,
        options: .defaultTap, mask: keyboardMask, runLoopModes: [.default]
    )
    private static let pointer = Registration(
        kind: .pointer, location: .cgSessionEventTap, placement: .tailAppendEventTap,
        options: .listenOnly, mask: pointerMask, runLoopModes: [.default, pointerMode]
    )

    private struct Installed {
        let keyboard: Resource
        let pointer: Resource
        var shouldPollPointerAgain = false
    }

    private let installed = Mutex<Installed?>(nil)

    func prepare(create: (Registration) -> Resource?) -> Activation? {
        guard let pointer = create(Self.pointer) else { return nil }
        guard let keyboard = create(Self.keyboard) else {
            pointer.retire()
            return nil
        }
        guard pointer.installedMask == Self.pointer.mask, keyboard.installedMask == Self.keyboard.mask else {
            keyboard.retire()
            pointer.retire()
            return nil
        }
        installed.withLock { $0 = Installed(keyboard: keyboard, pointer: pointer) }
        return Activation(enable: { [enablePointer = pointer.enable, enableKeyboard = keyboard.enable] mayEnable in
            mayEnable() && enablePointer() && mayEnable() && enableKeyboard() && mayEnable()
        }, verify: { [pointerEnabled = pointer.isEnabled, keyboardEnabled = keyboard.isEnabled] in
            pointerEnabled() && keyboardEnabled()
        })
    }

    func pollPointerBeforeKeyboard(_ poll: () -> Void) {
        repeat {
            installed.withLock { $0?.shouldPollPointerAgain = false }
            poll()
        } while installed.withLock({ $0?.shouldPollPointerAgain == true })
    }

    private func disabledResource(_ kind: Kind) -> Resource? {
        guard let resource = installed.withLock({ kind == .keyboard ? $0?.keyboard : $0?.pointer }) else { return nil }
        if !resource.isEnabled() { return resource }
        if kind == .pointer { installed.withLock { $0?.shouldPollPointerAgain = true } }
        return nil
    }

    func retireIfDisabled(_ kind: Kind) -> Bool {
        guard disabledResource(kind) != nil else { return false }
        stop()
        return true
    }

    func timeoutRecovery(_ kind: Kind) -> Activation? {
        guard let disabled = disabledResource(kind), let pair = installed.withLock({ $0 }) else { return nil }
        return Activation(enable: { mayEnable in
            mayEnable() && disabled.enable()
        }, verify: {
            pair.pointer.isEnabled() && pair.keyboard.isEnabled()
        })
    }

    func stop() {
        let resources = installed.withLock { pair in
            defer { pair = nil }
            return pair
        }
        resources?.keyboard.retire()
        resources?.pointer.retire()
    }

    static func observesPointer(_ type: CGEventType) -> Bool {
        type.rawValue < CGEventMask.bitWidth && pointerMask & (1 << type.rawValue) != 0
    }

    private static func mask(_ events: [CGEventType]) -> CGEventMask {
        events.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
    }
}

@MainActor
final class FnCommandTap: FnCommandTapSession {
    private let policy: FnCommandPolicy
    private let makeResource: FnCommandTapPair.ResourceFactory
    private let startupTimeout: DispatchTimeInterval
    private var worker: Worker?

    init(policy: FnCommandPolicy = .init(), makeResource: @escaping FnCommandTapPair.ResourceFactory = QuartzTapFactory.makeQuartzResource,
         startupTimeout: DispatchTimeInterval = .seconds(2)) {
        self.policy = policy
        self.makeResource = makeResource
        self.startupTimeout = startupTimeout
    }

    func start(onFailure: @escaping @MainActor @Sendable () -> Void) async -> Bool {
        guard !Task.isCancelled else { return false }
        stop()
        let worker = Worker(policy: policy, makeResource: makeResource, onFailure: onFailure)
        self.worker = worker
        let started = await worker.start(timeout: startupTimeout)
        guard self.worker === worker else { return false }
        guard started, worker.isRunning, !Task.isCancelled else {
            stop()
            return false
        }
        return true
    }

    func stop() {
        worker?.cancel()
        worker = nil
    }

    isolated deinit { stop() }
}

fileprivate final class Worker: Sendable {
    private enum Phase {
        case preparing, activating, running, recovering
        var activationPending: Bool { self == .activating || self == .recovering }
    }

    private struct Lifetime {
        var policy: FnCommandPolicy
        var disableObservedDuringActivation = false
        var loop: CFRunLoop?
        var startup: CheckedContinuation<Bool, Never>?
        var phase = Phase.preparing
        var cancelled = false
    }

    private let lifetime: Mutex<Lifetime>
    private let pair = FnCommandTapPair()
    private let makeResource: FnCommandTapPair.ResourceFactory
    private let onFailure: @MainActor @Sendable () -> Void
    private var isCancelled: Bool { lifetime.withLock { $0.cancelled } }
    var isRunning: Bool { lifetime.withLock { $0.phase == .running && !$0.cancelled } }

    init(policy: FnCommandPolicy, makeResource: @escaping FnCommandTapPair.ResourceFactory,
         onFailure: @escaping @MainActor @Sendable () -> Void) {
        lifetime = Mutex(Lifetime(policy: policy))
        self.makeResource = makeResource
        self.onFailure = onFailure
    }

    func start(timeout: DispatchTimeInterval) async -> Bool {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let accepted = lifetime.withLock { state in
                    guard !state.cancelled else { return false }
                    state.startup = continuation
                    return true
                }
                guard accepted else {
                    continuation.resume(returning: false)
                    return
                }
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeout) { [weak self] in
                    _ = self?.cancelRunLoop(onlyDuringStartup: true)
                }
                let thread = Thread { self.run() }
                thread.qualityOfService = .userInteractive
                thread.start()
            }
        } onCancel: { cancel() }
    }

    private func run() {
        guard let loop = CFRunLoopGetCurrent() else {
            cancel()
            return
        }
        let mayStart = lifetime.withLock { state in
            guard !state.cancelled else { return false }
            state.loop = CFRunLoopGetCurrent()
            return true
        }
        guard mayStart else { return }
        defer {
            pair.stop()
            let pending = lifetime.withLock { state in
                state.policy.reset()
                state.loop = nil
                defer { state.startup = nil }
                return state.startup
            }
            pending?.resume(returning: false)
        }
        guard let activation = pair.prepare(create: { registration in
            guard !isCancelled else { return nil }
            let callbacks = unsafe FnCommandTapPair.Callbacks(
                event: registration.kind == .keyboard ? Self.keyboardCallback : Self.pointerCallback,
                owner: self, mayRegister: { !self.isCancelled },
                onInvalidation: { [weak self] in self?.interrupt() }
            )
            return makeResource(registration, callbacks)
        }) else { return }
        var context = unsafe CFRunLoopSourceContext()
        unsafe context.perform = { _ in }
        guard let control = unsafe CFRunLoopSourceCreate(nil, 0, &context) else { return }
        CFRunLoopAddSource(loop, control, .defaultMode)
        defer { CFRunLoopSourceInvalidate(control) }
        CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) { self.beginActivation(activation) }
        CFRunLoopRun()
        interrupt()
    }

    private func beginActivation(_ activation: FnCommandTapPair.Activation) {
        let canActivate = lifetime.withLock { state in
            guard !state.cancelled else { return false }
            if state.phase == .running {
                state.policy.reset()
                state.phase = .recovering
            } else {
                state.phase = .activating
            }
            return true
        }
        guard canActivate else { return }
        performActivation({ activation.enable { !self.isCancelled } && activation.verify() }, verify: activation.verify)
    }

    private func performActivation(_ operation: @escaping @Sendable () -> Bool, verify: @escaping @Sendable () -> Bool) {
        DispatchQueue.global(qos: .userInteractive).async {
            let succeeded = !self.isCancelled && operation()
            self.lifetime.withLock { state in
                guard let loop = state.loop else { return }
                CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) {
                    self.finishActivation(succeeded, verify: verify)
                }
                CFRunLoopWakeUp(loop)
            }
        }
    }

    private func finishActivation(_ succeeded: Bool, verify: @escaping @Sendable () -> Bool) {
        let needsVerification = lifetime.withLock { state in
            guard succeeded, !state.cancelled, state.disableObservedDuringActivation else { return false }
            state.disableObservedDuringActivation = false
            return true
        }
        if needsVerification {
            performActivation(verify, verify: verify)
            return
        }
        let (ready, pending, failedRecovery) = lifetime.withLock { state in
            let ready = succeeded && !state.cancelled
            let failedRecovery = !succeeded && !state.cancelled && state.phase == .recovering
            state.phase = ready ? .running : .preparing
            defer { state.startup = nil }
            return (ready, state.startup, failedRecovery)
        }
        if !ready { retireAndStopRunLoop() }
        pending?.resume(returning: ready)
        if failedRecovery { Task { @MainActor in onFailure() } }
    }

    func cancel() {
        _ = cancelRunLoop()
    }

    private func interrupt() {
        if cancelRunLoop() { Task { @MainActor in onFailure() } }
    }

    private func cancelRunLoop(onlyDuringStartup: Bool = false) -> Bool {
        var pending: CheckedContinuation<Bool, Never>?
        let interrupted = lifetime.withLock { state in
            guard !state.cancelled, !onlyDuringStartup || state.startup != nil else { return false }
            state.cancelled = true
            pending = state.startup
            state.startup = nil
            if !state.phase.activationPending, let loop = state.loop {
                CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) { [weak self] in
                    self?.retireAndStopRunLoop()
                }
                CFRunLoopWakeUp(loop)
            }
            return state.phase == .running || state.phase == .recovering
        }
        pending?.resume(returning: false)
        return interrupted
    }

    private func retireAndStopRunLoop() {
        pair.stop()
        CFRunLoopStop(CFRunLoopGetCurrent())
    }

    private static let keyboardCallback: CGEventTapCallBack = { _, type, event, context in
        if let context = unsafe context {
            unsafe Unmanaged<Worker>.fromOpaque(context).takeUnretainedValue().receiveKeyboard(type, event: event)
        }
        return unsafe Unmanaged.passUnretained(event)
    }

    private static let pointerCallback: CGEventTapCallBack = { _, type, event, context in
        if let context = unsafe context {
            unsafe Unmanaged<Worker>.fromOpaque(context).takeUnretainedValue().receivePointer(type)
        }
        return unsafe Unmanaged.passUnretained(event)
    }

    private func receiveKeyboard(_ type: CGEventType, event: CGEvent) {
        guard shouldProcess(type, from: .keyboard), type == .flagsChanged || type == .keyDown || type == .keyUp else { return }
        let mode = CFRunLoopMode(rawValue: FnCommandTapPair.pointerMode.rawValue as CFString)
        pair.pollPointerBeforeKeyboard {
            if isRunning {
                CFRunLoopRunInMode(mode, 0, true)
            }
        }
        lifetime.withLock { state in
            guard state.phase == .running, !state.cancelled else { return }
            let flags = event.flags
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            let output = state.policy.keyboard(type: type, keyCode: keyCode, flags: flags)
            if output.flags != flags { event.flags = output.flags }
            if output.keyCode != keyCode { event.setIntegerValueField(.keyboardEventKeycode, value: output.keyCode) }
        }
    }

    private func receivePointer(_ type: CGEventType) {
        guard shouldProcess(type, from: .pointer), FnCommandTapPair.observesPointer(type) else { return }
        lifetime.withLock { state in
            if state.phase == .running, !state.cancelled { state.policy.observePointerInput() }
        }
    }

    private func shouldProcess(_ type: CGEventType, from kind: FnCommandTapPair.Kind) -> Bool {
        let disabled = type == .tapDisabledByTimeout || type == .tapDisabledByUserInput
        let phase: Phase? = lifetime.withLock { state in
            guard !state.cancelled else { return nil }
            if disabled && state.phase.activationPending { state.disableObservedDuringActivation = true }
            return state.phase
        }
        guard disabled else { return phase == .running }
        if phase == .recovering && type == .tapDisabledByUserInput {
            interrupt()
            return false
        }
        guard phase == .running else { return false }
        if type == .tapDisabledByTimeout {
            if let recovery = pair.timeoutRecovery(kind) { beginActivation(recovery) }
        } else if pair.retireIfDisabled(kind) {
            interrupt()
        }
        return false
    }

}

private enum QuartzTapFactory {
    static func makeQuartzResource(_ registration: FnCommandTapPair.Registration,
                                   _ callbacks: FnCommandTapPair.Callbacks) -> FnCommandTapPair.Resource? {
        guard let before = EventTapInventory.installedTaps(), callbacks.mayRegister(),
              let port = unsafe CGEvent.tapCreate(
                  tap: registration.location, place: registration.placement, options: registration.options,
                  eventsOfInterest: registration.mask,
                  callback: callbacks.event, userInfo: callbacks.context
              ) else { return nil }
        guard callbacks.mayRegister() else {
            CFMachPortInvalidate(port)
            return nil
        }
        CGEvent.tapEnable(tap: port, enable: false)
        let previousIDs = Set(before.map(\.eventTapID))
        let matches = EventTapInventory.installedTaps().map {
            EventTapInventory.matching($0, location: registration.location,
                                       options: registration.options, excluding: previousIDs)
        }
        guard CFMachPortIsValid(port), !CGEvent.tapIsEnabled(tap: port),
              let matches, matches.count == 1, let installed = matches.first else {
            CFMachPortInvalidate(port)
            return nil
        }
        let tap = QuartzTapPort(port: port)
        guard tap.installOnCurrentRunLoop(modes: registration.runLoopModes, notify: callbacks.onInvalidation) else {
            tap.retire()
            return nil
        }
        return .init(installedMask: installed.eventsOfInterest, enable: tap.enable, isEnabled: tap.isEnabled,
                     retire: tap.retire)
    }

}

enum EventTapInventory {
    static func matching(_ rows: [CGEventTapInformation], location: CGEventTapLocation, options: CGEventTapOptions,
                         excluding existingIDs: Set<UInt32>) -> [CGEventTapInformation] {
        rows.filter {
            $0.tappingProcess == getpid() && $0.processBeingTapped == 0 && $0.tapPoint == location &&
                $0.options == options && !$0.enabled && !existingIDs.contains($0.eventTapID)
        }
    }

    static func installedTaps() -> [CGEventTapInformation]? {
        var count: UInt32 = 0
        guard unsafe CGGetEventTapList(0, nil, &count) == .success else { return nil }
        for _ in 0..<3 {
            let (capacity, overflow) = count.addingReportingOverflow(8)
            guard !overflow else { return nil }
            var taps = Array(repeating: CGEventTapInformation(), count: Int(capacity))
            guard unsafe CGGetEventTapList(capacity, &taps, &count) == .success else { return nil }
            if count < capacity { return Array(taps.prefix(Int(count))) }
        }
        return nil
    }
}

private final class QuartzTapPort: Sendable {
    private let port: Mutex<CFMachPort>

    init(port: sending CFMachPort) {
        self.port = Mutex(port)
    }

    func installOnCurrentRunLoop(modes: [RunLoop.Mode], notify: @escaping @Sendable () -> Void) -> Bool {
        port.withLock { port in
            guard let source = CFMachPortCreateRunLoopSource(nil, port, 0),
                  PortInvalidation.observe(port, notify: notify) else { return false }
            for mode in modes {
                CFRunLoopAddSource(CFRunLoopGetCurrent(), source, CFRunLoopMode(rawValue: mode.rawValue as CFString))
            }
            return true
        }
    }

    func retire() {
        port.withLock { CFMachPortInvalidate($0) }
    }

    func enable() -> Bool {
        port.withLock { port in
            guard CFMachPortIsValid(port) else { return false }
            CGEvent.tapEnable(tap: port, enable: true)
            return Self.isEnabled(port)
        }
    }

    func isEnabled() -> Bool {
        port.withLock { Self.isEnabled($0) }
    }

    private static func isEnabled(_ port: CFMachPort) -> Bool {
        CFMachPortIsValid(port) && CGEvent.tapIsEnabled(tap: port)
    }
}

private enum PortInvalidation {
    @safe private struct Handler: Sendable {
        let original: CFMachPortInvalidationCallBack?
        let notify: @Sendable () -> Void
    }

    private static let handlers = Mutex<[ObjectIdentifier: Handler]>([:])
    private static let callback: CFMachPortInvalidationCallBack = { port, context in
        guard let port, let handler = handlers.withLock({ $0.removeValue(forKey: ObjectIdentifier(port)) }) else { return }
        unsafe handler.original?(port, context)
        handler.notify()
    }

    static func observe(_ port: CFMachPort, notify: @escaping @Sendable () -> Void) -> Bool {
        let identifier = ObjectIdentifier(port)
        let original = unsafe CFMachPortGetInvalidationCallBack(port)
        handlers.withLock { $0[identifier] = unsafe Handler(original: original, notify: notify) }
        unsafe CFMachPortSetInvalidationCallBack(port, callback)
        if let installed = unsafe CFMachPortGetInvalidationCallBack(port),
           unsafe unsafeBitCast(installed, to: UInt.self) == unsafeBitCast(callback, to: UInt.self) { return true }
        _ = handlers.withLock { $0.removeValue(forKey: identifier) }
        return false
    }
}
