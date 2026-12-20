import Carbon.HIToolbox
import CoreGraphics

struct FnCommandPolicy {
    private static let dictationKeyCode = 0xB0
    private static let nativeFnKeyCodes = Set([
        kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
        kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20,
        kVK_Help, kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown, kVK_ForwardDelete,
        kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow, kVK_ANSI_KeypadClear,
        dictationKeyCode
    ].map(Int64.init))
    private static let chordModifiers: CGEventFlags = [
        .maskShift, .maskControl, .maskAlternate, .maskCommand, .maskHelp
    ]

    private(set) var physicalFnHeld = false
    private var anotherModifierHeld = false
    private var interveningInput = false
    private var commandPublished = false

    mutating func reset() {
        self = Self()
    }

    mutating func observePointerInput() {
        markInterveningInput()
    }

    private mutating func markInterveningInput() {
        if physicalFnHeld || anotherModifierHeld { interveningInput = true }
    }

    mutating func keyboard(type: CGEventType, keyCode: Int64, flags: CGEventFlags) -> (keyCode: Int64, flags: CGEventFlags) {
        if type == .flagsChanged { return modifier(keyCode: keyCode, flags: flags) }
        guard type == .keyDown || type == .keyUp else { return (keyCode, flags) }
        markInterveningInput()
        guard flags.contains(.maskSecondaryFn), !flags.contains(.maskNumericPad),
              CGKeyCode(exactly: keyCode) != nil, !Self.nativeFnKeyCodes.contains(keyCode) else {
            return (keyCode, flags)
        }
        return (keyCode, flags.subtracting(.maskSecondaryFn).union(.maskCommand))
    }

    private mutating func modifier(keyCode: Int64, flags: CGEventFlags) -> (keyCode: Int64, flags: CGEventFlags) {
        let fnEvent = keyCode == Int64(kVK_Function)
        let fnFlag = flags.contains(.maskSecondaryFn)
        let realCommandHeld = flags.contains(.maskCommand)
        anotherModifierHeld = !flags.intersection(Self.chordModifiers).isEmpty
        if !physicalFnHeld && !anotherModifierHeld { interveningInput = false }
        if keyCode == Int64(kVK_CapsLock) {
            markInterveningInput()
            return (keyCode, flags)
        }
        if fnEvent && !fnFlag {
            let releasedCommand = commandPublished && !realCommandHeld
            let output = commandPublished && interveningInput ? flags.union(.maskSecondaryFn) : flags
            physicalFnHeld = false
            commandPublished = false
            if !anotherModifierHeld { interveningInput = false }
            return (releasedCommand ? Int64(kVK_Command) : keyCode, output)
        }
        if fnEvent { physicalFnHeld = true }
        guard physicalFnHeld, fnFlag else { return (keyCode, flags) }

        let publishesCommand = !commandPublished && !interveningInput && anotherModifierHeld
        commandPublished = commandPublished || publishesCommand
        guard commandPublished else { return (keyCode, flags) }

        let output = (interveningInput ? flags : flags.subtracting(.maskSecondaryFn)).union(.maskCommand)
        let pressedCommand = fnEvent && publishesCommand && !realCommandHeld
        return (pressedCommand ? Int64(kVK_Command) : keyCode, output)
    }
}
