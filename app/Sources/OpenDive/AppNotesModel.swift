import AppKit
import Foundation

/// Per-app notes: short instructions the planner follows in one app only.
/// The brain reads and writes `~/.opendive/app_notes.json` (python/opendive/app_notes.py);
/// this model reads and edits the same file, so Settings > Privacy shows and
/// changes exactly what the planner sees. The limits match the Python side:
/// one line of plain text, at most 200 chars, app names compared by key
/// (case, spaces and a trailing .app/.exe do not matter).
enum AppNotes {
    static let maxNoteChars = 200

    static var fileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".opendive/app_notes.json")
    }

    /// How app names are compared: case, spaces and a trailing .app don't matter.
    static func appKey(_ name: String) -> String {
        var key = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for suffix in [".app", ".exe"] where key.hasSuffix(suffix) {
            key = String(key.dropLast(suffix.count))
        }
        return key.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func load(from url: URL = AppNotes.fileURL) -> [String: String] {
        guard let data = try? Data(contentsOf: url),
            let object = try? JSONSerialization.jsonObject(with: data),
            let dict = object as? [String: Any]
        else { return [:] }
        var out: [String: String] = [:]
        for (key, value) in dict {
            if let text = value as? String { out[key] = text }
        }
        return out
    }

    static func save(_ notes: [String: String], to url: URL = AppNotes.fileURL) throws {
        var data = try JSONSerialization.data(
            withJSONObject: notes, options: [.prettyPrinted, .sortedKeys])
        data.append(Data("\n".utf8))
        try AppPrivateFiles.write(data, to: url)
    }

    /// Validate and store one app's note, replacing any note for the same app key.
    static func setNote(app: String, note: String, at url: URL = AppNotes.fileURL) throws {
        let name = app.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = note.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !text.isEmpty else {
            throw NSError(
                domain: "ai.opendive.appnotes", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "App and note are required."])
        }
        guard !text.contains("\n"), !text.contains("\r"),
            !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        else {
            throw NSError(
                domain: "ai.opendive.appnotes", code: 2,
                userInfo: [NSLocalizedDescriptionKey: "A note is one line of plain text."])
        }
        guard text.count <= maxNoteChars else {
            throw NSError(
                domain: "ai.opendive.appnotes", code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Note longer than \(maxNoteChars) chars."])
        }
        let key = appKey(name)
        var notes = load(from: url).filter { appKey($0.key) != key }
        notes[name] = text
        try save(notes, to: url)
    }

    /// Forget an app's note; true when one was removed.
    @discardableResult
    static func removeNote(app: String, at url: URL = AppNotes.fileURL) throws -> Bool {
        let key = appKey(app)
        let notes = load(from: url)
        let kept = notes.filter { appKey($0.key) != key }
        if kept.count == notes.count { return false }
        try save(kept, to: url)
        return true
    }

    /// The apps Settings offers: the names of the running regular apps as
    /// macOS reports them (localized, the same name the client reports as the
    /// front app), OpenDive itself left out, each name once, sorted.
    static func choices(running: [(name: String?, regular: Bool)], own: String?) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for app in running where app.regular {
            guard let name = app.name?.trimmingCharacters(in: .whitespacesAndNewlines),
                !name.isEmpty, name != own, seen.insert(name.lowercased()).inserted
            else { continue }
            out.append(name)
        }
        return out.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }
}

/// Settings > Privacy's per-app notes list and editor.
final class AppNotesModel: ObservableObject {
    @Published private(set) var notes: [String: String] = [:]
    @Published private(set) var choices: [String] = []
    @Published var error: String?

    let url: URL

    init(url: URL = AppNotes.fileURL) {
        self.url = url
        refresh()
        refreshChoices()
    }

    /// App names in the order Settings shows them.
    var appNames: [String] {
        notes.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    func refresh() {
        notes = AppNotes.load(from: url)
    }

    func refreshChoices() {
        let running = NSWorkspace.shared.runningApplications.map {
            (name: $0.localizedName, regular: $0.activationPolicy == .regular)
        }
        choices = AppNotes.choices(running: running, own: NSRunningApplication.current.localizedName)
    }

    @discardableResult
    func add(app: String, note: String) -> Bool {
        do {
            try AppNotes.setNote(app: app, note: note, at: url)
            refresh()
            error = nil
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    func remove(app: String) {
        do {
            _ = try AppNotes.removeNote(app: app, at: url)
            refresh()
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// The note for an app name, matched by key ("Mail.app" == "mail").
    func note(for app: String) -> String? {
        let key = AppNotes.appKey(app)
        return notes.first { AppNotes.appKey($0.key) == key }?.value
    }
}
