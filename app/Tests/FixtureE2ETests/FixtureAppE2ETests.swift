import AppKit
import ApplicationServices
import XCTest

/// End-to-end check for the Background-mode path: launch FixtureApp, drive
/// its search field and Search button over the Accessibility API, read the
/// result label, and confirm FixtureApp never became the frontmost app.
final class FixtureAppE2ETests: XCTestCase {
    func testSearchFieldSearchButtonAndResultWithoutActivating() throws {
        guard AXIsProcessTrusted() else {
            throw XCTSkip(
                "Accessibility permission is not granted to the test runner "
                    + "(\(Bundle.main.bundlePath)); grant Accessibility to the terminal/Xcode "
                    + "that runs `swift test` and rerun to exercise the FixtureApp e2e.")
        }

        let binary = try fixtureAppBinary()
        let frontmostBefore = NSWorkspace.shared.frontmostApplication

        let process = Process()
        process.executableURL = binary
        process.arguments = []
        try process.run()
        defer { stop(process) }

        let pid = process.processIdentifier
        let appElement = AXUIElementCreateApplication(pid)
        let window = try waitForWindow(appElement, process: process, timeout: 15)

        // Wait for the controls to exist (the first layout pass can lag launch).
        let deadline = Date().addingTimeInterval(10)
        var field: AXNode?
        var button: AXNode?
        while Date() < deadline {
            let nodes = walk(window)
            field = nodes.first(where: isSearchField)
            button = nodes.first(where: isSearchButton)
            if field != nil, button != nil { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        guard let field else {
            XCTFail("no search field in FixtureApp. AX tree:\n\(dumpTree(window))")
            return
        }
        guard let button else {
            XCTFail("no Search button in FixtureApp. AX tree:\n\(dumpTree(window))")
            return
        }

        // 1. Set the search field to "hello" via kAXValueAttribute.
        var settable: DarwinBoolean = false
        AXUIElementIsAttributeSettable(field.element, kAXValueAttribute as CFString, &settable)
        let setError = AXUIElementSetAttributeValue(
            field.element, kAXValueAttribute as CFString, "hello" as CFString)
        XCTAssertEqual(
            setError, .success,
            "setting kAXValueAttribute on the search field failed (settable=\(settable.boolValue))")
        XCTAssertEqual(
            stringAttribute(field.element, kAXValueAttribute as CFString), "hello",
            "search field value did not change")

        // 2. Press the Search button via kAXPressAction.
        let pressError = AXUIElementPerformAction(button.element, kAXPressAction as CFString)
        XCTAssertEqual(pressError, .success, "kAXPressAction on the Search button failed")

        // 3. The result label updates to "Results for: hello".
        let expected = "Results for: hello"
        let resultDeadline = Date().addingTimeInterval(5)
        var resultText: String?
        while Date() < resultDeadline {
            let nodes = walk(window)
            resultText = nodes.first(where: isResultLabel)?.value
                ?? nodes.first(where: { $0.role == "AXStaticText" && ($0.value?.contains("Results for:") ?? false) })?.value
            if resultText == expected { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        XCTAssertEqual(
            resultText, expected,
            "result label did not update. AX tree:\n\(dumpTree(window))")

        // 4. The app never became frontmost / active.
        Thread.sleep(forTimeInterval: 0.2)
        let frontmostAfter = NSWorkspace.shared.frontmostApplication
        XCTAssertNotEqual(
            frontmostAfter?.processIdentifier, pid,
            "FixtureApp must not become the frontmost app")
        XCTAssertEqual(
            frontmostAfter?.processIdentifier, frontmostBefore?.processIdentifier,
            "the frontmost app must stay unchanged while FixtureApp is driven")
        if let running = NSRunningApplication(processIdentifier: pid) {
            XCTAssertFalse(running.isActive, "FixtureApp must stay in the background")
        }
    }

    // MARK: Process / binary lookup

    private func fixtureAppBinary() throws -> URL {
        let fileManager = FileManager.default
        var candidates: [URL] = []
        if let override = ProcessInfo.processInfo.environment["FIXTURE_APP_BIN"],
            !override.isEmpty
        {
            candidates.append(URL(fileURLWithPath: override))
        }

        // Tests/FixtureE2ETests/FixtureAppE2ETests.swift → app/ package dir.
        let packageDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let buildDir = packageDir.appendingPathComponent(".build")
        candidates.append(buildDir.appendingPathComponent("debug/FixtureApp"))
        candidates.append(buildDir.appendingPathComponent("release/FixtureApp"))
        if let entries = try? fileManager.contentsOfDirectory(at: buildDir, includingPropertiesForKeys: nil) {
            for entry in entries {
                candidates.append(entry.appendingPathComponent("debug/FixtureApp"))
                candidates.append(entry.appendingPathComponent("release/FixtureApp"))
            }
        }

        // Siblings of the test bundle (swift test puts every binary in one dir).
        let bundle = Bundle.main.bundleURL
        candidates.append(bundle.deletingLastPathComponent().appendingPathComponent("FixtureApp"))
        if let plugins = Bundle.main.builtInPlugInsURL {
            candidates.append(plugins.deletingLastPathComponent().appendingPathComponent("FixtureApp"))
        }

        // Relative to the current directory (app/ or the repo root).
        let cwd = URL(fileURLWithPath: fileManager.currentDirectoryPath)
        for dir in [cwd, cwd.appendingPathComponent("app")] {
            candidates.append(dir.appendingPathComponent(".build/debug/FixtureApp"))
            candidates.append(dir.appendingPathComponent(".build/release/FixtureApp"))
        }

        for candidate in candidates where fileManager.isExecutableFile(atPath: candidate.path) {
            return candidate
        }
        XCTFail(
            "FixtureApp binary not found (run `swift build --package-path app` first). Looked in:\n"
                + candidates.map(\.path).joined(separator: "\n"))
        throw FixtureE2EError.binaryNotFound
    }

    private func stop(_ process: Process) {
        guard process.isRunning else { return }
        process.terminate()
        let deadline = Date().addingTimeInterval(2)
        while process.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
        }
        process.waitUntilExit()
    }

    // MARK: AX helpers

    private struct AXNode {
        let element: AXUIElement
        let role: String
        let title: String
        let description: String
        let value: String?
        let identifier: String
        let placeholder: String
        let help: String
    }

    private enum FixtureE2EError: LocalizedError {
        case binaryNotFound
        case noWindow(String)
        case processExited

        var errorDescription: String? {
            switch self {
            case .binaryNotFound: return "FixtureApp binary not found"
            case .noWindow(let message): return message
            case .processExited: return "FixtureApp exited before showing a window"
            }
        }
    }

    private func copyAttribute(_ element: AXUIElement, _ attribute: CFString) -> Any? {
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, attribute, &value)
        guard error == .success else { return nil }
        return value
    }

    private func stringAttribute(_ element: AXUIElement, _ attribute: CFString) -> String? {
        copyAttribute(element, attribute) as? String
    }

    private func stringValue(_ raw: Any?) -> String {
        switch raw {
        case let text as String: return text
        case let number as NSNumber: return number.stringValue
        default: return ""
        }
    }

    private func node(_ element: AXUIElement) -> AXNode {
        AXNode(
            element: element,
            role: stringValue(copyAttribute(element, kAXRoleAttribute as CFString)),
            title: stringValue(copyAttribute(element, kAXTitleAttribute as CFString)),
            description: stringValue(copyAttribute(element, kAXDescriptionAttribute as CFString)),
            value: copyAttribute(element, kAXValueAttribute as CFString).map {
                stringValue($0)
            },
            identifier: stringValue(copyAttribute(element, kAXIdentifierAttribute as CFString)),
            placeholder: stringValue(copyAttribute(element, kAXPlaceholderValueAttribute as CFString)),
            help: stringValue(copyAttribute(element, kAXHelpAttribute as CFString))
        )
    }

    private func walk(_ root: AXUIElement, maxDepth: Int = 12, maxNodes: Int = 500) -> [AXNode] {
        var out: [AXNode] = []
        var queue: [(AXUIElement, Int)] = [(root, 0)]
        var index = 0
        while index < queue.count && out.count < maxNodes {
            let (element, depth) = queue[index]
            index += 1
            out.append(node(element))
            if depth >= maxDepth { continue }
            if let children = copyAttribute(element, kAXChildrenAttribute as CFString) as? [AXUIElement] {
                for child in children {
                    queue.append((child, depth + 1))
                }
            }
        }
        return out
    }

    private func dumpTree(_ root: AXUIElement) -> String {
        walk(root).map { node in
            var parts = [node.role]
            if !node.title.isEmpty { parts.append("title=\(node.title)") }
            if !node.description.isEmpty { parts.append("desc=\(node.description)") }
            if !node.identifier.isEmpty { parts.append("id=\(node.identifier)") }
            if !node.placeholder.isEmpty { parts.append("placeholder=\(node.placeholder)") }
            if let value = node.value, !value.isEmpty { parts.append("value=\(value)") }
            return parts.joined(separator: " ")
        }.joined(separator: "\n")
    }

    private func isSearchField(_ node: AXNode) -> Bool {
        guard node.role == "AXTextField" || node.role == "AXSearchField" else { return false }
        let labels = [node.placeholder, node.description, node.title, node.identifier, node.help]
        return labels.contains { text in
            text.contains("Search field") || text == "searchField"
        }
    }

    private func isSearchButton(_ node: AXNode) -> Bool {
        guard node.role == "AXButton" else { return false }
        return node.title == "Search" || node.description == "Search"
            || node.identifier == "searchButton"
    }

    private func isResultLabel(_ node: AXNode) -> Bool {
        guard node.role == "AXStaticText" || node.role == "AXTextField" else { return false }
        return node.identifier == "resultLabel"
    }

    private func waitForWindow(
        _ appElement: AXUIElement, process: Process, timeout: TimeInterval
    ) throws -> AXUIElement {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !process.isRunning {
                throw FixtureE2EError.processExited
            }
            if let windows = copyAttribute(appElement, kAXWindowsAttribute as CFString)
                as? [AXUIElement], let first = windows.first
            {
                return first
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        throw FixtureE2EError.noWindow(
            "FixtureApp did not expose an AX window within \(Int(timeout))s")
    }
}
