import CoreGraphics
import HotkeyCore
import XCTest

@testable import OpenDive

/// Offline tests for the Phase 5 Settings parity logic: the shortcut recorder's
/// conflict rules, the optional shortcut store, Settings defaults and the
/// memory store. Views are exercised by `--shot`; these pin the pure rules.
final class SettingsControlsTests: XCTestCase {
    private func spec(_ keyCode: Int64, _ flags: CGEventFlags) -> HotkeySpec {
        HotkeySpec.from(keyCode: keyCode, flags: flags)!
    }

    // MARK: Shortcut conflicts (SHR-1 / SHR-2)

    func testMacOSBlockingConflictIsRefused() {
        let spotlight = spec(49, [.maskCommand])
        let conflict = ShortcutRecorderView.conflict(for: spotlight, others: [])
        XCTAssertEqual(conflict?.blocking, true)
        XCTAssertTrue(conflict?.message.contains("Spotlight") ?? false)
    }

    func testInputSourceChordIsSoftConflictKeptWithWarning() {
        let inputSource = spec(49, .maskControl)
        let conflict = ShortcutRecorderView.conflict(for: inputSource, others: [])
        XCTAssertEqual(conflict?.blocking, false)
        XCTAssertTrue(conflict?.message.contains("Select the previous input source") ?? false)
        XCTAssertTrue(conflict?.message.contains("Kept") ?? false)
    }

    func testChordEqualToAnotherOpenDiveShortcutIsRefused() {
        let talk = spec(49, .maskAlternate)
        let conflict = ShortcutRecorderView.conflict(
            for: talk, others: [(name: "Open the command box", spec: talk)])
        XCTAssertEqual(conflict?.blocking, true)
        XCTAssertTrue(conflict?.message.contains("Open the command box") ?? false)
    }

    func testEscapeChordIsKeptForStopping() {
        let esc = spec(53, [.maskCommand, .maskAlternate])
        let conflict = ShortcutRecorderView.conflict(for: esc, others: [])
        XCTAssertEqual(conflict?.blocking, true)
        XCTAssertTrue(conflict?.message.contains("Esc is kept for stopping") ?? false)
    }

    func testPlainTalkChordHasNoConflict() {
        let optionSpace = spec(49, .maskAlternate)
        XCTAssertNil(ShortcutRecorderView.conflict(for: optionSpace, others: []))
    }

    // MARK: Optional shortcut store (SET-37 / SHR-4)

    private func scratchDefaults() -> UserDefaults {
        let suite = "ai.opendive.tests.settings.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    func testOpenShortcutDefaultsToCommandShiftSpace() {
        let defaults = scratchDefaults()
        let open = ShortcutStore.chord(
            keyCodeKey: ShortcutStore.openKeyCode, modifiersKey: ShortcutStore.openModifiers,
            default: ShortcutStore.defaultOpen, defaults: defaults)
        XCTAssertEqual(open, ShortcutStore.defaultOpen)
        XCTAssertEqual(open?.symbol, "⇧⌘Space")
        let stop = ShortcutStore.chord(
            keyCodeKey: ShortcutStore.stopKeyCode, modifiersKey: ShortcutStore.stopModifiers,
            default: nil, defaults: defaults)
        XCTAssertNil(stop)
    }

    func testSavingAndRemovingAnOptionalShortcut() {
        let defaults = scratchDefaults()
        let chord = spec(40, [.maskControl, .maskAlternate])  // ⌃⌥K
        ShortcutStore.save(
            chord, keyCodeKey: ShortcutStore.stopKeyCode,
            modifiersKey: ShortcutStore.stopModifiers, defaults: defaults)
        XCTAssertEqual(
            ShortcutStore.chord(
                keyCodeKey: ShortcutStore.stopKeyCode,
                modifiersKey: ShortcutStore.stopModifiers, default: nil, defaults: defaults),
            chord)
        // Remove stores "None" explicitly (-1), which must not fall back to the default.
        ShortcutStore.save(
            nil, keyCodeKey: ShortcutStore.openKeyCode, modifiersKey: ShortcutStore.openModifiers,
            defaults: defaults)
        XCTAssertNil(
            ShortcutStore.chord(
                keyCodeKey: ShortcutStore.openKeyCode, modifiersKey: ShortcutStore.openModifiers,
                default: ShortcutStore.defaultOpen, defaults: defaults))
        XCTAssertEqual(defaults.integer(forKey: ShortcutStore.openKeyCode), -1)
    }

    // MARK: Settings defaults

    func testDefaultOnTogglesReadTrueWhenUnset() {
        let defaults = scratchDefaults()
        XCTAssertTrue(SettingsDefaults.bool(SettingsKeys.showBuddy, default: true, defaults: defaults))
        XCTAssertTrue(SettingsDefaults.bool(SettingsKeys.followCursor, default: true, defaults: defaults))
        XCTAssertTrue(SettingsDefaults.bool(SettingsKeys.drawingOn, default: true, defaults: defaults))
        XCTAssertTrue(SettingsDefaults.bool(SettingsKeys.memoryEnabled, default: true, defaults: defaults))
        XCTAssertTrue(SettingsDefaults.bool(SettingsKeys.confirmRisky, default: true, defaults: defaults))
        XCTAssertFalse(SettingsDefaults.bool(SettingsKeys.driveConsent, default: false, defaults: defaults))
        XCTAssertFalse(SettingsDefaults.bool(SettingsKeys.seeSelf, default: false, defaults: defaults))
        XCTAssertFalse(
            SettingsDefaults.bool(SettingsKeys.drawingsVisible, default: false, defaults: defaults))
    }

    func testConfirmTimeoutDefaultsToThreeAndClampsTo1Through10() {
        let defaults = scratchDefaults()
        XCTAssertEqual(SettingsDefaults.confirmTimeoutSeconds(in: defaults), 3)
        defaults.set(0, forKey: SettingsKeys.confirmTimeoutSeconds)
        XCTAssertEqual(SettingsDefaults.confirmTimeoutSeconds(in: defaults), 1)
        defaults.set(99, forKey: SettingsKeys.confirmTimeoutSeconds)
        XCTAssertEqual(SettingsDefaults.confirmTimeoutSeconds(in: defaults), 10)
        defaults.set(7, forKey: SettingsKeys.confirmTimeoutSeconds)
        XCTAssertEqual(SettingsDefaults.confirmTimeoutSeconds(in: defaults), 7)
    }

    func testPointerToleranceFallsBackToStandard() {
        XCTAssertEqual(
            PointerTolerance(rawValue: "") ?? .standard, PointerTolerance.standard)
        XCTAssertEqual(PointerTolerance(rawValue: "assistive"), .assistive)
        XCTAssertEqual(PointerTolerance.standard.title, "Standard")
        XCTAssertEqual(PointerTolerance.standard.effective(for: .background), .standard)
    }

    func testModeExplanationsDescribeInputBehaviour() {
        XCTAssertEqual(SettingsView.modeExplanation("dry-run"), "Shows what it would do. Nothing is clicked.")
        XCTAssertEqual(
            SettingsView.modeExplanation("background"),
            "Acts in your apps while you keep working. Your pointer stays put.")
        XCTAssertEqual(
            SettingsView.modeExplanation("drive"),
            "Uses your real mouse and keyboard. Move to take over.")
        XCTAssertEqual(
            SettingsView.modeExplanation("guide"),
            "Explains, points and draws. You do the clicking; it never acts.")
    }

    func testLoginItemNotes() {
        XCTAssertEqual(
            LoginItem.note(for: .unavailable),
            "Available once OpenDive runs as an app from its bundle.")
        XCTAssertEqual(
            LoginItem.note(for: .needsApproval),
            "Approve OpenDive in System Settings > General > Login Items.")
        XCTAssertNil(LoginItem.note(for: .off))
        XCTAssertNil(LoginItem.note(for: .on))
        XCTAssertEqual(LoginItem.note(for: .off, error: "Could not turn on launch at login."),
                       "Could not turn on launch at login.")
    }

    // MARK: Memory store (MEM-2)

    func testMemoryEntriesAndClear() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("opendive-settings-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("memory.txt")
        try "  open Mail first \n\n\tlikes short replies\n".write(to: url, atomically: true, encoding: .utf8)
        XCTAssertEqual(MemoryStore.entries(from: url), ["open Mail first", "likes short replies"])
        MemoryStore.clear(url: url)
        XCTAssertEqual(MemoryStore.entries(from: url), [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(MemoryStore.entries(from: dir.appendingPathComponent("missing.txt")), [])
    }
}
