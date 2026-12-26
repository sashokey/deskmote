import CryptoKit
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

private enum ModuleImports {
    static let inputAdapter = "App/DesktopRuntime/DeskMoteModules.swift"
    static let appsAdapter = "App/DesktopRuntime/FullTaskbarAccessories.swift"

    static func permits(_ module: String, in path: String) -> Bool {
        switch module {
        case "DeskMoteFinder", "DeskMoteFinderService":
            false
        case "DeskMote":
            path.hasPrefix("Tests/Unit/")
        case "DeskMoteApps":
            path == appsAdapter || path.hasPrefix("Tests/Unit/")
        case "CommandShift", "NaturalSwitch", "FnCommand":
            path == inputAdapter || path.hasPrefix("Tests/Unit/")
        default:
            true
        }
    }
}

private enum TestIsolation {
    static func violation(_ node: FunctionCallExprSyntax) -> String? {
        let callee = node.calledExpression
        let member = callee.as(MemberAccessExprSyntax.self)
        let name = callee.as(DeclReferenceExprSyntax.self)?.baseName.text
            ?? (member?.declName.baseName.text == "init" ? member?.base?.trimmedDescription : member?.declName.baseName.text)
        func argument(_ label: String) -> String? {
            node.arguments.first { $0.label?.text == label }?.expression.trimmedDescription
        }
        func hasHandler(_ label: String, after prior: String) -> Bool {
            argument(label) != nil || node.additionalTrailingClosures.contains { $0.label.text == label }
                || node.trailingClosure != nil && argument(prior) != nil
        }
        switch name {
        case "FinderSync" where !hasHandler("signalFailure", after: "submit"):
            return "inject Finder failure feedback"
        case "setupDockPanel" where !hasHandler("makeDockPanel", after: "makeTaskbarView"):
            return "inject a detached panel"
        case "StripOrderStore":
            guard let defaults = argument("defaults"), !defaults.hasSuffix(".standard") else {
                return "inject isolated order defaults"
            }
        case "TaskbarScreenOrchestrator":
            if argument("windowAdjustmentEnabled") == "false" { return nil }
            guard let poller = argument("windowPoller"), poller != "nil",
                  let fallback = argument("makeHeightFallback"), fallback != "nil" else {
                return "isolate window polling and adjustment"
            }
        default: break
        }
        return nil
    }
}

private final class ExceptionVisitor: SyntaxVisitor {
    let path: String
    let locations: SourceLocationConverter
    var remaining: Set<String>
    private var operations: [String] = []
    private var lines: [Int] = []

    init(path: String, tree: SourceFileSyntax) {
        self.path = path
        locations = SourceLocationConverter(fileName: path, tree: tree)
        remaining = reviewed[path, default: []]
        super.init(viewMode: .sourceAccurate)
    }

    override func visit(_ node: ImportDeclSyntax) -> SyntaxVisitorContinueKind {
        checkModule(node.path.first?.name, at: Syntax(node))
        return .visitChildren
    }

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        if path.hasPrefix("Tests/"), let violation = TestIsolation.violation(node) {
            reportFixture(violation, at: Syntax(node))
        }
        if node.calledExpression.as(DeclReferenceExprSyntax.self)?.baseName.text == "canImport" {
            checkModule(node.arguments.first?.expression.firstToken(viewMode: .sourceAccurate), at: Syntax(node))
        }
        return .visitChildren
    }

    override func visit(_ node: MemberAccessExprSyntax) -> SyntaxVisitorContinueKind {
        guard path.hasPrefix("Tests/") else { return .visitChildren }
        switch (node.base?.trimmedDescription, node.declName.baseName.text) {
        case ("NSWorkspace", "shared"), ("NSSound", "beep"):
            reportFixture("isolate \(node.trimmedDescription)", at: Syntax(node))
        default: break
        }
        return .visitChildren
    }

    private func reportFixture(_ violation: String, at node: Syntax) {
        let line = locations.location(for: node.positionAfterSkippingLeadingTrivia).line
        print("\(path):\(line): \(violation)")
    }

    private func checkModule(_ name: TokenSyntax?, at node: Syntax) {
        let module = name?.text.trimmingCharacters(in: CharacterSet(charactersIn: "`")) ?? ""
        if module.isEmpty || !ModuleImports.permits(module, in: path) {
            let line = locations.location(for: node.positionAfterSkippingLeadingTrivia).line
            print("\(path):\(line): forbidden module dependency \(module)")
        }
    }

    override func visit(_ token: TokenSyntax) -> SyntaxVisitorContinueKind {
        if token.tokenKind == .exclamationMark, let operation = token.parent {
            switch operation.kind {
            case .forceUnwrapExpr, .implicitlyUnwrappedOptionalType:
                check("forced optional", at: operation)
            case .tryExpr, .asExpr, .unresolvedAsExpr, .initializerDecl:
                check("forced conversion or initialization", at: operation)
            default: break
            }
        }
        if token.text == "Any" {
            switch token.tokenKind {
            case .keyword, .identifier: check("Any", at: Syntax(token))
            default: break
            }
        }
        return .visitChildren
    }

    override func visit(_ node: UnsafeExprSyntax) -> SyntaxVisitorContinueKind {
        let expression = Syntax(node)
        if let parent = expression.parent?.parent, parent.is(SequenceExprSyntax.self) {
            record(parent)
        } else {
            record(expression)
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

    override func visit(_ node: ClassDeclSyntax) -> SyntaxVisitorContinueKind {
        checkIsolation(node, node.inheritanceClause)
    }

    override func visit(_ node: StructDeclSyntax) -> SyntaxVisitorContinueKind {
        checkIsolation(node, node.inheritanceClause)
    }

    override func visit(_ node: EnumDeclSyntax) -> SyntaxVisitorContinueKind {
        checkIsolation(node, node.inheritanceClause)
    }

    private func checkIsolation(
        _ type: some NamedDeclSyntax & WithModifiersSyntax & WithAttributesSyntax,
        _ inheritance: InheritanceClauseSyntax?
    ) -> SyntaxVisitorContinueKind {
        let exported = type.modifiers.contains { ["public", "open"].contains($0.name.text) }
        guard exported else { return .visitChildren }
        let isolated = type.attributes.contains {
            $0.as(AttributeSyntax.self)?.attributeName.trimmedDescription == "MainActor"
        }
        let sendable = inheritance?.inheritedTypes.contains {
            ["Sendable", "Swift.Sendable"].contains($0.type.trimmedDescription)
        } == true
        if !isolated && !sendable {
            let line = locations.location(for: type.name.positionAfterSkippingLeadingTrivia).line
            print("\(path):\(line): \(type.name.text) requires explicit Sendable or @MainActor")
        }
        return .visitChildren
    }

    private func scope(of node: Syntax) -> String {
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
        return scope.reversed().joined(separator: ".")
    }

    private func check(_ exception: String, at node: Syntax) {
        let entry = exception + " " + scope(of: node)
        if remaining.remove(entry) == nil {
            let line = locations.location(for: node.positionAfterSkippingLeadingTrivia).line
            print("\(path):\(line): unreviewed \(entry)")
        } else if exception == "@safe" || exception == "@unchecked Sendable" {
            var declaration = node
            while let parent = declaration.parent, !declaration.is(DeclSyntax.self) {
                declaration = parent
            }
            record(declaration)
        }
    }

    private func record(_ node: Syntax) {
        let tokens = node.tokens(viewMode: .sourceAccurate).map { "\($0.text.utf8.count):\($0.text)" }
        operations.append("\(node.kind) \(scope(of: node)) \(tokens.joined())")
        lines.append(locations.location(for: node.positionAfterSkippingLeadingTrivia).line)
    }

    func verifyReview() throws {
        guard !operations.isEmpty || reviewedOperations[path] != nil else { return }
        let data = try JSONEncoder().encode(operations)
        let digest = Data(SHA256.hash(data: data)).base64EncodedString()
        if reviewedOperations[path] != digest {
            print("\(path): unreviewed safety operations at lines \(lines), SHA256 \(digest)")
        }
    }
}

private final class TestInventory: SyntaxVisitor {
    private(set) var cases: [String] = []

    override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
        let suite = suitePath(of: node)
        let name = node.name.text
        let parameters = node.signature.parameterClause.parameters
        if let test = node.attributes.compactMap({ $0.as(AttributeSyntax.self) }).first(where: {
            $0.attributeName.trimmedDescription == "Test"
        }) {
            let labels = parameters.map { $0.firstName.text + ":" }.joined()
            let method = suite + name + "(" + labels + ")"
            if case let .argumentList(arguments) = test.arguments,
               let values = arguments.first(where: { $0.label?.text == "arguments" }) {
                guard let array = values.expression.as(ArrayExprSyntax.self), !array.elements.isEmpty else {
                    print("Missing explicit parameter cases for \(method)")
                    return .skipChildren
                }
                for element in array.elements {
                    cases.append(method + "?value=" + element.expression.trimmedDescription)
                }
            } else {
                cases.append(method)
            }
        } else if name.hasPrefix("test"), parameters.isEmpty, !suite.isEmpty {
            cases.append(suite + name)
        }
        return .skipChildren
    }

    private func suitePath(of node: FunctionDeclSyntax) -> String {
        var parent = node.parent
        while let scope = parent {
            if let type = scope.as(ClassDeclSyntax.self) { return type.name.text + "/" }
            if let type = scope.as(StructDeclSyntax.self) { return type.name.text + "/" }
            if let type = scope.as(ExtensionDeclSyntax.self) { return type.extendedType.trimmedDescription + "/" }
            parent = scope.parent
        }
        return ""
    }
}

private let manifest = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("SwiftSafety.json")
private let reviewedOperations = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: manifest))

private let complete = CommandLine.arguments.dropFirst().first == "--complete"
private let arguments = CommandLine.arguments.dropFirst(complete ? 2 : 1)
private let inventory = arguments.first == "--inventory" ? TestInventory(viewMode: .sourceAccurate) : nil
private let paths = arguments.dropFirst(inventory == nil ? 0 : 2)
if complete {
    for path in Set(reviewed.keys).union(reviewedOperations.keys).subtracting(paths).sorted() {
        print("\(path): missing reviewed source")
    }
}
for path in paths {
    let source = try String(contentsOfFile: path, encoding: .utf8)
    let tree = Parser.parse(source: source)
    if path.hasPrefix("Tests/Unit/") { inventory?.walk(tree) }
    let visitor = ExceptionVisitor(path: path, tree: tree)
    visitor.walk(tree)
    try visitor.verifyReview()
    if complete {
        for entry in visitor.remaining.sorted() {
            print("\(path): unused review \(entry)")
        }
    }
}
if let inventory, let destination = arguments.dropFirst().first {
    try JSONEncoder().encode(inventory.cases.sorted()).write(to: URL(fileURLWithPath: destination))
}
