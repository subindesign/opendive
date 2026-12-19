import XCTest
@testable import SpeechCore

final class SpeechTextTests: XCTestCase {
    // MARK: spoken verbs

    func testSayLine() {
        XCTAssertEqual(
            SpeechText.extract(from: #"say "Clicking the search field""#),
            "Clicking the search field"
        )
    }

    func testDoneLine() {
        XCTAssertEqual(
            SpeechText.extract(from: #"done "Typed hello world""#),
            "Typed hello world"
        )
    }

    func testVerbIsCaseInsensitiveAndColonIsTolerated() {
        XCTAssertEqual(SpeechText.extract(from: #"Say "Done looking""#), "Done looking")
        XCTAssertEqual(SpeechText.extract(from: #"DONE "all set""#), "all set")
        XCTAssertEqual(SpeechText.extract(from: #"say: "colon form""#), "colon form")
        XCTAssertEqual(SpeechText.extract(from: #"done: "colon form""#), "colon form")
        XCTAssertEqual(SpeechText.extract(from: #"say : "spaced colon""#), "spaced colon")
    }

    func testSingleQuotedAndUnquotedTails() {
        XCTAssertEqual(SpeechText.extract(from: "say 'hello there'"), "hello there")
        XCTAssertEqual(SpeechText.extract(from: "done all done"), "all done")
    }

    func testSurroundingWhitespaceAndPaddingAreTrimmed() {
        XCTAssertEqual(SpeechText.extract(from: #"  say "  padded reply  "  "#), "padded reply")
        XCTAssertEqual(SpeechText.extract(from: "say \"line one\nline two\""), "line one\nline two")
    }

    // MARK: not spoken

    func testOtherVerbsAreNil() {
        let lines = [
            #"click 100 200"#,
            #"double 10 20"#,
            #"type "hello world""#,
            #"press cmd+c"#,
            #"scroll 10 20 0 3"#,
            "wait 500",
            #"open "Safari""#,
            #"point "Click the Apply button""#,
            #"drag 1 1 2 2"#,
            #"move 5 5"#,
            #"circle 100 100 60 "here""#,
            #"label 1 2 "a label""#,
            "clear",
            #"hold cmd"#,
            #"release cmd"#,
        ]
        for line in lines {
            XCTAssertNil(SpeechText.extract(from: line), "should not speak: \(line)")
        }
    }

    func testUnknownAndPrefixVerbsAreNil() {
        XCTAssertNil(SpeechText.extract(from: #"say2 "hello""#))
        XCTAssertNil(SpeechText.extract(from: #"doner "hello""#))
        XCTAssertNil(SpeechText.extract(from: "sayhello"))
        XCTAssertNil(SpeechText.extract(from: #"sayso "hello""#))
    }

    func testEmptyInputsAreNil() {
        XCTAssertNil(SpeechText.extract(from: ""))
        XCTAssertNil(SpeechText.extract(from: "   \t\n "))
        XCTAssertNil(SpeechText.extract(from: "say"))
        XCTAssertNil(SpeechText.extract(from: "done"))
        XCTAssertNil(SpeechText.extract(from: #"say """#))
        XCTAssertNil(SpeechText.extract(from: #"done """#))
        XCTAssertNil(SpeechText.extract(from: #"say "   ""#))
        XCTAssertNil(SpeechText.extract(from: "say "))
    }

    func testMalformedQuotesAreNil() {
        XCTAssertNil(SpeechText.extract(from: #"say "unterminated"#))
        XCTAssertNil(SpeechText.extract(from: #"done "one" extra"#))
        XCTAssertNil(SpeechText.extract(from: #"say ""#))
        XCTAssertNil(SpeechText.extract(from: "say '"))
    }

    // MARK: escapes

    func testEscapedQuotesAndNewlines() {
        XCTAssertEqual(
            SpeechText.extract(from: "say \"She said \\\"hi\\\"\""),
            "She said \"hi\""
        )
        XCTAssertEqual(
            SpeechText.extract(from: #"say "line one\nline two""#),
            "line one\nline two"
        )
        XCTAssertEqual(
            SpeechText.extract(from: #"done "a\tb""#),
            "a\tb"
        )
        XCTAssertEqual(
            SpeechText.extract(from: #"done "C:\\Users\\me""#),
            #"C:\Users\me"#
        )
        XCTAssertEqual(
            SpeechText.extract(from: "say 'it\\'s fine'"),
            "it's fine"
        )
        // Unknown escapes and a trailing backslash stay literal.
        XCTAssertEqual(
            SpeechText.extract(from: #"say "unknown \q escape""#),
            #"unknown \q escape"#
        )
        XCTAssertEqual(SpeechText.extract(from: #"say trailing \"#), #"trailing \"#)
    }

    // MARK: truncation

    func testTruncationDefaultsToMaxChars() {
        XCTAssertEqual(SpeechText.maxChars, 300)
        let long = String(repeating: "a", count: 400)
        let spoken = SpeechText.extract(from: "done \"\(long)\"")
        XCTAssertEqual(spoken?.count, 300)
        XCTAssertEqual(spoken, String(repeating: "a", count: 300))
    }

    func testTruncationCountsCharactersNotBytes() {
        let korean = String(repeating: "가", count: 350)
        let spoken = SpeechText.extract(from: #"say "\#(korean)""#)
        XCTAssertEqual(spoken?.count, 300)
        XCTAssertTrue(spoken?.hasSuffix("가") ?? false)
    }

    func testTruncationHonoursCustomLimitAndTrimsTheCut() {
        XCTAssertEqual(SpeechText.extract(from: #"say "one two three""#, maxChars: 7), "one two")
        // Cutting at 4 leaves a trailing space, which is trimmed away.
        XCTAssertEqual(SpeechText.extract(from: #"say "one two three""#, maxChars: 4), "one")
        XCTAssertEqual(SpeechText.extract(from: #"say "one two three""#, maxChars: 100), "one two three")
        // Leading padding is trimmed before the cut; a zero limit leaves nothing.
        XCTAssertEqual(SpeechText.extract(from: #"say "   hello""#, maxChars: 3), "hel")
        XCTAssertNil(SpeechText.extract(from: #"say "hello""#, maxChars: 0))
    }

    func testTruncationHappensAfterUnescaping() {
        // `\n` is two characters in the line but one in the text.
        let line = "say \"" + String(repeating: "ab\\n", count: 120) + "\""
        let spoken = SpeechText.extract(from: line, maxChars: 5)
        XCTAssertEqual(spoken, "ab\nab")
    }

    // MARK: language

    func testHangulDetection() {
        XCTAssertTrue(SpeechText.containsHangul("안녕하세요"))
        XCTAssertTrue(SpeechText.containsHangul("Done: 음악을 틀었어요"))
        XCTAssertTrue(SpeechText.containsHangul("ㄱ"))  // compatibility Jamo
        XCTAssertTrue(SpeechText.containsHangul("한글 and English"))
        XCTAssertFalse(SpeechText.containsHangul("Hello, OpenDive 123"))
        XCTAssertFalse(SpeechText.containsHangul(""))
        XCTAssertFalse(SpeechText.containsHangul("日本語"))
    }

    func testLanguageCodeFollowsScript() {
        XCTAssertEqual(SpeechText.languageCode(for: "안녕하세요, 오픈다이브입니다."), "ko")
        XCTAssertEqual(SpeechText.languageCode(for: "Hello, this is OpenDive."), "en")
        XCTAssertEqual(SpeechText.languageCode(for: "Typed hello world"), "en")
    }
}
