import XCTest

@testable import OpenDive

/// "Sign in with ChatGPT": the pure pieces of the `codex login` run — the
/// arguments, the timeout, the help text, the sign-in link filter, the
/// failure wording and the output buffer that finds the link across pipe
/// reads. No Process or browser is run.
final class ChatGPTPlanOptionTests: XCTestCase {
    func testSignInRunsCodexLoginOnly() {
        XCTAssertEqual(ChatGPTPlan.signInArguments, ["login"])
        XCTAssertEqual(ChatGPTPlan.signInTimeout, 180)
    }

    func testSignInHelpUsesOpenDiveWording() {
        XCTAssertEqual(ChatGPTPlan.signInHelp, "Runs codex login for you, then switches OpenDive to your ChatGPT plan. "
            + "Codex opens its sign-in page and keeps its own sign-in; OpenDive never sees it.")
    }

    func testSignInIsOfferedOnlyWhenCodexIsInstalledAndNotOnTheChatGPTPlan() {
        XCTAssertTrue(ChatGPTPlan.SignIn.signedOut.canSignIn)
        XCTAssertTrue(ChatGPTPlan.SignIn.apiKey.canSignIn)
        XCTAssertTrue(ChatGPTPlan.SignIn.unknown.canSignIn)
        XCTAssertFalse(ChatGPTPlan.SignIn.chatgpt.canSignIn)
        XCTAssertFalse(ChatGPTPlan.SignIn.missing.canSignIn)
        XCTAssertFalse(ChatGPTPlan.SignIn.unchecked.canSignIn)
    }

    func testOnlyOpenAIsOwnHTTPSSignInPageIsEverOffered() {
        let good =
            "Starting local login server on http://localhost:1455.\n"
            + "If your browser did not open, navigate to this URL to authenticate:\n\n"
            + "https://auth.openai.com/oauth/authorize?response_type=code&client_id=app_x&state=abc\n"
        XCTAssertEqual(
            ChatGPTPlan.signInPage(in: good)?.absoluteString,
            "https://auth.openai.com/oauth/authorize?response_type=code&client_id=app_x&state=abc")
        XCTAssertEqual(
            ChatGPTPlan.signInPage(in: "go to <https://auth.openai.com/x>.")?.host, "auth.openai.com")
        XCTAssertNil(ChatGPTPlan.signInPage(in: "http://auth.openai.com/oauth"), "not HTTPS")
        XCTAssertNil(ChatGPTPlan.signInPage(in: "https://auth.openai.com.evil.example/oauth"))
        XCTAssertNil(ChatGPTPlan.signInPage(in: "https://evil.example/https://auth.openai.com/"))
        let withUser = "https://" + "user" + "@auth.openai.com/oauth"
        XCTAssertNil(ChatGPTPlan.signInPage(in: withUser), "a user part before the host")
        XCTAssertNil(ChatGPTPlan.signInPage(in: "https://auth.openai.com:8443/oauth"))
        XCTAssertNil(ChatGPTPlan.signInPage(in: "http://localhost:1455/auth/callback"))
    }

    func testLoginOutputFindsALinkSplitAcrossReadsAndOffersItOnce() {
        let out = LoginOutput()
        XCTAssertNil(
            out.add(
                Data(
                    ("Starting local login server on http://localhost:1455.\n"
                        + "If your browser did not open, navigate to this URL:\n\n"
                        + "https://auth.openai.").utf8)))
        let url = out.add(
            Data("com/oauth/authorize?response_type=code&client_id=app_x\n".utf8))
        XCTAssertEqual(
            url?.absoluteString,
            "https://auth.openai.com/oauth/authorize?response_type=code&client_id=app_x")
        XCTAssertNil(
            out.add(Data("https://auth.openai.com/oauth/again\n".utf8)), "offered once")
    }

    func testLoginOutputWaitsForTheFinalChunkWhenTheLinkHasNoNewline() {
        let out = LoginOutput()
        XCTAssertNil(out.add(Data("https://auth.openai.com/oauth/authorize?x=1".utf8)))
        let url = out.add(Data(), last: true)
        XCTAssertEqual(url?.host, "auth.openai.com")
    }

    func testLoginOutputIgnoresLinksThatAreNotOpenAIsOwnHTTPSPage() {
        let out = LoginOutput()
        XCTAssertNil(
            out.add(
                Data(
                    ("http://localhost:1455/auth/callback\n"
                        + "https://auth.openai.com.evil.example/oauth\n").utf8)))
        XCTAssertNil(out.add(Data("https://evil.example/oauth\n".utf8), last: true))
    }

    func testEachWaySignInCanEndSaysWhatHappened() {
        XCTAssertNil(
            ChatGPTPlan.signInFailure(
                exitCode: 0, timedOut: false, cancelled: false, after: .chatgpt))
        XCTAssertEqual(
            ChatGPTPlan.signInFailure(
                exitCode: 15, timedOut: false, cancelled: true, after: .signedOut),
            "Sign-in cancelled.")
        XCTAssertTrue(
            ChatGPTPlan.signInFailure(
                exitCode: 15, timedOut: true, cancelled: false, after: .signedOut)?
                .contains("longer than 3 minutes") == true)
        XCTAssertTrue(
            ChatGPTPlan.signInFailure(
                exitCode: 0, timedOut: false, cancelled: false, after: .apiKey)?
                .contains("still signed in with an API key") == true)
        XCTAssertEqual(
            ChatGPTPlan.signInFailure(
                exitCode: 1, timedOut: false, cancelled: false, after: .signedOut),
            "Codex could not finish signing in (exit 1). Try again.")
        XCTAssertTrue(
            ChatGPTPlan.signInFailure(
                exitCode: 0, timedOut: false, cancelled: false, after: .unknown)?
                .contains("did not report a ChatGPT sign-in") == true)
    }
}
