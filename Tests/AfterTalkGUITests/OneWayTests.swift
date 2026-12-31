// OneWayTests.swift
// AfterTalkGUITests

import Foundation
import Testing

/// Reads the app's source and fails when a UI element that has one shared implementation is made
/// some other way. To cover another element, add a row to `rules` and to the table in CLAUDE.md
/// under "One way to make each UI element".
@Suite("One way to make each UI element")
struct OneWayTests {
    struct Rule: CustomTestStringConvertible, Sendable {
        let element: String
        /// Text that must not appear in the source.
        let banned: [String]
        /// Files that implement the element and so may contain the banned text.
        let allowedFiles: Set<String>
        let useInstead: String

        var testDescription: String { element }
    }

    static let rules = [
        Rule(
            element: "Tooltip",
            banned: [
                "BeginTooltip", "BeginItemTooltip", "SetTooltip(", "SetTooltipV", "SetItemTooltip",
                "enqueueTooltip", "func drawTooltip", "func drawPlatinumTooltip",
            ],
            // NativeWindowManager opens the OS window that Tooltip draws in.
            allowedFiles: ["Tooltip.swift", "NativeWindowManager.swift"],
            useInstead: "the .tooltip(_:) modifier, or Tooltip.show(_:at:) for something drawn on a Canvas"
        ),
    ]

    private static let sources: [(path: String, text: String)] = {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return ["Sources/AfterTalkGUI", "Packages/SwiftImGui/Sources/SwiftImGui"].flatMap { folder in
            let base = root.appendingPathComponent(folder).path
            let paths = (try? FileManager.default.subpathsOfDirectory(atPath: base)) ?? []
            return paths.filter { $0.hasSuffix(".swift") }.compactMap { path in
                (try? String(contentsOfFile: "\(base)/\(path)", encoding: .utf8)).map { ("\(folder)/\(path)", $0) }
            }
        }
    }()

    @Test("Only the shared implementation makes it", arguments: rules)
    func onlySharedImplementation(rule: Rule) {
        #expect(Self.sources.count > 100, "The source files were not found")
        for source in Self.sources where !rule.allowedFiles.contains((source.path as NSString).lastPathComponent) {
            for text in rule.banned where source.text.contains(text) {
                Issue.record("\(source.path) contains \"\(text)\". Use \(rule.useInstead).")
            }
        }
    }
}
