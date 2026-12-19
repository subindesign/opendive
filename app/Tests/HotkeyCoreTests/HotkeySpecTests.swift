import CoreGraphics
import XCTest

@testable import HotkeyCore

final class HotkeySpecTests: XCTestCase {
    // MARK: parse

    func testParseModifiersAndKey() {
        XCTAssertEqual(
            HotkeySpec.parse("ctrl+shift+k"),
            HotkeySpec(keyCode: 40, flags: [.maskControl, .maskShift], symbol: "⌃⇧K"))
        XCTAssertEqual(
            HotkeySpec.parse("alt+space"),
            HotkeySpec(keyCode: 49, flags: .maskAlternate, symbol: "⌥Space"))
        XCTAssertEqual(
            HotkeySpec.parse("cmd+h"),
            HotkeySpec(keyCode: 4, flags: .maskCommand, symbol: "⌘H"))
        XCTAssertEqual(
            HotkeySpec.parse("cmd+alt+escape"),
            HotkeySpec(keyCode: 53, flags: [.maskCommand, .maskAlternate], symbol: "⌥⌘Esc"))
        XCTAssertEqual(
            HotkeySpec.parse("ctrl+up"),
            HotkeySpec(keyCode: 126, flags: .maskControl, symbol: "⌃↑"))
        XCTAssertEqual(
            HotkeySpec.parse("ctrl+left"),
            HotkeySpec(keyCode: 123, flags: .maskControl, symbol: "⌃←"))
    }

    func testParseAcceptsAliasesCaseAndWhitespace() {
        let expected = HotkeySpec(keyCode: 40, flags: [.maskCommand, .maskShift], symbol: "⇧⌘K")
        XCTAssertEqual(HotkeySpec.parse(" CMD + SHIFT + k "), expected)
        XCTAssertEqual(HotkeySpec.parse("command+shift+k"), expected)
        XCTAssertEqual(HotkeySpec.parse("control+option+k")?.flags, [.maskControl, .maskAlternate])
        XCTAssertEqual(HotkeySpec.parse("ctrl+opt+k")?.flags, [.maskControl, .maskAlternate])
        XCTAssertEqual(
            HotkeySpec.parse("shift+cmd+k"), expected, "symbol is always in ⌃⌥⇧⌘ order")
        XCTAssertEqual(
            HotkeySpec.parse("shift+ctrl+k")?.symbol, "⌃⇧K", "symbol is always in ⌃⌥⇧⌘ order")
        XCTAssertEqual(HotkeySpec.parse("ctrl+esc"), HotkeySpec.parse("ctrl+escape"))
    }

    func testParseRejectsInvalidText() {
        let invalid = [
            "", "   ", "k", "cmd", "space", "cmd+", "cmd+shift", "cmd+unknown",
            "hyper+k", "cmd+shift+k+j", "cmd+cmd", "ctrl+ctrl",
        ]
        for text in invalid {
            XCTAssertNil(HotkeySpec.parse(text), "should not parse: \(text)")
        }
    }

    // MARK: from(keyCode:flags:)

    func testFromBuildsSymbolAndRequiresModifier() {
        XCTAssertEqual(
            HotkeySpec.from(keyCode: 49, flags: .maskAlternate),
            HotkeySpec(keyCode: 49, flags: .maskAlternate, symbol: "⌥Space"))
        XCTAssertEqual(
            HotkeySpec.from(keyCode: 40, flags: [.maskControl, .maskShift])?.symbol, "⌃⇧K")
        XCTAssertEqual(
            HotkeySpec.from(keyCode: 53, flags: [.maskCommand, .maskAlternate])?.symbol, "⌥⌘Esc")
        XCTAssertEqual(
            HotkeySpec.from(keyCode: 126, flags: .maskControl)?.symbol, "⌃↑")
        XCTAssertNil(HotkeySpec.from(keyCode: 40, flags: []))
        XCTAssertNil(HotkeySpec.from(keyCode: 40, flags: .maskAlphaShift))
        XCTAssertNil(HotkeySpec.from(keyCode: 40, flags: .maskSecondaryFn))
    }

    func testFromRejectsUnknownKeyCode() {
        XCTAssertNil(HotkeySpec.from(keyCode: 999, flags: .maskCommand))
        XCTAssertNil(HotkeySpec.from(keyCode: -1, flags: .maskCommand))
    }

    func testFromNormalizesNonModifierFlags() {
        let spec = HotkeySpec.from(
            keyCode: 40,
            flags: [.maskCommand, .maskShift, .maskAlphaShift, .maskSecondaryFn, .maskNumericPad])
        XCTAssertEqual(spec?.flags, [.maskCommand, .maskShift])
        XCTAssertEqual(spec?.symbol, "⇧⌘K")
    }

    func testSymbolRoundTripForEveryKey() {
        for (name, entry) in HotkeySpec.keys {
            guard let parsed = HotkeySpec.parse("cmd+\(name)") else {
                XCTFail("parse failed for \(name)")
                continue
            }
            XCTAssertEqual(parsed.keyCode, entry.0, name)
            XCTAssertEqual(parsed.flags, .maskCommand, name)
            XCTAssertEqual(parsed.symbol, "⌘" + entry.1, name)

            let rebuilt = HotkeySpec.from(keyCode: parsed.keyCode, flags: parsed.flags)
            XCTAssertEqual(rebuilt, parsed, name)
            XCTAssertEqual(rebuilt?.symbol, parsed.symbol, name)
            XCTAssertEqual(
                HotkeySpec.from(keyCode: parsed.keyCode, flags: parsed.flags)?.symbol,
                parsed.symbol, name)
        }
    }

    func testSymbolRoundTripForModifierCombinations() {
        let combos: [(String, CGEventFlags, String)] = [
            ("ctrl+space", .maskControl, "⌃Space"),
            ("alt+space", .maskAlternate, "⌥Space"),
            ("shift+space", .maskShift, "⇧Space"),
            ("cmd+space", .maskCommand, "⌘Space"),
            ("ctrl+alt+space", [.maskControl, .maskAlternate], "⌃⌥Space"),
            ("ctrl+shift+space", [.maskControl, .maskShift], "⌃⇧Space"),
            ("alt+cmd+space", [.maskAlternate, .maskCommand], "⌥⌘Space"),
            ("ctrl+alt+shift+cmd+k", [.maskControl, .maskAlternate, .maskShift, .maskCommand], "⌃⌥⇧⌘K"),
        ]
        for (text, flags, symbol) in combos {
            guard let parsed = HotkeySpec.parse(text) else {
                XCTFail("parse failed for \(text)")
                continue
            }
            XCTAssertEqual(parsed.flags, flags, text)
            XCTAssertEqual(parsed.symbol, symbol, text)
            XCTAssertEqual(
                HotkeySpec.from(keyCode: parsed.keyCode, flags: flags), parsed, text)
        }
    }

    // MARK: system conflicts

    func testSystemConflictTable() {
        let cases: [(String, String)] = [
            ("cmd+space", "Spotlight"),
            ("ctrl+space", "Input source switching"),
            ("alt+cmd+space", "Finder search"),
            ("cmd+tab", "App switcher"),
            ("cmd+shift+3", "Screenshots"),
            ("cmd+shift+4", "Screenshots"),
            ("cmd+shift+5", "Screenshots"),
            ("cmd+alt+escape", "Force Quit"),
            ("ctrl+up", "Mission Control / Spaces"),
            ("ctrl+down", "Mission Control / Spaces"),
            ("ctrl+left", "Mission Control / Spaces"),
            ("ctrl+right", "Mission Control / Spaces"),
            ("cmd+h", "Hide app"),
        ]
        for (chord, name) in cases {
            guard let spec = HotkeySpec.parse(chord) else {
                XCTFail("parse failed for \(chord)")
                continue
            }
            XCTAssertEqual(HotkeySpec.conflict(for: spec)?.name, name, chord)
            XCTAssertEqual(
                HotkeySpec.conflict(keyCode: spec.keyCode, flags: spec.flags)?.name, name, chord)
        }
        XCTAssertEqual(HotkeySpec.systemShortcuts.count, cases.count)
    }

    func testNonConflictingShortcuts() {
        XCTAssertNil(HotkeySpec.conflict(for: .optionSpace))
        for chord in ["cmd+shift+k", "ctrl+alt+m", "cmd+shift+space", "ctrl+escape", "cmd+6"] {
            XCTAssertNil(
                HotkeySpec.conflict(for: HotkeySpec.parse(chord)!), chord)
        }
    }

    func testConflictIgnoresNonModifierFlagsAndRequiresExactModifiers() {
        let withCaps = HotkeySpec(
            keyCode: 49, flags: [.maskCommand, .maskAlphaShift], symbol: "⌘Space")
        XCTAssertEqual(HotkeySpec.conflict(for: withCaps)?.name, "Spotlight")
        let withExtraShift = HotkeySpec(
            keyCode: 49, flags: [.maskCommand, .maskShift], symbol: "⇧⌘Space")
        XCTAssertNil(HotkeySpec.conflict(for: withExtraShift))
    }

    // MARK: default by layout count

    func testDefaultSelectionByInputSourceCount() {
        XCTAssertEqual(HotkeySpec.defaultSpec(enabledKeyboardInputSourceCount: 0), .optionSpace)
        XCTAssertEqual(HotkeySpec.defaultSpec(enabledKeyboardInputSourceCount: 1), .optionSpace)
        let multi = HotkeySpec.defaultSpec(enabledKeyboardInputSourceCount: 2)
        XCTAssertEqual(multi.keyCode, 49)
        XCTAssertEqual(multi.flags, [.maskControl, .maskShift])
        XCTAssertEqual(multi.symbol, "⌃⇧Space")
        XCTAssertEqual(multi, .controlShiftSpace)
        XCTAssertGreaterThanOrEqual(HotkeySpec.enabledKeyboardInputSourceCount(), 0)
    }

    // MARK: resolution order

    func testResolveOrder() {
        let envSpec = HotkeySpec.parse("cmd+shift+k")!
        let stored = HotkeySpec.parse("ctrl+alt+m")!
        let keyCode = Int(stored.keyCode)
        let modifiers = Int(stored.flags.rawValue)

        // A valid env wins over the stored pair and layout count.
        XCTAssertEqual(
            HotkeySpec.resolve(
                envValue: "cmd+shift+k", storedKeyCode: keyCode, storedModifiers: modifiers,
                layoutCount: 2),
            envSpec)
        // An invalid env falls through to the stored pair.
        XCTAssertEqual(
            HotkeySpec.resolve(
                envValue: "nonsense", storedKeyCode: keyCode, storedModifiers: modifiers,
                layoutCount: 2),
            stored)
        // Stored pair wins over the layout default.
        XCTAssertEqual(
            HotkeySpec.resolve(
                envValue: nil, storedKeyCode: keyCode, storedModifiers: modifiers,
                layoutCount: 2),
            stored)
        // Stored pair with no modifier is invalid -> default by layout count.
        XCTAssertEqual(
            HotkeySpec.resolve(
                envValue: nil, storedKeyCode: 40, storedModifiers: 0, layoutCount: 1),
            .optionSpace)
        XCTAssertEqual(
            HotkeySpec.resolve(
                envValue: nil, storedKeyCode: 40, storedModifiers: 0, layoutCount: 2),
            .controlShiftSpace)
        // Unknown stored keyCode -> default.
        XCTAssertEqual(
            HotkeySpec.resolve(
                envValue: nil, storedKeyCode: 999,
                storedModifiers: Int(CGEventFlags.maskCommand.rawValue), layoutCount: 2),
            .controlShiftSpace)
        // Missing or half-missing stored pair -> default.
        XCTAssertEqual(
            HotkeySpec.resolve(
                envValue: nil, storedKeyCode: nil, storedModifiers: nil, layoutCount: 1),
            .optionSpace)
        XCTAssertEqual(
            HotkeySpec.resolve(
                envValue: nil, storedKeyCode: nil, storedModifiers: nil, layoutCount: 3),
            .controlShiftSpace)
        XCTAssertEqual(
            HotkeySpec.resolve(
                envValue: nil, storedKeyCode: 40, storedModifiers: nil, layoutCount: 2),
            .controlShiftSpace)
    }

    func testCurrentReadsStoredPairAndEnv() {
        let suite = "HotkeyCoreTests-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            XCTFail("could not create suite defaults")
            return
        }
        defer { defaults.removePersistentDomain(forName: suite) }

        let stored = HotkeySpec.parse("ctrl+alt+m")!
        defaults.set(Int(stored.keyCode), forKey: HotkeySpec.keyCodeDefaultsKey)
        defaults.set(Int(stored.flags.rawValue), forKey: HotkeySpec.modifiersDefaultsKey)

        // Documented UserDefaults keys hold plain Ints.
        XCTAssertEqual(defaults.object(forKey: "opendive.hotkeyKeyCode") as? Int, Int(stored.keyCode))
        XCTAssertEqual(
            defaults.object(forKey: "opendive.hotkeyModifiers") as? Int,
            Int(stored.flags.rawValue))

        XCTAssertEqual(
            HotkeySpec.current(defaults: defaults, environment: [:], layoutCount: 2), stored)
        XCTAssertEqual(
            HotkeySpec.current(
                defaults: defaults, environment: ["OPENDIVE_HOTKEY": "cmd+shift+k"], layoutCount: 1),
            HotkeySpec.parse("cmd+shift+k"))
        XCTAssertEqual(
            HotkeySpec.current(
                defaults: defaults, environment: ["OPENDIVE_HOTKEY": "nonsense"], layoutCount: 2),
            stored)

        // Invalid stored modifiers fall back to the layout-aware default.
        defaults.set(0, forKey: HotkeySpec.modifiersDefaultsKey)
        XCTAssertEqual(
            HotkeySpec.current(defaults: defaults, environment: [:], layoutCount: 1), .optionSpace)
        XCTAssertEqual(
            HotkeySpec.current(defaults: defaults, environment: [:], layoutCount: 2),
            .controlShiftSpace)

        // No stored pair -> layout-aware default.
        defaults.removeObject(forKey: HotkeySpec.keyCodeDefaultsKey)
        defaults.removeObject(forKey: HotkeySpec.modifiersDefaultsKey)
        XCTAssertEqual(
            HotkeySpec.current(defaults: defaults, environment: [:], layoutCount: 1), .optionSpace)
        XCTAssertEqual(
            HotkeySpec.current(defaults: defaults, environment: [:], layoutCount: 2),
            .controlShiftSpace)
    }
}
