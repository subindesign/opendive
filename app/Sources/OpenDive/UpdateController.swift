import AppKit
import Combine
import Foundation
import Security

// MARK: - Pure update logic (no UI, no network)
//
// Update checks and progress parsing use `python -m opendive.updates
// check|download --json --current X [--progress]` (see python/opendive/updates.py).
// Everything in this section is a pure function so it can be reasoned about and
// exercised without a brain, a network or a window.

enum ODUpdate {
    // MARK: Versions

    /// MAJOR.MINOR.PATCH, nothing else (no `v`, no suffix).
    struct Version: Comparable, Equatable, Sendable, CustomStringConvertible {
        let major: Int, minor: Int, patch: Int

        init?(_ text: String) {
            let parts = text.trimmingCharacters(in: .whitespaces).split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count == 3 else { return nil }
            var nums: [Int] = []
            for p in parts {
                guard !p.isEmpty, p.count <= 6, p.allSatisfy(\.isASCII), p.allSatisfy(\.isNumber),
                    p == "0" || !p.hasPrefix("0"), let n = Int(p)
                else { return nil }
                nums.append(n)
            }
            (major, minor, patch) = (nums[0], nums[1], nums[2])
        }

        static func < (a: Version, b: Version) -> Bool {
            (a.major, a.minor, a.patch) < (b.major, b.minor, b.patch)
        }

        var description: String { "\(major).\(minor).\(patch)" }
    }

    /// True only for a strictly newer, well-formed version: never a downgrade
    /// or a reinstall of the same one.
    static func isNewer(_ candidate: String, than current: String) -> Bool {
        guard let c = Version(candidate), let cur = Version(current) else { return false }
        return c > cur
    }

    // MARK: The updater's answer

    struct Asset: Codable, Equatable, Sendable {
        var name: String
        var size: Int64
        var sha256: String?
        var teamID: String?
        enum CodingKeys: String, CodingKey { case name, size, sha256, teamID = "team_id" }
    }

    /// A verified newer release (from `check`), or a verified file on disk (from `download`).
    struct Offer: Equatable, Sendable {
        var current: String
        var version: String
        var tag: String
        var notes: String?
        var notesURL: URL?
        var releasesURL: URL?
        var asset: Asset
        var path: String?
    }

    enum Outcome: Equatable, Sendable {
        case available(Offer)
        case downloaded(Offer)
        case upToDate(String)
        case failed(String, releases: URL?)
    }

    struct Raw: Decodable {
        var status: String
        var current: String?
        var version: String?
        var tag: String?
        var notes: String?
        var notes_url: String?
        var releases_url: String?
        var asset: Asset?
        var path: String?
        var error: String?
    }

    static let unreadable = "OpenDive could not read the update check's answer. Try again later."

    /// Parse the one JSON object the updater prints. Any surprise is a plain
    /// failure, and an offer that is not strictly newer than `current` is
    /// refused here too.
    static func parse(_ data: Data, current: String) -> Outcome {
        let line = String(decoding: data, as: UTF8.self).split(separator: "\n").last { $0.hasPrefix("{") }
        guard let line, let raw = try? JSONDecoder().decode(Raw.self, from: Data(line.utf8)) else {
            return .failed(unreadable, releases: nil)
        }
        let releases = raw.releases_url.flatMap(URL.init(string:))
        switch raw.status {
        case "up_to_date": return .upToDate("OpenDive \(current) is up to date.")
        case "error": return .failed(raw.error ?? unreadable, releases: releases)
        case "available", "downloaded":
            guard let v = raw.version, let tag = raw.tag, let asset = raw.asset, tag == "v" + v,
                asset.size > 0, !asset.name.isEmpty
            else { return .failed(unreadable, releases: releases) }
            guard isNewer(v, than: current) else {
                return .failed("The update would not be newer than \(current), so it was refused.", releases: releases)
            }
            let offer = Offer(
                current: current, version: v, tag: tag, notes: raw.notes,
                notesURL: raw.notes_url.flatMap(URL.init(string:)), releasesURL: releases,
                asset: asset, path: raw.path)
            if raw.status == "available" { return .available(offer) }
            guard let p = raw.path, p.hasPrefix("/") else { return .failed(unreadable, releases: releases) }
            return .downloaded(offer)
        default:
            return .failed(unreadable, releases: releases)
        }
    }

    /// Download progress line on stderr: {"progress": N, "total": M}.
    static func progress(_ line: String) -> (done: Int64, total: Int64)? {
        struct P: Decodable { var progress: Int64; var total: Int64 }
        guard let p = try? JSONDecoder().decode(P.self, from: Data(line.utf8)), p.total > 0 else { return nil }
        return (p.progress, p.total)
    }

    /// Whole percent 0…100 for the menu title.
    static func percent(done: Int64, total: Int64) -> Int {
        guard total > 0 else { return 0 }
        return max(0, min(100, Int(done * 100 / total)))
    }

    // MARK: Commands (`python -m opendive.updates …`)

    static let module = ["-m", "opendive.updates"]

    static func checkArguments(current: String) -> [String] {
        module + ["check", "--json", "--current", current]
    }

    static func downloadArguments(current: String, to dir: String) -> [String] {
        module + ["download", "--json", "--progress", "--current", current, "--to", dir]
    }

    // MARK: When to check and when to install

    enum Trigger: Equatable, Sendable {
        case user  // "Check for Updates…"
        case daily  // Settings > General > Startup, off by default
    }

    /// Whether the daily check should ask GitHub now. Off (the default):
    /// never. On: at most once a day. A user click always checks.
    static func shouldCheck(_ trigger: Trigger, dailyOptIn: Bool, lastCheck: Date?, now: Date = Date()) -> Bool {
        switch trigger {
        case .user: return true
        case .daily:
            guard dailyOptIn else { return false }
            guard let last = lastCheck else { return true }
            return now.timeIntervalSince(last) >= 24 * 3600 || now < last
        }
    }

    /// What the app does with a check's answer. The daily check only tells
    /// the user; it never downloads on its own.
    enum Next: Equatable, Sendable {
        case askToDownload
        case notifyOnly
        case tellUser(String)
        case stayQuiet
    }

    static func next(after outcome: Outcome, trigger: Trigger) -> Next {
        switch (outcome, trigger) {
        case (.available, .user): return .askToDownload
        case (.available, .daily): return .notifyOnly
        case (.upToDate(let m), .user), (.failed(let m, _), .user):
            return .tellUser(m)
        case (.downloaded, _): return .askToDownload
        default: return .stayQuiet
        }
    }

    enum InstallGate: Equatable, Sendable {
        case ready
        case waitForTask(String)
    }

    static let stopTaskFirst = "Stop the current task first. OpenDive restarts to install the update."

    /// Restarting stops the brain and the session: never while a task runs.
    static func installGate(taskRunning: Bool) -> InstallGate {
        taskRunning ? .waitForTask(stopTaskFirst) : .ready
    }

    /// The one-line reason the app cannot install in place: macOS runs
    /// quarantined apps from a read-only AppTranslocation copy.
    static func translocationMessage(appPath: String) -> String? {
        guard appPath.contains("/AppTranslocation/") else { return nil }
        return "macOS is running OpenDive from a temporary copy. Move OpenDive to Applications, open it "
            + "from there, then check again."
    }

    /// "12.3 MB" for the alert's informative text.
    static func sizeText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    /// The menu-bar/status-menu item's title for each phase.
    static func menuTitle(_ phase: UpdateController.Phase) -> String {
        switch phase {
        case .idle: return "Check for Updates…"
        case .checking: return "Checking for Updates…"
        case .available(let o): return "Download OpenDive \(o.version)…"
        case .downloading(let o, let pct): return "Downloading OpenDive \(o.version)… \(pct)%"
        case .ready(let o, _): return "Restart to Install OpenDive \(o.version)…"
        case .installing: return "Installing…"
        }
    }

    static func menuEnabled(_ phase: UpdateController.Phase) -> Bool {
        switch phase {
        case .checking, .downloading, .installing: return false
        default: return true
        }
    }
}

// MARK: - Installer: stage, verify, swap, roll back

/// Install: stage the
/// verified DMG's app next to the running one, check its code signature, swap
/// the bundle keeping the old one, and go back if the new brain fails twice.
/// The updater has already proved the DMG (SHA-256).
enum UpdateInstall {
    /// `path` resolved (symlinks and `..` included) when it is a file inside
    /// `dir`; nil for anything outside. The updater child's JSON names the
    /// downloaded DMG, which is staged and then deleted — neither may touch a
    /// path outside the app's own Updates folder.
    static func confinedPath(_ path: String, in dir: URL) -> URL? {
        guard path.hasPrefix("/") else { return nil }
        let resolved = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
        let root = dir.standardizedFileURL.resolvingSymlinksInPath()
        let rootPath = root.path.hasSuffix("/") ? root.path : root.path + "/"
        guard resolved.path != root.path, resolved.path.hasPrefix(rootPath) else { return nil }
        return resolved
    }

    // MARK: Code signatures

    struct Signature: Equatable, Sendable {
        var valid: Bool
        var teamID: String?
        var adhoc: Bool
        var identifier: String?
        init(valid: Bool, teamID: String?, adhoc: Bool, identifier: String? = nil) {
            self.valid = valid
            self.teamID = teamID
            self.adhoc = adhoc
            self.identifier = identifier
        }
        static let unsigned = Signature(valid: false, teamID: nil, adhoc: false)
    }

    /// Reads a bundle's signature. Tests inject a fake.
    protocol SignatureChecking {
        /// `team`: when given, `valid` is true only if the signature also
        /// chains to Apple as a Developer ID certificate of that team.
        func signature(of bundle: URL, team: String?) -> Signature
    }

    /// The designated requirement for "Developer ID Application, this team".
    /// nil for anything that is not a 10-character team ID, so nothing can be
    /// injected into the requirement text.
    static func developerIDRequirement(team: String) -> String? {
        guard team.count == 10, team.allSatisfy({ $0.isASCII && ($0.isUppercase || $0.isNumber) }) else { return nil }
        return "anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] "
            + "and certificate leaf[subject.OU] = \"\(team)\""
    }

    /// The real checker: SecStaticCodeCheckValidity (strict, every
    /// architecture, nested code, and the Developer ID requirement when a
    /// team is given), then the team ID and ad-hoc flag.
    struct SecSignatureChecker: SignatureChecking {
        func signature(of bundle: URL, team: String?) -> Signature {
            var code: SecStaticCode?
            guard SecStaticCodeCreateWithPath(bundle as CFURL, [], &code) == errSecSuccess, let code else { return .unsigned }
            var requirement: SecRequirement?
            if let team {
                guard let text = UpdateInstall.developerIDRequirement(team: team),
                    SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess
                else { return .unsigned }
            }
            let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
            let valid = SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess
            var info: CFDictionary?
            guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
                let dict = info as? [String: Any]
            else { return Signature(valid: false, teamID: nil, adhoc: false) }
            let team = dict[kSecCodeInfoTeamIdentifier as String] as? String
            let codeFlags = (dict[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value ?? 0
            let adhoc = codeFlags & SecCodeSignatureFlags.adhoc.rawValue != 0
            return Signature(
                valid: valid, teamID: team, adhoc: adhoc,
                identifier: dict[kSecCodeInfoIdentifier as String] as? String)
        }
    }

    enum Trust: Equatable, Sendable {
        /// `note`: what the user should know (ad-hoc builds: not notarized,
        /// permissions asked again).
        case accept(note: String?)
        case refuse(String)
    }

    static let adhocNote =
        "This build is not notarized. OpenDive checked the download's SHA-256 and the app's code signature "
        + "instead. After the restart, macOS will ask you to allow Screen Recording, Accessibility and "
        + "Microphone again."

    static let runningBroken = "Your installed OpenDive's signature does not verify; reinstall from the releases page."

    /// A running Developer ID build accepts only the same team ID; a running
    /// ad-hoc build relies on the SHA-256 plus its own valid signature and
    /// says so.
    static func trust(running: Signature, candidate: Signature, manifestTeamID: String?) -> Trust {
        guard running.valid else { return .refuse(runningBroken) }
        guard candidate.valid else {
            return .refuse("The downloaded app's code signature is broken, so it was not installed.")
        }
        if let team = running.teamID, !team.isEmpty, !running.adhoc {
            guard candidate.teamID == team, !candidate.adhoc else {
                return .refuse(
                    "The downloaded app is signed by a different developer (\(candidate.teamID ?? "none")), "
                        + "so it was not installed.")
            }
            if let manifestTeamID, manifestTeamID != team {
                return .refuse(
                    "The download names another developer (\(manifestTeamID)), so the update was not installed.")
            }
            return .accept(note: nil)
        }
        return .accept(note: adhocNote)
    }

    // MARK: Disk images

    protocol DiskImageMounting {
        /// Returns the image's disk device (/dev/diskN) when known, for detach.
        func attach(_ dmg: URL, at mountPoint: URL) throws -> String?
        func detach(_ mountPoint: URL, device: String?)
    }

    /// hdiutil, read-only, not shown in Finder, nothing opened. Detaches by
    /// device, so an image whose volume is already unmounted is released too.
    struct Hdiutil: DiskImageMounting {
        func attach(_ dmg: URL, at mountPoint: URL) throws -> String? {
            let (status, out) = Self.run([
                "attach", "-nobrowse", "-readonly", "-noautoopen", "-plist",
                "-mountpoint", mountPoint.path, dmg.path,
            ])
            if status != 0 { throw Failure("The downloaded disk image could not be opened (hdiutil \(status)).") }
            return Self.wholeDisk(plist: out)
        }
        func detach(_ mountPoint: URL, device: String?) {
            let target = device ?? mountPoint.path
            if Self.run(["detach", target, "-quiet"]).0 != 0 {
                _ = Self.run(["detach", target, "-force", "-quiet"])
            }
        }
        /// The whole-disk entry (/dev/disk7, not /dev/disk7s1) in `hdiutil attach -plist` output.
        static func wholeDisk(plist: Data) -> String? {
            guard let root = try? PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any],
                let entities = root["system-entities"] as? [[String: Any]]
            else { return nil }
            return entities.compactMap { $0["dev-entry"] as? String }
                .filter { $0.hasPrefix("/dev/disk") }.min { $0.count < $1.count }
        }
        static func run(_ args: [String]) -> (Int32, Data) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
            p.arguments = args
            let out = Pipe()
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            do { try p.run() } catch { return (-1, Data()) }
            let data = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            return (p.terminationStatus, data)
        }
    }

    struct Failure: Error, Equatable, CustomStringConvertible {
        let message: String
        init(_ message: String) { self.message = message }
        var description: String { message }
    }

    // MARK: State kept across the restart

    /// profile/update-state.json: what was installed over what, and how the
    /// new build's brain has done since.
    struct State: Codable, Equatable, Sendable {
        var fromVersion: String
        var toVersion: String
        var appPath: String
        var previousPath: String
        var launches = 0
        var brainFailures = 0
        var healthy = false
    }

    enum Health: Equatable, Sendable {
        case nothingPending
        case confirmed
        case watching(failures: Int)
        /// The new build's brain failed twice in a row: offer to go back.
        case offerRollback(to: String)
    }

    static let failuresBeforeRollback = 2
}

/// Stages, installs and rolls back. `profile` is the app's own folder
/// (~/Library/Application Support/OpenDive, or a test folder): the DMG mount
/// point, the previous app and the state live there.
final class UpdateInstaller {
    let profile: URL
    var signatures: UpdateInstall.SignatureChecking
    var mounter: UpdateInstall.DiskImageMounting
    let fm = FileManager.default

    init(
        profile: URL, signatures: UpdateInstall.SignatureChecking = UpdateInstall.SecSignatureChecker(),
        mounter: UpdateInstall.DiskImageMounting = UpdateInstall.Hdiutil()
    ) {
        self.profile = profile
        self.signatures = signatures
        self.mounter = mounter
    }

    var updatesDir: URL { profile.appendingPathComponent("Updates") }
    var previousApp: URL { profile.appendingPathComponent("OpenDive-previous.app") }
    var stateURL: URL { profile.appendingPathComponent("update-state.json") }
    static func stagedApp(next running: URL) -> URL {
        running.deletingLastPathComponent().appendingPathComponent(".OpenDive-update.app")
    }

    struct Staged: Equatable {
        var app: URL
        var version: String
        /// Shown in the "Restart and install?" dialog.
        var note: String?
        var manifestTeamID: String?
    }

    func prepareProfile() throws {
        try fm.createDirectory(at: updatesDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    static func bundleInfo(_ app: URL) -> (id: String?, version: String?) {
        guard let d = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")) else { return (nil, nil) }
        return (d["CFBundleIdentifier"] as? String, d["CFBundleShortVersionString"] as? String)
    }

    /// Mount the DMG read-only, copy its OpenDive.app next to the running app
    /// as .OpenDive-update.app, detach, then check the copy: same bundle id,
    /// the version the check promised, a signature we trust.
    func stage(dmg: URL, runningApp: URL, expectedVersion: String, manifestTeamID: String?) throws -> Staged {
        try prepareProfile()
        let mount = updatesDir.appendingPathComponent("mount-\(UUID().uuidString.prefix(8))")
        try fm.createDirectory(at: mount, withIntermediateDirectories: true)
        let staged = Self.stagedApp(next: runningApp)
        if fm.fileExists(atPath: staged.path) { try fm.removeItem(at: staged) }
        do {
            let device = try mounter.attach(dmg, at: mount)
            defer {
                mounter.detach(mount, device: device)
                try? fm.removeItem(at: mount)
            }
            let source = mount.appendingPathComponent("OpenDive.app")
            // attributesOfItem does not follow a final symlink (lstat): a link
            // named OpenDive.app pointing anywhere else is refused, not copied.
            guard let type = (try? fm.attributesOfItem(atPath: source.path))?[.type] as? FileAttributeType else {
                throw UpdateInstall.Failure("The disk image has no OpenDive.app, so nothing was installed.")
            }
            guard type == .typeDirectory else {
                throw UpdateInstall.Failure("The disk image's OpenDive.app is a link or a file, not an app, so nothing was installed.")
            }
            try fm.copyItem(at: source, to: staged)
        } catch let f as UpdateInstall.Failure {
            try? fm.removeItem(at: mount)
            throw f
        } catch {
            try? fm.removeItem(at: staged)
            throw UpdateInstall.Failure("Could not copy the new version next to OpenDive: \(error.localizedDescription)")
        }
        do {
            try check(
                staged: staged, runningApp: runningApp, expectedVersion: expectedVersion,
                manifestTeamID: manifestTeamID)
        } catch {
            try? fm.removeItem(at: staged)
            throw error
        }
        let (running, candidate) = signaturePair(runningApp: runningApp, staged: staged)
        let note: String?
        if case .accept(let n) = UpdateInstall.trust(
            running: running, candidate: candidate, manifestTeamID: manifestTeamID)
        { note = n } else { note = nil }
        return Staged(app: staged, version: expectedVersion, note: note, manifestTeamID: manifestTeamID)
    }

    func check(staged: URL, runningApp: URL, expectedVersion: String, manifestTeamID: String?) throws {
        let new = Self.bundleInfo(staged), old = Self.bundleInfo(runningApp)
        guard let id = new.id, id == old.id else {
            throw UpdateInstall.Failure("The downloaded app is not OpenDive (\(new.id ?? "no bundle id")), so it was not installed.")
        }
        guard new.version == expectedVersion else {
            throw UpdateInstall.Failure("The downloaded app is version \(new.version ?? "?"), not \(expectedVersion), so it was not installed.")
        }
        if let current = old.version, !ODUpdate.isNewer(expectedVersion, than: current) {
            throw UpdateInstall.Failure("The update would go back to an older version, so it was not installed.")
        }
        let (running, candidate) = signaturePair(runningApp: runningApp, staged: staged)
        switch UpdateInstall.trust(running: running, candidate: candidate, manifestTeamID: manifestTeamID) {
        case .accept: return
        case .refuse(let why): throw UpdateInstall.Failure(why)
        }
    }

    /// The running app counts as a Developer ID build of team T only when its
    /// own signature satisfies the Apple-anchored requirement for T; then the
    /// candidate must satisfy that same requirement.
    func signaturePair(runningApp: URL, staged: URL) -> (UpdateInstall.Signature, UpdateInstall.Signature) {
        var running = signatures.signature(of: runningApp, team: nil)
        if let team = running.teamID, !running.adhoc, !signatures.signature(of: runningApp, team: team).valid {
            running.teamID = nil
        }
        guard let team = running.adhoc ? nil : running.teamID else {
            return (running, signatures.signature(of: staged, team: nil))
        }
        let anchored = signatures.signature(of: staged, team: team)
        if anchored.valid { return (running, anchored) }
        var plain = signatures.signature(of: staged, team: nil)
        if plain.teamID == team { plain.valid = false }
        return (running, plain)
    }

    /// Swap the bundle in place (FileManager.replaceItemAt, same folder, same
    /// name), keep the old one as OpenDive-previous.app in the profile, and
    /// record the state the new build reads on launch.
    @discardableResult
    func install(_ staged: Staged, runningApp: URL) throws -> UpdateInstall.State {
        try prepareProfile()
        let fromVersion = Self.bundleInfo(runningApp).version ?? "?"
        // Check again right before the swap: the staged copy sat on disk.
        try check(
            staged: staged.app, runningApp: runningApp, expectedVersion: staged.version,
            manifestTeamID: staged.manifestTeamID)
        if fm.fileExists(atPath: previousApp.path) { try fm.removeItem(at: previousApp) }
        let backupName = ".OpenDive-previous.app"
        let backup = runningApp.deletingLastPathComponent().appendingPathComponent(backupName)
        if fm.fileExists(atPath: backup.path) { try fm.removeItem(at: backup) }
        do {
            _ = try fm.replaceItemAt(
                runningApp, withItemAt: staged.app, backupItemName: backupName,
                options: [.withoutDeletingBackupItem])
        } catch {
            throw UpdateInstall.Failure("Could not replace OpenDive (\(error.localizedDescription)). Nothing was changed.")
        }
        if fm.fileExists(atPath: backup.path) { try fm.moveItem(at: backup, to: previousApp) }
        let state = UpdateInstall.State(
            fromVersion: fromVersion, toVersion: staged.version, appPath: runningApp.path,
            previousPath: previousApp.path)
        try save(state)
        return state
    }

    func load() -> UpdateInstall.State? {
        guard let d = try? Data(contentsOf: stateURL) else { return nil }
        return try? JSONDecoder().decode(UpdateInstall.State.self, from: d)
    }

    func save(_ s: UpdateInstall.State) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(s).write(to: stateURL, options: .atomic)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stateURL.path)
    }

    /// The launch marker: the new build counts its launches.
    func recordLaunch(version: String) {
        guard var s = load(), s.toVersion == version, !s.healthy else { return }
        s.launches += 1
        try? save(s)
    }

    /// The brain's health after an update: one good start confirms it; two
    /// failures in a row offer the previous version. Builds that were not
    /// just installed by the updater are left alone.
    func recordBrain(ok: Bool, version: String) -> UpdateInstall.Health {
        guard var s = load(), s.toVersion == version else { return .nothingPending }
        if s.healthy { return .confirmed }
        if ok {
            s.healthy = true
            s.brainFailures = 0
            try? save(s)
            return .confirmed
        }
        s.brainFailures += 1
        try? save(s)
        guard s.brainFailures >= UpdateInstall.failuresBeforeRollback,
            fm.fileExists(atPath: s.previousPath)
        else { return .watching(failures: s.brainFailures) }
        return .offerRollback(to: s.fromVersion)
    }

    var rollbackVersion: String? {
        guard let s = load(), !s.healthy, s.brainFailures >= UpdateInstall.failuresBeforeRollback,
            fm.fileExists(atPath: s.previousPath)
        else { return nil }
        return s.fromVersion
    }

    /// Go back: swap OpenDive-previous.app into the app's place. The failed
    /// build is deleted and the state cleared.
    func rollback(runningApp: URL) throws {
        guard let s = load(), fm.fileExists(atPath: s.previousPath) else {
            throw UpdateInstall.Failure("The previous version is no longer on this Mac.")
        }
        let previous = URL(fileURLWithPath: s.previousPath)
        let staged = Self.stagedApp(next: runningApp)
        if fm.fileExists(atPath: staged.path) { try fm.removeItem(at: staged) }
        try fm.copyItem(at: previous, to: staged)
        do {
            _ = try fm.replaceItemAt(runningApp, withItemAt: staged)
        } catch {
            try? fm.removeItem(at: staged)
            throw UpdateInstall.Failure("Could not go back (\(error.localizedDescription)). Nothing was changed.")
        }
        try? fm.removeItem(at: previous)
        try? fm.removeItem(at: stateURL)
    }

    /// Remove a downloaded DMG and any staged copy (after an install or "Later").
    func cleanDownloads(runningApp: URL) {
        try? fm.removeItem(at: updatesDir)
        try? fm.removeItem(at: Self.stagedApp(next: runningApp))
    }
}

// MARK: - The controller

/// "Check for Updates…" and the opt-in daily check.
///
/// Flow: check (one GET, in the brain), then "OpenDive X is available (you
/// have Y). Download?", download with progress in the menu (the updater
/// requires the published SHA-256), stage and check the code signature, then
/// "Ready. Restart and install?". Two confirmations; never during a task.
/// Nothing runs until the user clicks or turns the daily check on.
final class UpdateController: NSObject, ObservableObject {
    enum Phase: Equatable {
        case idle
        case checking
        case available(ODUpdate.Offer)
        case downloading(ODUpdate.Offer, percent: Int)
        case ready(ODUpdate.Offer, UpdateInstaller.Staged)
        case installing
    }

    /// The menu item the app delegate keeps current (title, enabled, action).
    @Published private(set) var phase: Phase = .idle
    /// "Check for updates once a day" (UserDefaults `opendive.updateDaily`,
    /// default off). Read straight from the defaults so a Settings toggle
    /// (`@AppStorage(UpdateController.dailyKey)`) takes effect at once.
    var dailyOptIn: Bool {
        get { defaults.bool(forKey: Self.dailyKey) }
        set {
            defaults.set(newValue, forKey: Self.dailyKey)
            changed()
        }
    }
    /// The version the previous build can be restored to, once two brain
    /// starts in a row failed after an update (drives the "Go back…" item).
    @Published private(set) var rollbackVersion: String?

    static let dailyKey = "opendive.updateDaily"
    static let lastCheckKey = "opendive.updateLastCheck"
    /// The popover notice ("OpenDive X is available (you have Y)."): set by a
    /// daily check when no BrainModel is attached, cleared by Download/Later.
    static let noticeKey = "opendive.updateNotice"
    /// Called on the main thread whenever the phase or the menu text changes.
    var changed: () -> Void = {}

    /// The brain model, when attached: the daily check sets its `update`
    /// banner (the popover notice), brain start results feed rollback, and a
    /// task/confirm/mic blocks a restart.
    weak var model: BrainModel?
    /// Overrides `taskRunning(model:)` in tests.
    var gateOverride: Bool?

    let appURL: URL
    let current: String
    let installer: UpdateInstaller
    private let defaults: UserDefaults
    private let work = DispatchQueue(label: "ai.opendive.update")
    private var timer: Timer?
    private var connectionSink: AnyCancellable?
    private var lastConnection: BrainConnection = .idle
    private var rollbackPrompted = false

    /// The app's own folder for staging; a dev or test run sets
    /// OPENDIVE_UPDATE_PROFILE so it never touches the real one.
    static var profile: URL {
        if let p = ProcessInfo.processInfo.environment["OPENDIVE_UPDATE_PROFILE"], p.hasPrefix("/") {
            return URL(fileURLWithPath: p)
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("OpenDive")
    }

    init(
        model: BrainModel? = nil,
        appURL: URL = Bundle.main.bundleURL,
        current: String = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.0.0",
        defaults: UserDefaults = .standard,
        installer: UpdateInstaller? = nil
    ) {
        self.model = model
        self.appURL = appURL
        self.current = current
        self.defaults = defaults
        self.installer = installer ?? UpdateInstaller(profile: Self.profile)
        super.init()
        self.rollbackVersion = self.installer.rollbackVersion
    }

    // MARK: Menu

    var menuTitle: String { ODUpdate.menuTitle(phase) }
    var menuEnabled: Bool { ODUpdate.menuEnabled(phase) }
    /// "Go back to OpenDive 0.1.0…" while a rollback is staged for the
    /// "Go back…" menu item; nil when there is nothing to go back to.
    var rollbackMenuTitle: String? {
        rollbackVersion.map { "Go back to OpenDive \($0)…" }
    }

    /// The menu item's action: what the next step is depends on the phase.
    @objc func menuAction() { nextAction() }
    /// The "Go back…" menu item's action.
    @objc func rollbackAction() { askToRollback() }

    /// What the next click of the menu item does, by phase.
    func nextAction() {
        switch phase {
        case .idle: check(.user)
        case .available(let o): askToDownload(o)
        case .ready(let o, let s): askToRestart(o, s)
        default: break
        }
    }

    private func setPhase(_ p: Phase) {
        DispatchQueue.main.async {
            self.phase = p
            self.changed()
        }
    }

    // MARK: Launch, daily timer, brain health

    /// On launch: count the launch of a just-installed build, watch the
    /// brain's connection (a good start confirms an update, two failed starts
    /// in a row offer to go back), and start the daily timer (hourly, first
    /// tick 30 s after launch — which does nothing while the setting is off).
    func start() {
        installer.recordLaunch(version: current)
        rollbackVersion = installer.rollbackVersion
        if let model {
            lastConnection = model.connection
            connectionSink = model.$connection
                .receive(on: RunLoop.main)
                .sink { [weak self] connection in self?.connectionChanged(connection) }
        }
        let timer = Timer(timeInterval: 3600, repeats: true) { [weak self] _ in self?.dailyTick() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in self?.dailyTick() }
    }

    /// Stops the daily timer and the connection watch.
    func stop() {
        timer?.invalidate()
        timer = nil
        connectionSink?.cancel()
        connectionSink = nil
    }

    private func connectionChanged(_ connection: BrainConnection) {
        guard connection != lastConnection else { return }
        lastConnection = connection
        if connection == .connected {
            brainResult(ok: true)
        } else if connection == .notReachable {
            brainResult(ok: false)
        }
    }

    var lastCheck: Date? { defaults.object(forKey: Self.lastCheckKey) as? Date }

    /// The daily tick: checks only when the toggle is on and the last check
    /// is a day old or more; a newer release only sets the popover notice.
    func dailyTick(now: Date = Date()) {
        guard phase == .idle,
            ODUpdate.shouldCheck(.daily, dailyOptIn: dailyOptIn, lastCheck: lastCheck, now: now)
        else { return }
        check(.daily)
    }

    /// The brain's start result after an update: one good start confirms it;
    /// two failures in a row offer to go back (once per launch).
    func brainResult(ok: Bool) {
        if case .offerRollback = installer.recordBrain(ok: ok, version: current) {
            rollbackVersion = installer.rollbackVersion
            changed()
            guard !rollbackPrompted else { return }
            DispatchQueue.main.async { self.askToRollback() }
        }
    }

    /// Restart (an update or a rollback) waits while a task, a confirm or an
    /// open microphone is under way.
    static func taskRunning(model: BrainModel) -> Bool {
        model.running || model.pendingConfirm != nil || model.listening || model.liveRunning
    }

    /// The updater command: the installed brain's Python, else the dev venv
    /// interpreter with PYTHONPATH pointing at the repo's `python/` folder.
    func runner() -> ODUpdate.Runner? {
        let fm = FileManager.default
        let env = BrainModel.childEnvironment()
        let bin = BrainModel.brainPath
        if fm.isExecutableFile(atPath: bin) {
            if let data = try? String(contentsOfFile: bin, encoding: .utf8),
                let first = data.split(separator: "\n").first, first.hasPrefix("#!")
            {
                var parts = first.dropFirst(2).split(separator: " ").map(String.init)
                if parts.first == "/usr/bin/env", parts.count > 1 { parts.removeFirst() }
                if let interpreter = parts.first, fm.isExecutableFile(atPath: interpreter) {
                    return ODUpdate.Runner(executable: interpreter, prefix: ["-I"], environment: env)
                }
            }
            if let data = try? Data(contentsOf: URL(fileURLWithPath: bin)), data.starts(with: [0xCF, 0xFA, 0xED, 0xFE]) {
                // A Mach-O `opendive` binary: the updater is a Python module, so
                // find an interpreter beside it (its venv's python).
                let venv = URL(fileURLWithPath: bin).deletingLastPathComponent().appendingPathComponent("python")
                if fm.isExecutableFile(atPath: venv.path) {
                    return ODUpdate.Runner(executable: venv.path, prefix: [], environment: env)
                }
            }
        }
        let repo = fm.homeDirectoryForCurrentUser.appendingPathComponent("projects/opendive").path
        let python = repo + "/.venv/bin/python"
        guard fm.isExecutableFile(atPath: python) else { return nil }
        var env2 = env
        env2["PYTHONPATH"] = repo + "/python"
        return ODUpdate.Runner(executable: python, prefix: [], environment: env2)
    }

    // MARK: Steps

    func check(_ trigger: ODUpdate.Trigger) {
        guard phase == .idle,
            ODUpdate.shouldCheck(trigger, dailyOptIn: dailyOptIn, lastCheck: lastCheck)
        else { return }
        guard let r = runner() else {
            if trigger == .user { fail("The updater is not available on this Mac (no Python brain found).", releases: nil) }
            return
        }
        setPhase(.checking)
        let current = self.current
        work.async { [weak self] in
            let outcome = r.check(current: current)
            DispatchQueue.main.async {
                guard let self else { return }
                self.defaults.set(Date(), forKey: Self.lastCheckKey)
                self.phase = .idle
                self.handle(outcome, trigger: trigger)
                self.changed()
            }
        }
    }

    func handle(_ outcome: ODUpdate.Outcome, trigger: ODUpdate.Trigger) {
        switch ODUpdate.next(after: outcome, trigger: trigger) {
        case .askToDownload:
            if case .available(let o) = outcome {
                phase = .available(o)
                announce(o)
                askToDownload(o)
            }
        case .notifyOnly:
            if case .available(let o) = outcome {
                phase = .available(o)
                announce(o)
                AppLog.log("update: daily check — notice only, nothing downloaded")
            }
        case .tellUser(let words):
            switch outcome {
            case .failed(_, let u): fail(words, releases: u)
            default: tell(words, releases: nil)
            }
        case .stayQuiet:
            break
        }
    }

    /// Tells the user a newer release exists without downloading it: the
    /// popover/window notice (`model.update`) and the stored notice key.
    private func announce(_ o: ODUpdate.Offer) {
        defaults.set("OpenDive \(o.version) is available (you have \(o.current)).", forKey: Self.noticeKey)
        if let model {
            model.update = UpdateCheck(
                current: o.current, latest: o.version, available: true,
                url: o.notesURL?.absoluteString ?? o.releasesURL?.absoluteString, error: nil)
            model.updateMessage = nil
        }
        AppLog.log("update available: \(o.version) (you have \(o.current))")
    }

    func askToDownload(_ o: ODUpdate.Offer) {
        defaults.removeObject(forKey: Self.noticeKey)
        let info =
            "\(ODUpdate.sizeText(o.asset.size)) from GitHub. "
            + "OpenDive checks the download's SHA-256 and the app's code signature before anything is installed."
        let a = alert(
            "OpenDive \(o.version) is available (you have \(o.current)). Download?", info,
            buttons: ["Download", "Later", "Release notes"])
        switch a {
        case .alertFirstButtonReturn: download(o)
        case .alertThirdButtonReturn: if let u = o.notesURL { NSWorkspace.shared.open(u) }
        default: break  // Later: stays in the menu as "Download OpenDive X…"
        }
    }

    func download(_ o: ODUpdate.Offer) {
        guard let r = runner() else { return fail("The updater is not available on this Mac.", releases: o.releasesURL) }
        setPhase(.downloading(o, percent: 0))
        let dir = installer.updatesDir.path, current = self.current, app = appURL, installer = self.installer
        work.async { [weak self] in
            let outcome = r.download(current: current, to: dir) { done, total in
                let pct = ODUpdate.percent(done: done, total: total)
                DispatchQueue.main.async {
                    guard let self, case .downloading(let o2, let old) = self.phase, old != pct else { return }
                    self.phase = .downloading(o2, percent: pct)
                    self.changed()
                }
            }
            guard case .downloaded(let got) = outcome, let path = got.path else {
                DispatchQueue.main.async {
                    self?.phase = .idle
                    if case .failed(let why, let u) = outcome { self?.fail(why, releases: u ?? o.releasesURL) }
                    else { self?.fail(ODUpdate.unreadable, releases: o.releasesURL) }
                    self?.changed()
                }
                return
            }
            // The child's JSON names the file: it must resolve inside the app's
            // own Updates folder before anything is staged or deleted.
            guard let dmg = UpdateInstall.confinedPath(path, in: installer.updatesDir) else {
                AppLog.log("update: refused download path outside \(dir): \(path)")
                DispatchQueue.main.async {
                    self?.phase = .idle
                    self?.changed()
                    self?.fail("The updater reported a download outside its folder, so nothing was installed.", releases: got.releasesURL)
                }
                return
            }
            let staged: Result<UpdateInstaller.Staged, Error> = Result {
                try installer.stage(
                    dmg: dmg, runningApp: app, expectedVersion: got.version,
                    manifestTeamID: got.asset.teamID)
            }
            try? FileManager.default.removeItem(at: dmg)  // the DMG is not needed once staged
            DispatchQueue.main.async {
                guard let self else { return }
                switch staged {
                case .success(let s):
                    self.phase = .ready(got, s)
                    self.changed()
                    self.askToRestart(got, s)
                case .failure(let e):
                    self.phase = .idle
                    self.changed()
                    self.fail((e as? UpdateInstall.Failure)?.message ?? e.localizedDescription, releases: got.releasesURL)
                }
            }
        }
    }

    func askToRestart(_ o: ODUpdate.Offer, _ s: UpdateInstaller.Staged) {
        var info = "OpenDive \(o.version) is downloaded and verified. OpenDive quits and opens again."
        if let note = s.note { info += "\n\n" + note }
        let a = alert("Ready. Restart and install?", info, buttons: ["Restart", "Later"], safeDefault: 1)
        guard a == .alertFirstButtonReturn else { return }
        if case .waitForTask(let why) = ODUpdate.installGate(taskRunning: gateRunning) {
            tell(why, releases: nil)
            return
        }
        install(s)
    }

    /// Whether a task, a confirm or an open microphone is active: read from
    /// the attached model (or `gateOverride` in tests); false when neither is
    /// set, so a headless install is not blocked.
    var gateRunning: Bool {
        if let gateOverride { return gateOverride }
        guard let model else { return false }
        return UpdateController.taskRunning(model: model)
    }

    /// Called just before `install`/`rollback` quits the app: a hook for the
    /// app delegate on top of `model.stop()`, which is always called.
    var beforeQuit: () -> Void = {}

    func install(_ s: UpdateInstaller.Staged) {
        if let why = ODUpdate.translocationMessage(appPath: appURL.path) {
            return fail(why, releases: nil)
        }
        setPhase(.installing)
        model?.stop()
        beforeQuit()
        do {
            try installer.install(s, runningApp: appURL)
        } catch {
            phase = .idle
            changed()
            installer.cleanDownloads(runningApp: appURL)
            model?.retryConnection()  // nothing changed: bring the brain back
            return fail((error as? UpdateInstall.Failure)?.message ?? error.localizedDescription, releases: nil)
        }
        relaunch()
    }

    /// Open the app again once this process has exited, so the new build
    /// never meets this one's brain or shortcuts, then quit.
    func relaunch() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = [
            "-c", "while kill -0 \"$1\" 2>/dev/null; do sleep 0.2; done; /usr/bin/open \"$2\"", "sh",
            String(ProcessInfo.processInfo.processIdentifier), appURL.path,
        ]
        try? p.run()
        NSApp.terminate(nil)
    }

    // MARK: Rollback

    func askToRollback() {
        guard let old = installer.rollbackVersion else { return }
        rollbackPrompted = true
        let a = alert(
            "Go back to OpenDive \(old)?",
            "OpenDive \(current)'s brain did not start twice in a row. Going back restores the version you "
                + "had before the update.",
            buttons: ["Go back to \(old)", "Keep \(current)"], safeDefault: 1)
        guard a == .alertFirstButtonReturn else { return }
        if case .waitForTask(let why) = ODUpdate.installGate(taskRunning: gateRunning) {
            tell(why, releases: nil)
            return
        }
        model?.stop()
        beforeQuit()
        do {
            try installer.rollback(runningApp: appURL)
        } catch {
            model?.retryConnection()
            return fail((error as? UpdateInstall.Failure)?.message ?? error.localizedDescription, releases: nil)
        }
        relaunch()
    }

    // MARK: Words

    func fail(_ words: String, releases: URL?) {
        AppLog.log("update: \(words)")
        if alert("OpenDive could not update", words, buttons: releases == nil ? ["OK"] : ["OK", "View releases"])
            == .alertSecondButtonReturn, let releases
        {
            NSWorkspace.shared.open(releases)
        }
    }

    func tell(_ words: String, releases: URL?) {
        if alert(words, "", buttons: releases == nil ? ["OK"] : ["OK", "View releases"]) == .alertSecondButtonReturn,
            let releases
        {
            NSWorkspace.shared.open(releases)
        }
    }

    /// `safeDefault`: the index of the button that Return presses. The Restart
    /// and Go back dialogs open on their own, so a stray Return must answer
    /// Later / Keep, never the action; that button also has focus, so Space
    /// presses it too — the action needs a click.
    @discardableResult
    func alert(_ title: String, _ info: String, buttons: [String], safeDefault: Int? = nil) -> NSApplication.ModalResponse {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = title
        a.informativeText = info
        for b in buttons { a.addButton(withTitle: b) }
        if let i = safeDefault, a.buttons.indices.contains(i) {
            for b in a.buttons { b.keyEquivalent = "" }
            a.buttons[i].keyEquivalent = "\r"
            a.window.initialFirstResponder = a.buttons[i]
        }
        return a.runModal()
    }
}

// MARK: - Running the updater

extension ODUpdate {
    /// Runs the updater command and returns its stdout. Progress lines on
    /// stderr go to `progress`. Kills it after `timeout`.
    struct Runner {
        var executable: String
        var prefix: [String]  // interpreter flags (`-I` keeps the user's Python setup out)
        var environment: [String: String]

        init(executable: String, prefix: [String] = [], environment: [String: String] = ProcessInfo.processInfo.environment) {
            self.executable = executable
            self.prefix = prefix
            self.environment = environment
        }

        func run(
            _ arguments: [String], timeout: TimeInterval,
            progress: @escaping (Int64, Int64) -> Void = { _, _ in }
        ) -> Data? {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: executable)
            p.arguments = prefix + arguments
            var env = environment
            env["PYTHONUNBUFFERED"] = "1"
            p.environment = env
            let out = Pipe(), err = Pipe()
            p.standardOutput = out
            p.standardError = err
            p.standardInput = FileHandle.nullDevice
            var collected = Data()
            let lock = NSLock()
            out.fileHandleForReading.readabilityHandler = { h in
                let d = h.availableData
                lock.lock()
                collected.append(d)
                lock.unlock()
            }
            var pending = ""
            func lines(_ d: Data, flush: Bool) {
                lock.lock()
                pending += String(decoding: d, as: UTF8.self)
                if flush { pending += "\n" }
                var found: [(Int64, Int64)] = []
                while let nl = pending.firstIndex(of: "\n") {
                    let line = String(pending[..<nl])
                    pending = String(pending[pending.index(after: nl)...])
                    if let pr = ODUpdate.progress(line) { found.append((pr.done, pr.total)) }
                }
                lock.unlock()
                for (d, t) in found { progress(d, t) }
            }
            err.fileHandleForReading.readabilityHandler = { h in lines(h.availableData, flush: false) }
            do { try p.run() } catch { return nil }
            let deadline = Date().addingTimeInterval(timeout)
            while p.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
            if p.isRunning {
                p.terminate()
                p.waitUntilExit()
                return nil
            }
            p.waitUntilExit()
            out.fileHandleForReading.readabilityHandler = nil
            err.fileHandleForReading.readabilityHandler = nil
            let rest = out.fileHandleForReading.readDataToEndOfFile()
            lines(err.fileHandleForReading.readDataToEndOfFile(), flush: true)
            lock.lock()
            defer { lock.unlock() }
            return collected + rest
        }

        func check(current: String, timeout: TimeInterval = 60) -> ODUpdate.Outcome {
            guard let d = run(ODUpdate.checkArguments(current: current), timeout: timeout) else {
                return .failed("The update check did not finish. Try again later.", releases: nil)
            }
            return ODUpdate.parse(d, current: current)
        }

        func download(
            current: String, to dir: String, timeout: TimeInterval = 1800,
            progress: @escaping (Int64, Int64) -> Void = { _, _ in }
        ) -> ODUpdate.Outcome {
            guard
                let d = run(
                    ODUpdate.downloadArguments(current: current, to: dir), timeout: timeout,
                    progress: progress)
            else {
                return .failed("The download did not finish. Try again later.", releases: nil)
            }
            return ODUpdate.parse(d, current: current)
        }
    }
}
