import Foundation
import XCTest

@testable import OpenDive

/// Offline tests for the update core (`ODUpdate`), the installer's trust and
/// rollback state machine (`UpdateInstall` / `UpdateInstaller`) and the
/// updater process runner. No network, no real app bundle, no hdiutil:
/// disk images and signatures use the injected fakes.
final class UpdateCoreTests: XCTestCase {
    // MARK: Fixtures

    private func json(_ object: [String: Any]) -> Data {
        try! JSONSerialization.data(withJSONObject: object)
    }

    private func payload(
        status: String = "available",
        current: String = "0.1.0",
        version: String = "0.2.0",
        tag: String = "v0.2.0",
        sha: String = String(repeating: "a", count: 64),
        path: String? = nil,
        error: String? = nil
    ) -> Data {
        var dict: [String: Any] = [
            "status": status,
            "current": current,
            "version": version,
            "tag": tag,
            "notes": "notes",
            "notes_url": "https://github.com/subindesign/opendive/releases/tag/v0.2.0",
            "releases_url": "https://github.com/subindesign/opendive/releases",
            "asset": ["name": "OpenDive-0.2.0.dmg", "size": 4321, "sha256": sha, "team_id": NSNull()],
        ]
        dict["path"] = path ?? NSNull()
        dict["error"] = error ?? NSNull()
        return json(dict)
    }

    /// Writes a minimal app bundle: `Name.app/Contents/Info.plist`.
    private func makeBundle(at url: URL, id: String = "ai.opendive.app", version: String) throws {
        let contents = url.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let plist: [String: Any] = ["CFBundleIdentifier": id, "CFBundleShortVersionString": version]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
    }

    private struct FakeSignatures: UpdateInstall.SignatureChecking {
        var running: UpdateInstall.Signature
        var candidate: UpdateInstall.Signature
        /// Returned for `signature(of:team:)` on the running app (the Apple-
        /// anchored Developer ID check) when a team is requested.
        var anchoredRunning: UpdateInstall.Signature?
        /// The same for the staged download.
        var anchoredCandidate: UpdateInstall.Signature?
        func signature(of bundle: URL, team: String?) -> UpdateInstall.Signature {
            let isRunning = bundle.lastPathComponent == "OpenDive.app"
            if team != nil { return (isRunning ? anchoredRunning : anchoredCandidate) ?? .unsigned }
            return isRunning ? running : candidate
        }
    }

    private final class FakeMounter: UpdateInstall.DiskImageMounting {
        var candidate: URL
        var attaches = 0
        var detaches = 0
        init(candidate: URL) { self.candidate = candidate }
        func attach(_ dmg: URL, at mountPoint: URL) throws -> String? {
            attaches += 1
            try FileManager.default.copyItem(
                at: candidate, to: mountPoint.appendingPathComponent("OpenDive.app"))
            return "/dev/disk99"
        }
        func detach(_ mountPoint: URL, device: String?) { detaches += 1 }
    }

    // MARK: Versions and the answer

    func testVersionParsingAndStrictlyNewer() {
        XCTAssertEqual(ODUpdate.Version("0.2.0")?.description, "0.2.0")
        XCTAssertNil(ODUpdate.Version("v0.2.0"))
        XCTAssertNil(ODUpdate.Version("0.2"))
        XCTAssertNil(ODUpdate.Version("0.2.0-beta"))
        XCTAssertNil(ODUpdate.Version("01.2.0"))
        XCTAssertTrue(ODUpdate.isNewer("0.2.0", than: "0.1.9"))
        XCTAssertTrue(ODUpdate.isNewer("1.0.0", than: "0.9.9"))
        XCTAssertFalse(ODUpdate.isNewer("0.2.0", than: "0.2.0"))
        XCTAssertFalse(ODUpdate.isNewer("0.1.9", than: "0.2.0"))
        XCTAssertFalse(ODUpdate.isNewer("0.2", than: "0.1.0"))
    }

    func testParseAvailableOffer() {
        let outcome = ODUpdate.parse(payload(), current: "0.1.0")
        guard case .available(let offer) = outcome else { return XCTFail("expected available, got \(outcome)") }
        XCTAssertEqual(offer.current, "0.1.0")
        XCTAssertEqual(offer.version, "0.2.0")
        XCTAssertEqual(offer.tag, "v0.2.0")
        XCTAssertEqual(offer.asset.name, "OpenDive-0.2.0.dmg")
        XCTAssertEqual(offer.asset.size, 4321)
        XCTAssertEqual(offer.asset.sha256, String(repeating: "a", count: 64))
        XCTAssertNil(offer.asset.teamID)
        XCTAssertEqual(offer.notesURL?.absoluteString, "https://github.com/subindesign/opendive/releases/tag/v0.2.0")
        XCTAssertEqual(offer.releasesURL?.absoluteString, "https://github.com/subindesign/opendive/releases")
        XCTAssertNil(offer.path)
    }

    func testParseRefusesDowngradeMalformedAndErrors() {
        let older = ODUpdate.parse(payload(version: "0.0.9", tag: "v0.0.9"), current: "0.1.0")
        guard case .failed(let why, _) = older else { return XCTFail("expected refusal") }
        XCTAssertTrue(why.contains("would not be newer"), why)

        let badTag = ODUpdate.parse(payload(tag: "0.2.0"), current: "0.1.0")
        guard case .failed = badTag else { return XCTFail("expected refusal for a tag without v") }

        let failed = ODUpdate.parse(
            payload(status: "error", version: "9.9.9", tag: "v9.9.9", error: "no release published yet"),
            current: "0.1.0")
        guard case .failed(let message, let releases) = failed else { return XCTFail("expected failure") }
        XCTAssertEqual(message, "no release published yet")
        XCTAssertEqual(releases?.absoluteString, "https://github.com/subindesign/opendive/releases")

        guard case .failed(let unreadable, _) = ODUpdate.parse(Data("not json".utf8), current: "0.1.0") else {
            return XCTFail("expected unreadable failure")
        }
        XCTAssertEqual(unreadable, ODUpdate.unreadable)

        guard case .upToDate = ODUpdate.parse(payload(status: "up_to_date", version: "0.1.0", tag: "v0.1.0"), current: "0.1.0") else {
            return XCTFail("expected up to date")
        }
    }

    func testParseDownloadedRequiresAnAbsolutePath() {
        let ok = ODUpdate.parse(payload(status: "downloaded", path: "/tmp/OpenDive-0.2.0.dmg"), current: "0.1.0")
        guard case .downloaded(let offer) = ok else { return XCTFail("expected downloaded") }
        XCTAssertEqual(offer.path, "/tmp/OpenDive-0.2.0.dmg")

        let relative = ODUpdate.parse(payload(status: "downloaded", path: "OpenDive-0.2.0.dmg"), current: "0.1.0")
        guard case .failed = relative else { return XCTFail("a relative path must be refused") }

        let missing = ODUpdate.parse(payload(status: "downloaded", path: nil), current: "0.1.0")
        guard case .failed = missing else { return XCTFail("a missing path must be refused") }
    }

    func testProgressLinesAndPercent() {
        let p = ODUpdate.progress(#"{"progress": 50, "total": 200}"#)
        XCTAssertEqual(p?.done, 50)
        XCTAssertEqual(p?.total, 200)
        XCTAssertNil(ODUpdate.progress("not json"))
        XCTAssertNil(ODUpdate.progress(#"{"progress": 5, "total": 0}"#))
        XCTAssertEqual(ODUpdate.percent(done: 50, total: 200), 25)
        XCTAssertEqual(ODUpdate.percent(done: 300, total: 200), 100)
        XCTAssertEqual(ODUpdate.percent(done: 1, total: 0), 0)
    }

    // MARK: When to check and when to install

    func testDailyOptInGate() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertTrue(ODUpdate.shouldCheck(.user, dailyOptIn: false, lastCheck: now, now: now))
        XCTAssertFalse(ODUpdate.shouldCheck(.daily, dailyOptIn: false, lastCheck: nil, now: now))
        XCTAssertTrue(ODUpdate.shouldCheck(.daily, dailyOptIn: true, lastCheck: nil, now: now))
        XCTAssertFalse(
            ODUpdate.shouldCheck(.daily, dailyOptIn: true, lastCheck: now.addingTimeInterval(-23 * 3600), now: now))
        XCTAssertTrue(
            ODUpdate.shouldCheck(.daily, dailyOptIn: true, lastCheck: now.addingTimeInterval(-24 * 3600), now: now))
        // A clock that went backwards still lets the daily check run once.
        XCTAssertTrue(
            ODUpdate.shouldCheck(.daily, dailyOptIn: true, lastCheck: now.addingTimeInterval(3600), now: now))
    }

    func testNextStepOnlyNotifiesForTheDailyCheck() {
        let offer = ODUpdate.Offer(
            current: "0.1.0", version: "0.2.0", tag: "v0.2.0", notes: nil, notesURL: nil,
            releasesURL: nil, asset: .init(name: "OpenDive-0.2.0.dmg", size: 10, sha256: nil, teamID: nil), path: nil)
        XCTAssertEqual(ODUpdate.next(after: .available(offer), trigger: .user), .askToDownload)
        XCTAssertEqual(ODUpdate.next(after: .available(offer), trigger: .daily), .notifyOnly)
        XCTAssertEqual(ODUpdate.next(after: .downloaded(offer), trigger: .daily), .askToDownload)
        XCTAssertEqual(ODUpdate.next(after: .upToDate("ok"), trigger: .user), .tellUser("ok"))
        XCTAssertEqual(ODUpdate.next(after: .upToDate("ok"), trigger: .daily), .stayQuiet)
        XCTAssertEqual(ODUpdate.next(after: .failed("bad", releases: nil), trigger: .user), .tellUser("bad"))
        XCTAssertEqual(ODUpdate.next(after: .failed("bad", releases: nil), trigger: .daily), .stayQuiet)
    }

    func testInstallGateRefusesWhileATaskRuns() {
        XCTAssertEqual(ODUpdate.installGate(taskRunning: false), .ready)
        let busy = ODUpdate.installGate(taskRunning: true)
        XCTAssertEqual(busy, .waitForTask(ODUpdate.stopTaskFirst))
        XCTAssertTrue(ODUpdate.stopTaskFirst.contains("Stop the current task first"))
    }

    func testMenuTitlesAndEnabledStates() {
        let offer = ODUpdate.Offer(
            current: "0.1.0", version: "0.2.0", tag: "v0.2.0", notes: nil, notesURL: nil,
            releasesURL: nil, asset: .init(name: "OpenDive-0.2.0.dmg", size: 10, sha256: nil, teamID: nil), path: nil)
        let staged = UpdateInstaller.Staged(app: URL(fileURLWithPath: "/tmp/.OpenDive-update.app"), version: "0.2.0")
        XCTAssertEqual(ODUpdate.menuTitle(.idle), "Check for Updates…")
        XCTAssertEqual(ODUpdate.menuTitle(.checking), "Checking for Updates…")
        XCTAssertEqual(ODUpdate.menuTitle(.available(offer)), "Download OpenDive 0.2.0…")
        XCTAssertEqual(ODUpdate.menuTitle(.downloading(offer, percent: 40)), "Downloading OpenDive 0.2.0… 40%")
        XCTAssertEqual(ODUpdate.menuTitle(.ready(offer, staged)), "Restart to Install OpenDive 0.2.0…")
        XCTAssertEqual(ODUpdate.menuTitle(.installing), "Installing…")
        XCTAssertTrue(ODUpdate.menuEnabled(.idle))
        XCTAssertTrue(ODUpdate.menuEnabled(.available(offer)))
        XCTAssertTrue(ODUpdate.menuEnabled(.ready(offer, staged)))
        XCTAssertFalse(ODUpdate.menuEnabled(.checking))
        XCTAssertFalse(ODUpdate.menuEnabled(.downloading(offer, percent: 0)))
        XCTAssertFalse(ODUpdate.menuEnabled(.installing))
    }

    func testTranslocationGuidance() {
        XCTAssertNil(ODUpdate.translocationMessage(appPath: "/Applications/OpenDive.app"))
        let translocated = ODUpdate.translocationMessage(
            appPath: "/private/var/folders/x/AppTranslocation/ABC/d/OpenDive.app")
        XCTAssertEqual(
            translocated,
            "macOS is running OpenDive from a temporary copy. Move OpenDive to Applications, open it "
                + "from there, then check again.")
    }

    // MARK: Code signatures

    func testDeveloperIDRequirementOnlyAcceptsAWellFormedTeam() {
        XCTAssertNotNil(UpdateInstall.developerIDRequirement(team: "ABCDE12345"))
        XCTAssertNil(UpdateInstall.developerIDRequirement(team: "short"))
        XCTAssertNil(UpdateInstall.developerIDRequirement(team: "abcde12345"))
        XCTAssertNil(UpdateInstall.developerIDRequirement(team: "ABCDE12345\" or true"))
    }

    func testTrustRules() {
        let devTeam = UpdateInstall.Signature(valid: true, teamID: "TEAM123456", adhoc: false)
        let otherTeam = UpdateInstall.Signature(valid: true, teamID: "OTHER12345", adhoc: false)
        let adhoc = UpdateInstall.Signature(valid: true, teamID: nil, adhoc: true)
        let broken = UpdateInstall.Signature(valid: false, teamID: nil, adhoc: false)

        XCTAssertEqual(
            UpdateInstall.trust(running: broken, candidate: devTeam, manifestTeamID: "TEAM123456"),
            .refuse(UpdateInstall.runningBroken))
        XCTAssertEqual(
            UpdateInstall.trust(running: devTeam, candidate: broken, manifestTeamID: "TEAM123456"),
            .refuse("The downloaded app's code signature is broken, so it was not installed."))
        XCTAssertEqual(
            UpdateInstall.trust(running: devTeam, candidate: devTeam, manifestTeamID: "TEAM123456"),
            .accept(note: nil))
        guard case .refuse(let different) = UpdateInstall.trust(
            running: devTeam, candidate: otherTeam, manifestTeamID: "TEAM123456")
        else { return XCTFail("another developer must be refused") }
        XCTAssertTrue(different.contains("different developer"), different)
        guard case .refuse(let manifest) = UpdateInstall.trust(
            running: devTeam, candidate: devTeam, manifestTeamID: "OTHER12345")
        else { return XCTFail("a manifest naming another team must be refused") }
        XCTAssertTrue(manifest.contains("another developer"), manifest)
        // A running ad-hoc build relies on the SHA-256 + its own valid signature.
        XCTAssertEqual(
            UpdateInstall.trust(running: adhoc, candidate: adhoc, manifestTeamID: nil),
            .accept(note: UpdateInstall.adhocNote))
        XCTAssertEqual(
            UpdateInstall.trust(running: UpdateInstall.Signature(valid: true, teamID: nil, adhoc: false), candidate: adhoc, manifestTeamID: nil),
            .accept(note: UpdateInstall.adhocNote))
    }

    func testHdiutilWholeDiskPicksTheWholeDiskEntry() {
        let plist: [String: Any] = [
            "system-entities": [
                ["dev-entry": "/dev/disk7s1"],
                ["dev-entry": "/dev/disk7"],
            ]
        ]
        let data = try! PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        XCTAssertEqual(UpdateInstall.Hdiutil.wholeDisk(plist: data), "/dev/disk7")
        XCTAssertNil(UpdateInstall.Hdiutil.wholeDisk(plist: Data("junk".utf8)))
    }

    // MARK: Installer state machine

    func testHealthCountsTwoFailedBrainStartsThenOffersRollback() throws {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("od-update-health-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let running = tmp.appendingPathComponent("OpenDive.app")
        let previous = tmp.appendingPathComponent("OpenDive-previous.app")
        try FileManager.default.createDirectory(at: previous, withIntermediateDirectories: true)
        let installer = UpdateInstaller(profile: tmp.appendingPathComponent("profile"))
        try FileManager.default.createDirectory(at: installer.profile, withIntermediateDirectories: true)

        // Not installed by the updater: nothing pending for any result.
        XCTAssertEqual(installer.recordBrain(ok: false, version: "0.2.0"), .nothingPending)
        XCTAssertNil(installer.rollbackVersion)

        let state = UpdateInstall.State(
            fromVersion: "0.1.0", toVersion: "0.2.0", appPath: running.path, previousPath: previous.path)
        try installer.save(state)
        installer.recordLaunch(version: "0.2.0")
        installer.recordLaunch(version: "0.2.0")
        XCTAssertEqual(installer.load()?.launches, 2)
        XCTAssertEqual(installer.recordBrain(ok: false, version: "0.2.0"), .watching(failures: 1))
        XCTAssertNil(installer.rollbackVersion, "one failed start is not enough")
        XCTAssertEqual(installer.recordBrain(ok: false, version: "0.2.0"), .offerRollback(to: "0.1.0"))
        XCTAssertEqual(installer.rollbackVersion, "0.1.0")
        XCTAssertEqual(installer.recordBrain(ok: false, version: "0.3.0"), .nothingPending)
    }

    func testGoodBrainStartConfirmsAndClearsTheOffer() throws {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("od-update-confirm-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let installer = UpdateInstaller(profile: tmp)
        try FileManager.default.createDirectory(at: installer.profile, withIntermediateDirectories: true)
        try installer.save(
            UpdateInstall.State(
                fromVersion: "0.1.0", toVersion: "0.2.0", appPath: "/tmp/OpenDive.app",
                previousPath: "/tmp/OpenDive-previous.app"))
        XCTAssertEqual(installer.recordBrain(ok: false, version: "0.2.0"), .watching(failures: 1))
        XCTAssertEqual(installer.recordBrain(ok: true, version: "0.2.0"), .confirmed)
        XCTAssertNil(installer.rollbackVersion)
        XCTAssertEqual(installer.recordBrain(ok: false, version: "0.2.0"), .confirmed, "healthy stays confirmed")
        XCTAssertEqual(installer.load()?.healthy, true)
        XCTAssertEqual(installer.load()?.brainFailures, 0)
    }

    // MARK: Staging, installing, rolling back (fake mounter, fake signatures)

    func testStageChecksBundleVersionAndSignaturesThenInstallSwaps() throws {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("od-update-install-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default
        let running = tmp.appendingPathComponent("apps/OpenDive.app")
        let candidate = tmp.appendingPathComponent("candidate/OpenDive.app")
        try makeBundle(at: running, version: "0.1.0")
        try makeBundle(at: candidate, version: "0.2.0")
        let dmg = tmp.appendingPathComponent("OpenDive-0.2.0.dmg")
        try Data("dmg".utf8).write(to: dmg)

        let mounter = FakeMounter(candidate: candidate)
        let adhoc = UpdateInstall.Signature(valid: true, teamID: nil, adhoc: true)
        let installer = UpdateInstaller(
            profile: tmp.appendingPathComponent("profile"),
            signatures: FakeSignatures(running: adhoc, candidate: adhoc),
            mounter: mounter)
        let staged = try installer.stage(
            dmg: dmg, runningApp: running, expectedVersion: "0.2.0", manifestTeamID: nil)
        XCTAssertEqual(staged.version, "0.2.0")
        XCTAssertEqual(staged.note, UpdateInstall.adhocNote)
        XCTAssertEqual(mounter.attaches, 1)
        XCTAssertEqual(mounter.detaches, 1)
        XCTAssertEqual(UpdateInstaller.bundleInfo(staged.app).version, "0.2.0")
        XCTAssertEqual(staged.app.lastPathComponent, ".OpenDive-update.app")

        let state = try installer.install(staged, runningApp: running)
        XCTAssertEqual(state.fromVersion, "0.1.0")
        XCTAssertEqual(state.toVersion, "0.2.0")
        XCTAssertEqual(UpdateInstaller.bundleInfo(running).version, "0.2.0")
        XCTAssertEqual(UpdateInstaller.bundleInfo(installer.previousApp).version, "0.1.0")
        XCTAssertEqual(installer.load()?.toVersion, "0.2.0")
        XCTAssertEqual(installer.rollbackVersion, nil)

        // Rollback restores the previous build and clears the state.
        try installer.rollback(runningApp: running)
        XCTAssertEqual(UpdateInstaller.bundleInfo(running).version, "0.1.0")
        XCTAssertNil(installer.load())
        XCTAssertFalse(fm.fileExists(atPath: installer.previousApp.path))
    }

    func testStageRefusesTheWrongVersionOrDeveloper() throws {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("od-update-stage-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let running = tmp.appendingPathComponent("apps/OpenDive.app")
        let candidate = tmp.appendingPathComponent("candidate/OpenDive.app")
        try makeBundle(at: running, version: "0.1.0")
        try makeBundle(at: candidate, version: "0.9.9")
        let dmg = tmp.appendingPathComponent("x.dmg")
        try Data("dmg".utf8).write(to: dmg)
        let adhoc = UpdateInstall.Signature(valid: true, teamID: nil, adhoc: true)
        let installer = UpdateInstaller(
            profile: tmp.appendingPathComponent("profile"),
            signatures: FakeSignatures(running: adhoc, candidate: adhoc),
            mounter: FakeMounter(candidate: candidate))
        XCTAssertThrowsError(
            try installer.stage(dmg: dmg, runningApp: running, expectedVersion: "0.2.0", manifestTeamID: nil)
        ) { error in
            let message = (error as? UpdateInstall.Failure)?.message ?? "\(error)"
            XCTAssertTrue(message.contains("version 0.9.9"), message)
        }
        // Nothing is left staged next to the app.
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: UpdateInstaller.stagedApp(next: running).path))

        // A running Developer ID build refuses a download signed by another team.
        let devTeam = UpdateInstall.Signature(valid: true, teamID: "TEAM123456", adhoc: false)
        let otherTeam = UpdateInstall.Signature(valid: true, teamID: "OTHER12345", adhoc: false)
        try makeBundle(at: candidate, version: "0.2.0")
        let signed = UpdateInstaller(
            profile: tmp.appendingPathComponent("profile2"),
            signatures: FakeSignatures(
                running: devTeam, candidate: otherTeam, anchoredRunning: devTeam,
                anchoredCandidate: .unsigned),
            mounter: FakeMounter(candidate: candidate))
        XCTAssertThrowsError(
            try signed.stage(dmg: dmg, runningApp: running, expectedVersion: "0.2.0", manifestTeamID: "TEAM123456")
        ) { error in
            let message = (error as? UpdateInstall.Failure)?.message ?? "\(error)"
            XCTAssertTrue(message.contains("different developer"), message)
        }
    }

    func testStageRefusesADiskImageWithoutAnApp() throws {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("od-update-noapp-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let running = tmp.appendingPathComponent("apps/OpenDive.app")
        try makeBundle(at: running, version: "0.1.0")
        let dmg = tmp.appendingPathComponent("x.dmg")
        try Data("dmg".utf8).write(to: dmg)
        final class EmptyMounter: UpdateInstall.DiskImageMounting {
            func attach(_ dmg: URL, at mountPoint: URL) throws -> String? { nil }
            func detach(_ mountPoint: URL, device: String?) {}
        }
        let adhoc = UpdateInstall.Signature(valid: true, teamID: nil, adhoc: true)
        let installer = UpdateInstaller(
            profile: tmp.appendingPathComponent("profile"),
            signatures: FakeSignatures(running: adhoc, candidate: adhoc), mounter: EmptyMounter())
        XCTAssertThrowsError(
            try installer.stage(dmg: dmg, runningApp: running, expectedVersion: "0.2.0", manifestTeamID: nil)
        ) { error in
            let message = (error as? UpdateInstall.Failure)?.message ?? "\(error)"
            XCTAssertTrue(message.contains("no OpenDive.app"), message)
        }
    }

    func testRollbackWithoutAPreviousCopyFailsInPlainWords() throws {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("od-update-norollback-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let installer = UpdateInstaller(profile: tmp)
        try FileManager.default.createDirectory(at: installer.profile, withIntermediateDirectories: true)
        try installer.save(
            UpdateInstall.State(
                fromVersion: "0.1.0", toVersion: "0.2.0", appPath: "/tmp/OpenDive.app",
                previousPath: tmp.appendingPathComponent("gone.app").path))
        XCTAssertThrowsError(try installer.rollback(runningApp: tmp.appendingPathComponent("OpenDive.app"))) { error in
            let message = (error as? UpdateInstall.Failure)?.message ?? "\(error)"
            XCTAssertEqual(message, "The previous version is no longer on this Mac.")
        }
    }

    // MARK: Controller state

    func testControllerReadsDailyOptInFromDefaultsAndBuildsRollbackMenuTitle() throws {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("od-update-ctrl-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let defaults = UserDefaults(suiteName: "ai.opendive.app.tests.\(UUID().uuidString)")!
        let installer = UpdateInstaller(profile: tmp)
        try FileManager.default.createDirectory(at: installer.profile, withIntermediateDirectories: true)
        let previous = tmp.appendingPathComponent("OpenDive-previous.app")
        try FileManager.default.createDirectory(at: previous, withIntermediateDirectories: true)
        try installer.save(
            UpdateInstall.State(
                fromVersion: "0.1.0", toVersion: "0.2.0", appPath: "/tmp/OpenDive.app",
                previousPath: previous.path, launches: 1, brainFailures: 2, healthy: false))
        let controller = UpdateController(
            appURL: URL(fileURLWithPath: "/tmp/OpenDive.app"), current: "0.2.0", defaults: defaults,
            installer: installer)
        XCTAssertFalse(controller.dailyOptIn, "default off")
        XCTAssertEqual(controller.phase, .idle)
        XCTAssertEqual(controller.menuTitle, "Check for Updates…")
        XCTAssertTrue(controller.menuEnabled)
        XCTAssertEqual(controller.rollbackVersion, "0.1.0")
        XCTAssertEqual(controller.rollbackMenuTitle, "Go back to OpenDive 0.1.0…")

        controller.dailyOptIn = true
        XCTAssertTrue(defaults.bool(forKey: UpdateController.dailyKey))
        XCTAssertTrue(controller.dailyOptIn)
    }

    func testDailyCheckNoticeOnlyNeverStartsADownload() {
        let defaults = UserDefaults(suiteName: "ai.opendive.app.tests.\(UUID().uuidString)")!
        let controller = UpdateController(
            appURL: URL(fileURLWithPath: "/tmp/OpenDive.app"), current: "0.1.0", defaults: defaults,
            installer: UpdateInstaller(profile: URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("od-update-notice-\(UUID().uuidString)")))
        let offer = ODUpdate.Offer(
            current: "0.1.0", version: "0.2.0", tag: "v0.2.0", notes: nil,
            notesURL: URL(string: "https://github.com/subindesign/opendive/releases"), releasesURL: nil,
            asset: .init(name: "OpenDive-0.2.0.dmg", size: 10, sha256: nil, teamID: nil), path: nil)
        controller.handle(.available(offer), trigger: .daily)
        XCTAssertEqual(controller.phase, .available(offer))
        XCTAssertEqual(
            defaults.string(forKey: UpdateController.noticeKey),
            "OpenDive 0.2.0 is available (you have 0.1.0).")

        let other = UpdateController(
            appURL: URL(fileURLWithPath: "/tmp/OpenDive.app"), current: "0.2.0", defaults: defaults)
        other.handle(.upToDate("up to date"), trigger: .daily)
        XCTAssertEqual(other.phase, .idle)
    }

    // MARK: Runner

    func testRunnerReturnsStdoutAndParsesProgressFromStderr() {
        let runner = ODUpdate.Runner(executable: "/bin/sh", prefix: [], environment: ["PATH": "/bin:/usr/bin"])
        var seen: [(Int64, Int64)] = []
        let out = runner.run(
            [
                "-c",
                #"echo '{"progress": 5, "total": 10}' >&2; echo '{"progress": 10, "total": 10}' >&2; echo '{"status": "up_to_date"}'"#,
            ], timeout: 5
        ) { done, total in seen.append((done, total)) }
        XCTAssertEqual(String(decoding: out ?? Data(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines), #"{"status": "up_to_date"}"#)
        XCTAssertEqual(seen.map { $0.0 }, [5, 10])
        XCTAssertEqual(seen.map { $0.1 }, [10, 10])

        // A command that outlives its timeout is killed and reported as no answer.
        let slow = ODUpdate.Runner(executable: "/bin/sleep", prefix: [], environment: [:]).run(["5"], timeout: 0.2)
        XCTAssertNil(slow)
    }

    func testRunnerCheckParsesTheUpdaterAnswer() {
        // `check` runs `<interpreter> -I -m opendive.updates check …`; with
        // /bin/sh standing in as the interpreter that command fails at once,
        // which must come back as a plain failure, never a crash or an offer.
        let runner = ODUpdate.Runner(
            executable: "/bin/sh",
            prefix: [],
            environment: ["PATH": "/bin:/usr/bin"])
        guard case .failed(let why, _) = runner.check(current: "0.1.0", timeout: 5) else {
            return XCTFail("expected a plain failure from a broken updater command")
        }
        XCTAssertFalse(why.isEmpty)
        XCTAssertEqual(ODUpdate.checkArguments(current: "0.1.0"), ["-m", "opendive.updates", "check", "--json", "--current", "0.1.0"])
        XCTAssertEqual(
            ODUpdate.downloadArguments(current: "0.1.0", to: "/tmp/updates"),
            ["-m", "opendive.updates", "download", "--json", "--progress", "--current", "0.1.0", "--to", "/tmp/updates"])
    }
}
