import Foundation

/// Tiny append-only log for diagnosing the app: ~/.opendive/app.log
///
/// The path can be moved for tests and dev runs: an absolute `OPENDIVE_LOG_FILE`
/// wins, and a process running under XCTest writes to its own temporary file so
/// `swift test` never appends to the user's real log.
enum AppLog {
    static let overrideKey = "OPENDIVE_LOG_FILE"
    static let xctestMarkerKey = "XCTestConfigurationFilePath"

    private static let queue = DispatchQueue(label: "ai.opendive.log")
    private static let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    static var fileURL: URL {
        resolveFileURL(
            environment: ProcessInfo.processInfo.environment,
            isTesting: isRunningUnderXCTest,
            home: FileManager.default.homeDirectoryForCurrentUser,
            temporaryDirectory: URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true),
            processID: ProcessInfo.processInfo.processIdentifier)
    }

    /// True when this process is an XCTest run: the runner sets
    /// `XCTestConfigurationFilePath`, and the test framework is linked in.
    static var isRunningUnderXCTest: Bool {
        isTestEnvironment(
            environment: ProcessInfo.processInfo.environment,
            hasXCTestClass: NSClassFromString("XCTestCase") != nil)
    }

    /// The test-run signals, on their own so every branch can be exercised.
    static func isTestEnvironment(environment: [String: String], hasXCTestClass: Bool) -> Bool {
        environment[xctestMarkerKey] != nil || hasXCTestClass
    }

    /// The pure path choice: `OPENDIVE_LOG_FILE` when it is an absolute path,
    /// else a per-process file in the temporary directory under XCTest, else
    /// the real log in the user's home folder.
    static func resolveFileURL(
        environment: [String: String],
        isTesting: Bool,
        home: URL,
        temporaryDirectory: URL,
        processID: Int32
    ) -> URL {
        if let override = environment[overrideKey], override.hasPrefix("/") {
            return URL(fileURLWithPath: override)
        }
        if isTesting {
            return temporaryDirectory.appendingPathComponent("opendive-test-app-\(processID).log")
        }
        return home.appendingPathComponent(".opendive/app.log")
    }

    static func log(_ message: String) {
        let line = "\(formatter.string(from: Date())) \(message)\n"
        queue.async {
            let url = fileURL
            AppPrivateFiles.prepareDirectory(url.deletingLastPathComponent())
            AppPrivateFiles.prepareFile(url)
            guard let data = line.data(using: .utf8) else { return }
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? AppPrivateFiles.write(data, to: url)
            }
            try? FileManager.default.setAttributes(
                [.posixPermissions: AppPrivateFiles.filePermissions], ofItemAtPath: url.path)
            // keep it small
            if let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? Int,
               size > 512_000,
               let text = try? String(contentsOf: url, encoding: .utf8) {
                let keep = String(text.suffix(200_000))
                try? AppPrivateFiles.write(keep, to: url)
            }
        }
    }
}
