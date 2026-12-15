import Foundation
import SwiftParser
import SwiftSyntax

private let reviewed: [String: Set<String>] = [
    "Platform/Accessibility/AXWindowAccess.swift": ["@unchecked Sendable struct AXElementKey"],
    "Platform/CoreGraphics/WindowSpaceReaders.swift": ["nonisolated(unsafe) enum SpaceNativeReader.let library"],
    "Tests/Unit/AppsMenuViewTests.swift": [
        "@unchecked Sendable class AppsMenuViewTests.class RunningFixture",
        "@unchecked Sendable class AppsMenuViewTests.class CountedNotifications"
    ],
    "Tests/Unit/InventoryLifecycleTests.swift": ["@unchecked Sendable class FamilyRunningApplication"]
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

    override func visit(_ node: AttributeSyntax) -> SyntaxVisitorContinueKind {
        switch node.attributeName.trimmedDescription {
        case "unchecked":
            let type = node.parent?.parent?.as(AttributedTypeSyntax.self)?.baseType.trimmedDescription
            check("@unchecked " + (type ?? "unknown"), at: Syntax(node))
        case "preconcurrency":
            check("@preconcurrency", at: Syntax(node))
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
    guard ["unchecked", "nonisolated", "preconcurrency", "diagnose"].contains(where: source.contains) else { continue }
    let tree = Parser.parse(source: source)
    ExceptionVisitor(path: path, tree: tree).walk(tree)
}
