import AppKit
import Combine

enum PanelVisibilityState: String, Equatable {
    case unknown
    case desktop
    case fullscreen

    var isVisible: Bool { self == .desktop }
}

struct SystemPresentation: Equatable {
    let fullscreenPID: pid_t?

    init(pid: pid_t?, options: NSApplication.PresentationOptions) {
        let hidesSystemUI = options.contains([.hideDock, .hideMenuBar])
        fullscreenPID = hidesSystemUI || options.contains(.fullScreen) ? pid : nil
    }

    @MainActor
    static func changes() -> AnyPublisher<Self, Never> {
        let app = NSApplication.shared
        let workspace = NSWorkspace.shared
        func read() -> Self {
            Self(pid: workspace.frontmostApplication?.processIdentifier, options: app.currentSystemPresentationOptions)
        }
        let options = app.publisher(for: \.currentSystemPresentationOptions, options: [.new]).map { _ in () }
        let activation = workspace.publisher(for: \.frontmostApplication, options: [.new]).map { _ in () }
        return options.merge(with: activation)
            .receive(on: DispatchQueue.main)
            .map { read() }
            .prepend(read())
            .removeDuplicates()
            .eraseToAnyPublisher()
    }
}

enum DisplayCoverage {
    static func display(for frame: CGRect?, in table: WindowDisplayAttribution.Table) -> String? {
        guard let frame else { return nil }
        return table.displays.first { $0.cgFrame == frame }?.uuid
    }
}
