import CoreGraphics
import Foundation
import Synchronization

@MainActor
protocol FnCommandTapSession: AnyObject {
    func start(onFailure: @escaping @MainActor @Sendable () -> Void) async -> Bool
    func stop()
}

final class FnCommandTapPair {
    enum Kind { case keyboard, pointer }

    struct Registration {
        let kind: Kind
        let location: CGEventTapLocation
        let placement: CGEventTapPlacement
        let options: CGEventTapOptions
        let mask: CGEventMask
        let runLoopModes: [RunLoop.Mode]
    }

    struct Callbacks {
        let event: CGEventTapCallBack
        let context: UnsafeMutableRawPointer
        let mayRegister: @Sendable () -> Bool
        let onInvalidation: @Sendable () -> Void
    }

    typealias ResourceFactory = @Sendable (Registration, CFRunLoop, Callbacks) -> Resource?

    struct Resource {
        let installedMask: CGEventMask
        let enable: @Sendable () -> Bool
        let isEnabled: @Sendable () -> Bool
        let retire: () -> Void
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

    private var keyboard: Resource?
    private var pointer: Resource?
    private var shouldPollPointerAgain = false

    func prepare(create: (Registration) -> Resource?) -> Activation? {
        pointer = create(Self.pointer)
        keyboard = pointer == nil ? nil : create(Self.keyboard)
        guard let pointer, let keyboard,
              pointer.installedMask == Self.pointer.mask, keyboard.installedMask == Self.keyboard.mask else {
            stop()
            return nil
        }
        return Activation(enable: { [enablePointer = pointer.enable, enableKeyboard = keyboard.enable] mayEnable in
            mayEnable() && enablePointer() && mayEnable() && enableKeyboard() && mayEnable()
        }, verify: { [pointerEnabled = pointer.isEnabled, keyboardEnabled = keyboard.isEnabled] in
            pointerEnabled() && keyboardEnabled()
        })
    }

    func pollPointerBeforeKeyboard(_ poll: () -> Void) {
        repeat {
            shouldPollPointerAgain = false
            poll()
        } while shouldPollPointerAgain
    }

    func retireIfDisabled(_ kind: Kind) -> Bool {
        guard let resource = kind == .keyboard ? keyboard : pointer else { return false }
        if resource.isEnabled() {
            if kind == .pointer { shouldPollPointerAgain = true }
            return false
        }
        stop()
        return true
    }

    func stop() {
        keyboard?.retire()
        pointer?.retire()
        keyboard = nil
        pointer = nil
        shouldPollPointerAgain = false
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

    init(policy: FnCommandPolicy = .init(), makeResource: @escaping FnCommandTapPair.ResourceFactory = Worker.makeQuartzResource,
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

private final class Worker: @unchecked Sendable {
    private enum Phase { case preparing, activating, running }

    private struct Lifetime: @unchecked Sendable {
        var loop: CFRunLoop?
        var startup: CheckedContinuation<Bool, Never>?
        var phase = Phase.preparing
        var cancelled = false
    }

    private let lifetime = Mutex(Lifetime())
    private let pair = FnCommandTapPair()
    private var policy: FnCommandPolicy
    private let makeResource: FnCommandTapPair.ResourceFactory
    private let onFailure: @MainActor @Sendable () -> Void
    private var disableObservedDuringActivation = false
    private var isCancelled: Bool { lifetime.withLock { $0.cancelled } }
    var isRunning: Bool { lifetime.withLock { $0.phase == .running && !$0.cancelled } }

    init(policy: FnCommandPolicy, makeResource: @escaping FnCommandTapPair.ResourceFactory,
         onFailure: @escaping @MainActor @Sendable () -> Void) {
        self.policy = policy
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
        let loop = CFRunLoopGetCurrent()!
        let mayStart = lifetime.withLock { state in
            guard !state.cancelled else { return false }
            state.loop = loop
            return true
        }
        guard mayStart else { return }
        defer {
            pair.stop()
            policy.reset()
            let pending = lifetime.withLock { state in
                state.loop = nil
                defer { state.startup = nil }
                return state.startup
            }
            pending?.resume(returning: false)
        }
        guard let activation = pair.prepare(create: { registration in
            guard !isCancelled else { return nil }
            let callbacks = FnCommandTapPair.Callbacks(
                event: registration.kind == .keyboard ? Self.keyboardCallback : Self.pointerCallback,
                context: Unmanaged.passUnretained(self).toOpaque(), mayRegister: { !self.isCancelled },
                onInvalidation: { [weak self] in self?.interrupt() }
            )
            return makeResource(registration, loop, callbacks)
        }) else { return }
        var context = CFRunLoopSourceContext()
        context.perform = { _ in }
        guard let control = CFRunLoopSourceCreate(nil, 0, &context) else { return }
        CFRunLoopAddSource(loop, control, .defaultMode)
        defer { CFRunLoopSourceInvalidate(control) }
        CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) { self.beginActivation(activation) }
        CFRunLoopRun()
        interrupt()
    }

    private func beginActivation(_ activation: FnCommandTapPair.Activation) {
        let canActivate = lifetime.withLock { state in
            guard !state.cancelled else { return false }
            state.phase = .activating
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
        if succeeded, !isCancelled, disableObservedDuringActivation {
            disableObservedDuringActivation = false
            performActivation(verify, verify: verify)
            return
        }
        let (ready, pending) = lifetime.withLock { state in
            let ready = succeeded && !state.cancelled
            state.phase = ready ? .running : .preparing
            defer { state.startup = nil }
            return (ready, state.startup)
        }
        if !ready { retireAndStopRunLoop() }
        pending?.resume(returning: ready)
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
            if state.phase != .activating, let loop = state.loop {
                CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) { [weak self] in
                    self?.retireAndStopRunLoop()
                }
                CFRunLoopWakeUp(loop)
            }
            return state.phase == .running
        }
        pending?.resume(returning: false)
        return interrupted
    }

    private func retireAndStopRunLoop() {
        pair.stop()
        CFRunLoopStop(CFRunLoopGetCurrent())
    }

    private static let keyboardCallback: CGEventTapCallBack = { _, type, event, context in
        if let context {
            Unmanaged<Worker>.fromOpaque(context).takeUnretainedValue().receiveKeyboard(type, event: event)
        }
        return Unmanaged.passUnretained(event)
    }

    private static let pointerCallback: CGEventTapCallBack = { _, type, event, context in
        if let context {
            Unmanaged<Worker>.fromOpaque(context).takeUnretainedValue().receivePointer(type)
        }
        return Unmanaged.passUnretained(event)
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
            let output = policy.keyboard(type: type, keyCode: keyCode, flags: flags)
            if output.flags != flags { event.flags = output.flags }
            if output.keyCode != keyCode { event.setIntegerValueField(.keyboardEventKeycode, value: output.keyCode) }
        }
    }

    private func receivePointer(_ type: CGEventType) {
        guard shouldProcess(type, from: .pointer), FnCommandTapPair.observesPointer(type) else { return }
        lifetime.withLock { state in
            if state.phase == .running, !state.cancelled { policy.observePointerInput() }
        }
    }

    private func shouldProcess(_ type: CGEventType, from kind: FnCommandTapPair.Kind) -> Bool {
        guard let phase = lifetime.withLock({ $0.cancelled ? nil : $0.phase }) else { return false }
        guard type == .tapDisabledByTimeout || type == .tapDisabledByUserInput else { return phase == .running }
        if phase == .activating { disableObservedDuringActivation = true }
        if phase == .running, pair.retireIfDisabled(kind) { interrupt() }
        return false
    }

    static func makeQuartzResource(_ registration: FnCommandTapPair.Registration, _ loop: CFRunLoop,
                                   _ callbacks: FnCommandTapPair.Callbacks) -> FnCommandTapPair.Resource? {
        guard let before = Self.installedTaps(), callbacks.mayRegister(),
              let port = CGEvent.tapCreate(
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
        let matches = Self.installedTaps()?.filter {
            $0.tappingProcess == getpid() && $0.processBeingTapped == 0 && $0.tapPoint == registration.location &&
                $0.options == registration.options && !$0.enabled && !previousIDs.contains($0.eventTapID)
        }
        guard CFMachPortIsValid(port), !CGEvent.tapIsEnabled(tap: port),
              let matches, matches.count == 1, let installed = matches.first,
              let source = CFMachPortCreateRunLoopSource(nil, port, 0),
              PortInvalidation.observe(port, notify: callbacks.onInvalidation) else {
            CFMachPortInvalidate(port)
            return nil
        }
        for mode in registration.runLoopModes {
            CFRunLoopAddSource(loop, source, CFRunLoopMode(rawValue: mode.rawValue as CFString))
        }
        let tap = QuartzTapPort(port: port)
        return .init(installedMask: installed.eventsOfInterest, enable: tap.enable, isEnabled: tap.isEnabled,
                     retire: { CFMachPortInvalidate(port) })
    }

    private static func installedTaps() -> [CGEventTapInformation]? {
        var count: UInt32 = 0
        guard CGGetEventTapList(0, nil, &count) == .success else { return nil }
        for _ in 0..<3 {
            let (capacity, overflow) = count.addingReportingOverflow(8)
            guard !overflow else { return nil }
            var taps = Array(repeating: CGEventTapInformation(), count: Int(capacity))
            guard CGGetEventTapList(capacity, &taps, &count) == .success else { return nil }
            if count < capacity { return Array(taps.prefix(Int(count))) }
        }
        return nil
    }
}

private struct QuartzTapPort: @unchecked Sendable {
    let port: CFMachPort

    func enable() -> Bool {
        guard CFMachPortIsValid(port) else { return false }
        CGEvent.tapEnable(tap: port, enable: true)
        return isEnabled()
    }

    func isEnabled() -> Bool {
        CFMachPortIsValid(port) && CGEvent.tapIsEnabled(tap: port)
    }
}

private enum PortInvalidation {
    private struct Handler: Sendable {
        let original: CFMachPortInvalidationCallBack?
        let notify: @Sendable () -> Void
    }

    private static let handlers = Mutex<[ObjectIdentifier: Handler]>([:])
    private static let callback: CFMachPortInvalidationCallBack = { port, context in
        guard let port, let handler = handlers.withLock({ $0.removeValue(forKey: ObjectIdentifier(port)) }) else { return }
        handler.original?(port, context)
        handler.notify()
    }

    static func observe(_ port: CFMachPort, notify: @escaping @Sendable () -> Void) -> Bool {
        let identifier = ObjectIdentifier(port)
        let original = CFMachPortGetInvalidationCallBack(port)
        handlers.withLock { $0[identifier] = Handler(original: original, notify: notify) }
        CFMachPortSetInvalidationCallBack(port, callback)
        if let installed = CFMachPortGetInvalidationCallBack(port),
           unsafeBitCast(installed, to: UInt.self) == unsafeBitCast(callback, to: UInt.self) { return true }
        _ = handlers.withLock { $0.removeValue(forKey: identifier) }
        return false
    }
}
