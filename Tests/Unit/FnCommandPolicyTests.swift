import Carbon.HIToolbox
import CoreGraphics
import XCTest
@testable import CommandShift
@testable import FnCommand

final class FnCommandPolicyTests: XCTestCase {
    func testOrdinaryKeysUseFnFlagFromEachEvent() {
        for observedFnPress in [false, true] {
            var policy = FnCommandPolicy()
            if observedFnPress { _ = modifier(&policy, kVK_Function, .maskSecondaryFn) }
            for code in [kVK_ANSI_A, kVK_ANSI_C, kVK_ANSI_X, kVK_ANSI_V, kVK_ANSI_1, kVK_Tab] {
                assertKeyEdges(&policy, code: code, input: [], expected: [])
                assertKeyEdges(&policy, code: code, input: .maskSecondaryFn, expected: .maskCommand)
                assertKeyEdges(&policy, code: code, input: [.maskSecondaryFn, .maskShift],
                               expected: [.maskCommand, .maskShift])
            }
        }
    }

    func testPreservesNativeKeysAndInvalidKeyCodes() {
        let nativeKeys = [
            kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
            kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20,
            kVK_Help, kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown, kVK_ForwardDelete,
            kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow, kVK_ANSI_KeypadClear
        ]
        let input: CGEventFlags = [.maskSecondaryFn, .maskShift]
        let keypad: CGEventFlags = [.maskSecondaryFn, .maskNumericPad]
        for observedFnPress in [false, true] {
            var policy = FnCommandPolicy()
            if observedFnPress { _ = modifier(&policy, kVK_Function, .maskSecondaryFn) }
            for code in nativeKeys {
                assertKeyEdges(&policy, code: code, input: input, expected: input)
            }
            assertKeyEdges(&policy, code: kVK_ANSI_KeypadEnter, input: keypad, expected: keypad)
            assertKeyEdges(&policy, code: -1, input: input, expected: input)
        }
    }

    func testPreservesDictationKeyOnF5() {
        var policy = FnCommandPolicy()
        let dictationKeyCode = 0xB0
        let flags: CGEventFlags = [.maskSecondaryFn, .maskNonCoalesced]
        assertKeyEdges(&policy, code: dictationKeyCode, input: flags, expected: flags)
    }

    func testStandaloneFnPreservesModifierEvents() {
        var policy = FnCommandPolicy()
        let press = modifier(&policy, kVK_Function, .maskSecondaryFn)
        XCTAssertEqual(press.keyCode, Int64(kVK_Function))
        XCTAssertEqual(press.flags, .maskSecondaryFn)
        let release = modifier(&policy, kVK_Function, [])
        XCTAssertEqual(release.keyCode, Int64(kVK_Function))
        XCTAssertEqual(release.flags, [])
    }

    func testPassiveRecognizerReceivesFnShiftAsCommandShift() {
        for fnFirst in [true, false] {
            for fnReleasedFirst in [true, false] {
                var stream = ShortcutStream()
                if fnFirst {
                    stream.send(.flagsChanged, kVK_Function, .maskSecondaryFn)
                    stream.send(.flagsChanged, kVK_Shift, [.maskShift, .maskSecondaryFn])
                } else {
                    stream.send(.flagsChanged, kVK_Shift, .maskShift)
                    let press = stream.send(.flagsChanged, kVK_Function, [.maskShift, .maskSecondaryFn])
                    XCTAssertEqual(press.keyCode, Int64(kVK_Command))
                }
                XCTAssertEqual(stream.switchCount, 0)
                if fnReleasedFirst {
                    let release = stream.send(.flagsChanged, kVK_Function, .maskShift)
                    XCTAssertEqual(release.keyCode, Int64(kVK_Command))
                    stream.send(.flagsChanged, kVK_Shift, [])
                } else {
                    let release = stream.send(.flagsChanged, kVK_Shift, .maskSecondaryFn)
                    XCTAssertEqual(release.keyCode, Int64(kVK_Shift))
                    XCTAssertEqual(release.flags, [.maskCommand])
                    stream.send(.flagsChanged, kVK_Function, [])
                }
                XCTAssertEqual(stream.switchCount, 1)
            }
        }
        var real = ShortcutStream()
        real.send(.flagsChanged, kVK_Command, .maskCommand)
        real.send(.flagsChanged, kVK_Shift, [.maskCommand, .maskShift])
        XCTAssertEqual(real.switchCount, 0)
        real.send(.flagsChanged, kVK_Shift, .maskCommand)
        real.send(.flagsChanged, kVK_Command, [])
        XCTAssertEqual(real.switchCount, 1)
    }

    func testInterveningInputCancelsModifierOnlyGesture() {
        var scroll = ShortcutStream()
        scroll.send(.flagsChanged, kVK_Function, .maskSecondaryFn)
        scroll.pointer(.scrollWheel, flags: [])
        scroll.send(.flagsChanged, kVK_Shift, [.maskSecondaryFn, .maskShift])
        scroll.send(.flagsChanged, kVK_Function, .maskShift)
        scroll.send(.flagsChanged, kVK_Shift, [])
        XCTAssertEqual(scroll.switchCount, 0)
        scroll.send(.flagsChanged, kVK_Function, .maskSecondaryFn)
        scroll.pointer(.scrollWheel, flags: [])
        let ordinary = scroll.send(.keyDown, kVK_ANSI_C, .maskSecondaryFn)
        XCTAssertEqual(ordinary.flags, [.maskCommand])

        var shiftFirst = ShortcutStream()
        shiftFirst.send(.flagsChanged, kVK_Shift, .maskShift)
        shiftFirst.pointer(.scrollWheel, flags: [])
        shiftFirst.send(.flagsChanged, kVK_Function, [.maskSecondaryFn, .maskShift])
        shiftFirst.send(.flagsChanged, kVK_Shift, .maskSecondaryFn)
        shiftFirst.send(.flagsChanged, kVK_Function, [])
        XCTAssertEqual(shiftFirst.switchCount, 0)
        shiftFirst.send(.flagsChanged, kVK_Shift, .maskShift)
        shiftFirst.send(.flagsChanged, kVK_Function, [.maskSecondaryFn, .maskShift])
        shiftFirst.send(.flagsChanged, kVK_Shift, .maskSecondaryFn)
        shiftFirst.send(.flagsChanged, kVK_Function, [])
        XCTAssertEqual(shiftFirst.switchCount, 1)

        var delete = ShortcutStream()
        delete.send(.flagsChanged, kVK_Function, .maskSecondaryFn)
        delete.send(.keyDown, kVK_ForwardDelete, .maskSecondaryFn)
        delete.send(.keyUp, kVK_ForwardDelete, .maskSecondaryFn)
        delete.send(.flagsChanged, kVK_Shift, [.maskSecondaryFn, .maskShift])
        delete.send(.flagsChanged, kVK_Shift, .maskSecondaryFn)
        delete.send(.flagsChanged, kVK_Function, [])
        XCTAssertEqual(delete.switchCount, 0)

        var click = ShortcutStream()
        click.send(.flagsChanged, kVK_Function, .maskSecondaryFn)
        click.send(.flagsChanged, kVK_Shift, [.maskSecondaryFn, .maskShift])
        click.pointer(.leftMouseDown, flags: [], deliverToRecognizer: false)
        click.send(.flagsChanged, kVK_Function, .maskShift)
        click.send(.flagsChanged, kVK_Shift, [])
        XCTAssertEqual(click.switchCount, 0)
    }

    func testCapsLockIsNativeAndCancelsFnShift() {
        for capsBeforeShift in [true, false] {
            var stream = ShortcutStream()
            stream.send(.flagsChanged, kVK_Function, .maskSecondaryFn)
            if !capsBeforeShift { stream.send(.flagsChanged, kVK_Shift, [.maskSecondaryFn, .maskShift]) }
            let capsFlags: CGEventFlags = capsBeforeShift ? [.maskSecondaryFn, .maskAlphaShift]
                : [.maskSecondaryFn, .maskAlphaShift, .maskShift]
            let caps = stream.send(.flagsChanged, kVK_CapsLock, capsFlags)
            XCTAssertEqual(caps.keyCode, Int64(kVK_CapsLock))
            XCTAssertEqual(caps.flags, capsFlags)
            if capsBeforeShift {
                stream.send(.flagsChanged, kVK_Shift, [.maskSecondaryFn, .maskAlphaShift, .maskShift])
            }
            stream.send(.flagsChanged, kVK_Shift, [.maskSecondaryFn, .maskAlphaShift])
            stream.send(.flagsChanged, kVK_Function, .maskAlphaShift)
            XCTAssertEqual(stream.switchCount, 0)
        }
    }

    func testModifierResetAndRealCommandOverlap() {
        var stream = ShortcutStream()
        stream.send(.flagsChanged, kVK_Function, .maskSecondaryFn)
        stream.policy.reset()
        XCTAssertFalse(stream.policy.physicalFnHeld)
        for type in [CGEventType.keyDown, .keyUp] {
            let heldAtStart = stream.send(type, kVK_ANSI_C, .maskSecondaryFn)
            XCTAssertEqual(heldAtStart.flags, .maskCommand)
        }
        stream.send(.flagsChanged, kVK_Function, [])
        stream.send(.flagsChanged, kVK_Function, .maskSecondaryFn)
        stream.send(.flagsChanged, kVK_Shift, [.maskSecondaryFn, .maskShift])
        stream.send(.flagsChanged, kVK_RightCommand, [.maskSecondaryFn, .maskShift, .maskCommand])
        let release = stream.send(.flagsChanged, kVK_Function, [.maskShift, .maskCommand])
        XCTAssertEqual(release.keyCode, Int64(kVK_Function))
        XCTAssertEqual(release.flags, [.maskShift, .maskCommand])
        XCTAssertEqual(stream.switchCount, 0)
        stream.send(.flagsChanged, kVK_Shift, .maskCommand)
        stream.send(.flagsChanged, kVK_RightCommand, [])
        XCTAssertEqual(stream.switchCount, 1)
        stream.policy.reset()
        stream.send(.flagsChanged, kVK_Shift, .maskShift)
        stream.send(.flagsChanged, kVK_Function, [.maskSecondaryFn, .maskShift])
        stream.send(.flagsChanged, kVK_Shift, .maskSecondaryFn)
        stream.send(.flagsChanged, kVK_Function, [])
        XCTAssertEqual(stream.switchCount, 2)
    }

    private func modifier(_ policy: inout FnCommandPolicy, _ code: Int, _ flags: CGEventFlags)
        -> (keyCode: Int64, flags: CGEventFlags) {
        policy.keyboard(type: .flagsChanged, keyCode: Int64(code), flags: flags)
    }

    private func assertKeyEdges(_ policy: inout FnCommandPolicy, code: Int, input: CGEventFlags, expected: CGEventFlags,
                                file: StaticString = #filePath, line: UInt = #line) {
        for type in [CGEventType.keyDown, .keyUp] {
            let output = policy.keyboard(type: type, keyCode: Int64(code), flags: input)
            XCTAssertEqual(output.keyCode, Int64(code), file: file, line: line)
            XCTAssertEqual(output.flags, expected, file: file, line: line)
        }
    }
}

private struct ShortcutStream {
    var policy = FnCommandPolicy()
    private var recognizer = ShortcutRecognizer()
    private(set) var switchCount = 0

    @discardableResult
    mutating func send(_ type: CGEventType, _ code: Int, _ flags: CGEventFlags)
        -> (keyCode: Int64, flags: CGEventFlags) {
        let output = policy.keyboard(type: type, keyCode: Int64(code), flags: flags)
        if recognizer.handle(type, flags: output.flags, keyCode: output.keyCode) { switchCount += 1 }
        return output
    }

    mutating func pointer(_ type: CGEventType, flags: CGEventFlags, deliverToRecognizer: Bool = true) {
        policy.observePointerInput()
        if deliverToRecognizer, recognizer.handle(type, flags: flags) { switchCount += 1 }
    }
}
