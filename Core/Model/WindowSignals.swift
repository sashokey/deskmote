struct PlatformActionRequest: Hashable, Sendable {
    let kind: ActionKind
    let windowID: WindowID?

    enum ActionKind: String, Hashable, Codable, Sendable {
        case activateWindow
        case minimizeWindow
        case closeWindow
    }
}
