import Foundation

/// File-system privacy for what the app writes under `~/.opendive`:
/// the folder is 0700 and its files (app.log, app_status.json, memory.txt,
/// app_notes.json, ...) are 0600.
///
/// The app's own folder is tightened when it already exists (an older install
/// may have left it 0755); shared folders such as the temp directory used by
/// XCTest are never changed.
enum AppPrivateFiles {
    static let directoryPermissions: NSNumber = 0o700
    static let filePermissions: NSNumber = 0o600

    /// Create `url` as a directory and make sure the app's own `~/.opendive`
    /// folder is 0700.
    static func prepareDirectory(_ url: URL, fm: FileManager = .default) {
        if !fm.fileExists(atPath: url.path) {
            try? fm.createDirectory(
                at: url, withIntermediateDirectories: true,
                attributes: [.posixPermissions: directoryPermissions])
        }
        if url.lastPathComponent == ".opendive" {
            try? fm.setAttributes(
                [.posixPermissions: directoryPermissions], ofItemAtPath: url.path)
        }
    }

    /// Create the file (0600) when missing so no default-umask window exists,
    /// then make sure an existing file is 0600 too.
    static func prepareFile(_ url: URL, fm: FileManager = .default) {
        prepareDirectory(url.deletingLastPathComponent(), fm: fm)
        if !fm.fileExists(atPath: url.path) {
            fm.createFile(
                atPath: url.path, contents: Data(),
                attributes: [.posixPermissions: filePermissions])
        }
        try? fm.setAttributes([.posixPermissions: filePermissions], ofItemAtPath: url.path)
    }

    /// Write `data` atomically and leave the file 0600.
    static func write(_ data: Data, to url: URL, fm: FileManager = .default) throws {
        prepareDirectory(url.deletingLastPathComponent(), fm: fm)
        try data.write(to: url, options: .atomic)
        try? fm.setAttributes([.posixPermissions: filePermissions], ofItemAtPath: url.path)
    }

    /// Write `text` (UTF-8) atomically and leave the file 0600.
    static func write(_ text: String, to url: URL, fm: FileManager = .default) throws {
        try write(Data(text.utf8), to: url, fm: fm)
    }
}
