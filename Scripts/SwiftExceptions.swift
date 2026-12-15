import Foundation
import SwiftParser
import SwiftSyntax

private let reviewed: [String: Set<String>] = [
    "Platform/Accessibility/AXWindowAccess.swift": ["@unchecked Sendable struct AXElementKey"],
    "Modules/CommandShift/KeyboardMonitor.swift": [
        "@safe class KeyboardMonitor", "@safe enum TapInvalidation.struct Handler"
    ],
    "Modules/FnCommand/FnCommandTap.swift": [
        "@safe class FnCommandTapPair.struct Callbacks", "@safe enum PortInvalidation.struct Handler"
    ],
    "Modules/NaturalSwitch/DeviceMonitor.swift": [
        "@safe class DeviceMonitor", "@safe class DeviceMonitor.struct Notifications"
    ],
    "Modules/NaturalSwitch/ScrollController.swift": ["@safe class ScrollController"],
    "Tests/Unit/CommandShiftKeyboardMonitorTests.swift": ["@safe class TapFixture"],
    "Tests/Unit/NaturalSwitchHIDDeviceTests.swift": ["@safe class NotificationFixture"],
    "App/DesktopViews/TaskbarButtonView.swift": ["Any class TaskbarButtonView.func defaultAnimation(forKey key: NSAnimatablePropertyKey) -> Any?"],
    "Core/Model/TrackedWindowModels.swift": [
        "Any struct WindowDescription.func decode(_ raw: CFArray?) -> [Self]?", "Any struct WindowDescription.func decodeRow(_ row: [String: Any]) -> Self"
    ],
    "Modules/Apps/AppsMenuView.swift": [
        "Any class AppsAllDocument.func accessibilityChildren() -> [Any]?",
        "Any class AppsMenuSearchFieldCell.func select(withFrame rect: NSRect, in controlView: NSView, editor textObj: NSText, delegate: Any?, start selStart: Int, length selLength: Int)", "Any class AppsMenuSearchFieldCell.func edit(withFrame rect: NSRect, in controlView: NSView, editor textObj: NSText, delegate: Any?, event: NSEvent?)"
    ],
    "Tests/FinderFileCreator/FinderFileCreationIPCTests.swift": [
        "Any enum FinderFileCreationIPCTests.class RecordingConnection.func remoteObjectProxyWithErrorHandler(_ handler: @escaping (any Error) -> Void) -> Any"
    ],
    "Tests/Unit/AppsMenuViewTests.swift": [
        "@unchecked Sendable class AppsMenuViewTests.class RunningFixture",
        "@unchecked Sendable class AppsMenuViewTests.class CountedNotifications",
        "Any class AppsMenuViewTests.class RunningFixture.func isEqual(_ object: Any?) -> Bool",
        "Any class AppsMenuViewTests.class CountedNotifications.func addObserver(forName name: NSNotification.Name?, object obj: Any?, queue: OperationQueue?, using block: @escaping @Sendable (Notification) -> Void) -> any NSObjectProtocol",
        "Any class AppsMenuViewTests.class CountedNotifications.func removeObserver(_ observer: Any)"
    ],
    "Tests/Unit/InventoryLifecycleTests.swift": ["@unchecked Sendable class FamilyRunningApplication"],
    "Tests/Unit/PanelLifecycleTests.swift": ["Any class PanelLifecycleTests.class DetachedDockPanel.func orderOut(_ sender: Any?)"],
    "Tests/Unit/PresenterCrossDisplayRegressionTests.swift": [
        "Any class TaskbarMemoryDefaults.func object(forKey key: String) -> Any?", "Any class TaskbarMemoryDefaults.func dictionary(forKey key: String) -> [String: Any]?",
        "Any class TaskbarMemoryDefaults.func set(_ value: Any?, forKey key: String)", "Any extension PresenterCrossDisplayRegressionTests.class CaptionCell.var objectValue"
    ],
    "Tests/Unit/TaskbarBehaviorTests.swift": ["Any class BehaviorPermissionWindow.func makeKeyAndOrderFront(_ sender: Any?)"],
    "Tests/Unit/TaskbarLeadingSlotTests.swift": ["Any class TaskbarLeadingSlotTests.class DetachedPanel.func orderOut(_ sender: Any?)"],
    "Tests/Unit/TaskbarRendererTests.swift": [
        "Any class TaskbarRendererTests.class FileDrag.var draggingSource",
        "Any class TaskbarRendererTests.class FileDrag.func enumerateDraggingItems(options enumOpts: NSDraggingItemEnumerationOptions, for view: NSView?, classes classArray: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any], using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void)"
    ]
]

private final class ExceptionVisitor: SyntaxVisitor {
    let path: String
    let locations: SourceLocationConverter
    var remaining: Set<String>

    init(path: String, tree: SourceFileSyntax) {
        self.path = path
        locations = SourceLocationConverter(fileName: path, tree: tree)
        remaining = reviewed[path, default: []]
        super.init(viewMode: .sourceAccurate)
    }

    override func visit(_ token: TokenSyntax) -> SyntaxVisitorContinueKind {
        if token.text == "Any" {
            switch token.tokenKind {
            case .keyword, .identifier: check("Any", at: Syntax(token))
            default: break
            }
        }
        return .visitChildren
    }

    override func visit(_ node: AttributeSyntax) -> SyntaxVisitorContinueKind {
        switch node.attributeName.trimmedDescription {
        case "unchecked":
            let type = node.parent?.parent?.as(AttributedTypeSyntax.self)?.baseType.trimmedDescription
            check("@unchecked " + (type ?? "unknown"), at: Syntax(node))
        case "preconcurrency", "unsafe", "safe":
            check("@" + node.attributeName.trimmedDescription, at: Syntax(node))
        case "diagnose":
            if node.tokens(viewMode: .sourceAccurate).contains(where: { ["ignored", "warning"].contains($0.text) }) {
                check("@diagnose", at: Syntax(node))
            }
        default: break
        }
        return .visitChildren
    }

    override func visit(_ node: DeclModifierSyntax) -> SyntaxVisitorContinueKind {
        if node.name.text == "nonisolated", node.detail?.detail.text == "unsafe" {
            check("nonisolated(unsafe)", at: Syntax(node))
        }
        return .visitChildren
    }

    private func check(_ exception: String, at node: Syntax) {
        var scope: [String] = []
        var parent = node.parent
        while let current = parent {
            if let type = current.as(ClassDeclSyntax.self) { scope.append("class " + type.name.text) }
            else if let type = current.as(StructDeclSyntax.self) { scope.append("struct " + type.name.text) }
            else if let type = current.as(EnumDeclSyntax.self) { scope.append("enum " + type.name.text) }
            else if let ext = current.as(ExtensionDeclSyntax.self) { scope.append("extension " + ext.extendedType.trimmedDescription) }
            else if let function = current.as(FunctionDeclSyntax.self) {
                let signature = function.signature.trimmedDescription.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                scope.append("func " + function.name.text + signature)
            }
            else if let variable = current.as(VariableDeclSyntax.self) {
                let names = variable.bindings.map { $0.pattern.trimmedDescription }.joined(separator: ",")
                scope.append(variable.bindingSpecifier.text + " " + names)
            } else if let decl = current.as(DeclSyntax.self), !current.is(IfConfigDeclSyntax.self) {
                scope.append(String(describing: decl.kind))
            }
            parent = current.parent
        }
        let entry = exception + " " + scope.reversed().joined(separator: ".")
        if remaining.remove(entry) == nil {
            let line = locations.location(for: node.positionAfterSkippingLeadingTrivia).line
            print("\(path):\(line): unreviewed \(entry)")
        }
    }
}

for path in CommandLine.arguments.dropFirst() {
    let source = try String(contentsOfFile: path, encoding: .utf8)
    guard ["unchecked", "nonisolated", "preconcurrency", "diagnose", "Any", "safe"].contains(where: source.contains) else { continue }
    let tree = Parser.parse(source: source)
    ExceptionVisitor(path: path, tree: tree).walk(tree)
}
