//
//  BrowserSessionRecoveryCopyTests.swift
//  PinemeterTests
//
//  Locks the per-provider login prompt (D-03) and the "reconnected" copy
//  (D-04) so the real recheck window and the real site names never drift
//  from what the code actually does.
//

import XCTest
@testable import Pinemeter

final class BrowserSessionRecoveryCopyTests: XCTestCase {
    private let refusedAt = Date(timeIntervalSince1970: 1_800_000_000)

    func test_chatGPT_statesTheRefusalAndItsTimeAsAPastEvent() throws {
        let copy = try XCTUnwrap(BrowserLoginPromptCopy(provider: .chatGPT, refusedAt: refusedAt))
        let time = refusedAt.formatted(date: .abbreviated, time: .shortened)

        XCTAssertEqual(copy.title, "ChatGPT Sign-In Failed")
        XCTAssertEqual(
            copy.message,
            "ChatGPT refused your saved sign-in (\(time)), and Pinemeter could not restore it from your browsers. "
                + "Codex routes use your ChatGPT account. If ChatGPT still needs a sign-in, open chatgpt.com here "
                + "and sign in with Chrome, Safari, or Firefox. Pinemeter then rechecks your browsers every "
                + "30 seconds for 10 minutes and reconnects automatically."
        )
        XCTAssertEqual(
            copy.signInButton,
            BrowserSignInButton(title: "Open chatgpt.com", url: URL(string: "https://chatgpt.com/auth/login")!)
        )
        XCTAssertEqual(copy.dismissButtonTitle, "Later")
    }

    func test_claudeWithoutARefusal_saysWhatFailedAndWhen() throws {
        let copy = try XCTUnwrap(BrowserLoginPromptCopy(provider: .claude, refusedAt: nil, now: refusedAt))
        let time = refusedAt.formatted(date: .abbreviated, time: .shortened)

        XCTAssertEqual(copy.title, "Claude Sign-In Failed")
        XCTAssertTrue(copy.message.hasPrefix("Pinemeter could not restore your Claude browser session (\(time))."))
        XCTAssertFalse(copy.message.contains("refused"))
        XCTAssertTrue(copy.message.contains("Claude routes use your Claude account."))
        XCTAssertEqual(
            copy.signInButton,
            BrowserSignInButton(title: "Open claude.ai", url: URL(string: "https://claude.ai/login")!)
        )
    }

    func test_gemini_hasNoSignInMessage() {
        XCTAssertNil(BrowserLoginPromptCopy(provider: .gemini, refusedAt: refusedAt))
    }

    func test_secondsAndMinutes_areDerivedFromThePolicy() throws {
        let copy = try XCTUnwrap(BrowserLoginPromptCopy(
            provider: .chatGPT,
            refusedAt: refusedAt,
            policy: BrowserRecoveryWatchPolicy(interval: .seconds(15), maxAttempts: 8)
        ))

        XCTAssertTrue(copy.message.contains("every 15 seconds for 2 minutes"), copy.message)
    }

    func test_reconnectedCopy_chatGPT() {
        let notice = BrowserReconnectedNotice(provider: .chatGPT)
        XCTAssertEqual(notice.title, "ChatGPT reconnected")
        XCTAssertEqual(notice.body, "Codex routes use fresh ChatGPT quota again.")
    }

    func test_reconnectedCopy_claude() {
        let notice = BrowserReconnectedNotice(provider: .claude)
        XCTAssertEqual(notice.title, "Claude reconnected")
        XCTAssertEqual(notice.body, "Claude routes use fresh Claude quota again.")
    }
}
