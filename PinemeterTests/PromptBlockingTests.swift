//
//  PromptBlockingTests.swift
//  PinemeterTests
//
//  A sign-in alert nobody answered held the main actor, so no refresh ran and
//  every broker pick waited for one (#497). These tests pin both halves of the
//  fix: a message on screen blocks nothing, and a pick does not depend on a
//  refresh ever finishing.
//

import AppKit
import XCTest
@testable import Pinemeter

@MainActor
final class PromptBlockingTests: XCTestCase {
    private nonisolated static let model = "codex/gpt-6-astra"

    override func setUp() async throws {
        _ = NSApplication.shared
    }

    // MARK: - Acceptance

    func test_signInMessageHeldOpen_refreshCompletesAndPickAnswers() async throws {
        let presenter = MessagePanelPresenter()
        let claudeMessage = SessionKeyImportPromptCoordinator.loginPanelID(for: .claude)
        defer { presenter.panel(id: claudeMessage)?.dismiss() }
        let refreshes = Counter()
        let broker = try makeService(decide: Self.degradedDecide)
        let appModel = makeAppModel(broker: broker, prompt: Self.show(in: presenter))
        defer { appModel.browserRecoveryWatchTask?.cancel() }
        await broker.setRefreshHandler {
            await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
            refreshes.increment()
        }

        let first = await finishes(within: 10) { await appModel.refreshConfiguredUsageProviders(forceRefresh: true) }
        XCTAssertTrue(first, "the refresh that raised the message must complete")
        let panel = try XCTUnwrap(presenter.panel(id: claudeMessage))
        XCTAssertTrue(panel.window.isVisible)

        let decision = await answer(from: broker, within: 10)

        XCTAssertNotNil(decision, "a pick must answer while the message is open")
        XCTAssertEqual(refreshes.count, 1, "and the refresh behind the pick must complete")
        XCTAssertTrue(panel.window.isVisible, "nobody answered the message")
    }

    func test_pickAnswersWithinItsLimit_whileARefreshNeverReturns() async throws {
        let service = try makeService(pickRefreshWait: 0.2)
        await service.updateOracleSnapshot(Self.oracle(used: 50, age: 7200))
        await service.setRefreshHandler { await Self.never() }

        let decision = await answer(from: service, within: 5)

        let picked = try XCTUnwrap(decision, "the pick waited for a refresh that never returns")
        XCTAssertEqual(picked.model, Self.model)
        XCTAssertTrue(picked.degraded, "an old reading is reported like any other stale one")
        XCTAssertEqual(picked.retryable, true)
        let status = await service.status()
        XCTAssertTrue(status.oracle.stale)
    }

    // MARK: - Bounded refresh

    func test_limitReached_keepsTheCreditReserveHold() async throws {
        let service = try makeService(pickRefreshWait: 0.2)
        await service.updateOracleSnapshot(Self.oracle(used: 100, age: 7200, creditBalance: 10))
        await service.setRefreshHandler { await Self.never() }

        let decision = await answer(from: service, within: 5)

        XCTAssertEqual(decision?.source, .forcedDegraded)
        XCTAssertEqual(decision?.degraded, true)
    }

    func test_limitReached_honorsACooldownSetDuringTheWait() async throws {
        let other = BrokerCandidate(route: .codex, model: "gpt-6-luna")
        let service = try makeService(pickRefreshWait: 0.5, extra: [other])
        await service.updateOracleSnapshot(Self.oracle(used: 50, age: 7200))
        await service.setRefreshHandler {
            try await service.down(target: Self.model, minutes: 60)
            await Self.never()
        }

        let decision = await answer(from: service, within: 5)

        XCTAssertEqual(decision?.model, other.id)
    }

    func test_stuckRefresh_isJoinedThenReplaced() async throws {
        let clock = TestClock()
        let refreshes = Counter()
        let service = try makeService(pickRefreshWait: 0.2, clock: clock, decide: Self.degradedDecide)
        await service.setRefreshHandler {
            refreshes.increment()
            await Self.never()
        }

        _ = await answer(from: service, within: 5)
        clock.advance(20)
        _ = await answer(from: service, within: 5)
        XCTAssertEqual(refreshes.count, 1, "a second refresh would only hang beside the first")

        clock.advance(BrokerService.stuckRefreshRetryInterval)
        _ = await answer(from: service, within: 5)
        XCTAssertEqual(refreshes.count, 2, "one hang must not end refreshing for good")
    }

    func test_refreshTool_reportsARefreshThatIsStillRunning() async throws {
        let service = try makeService(refreshLimit: 0.2)
        await service.setRefreshHandler { await Self.never() }

        let refresh = Task { () -> BrokerRefreshStillRunning? in
            do { try await service.refresh() } catch { return error as? BrokerRefreshStillRunning }
            return nil
        }
        let error = await BoundedWait.value(of: refresh, within: 5).flatMap { $0 }

        XCTAssertEqual(error, BrokerRefreshStillRunning(limitSeconds: 0.2))
    }

    // MARK: - Status

    func test_status_reportsARefreshOnlyPastItsLimit() async throws {
        let clock = TestClock()
        let startedAt = clock.now
        let service = try makeService(pickRefreshWait: 0.1, clock: clock, decide: Self.degradedDecide)
        await service.setRefreshHandler { await Self.never() }
        _ = await answer(from: service, within: 5)

        clock.advance(45)
        let atLimit = await service.status()
        XCTAssertNil(atLimit.stuckRefresh)

        clock.advance(1)
        let status = await service.status()
        XCTAssertEqual(
            status.stuckRefresh,
            BrokerStatus.StuckRefresh(startedAt: startedAt, ageSeconds: 46, limitSeconds: 45)
        )
        XCTAssertTrue(try status.jsonString().contains("\"stuckRefresh\":{"))
    }

    func test_status_reportsTheAppsOwnStuckRefresh_untilItFinishes() async throws {
        let clock = TestClock()
        let service = try makeService(clock: clock)
        let id = UUID()
        await service.usageRefreshStarted(id)
        clock.advance(60)

        let stuck = await service.status()
        XCTAssertEqual(stuck.stuckRefresh?.ageSeconds, 60)

        await service.usageRefreshFinished(id)
        let healthy = await service.status()
        XCTAssertNil(healthy.stuckRefresh)
        XCTAssertFalse(try healthy.jsonString().contains("stuckRefresh"))
    }

    // MARK: - Refresh path

    /// The browser scan can sit behind a macOS Keychain prompt. The refresh
    /// moves on without it.
    func test_refreshCompletes_whileBrowserRecoveryNeverReturns() async throws {
        let broker = try makeService()
        let appModel = makeAppModel(broker: broker, importService: HangingImportService(), recoveryLimit: 0.2) { _ in }

        let finished = await finishes(within: 10) {
            await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
        }

        XCTAssertTrue(finished)
    }

    // MARK: - Messages

    func test_panelIsAlwaysLargeEnoughToSeeAndDismiss() {
        let short = MessagePanel(content: Self.content(message: "")) {}
        let long = MessagePanel(content: Self.content(message: String(repeating: "A long reason. ", count: 80))) {}

        XCTAssertEqual(short.window.contentLayoutRect.width, MessagePanel.width, accuracy: 1)
        XCTAssertGreaterThanOrEqual(short.window.contentLayoutRect.height, MessagePanel.minimumHeight)
        XCTAssertGreaterThan(long.window.contentLayoutRect.height, short.window.contentLayoutRect.height)
        XCTAssertEqual(MessagePanel.height(fitting: 6), MessagePanel.minimumHeight)
        XCTAssertEqual(MessagePanel.height(fitting: .infinity), MessagePanel.minimumHeight)
        XCTAssertFalse(short.window.hidesOnDeactivate, "the app is rarely active, so the message would vanish")
    }

    func test_closingAMessage_runsNoChoice() throws {
        let presenter = MessagePanelPresenter()
        var chosen = 0
        var closed = 0
        presenter.show(id: "m", content: Self.content { chosen += 1 }) { closed += 1 }
        let panel = try XCTUnwrap(presenter.panel(id: "m"))

        panel.dismiss()
        panel.choose(0)

        XCTAssertEqual(chosen, 0)
        XCTAssertEqual(closed, 1)
        XCTAssertNil(presenter.panel(id: "m"))
    }

    func test_choice_runsOnceAndClosesTheMessage() throws {
        let presenter = MessagePanelPresenter()
        var chosen = 0
        var closed = 0
        presenter.show(id: "m", content: Self.content { chosen += 1 }) { closed += 1 }
        let panel = try XCTUnwrap(presenter.panel(id: "m"))

        panel.choose(0)
        panel.choose(0)

        XCTAssertEqual(chosen, 1)
        XCTAssertEqual(closed, 1)
        XCTAssertNil(presenter.panel(id: "m"))
    }

    func test_replacedMessage_isNotReportedAsClosed() {
        let presenter = MessagePanelPresenter()
        var closed: [String] = []
        presenter.show(id: "m", content: Self.content()) { closed.append("first") }
        presenter.show(id: "m", content: Self.content()) { closed.append("second") }
        XCTAssertEqual(closed, [])

        presenter.panel(id: "m")?.dismiss()
        XCTAssertEqual(closed, ["second"])
    }

    /// Two providers get two messages, and a repeat failure opens no other one.
    func test_eachProviderHasOneMessage() throws {
        let presenter = MessagePanelPresenter()
        let show = Self.show(in: presenter)
        show([.chatGPT])
        let first = try XCTUnwrap(presenter.panel(id: SessionKeyImportPromptCoordinator.loginPanelID(for: .chatGPT)))
        show([.claude, .chatGPT, .gemini])

        XCTAssertTrue(presenter.panel(id: SessionKeyImportPromptCoordinator.loginPanelID(for: .chatGPT)) === first)
        XCTAssertEqual(signInChoices(presenter, .chatGPT), ["Open chatgpt.com"])
        XCTAssertEqual(signInChoices(presenter, .claude), ["Open claude.ai"])
        XCTAssertNil(signInChoices(presenter, .gemini))
        closeSignInMessages(presenter)
    }

    /// A repeat failure keeps the open message. The recovery closes it, and the
    /// next failure opens a new one.
    func test_signInMessage_closesWhenTheProviderRecovers() async throws {
        let presenter = MessagePanelPresenter()
        let id = SessionKeyImportPromptCoordinator.loginPanelID(for: .claude)
        let usage = SwitchableUsageService()
        let appModel = makeAppModel(
            broker: try makeService(), usageService: usage, closePrompt: Self.close(in: presenter),
            prompt: Self.show(in: presenter)
        )
        defer { appModel.browserRecoveryWatchTask?.cancel() }

        await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
        let message = try XCTUnwrap(presenter.panel(id: id))
        XCTAssertNotNil(appModel.browserSignInRefusedAt(.claude))
        await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
        XCTAssertTrue(presenter.panel(id: id) === message)

        await usage.setWorking(true)
        await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
        XCTAssertNil(appModel.browserSignInRefusedAt(.claude))
        XCTAssertNil(presenter.panel(id: id))
        XCTAssertFalse(message.window.isVisible)

        await usage.setWorking(false)
        await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
        let next = try XCTUnwrap(presenter.panel(id: id))
        XCTAssertFalse(next === message)
        XCTAssertTrue(next.window.isVisible)
        next.dismiss()
        XCTAssertNil(presenter.panel(id: id))
    }

    /// "Later" closes the message, not the episode: the same failure asks once.
    func test_dismissedMessage_doesNotReturnForTheSameFailure() async throws {
        let presenter = MessagePanelPresenter()
        let id = SessionKeyImportPromptCoordinator.loginPanelID(for: .claude)
        let appModel = makeAppModel(
            broker: try makeService(), watchPolicy: .init(interval: .milliseconds(1), maxAttempts: 1),
            watchSleep: { _ in }, closePrompt: Self.close(in: presenter), prompt: Self.show(in: presenter)
        )
        await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
        try XCTUnwrap(presenter.panel(id: id)).dismiss()
        await appModel.browserRecoveryWatchTask?.value

        await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
        XCTAssertNil(presenter.panel(id: id))
    }

    // MARK: - Buttons of a message that outlived the failure

    func test_buttons_onAProviderThatWorks_doNothing() async throws {
        let usage = SwitchableUsageService()
        await usage.setWorking(true)
        let scans = Self.emptyScan()
        let notices = NotificationServiceSpy()
        let appModel = makeAppModel(
            broker: try makeService(), usageService: usage, importService: scans, notifications: notices
        ) { _ in XCTFail("nothing to sign in to") }
        await appModel.refreshConfiguredUsageProviders(forceRefresh: true)

        await appModel.reconnectBrowserSession(for: .claude)
        await appModel.browserSignInOpened(for: .claude)

        let scanned = await scans.requestedSources
        XCTAssertTrue(scanned.isEmpty)
        XCTAssertNil(appModel.browserRecoveryWatchTask)
        XCTAssertEqual(notices.sentReconnectedProviders, [])
    }

    func test_buttons_onAProviderThatFails_stillAct() async throws {
        let scans = Self.emptyScan()
        var prompts: [[CredentialProvider]] = []
        let appModel = makeAppModel(
            broker: try makeService(), usageService: SwitchableUsageService(), importService: scans
        ) { prompts.append($0) }
        defer { appModel.browserRecoveryWatchTask?.cancel() }
        await appModel.refreshUsage(forceRefresh: true)

        await appModel.browserSignInOpened(for: .claude)
        XCTAssertNotNil(appModel.browserRecoveryWatchTask)

        await appModel.reconnectBrowserSession(for: .claude)
        let scanned = await scans.requestedSources
        XCTAssertFalse(scanned.isEmpty)
        XCTAssertEqual(prompts, [[.claude]])
    }

    /// A poll that still runs says nothing, so a click goes by the last one
    /// that finished.
    func test_buttons_goByTheLastFinishedPoll_whileAnotherRuns() async throws {
        let usage = SwitchableUsageService()
        await usage.setWorking(true)
        let scans = Self.emptyScan()
        let notices = NotificationServiceSpy()
        let appModel = makeAppModel(
            broker: try makeService(), usageService: usage, importService: scans, notifications: notices
        ) { _ in }
        defer { appModel.browserRecoveryWatchTask?.cancel() }
        await appModel.refreshUsage(forceRefresh: true)

        var poll = await startHeldPoll(appModel, usage)
        await appModel.reconnectBrowserSession(for: .claude)
        await appModel.browserSignInOpened(for: .claude)
        let scanned = await scans.requestedSources
        XCTAssertTrue(scanned.isEmpty)
        XCTAssertNil(appModel.browserRecoveryWatchTask)
        await usage.setWorking(false)
        await usage.setHeld(false)
        await poll.value

        poll = await startHeldPoll(appModel, usage)
        await appModel.browserSignInOpened(for: .claude)
        XCTAssertNotNil(appModel.browserRecoveryWatchTask)
        XCTAssertEqual(notices.sentReconnectedProviders, [])
        await usage.setHeld(false)
        await poll.value
    }

    /// A click on an alert that outlived the failure still does something: it
    /// refreshes the provider once. A poll that already runs is that refresh.
    func test_reconnect_onAProviderThatWorks_refreshesItOnce() async throws {
        let usage = SwitchableUsageService()
        await usage.setWorking(true)
        let scans = Self.emptyScan()
        let notices = NotificationServiceSpy()
        let appModel = makeAppModel(
            broker: try makeService(), usageService: usage, importService: scans, notifications: notices
        ) { _ in XCTFail("nothing to sign in to") }
        await appModel.refreshUsage(forceRefresh: true)

        await appModel.reconnectBrowserSession(for: .claude)
        await waitUntil { await usage.requests == 2 }
        await waitUntil { !appModel.isRefreshing }

        let poll = await startHeldPoll(appModel, usage)
        await waitUntil { await usage.requests == 3 }
        await appModel.reconnectBrowserSession(for: .claude)
        try await Task.sleep(for: .milliseconds(50))
        await usage.setHeld(false)
        await poll.value
        let requests = await usage.requests
        XCTAssertEqual(requests, 3, "no second poll starts beside the running one")
        let scanned = await scans.requestedSources
        XCTAssertTrue(scanned.isEmpty)
        XCTAssertNil(appModel.browserRecoveryWatchTask)
        XCTAssertEqual(notices.sentReconnectedProviders, [])
    }

    /// No poll has finished yet and the running one is stuck, so nobody knows
    /// whether the provider works. The click acts, and claims nothing.
    func test_buttons_actWithoutANotice_whenNoPollHasFinished() async throws {
        let usage = SwitchableUsageService()
        await usage.setWorking(true)
        let scans = Self.emptyScan()
        let notices = NotificationServiceSpy()
        let appModel = makeAppModel(
            broker: try makeService(), usageService: usage, importService: scans, notifications: notices,
            watchPolicy: .init(interval: .milliseconds(1), maxAttempts: 2), watchSleep: { _ in }
        ) { _ in }
        appModel.claudeCredentialState = Self.claudeState(.valid)
        let poll = await startHeldPoll(appModel, usage)

        let reconnected = await finishes(within: 10) { await appModel.reconnectBrowserSession(for: .claude) }
        XCTAssertTrue(reconnected)
        await appModel.browserRecoveryWatchTask?.value
        let afterReconnect = await scans.requestedSources.count
        XCTAssertGreaterThan(afterReconnect, 0, "Reconnect must still scan")

        let opened = await finishes(within: 10) { await appModel.browserSignInOpened(for: .claude) }
        XCTAssertTrue(opened)
        await appModel.browserRecoveryWatchTask?.value
        let afterSignIn = await scans.requestedSources.count
        XCTAssertGreaterThan(afterSignIn, afterReconnect, "the recheck must still scan")

        XCTAssertTrue(appModel.isRefreshing, "the poll is still running")
        await usage.setHeld(false)
        await poll.value
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(notices.sentReconnectedProviders, [])
    }

    /// A click during a stuck poll starts a recheck without knowing whether the
    /// provider fails. Only a poll that shows a failure earns the notice.
    func test_recheckAfterAStuckPoll_announcesOnlyAFailureItSaw() async throws {
        for fails in [false, true] {
            let usage = SwitchableUsageService()
            await usage.setWorking(true)
            let notices = NotificationServiceSpy()
            let gate = SleepGate()
            let appModel = makeAppModel(
                broker: try makeService(), usageService: usage, notifications: notices,
                watchSleep: { _ in try await gate.wait() }
            ) { _ in }
            appModel.claudeCredentialState = Self.claudeState(.valid)
            let poll = await startHeldPoll(appModel, usage)
            await appModel.browserSignInOpened(for: .claude)

            await usage.setWorking(!fails)
            await usage.setHeld(false)
            await poll.value
            await usage.setWorking(true)
            await gate.letOneRoundRun()
            let watch = try XCTUnwrap(appModel.browserRecoveryWatchTask)
            let finished = await finishes(within: 10) { await watch.value }

            XCTAssertTrue(finished)
            XCTAssertEqual(notices.sentReconnectedProviders, fails ? [.claude] : [], "fails: \(fails)")
            watch.cancel()
        }
    }

    // MARK: - A start while the recheck runs

    /// The recheck's own poll is in flight when the user opens the sign-in
    /// page. Cancelling it would leave the provider looking healthy.
    func test_clickDuringTheRechecksOwnPoll_cancelsNothing() async throws {
        let usage = SwitchableUsageService()
        let notices = NotificationServiceSpy()
        let gate = SleepGate()
        let appModel = makeAppModel(
            broker: try makeService(), usageService: usage, notifications: notices,
            watchSleep: { _ in try await gate.wait() }
        ) { _ in }
        await appModel.refreshUsage(forceRefresh: true)
        await appModel.browserSignInOpened(for: .claude)
        let watch = try XCTUnwrap(appModel.browserRecoveryWatchTask)
        await usage.setHeld(true)
        await gate.letOneRoundRun()
        await waitUntil { appModel.isRefreshing }

        await appModel.browserSignInOpened(for: .claude)
        XCTAssertEqual(appModel.browserRecoveryWatchTask, watch)
        XCTAssertFalse(watch.isCancelled)
        await usage.setHeld(false)
        await waitUntil { await gate.waits == 2 }
        let interrupted = await usage.interruptedRequests
        XCTAssertEqual(interrupted, 0)
        XCTAssertEqual(notices.sentReconnectedProviders, [])

        await usage.setWorking(true)
        await gate.letOneRoundRun()
        let finished = await finishes(within: 10) { await watch.value }
        XCTAssertTrue(finished)
        XCTAssertEqual(notices.sentReconnectedProviders, [.claude])
    }

    /// ChatGPT joins while the round polls Claude, and its credential is usable
    /// when the round ends. No poll has shown that it works, so only the next
    /// round, which polls it, can announce it.
    func test_providerThatJoinsDuringARound_waitsForTheNextRound() async throws {
        let usage = SwitchableUsageService()
        let notices = NotificationServiceSpy()
        let gate = SleepGate()
        let appModel = makeAppModel(
            broker: try makeService(), usageService: usage, notifications: notices,
            watchSleep: { _ in try await gate.wait() }, chatGPT: SwitchableChatGPTService(works: true)
        ) { _ in }
        appModel.settings.isChatGPTUsageShown = true
        appModel.hasChatGPTSessionCookie = true
        appModel.chatGPTCredentialState = Self.chatGPTState(.missing)
        defer { appModel.browserRecoveryWatchTask?.cancel() }
        await appModel.refreshUsage(forceRefresh: true)
        appModel.startBrowserRecoveryWatch(for: [.claude])
        let watch = try XCTUnwrap(appModel.browserRecoveryWatchTask)
        await usage.setHeld(true)
        await gate.letOneRoundRun()
        await waitUntil { appModel.isRefreshing }

        appModel.startBrowserRecoveryWatch(for: [.chatGPT])
        appModel.chatGPTCredentialState = Self.chatGPTState(.valid)
        XCTAssertEqual(appModel.browserRecoveryWatchTask, watch)
        await usage.setHeld(false)
        await waitUntil { await gate.waits == 2 }
        let interrupted = await usage.interruptedRequests
        XCTAssertEqual(interrupted, 0)
        XCTAssertEqual(notices.sentReconnectedProviders, [])

        await gate.letOneRoundRun()
        await waitUntil { await gate.waits == 3 }
        XCTAssertEqual(notices.sentReconnectedProviders, [.chatGPT])
    }

    func test_startWhileTheLastNoticeIsPosted_isNotLost() async throws {
        let usage = SwitchableUsageService()
        let notices = NotificationServiceSpy()
        let gate = SleepGate()
        let appModel = makeAppModel(
            broker: try makeService(), usageService: usage, notifications: notices,
            watchSleep: { _ in try await gate.wait() }
        ) { _ in }
        defer { appModel.browserRecoveryWatchTask?.cancel() }
        appModel.chatGPTCredentialState = Self.chatGPTState(.missing)
        notices.whileSendingReconnected = { _ in appModel.startBrowserRecoveryWatch(for: [.chatGPT]) }
        await appModel.refreshUsage(forceRefresh: true)
        appModel.startBrowserRecoveryWatch(for: [.claude])
        await usage.setWorking(true)
        await gate.letOneRoundRun()

        await waitUntil { await gate.waits == 2 }
        XCTAssertEqual(notices.sentReconnectedProviders, [.claude])
    }

    /// One round is allowed. A start during it gives another one, and a start
    /// after the end begins a new recheck.
    func test_startInTheLastRoundOrAfterIt_isNotLost() async throws {
        let usage = SwitchableUsageService()
        let gate = SleepGate()
        let appModel = makeAppModel(
            broker: try makeService(), usageService: usage,
            watchPolicy: .init(interval: .milliseconds(1), maxAttempts: 1), watchSleep: { _ in try await gate.wait() }
        ) { _ in }
        defer { appModel.browserRecoveryWatchTask?.cancel() }
        await appModel.refreshUsage(forceRefresh: true)
        appModel.startBrowserRecoveryWatch(for: [.claude])
        let first = try XCTUnwrap(appModel.browserRecoveryWatchTask)
        await usage.setHeld(true)
        await gate.letOneRoundRun()
        await waitUntil { appModel.isRefreshing }

        appModel.startBrowserRecoveryWatch(for: [.claude])
        await usage.setHeld(false)
        await waitUntil { await gate.waits == 2 }
        XCTAssertEqual(appModel.browserRecoveryWatchTask, first)

        await gate.letOneRoundRun()
        let ended = await finishes(within: 10) { await first.value }
        XCTAssertTrue(ended, "no start came, so the recheck ends after its last round")

        appModel.startBrowserRecoveryWatch(for: [.claude])
        XCTAssertNotEqual(appModel.browserRecoveryWatchTask, first)
        await waitUntil { await gate.waits == 3 }
    }

    // MARK: - Recovery (#502)

    /// Each provider has its own message, and only the recovered one closes.
    func test_oneProviderRecovers_onlyItsMessageCloses() async throws {
        let usage = SwitchableUsageService()
        let notices = NotificationServiceSpy()
        let messages = MessageLog()
        let appModel = makeAppModel(
            broker: try makeService(), usageService: usage, notifications: notices,
            chatGPT: SwitchableChatGPTService(works: true), messages: messages
        ) { _ in }
        defer { appModel.browserRecoveryWatchTask?.cancel() }
        appModel.settings.isChatGPTUsageShown = true
        appModel.chatGPTCredentialState = Self.chatGPTState(.missing)
        await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
        XCTAssertEqual(messages.events, ["open chatGPT", "open claude"])

        appModel.hasChatGPTSessionCookie = true
        await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
        await waitUntil { !notices.sentReconnectedProviders.isEmpty }

        XCTAssertEqual(messages.events, ["open chatGPT", "open claude", "close chatGPT"])
        XCTAssertEqual(notices.sentReconnectedProviders, [.chatGPT])
    }

    /// The scan inside the refresh saves a new sign-in, and its own poll shows
    /// that it works.
    func test_scanInsideARefresh_recoversWithOneNotice() async throws {
        let usage = SwitchableUsageService()
        let notices = NotificationServiceSpy()
        let messages = MessageLog()
        let appModel = try makeScanningModel(usage, notices, messages)
        defer { appModel.browserRecoveryWatchTask?.cancel() }
        await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
        XCTAssertEqual(messages.events, ["open claude"])

        await usage.setWorkingAfterValidation()
        await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
        await waitUntil { !notices.sentReconnectedProviders.isEmpty }

        XCTAssertEqual(messages.events, ["open claude", "close claude"])
        XCTAssertEqual(notices.sentReconnectedProviders, [.claude])
    }

    /// The refresh's own scan ends the episode, and the provider is refused
    /// again before that refresh ends: one new message, which stays.
    func test_failureAfterARecoveryInTheSameRefresh_isAnnouncedOnce() async throws {
        let usage = SwitchableUsageService()
        let notices = NotificationServiceSpy()
        let messages = MessageLog()
        let appModel = try makeScanningModel(usage, notices, messages)
        defer { appModel.browserRecoveryWatchTask?.cancel() }
        appModel.settings.claudeAccounts.append(Self.secondaryAccount)
        await usage.setAccount("secondary", works: true)
        await appModel.refreshConfiguredUsageProviders(forceRefresh: true)

        // The scan's poll of the second account stays in flight, so the primary
        // is refused again while the scan still runs.
        await usage.setWorkingAfterValidation(holdingAccounts: true)
        let refresh = Task { await appModel.refreshConfiguredUsageProviders(forceRefresh: true) }
        await waitUntil { await usage.heldAccountRequests == 1 }
        await waitUntil { !notices.sentReconnectedProviders.isEmpty }
        await usage.setWorking(false)
        await appModel.refreshUsage(forceRefresh: true)
        await usage.releaseAccounts()
        await refresh.value

        XCTAssertEqual(messages.events, ["open claude", "close claude", "open claude"])
        XCTAssertEqual(notices.sentReconnectedProviders, [.claude])
    }

    func test_providerThatFailsAgainAfterARecovery_isAnnouncedAgain() async throws {
        let usage = SwitchableUsageService()
        let messages = MessageLog()
        let appModel = makeAppModel(broker: try makeService(), usageService: usage, messages: messages) { _ in }
        defer { appModel.browserRecoveryWatchTask?.cancel() }

        for works in [false, false, true, false] {
            await usage.setWorking(works)
            await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
        }

        XCTAssertEqual(messages.events, ["open claude", "close claude", "open claude"])
    }

    /// The credential stays usable during an outage, and a running poll has
    /// cleared the last error. Neither a second refresh, nor a recheck round,
    /// nor Reconnect may take that for a recovery.
    func test_overlappingPolls_areNoRecovery() async throws {
        let usage = SwitchableUsageService()
        let notices = NotificationServiceSpy()
        let messages = MessageLog()
        let gate = SleepGate()
        let appModel = makeAppModel(
            broker: try makeService(), usageService: usage, notifications: notices,
            watchSleep: { _ in try await gate.wait() }, messages: messages
        ) { _ in }
        defer { appModel.browserRecoveryWatchTask?.cancel() }
        appModel.claudeCredentialState = Self.claudeState(.valid)
        await usage.setFailure(AppError.networkError(.networkUnavailable))
        await appModel.reconnectBrowserSession(for: .claude)
        XCTAssertEqual(messages.events, ["open claude"])

        let poll = await startHeldPoll(appModel, usage)
        XCTAssertNil(appModel.errorMessage)
        XCTAssertTrue(appModel.claudeCredentialState.isUsable)
        await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
        await waitUntil { await gate.waits == 1 }
        await gate.letOneRoundRun()
        await waitUntil { await gate.waits == 2 }
        XCTAssertEqual(messages.events, ["open claude"])
        await appModel.reconnectBrowserSession(for: .claude)
        XCTAssertEqual(messages.events, ["open claude", "open claude"], "Reconnect always asks again")
        await usage.setHeld(false)
        await poll.value
        XCTAssertEqual(messages.events, ["open claude", "open claude"], "nothing closed it")
        XCTAssertEqual(notices.sentReconnectedProviders, [])

        await usage.setWorking(true)
        await appModel.refreshUsage(forceRefresh: true)
        await waitUntil { !notices.sentReconnectedProviders.isEmpty }
        XCTAssertEqual(notices.sentReconnectedProviders, [.claude])
        XCTAssertEqual(messages.events.last, "close claude")
    }

    func test_cancelledPoll_isNoRecovery() async throws {
        let chatGPT = SwitchableChatGPTService(works: false)
        let notices = NotificationServiceSpy()
        let messages = MessageLog()
        let gate = SleepGate()
        let appModel = makeAppModel(
            broker: try makeService(), notifications: notices, watchSleep: { _ in try await gate.wait() },
            chatGPT: chatGPT, messages: messages
        ) { _ in }
        defer { appModel.browserRecoveryWatchTask?.cancel() }
        appModel.settings.isChatGPTUsageShown = true
        appModel.hasChatGPTSessionCookie = true
        appModel.chatGPTCredentialState = Self.chatGPTState(.valid)
        await appModel.reconnectBrowserSession(for: .chatGPT)

        await chatGPT.setHeld(true)
        let poll = Task { await appModel.refreshChatGPTUsage() }
        await waitUntil { appModel.isRefreshingChatGPT }
        poll.cancel()
        await poll.value
        XCTAssertNil(appModel.chatGPTErrorMessage, "the interrupted poll cleared the error")
        XCTAssertTrue(appModel.chatGPTCredentialState.isUsable)
        await chatGPT.setHeld(false)
        await waitUntil { await gate.waits == 1 }
        await gate.letOneRoundRun()
        await waitUntil { await gate.waits == 2 }

        XCTAssertEqual(messages.events, ["open chatGPT"])
        XCTAssertEqual(notices.sentReconnectedProviders, [])
    }

    /// Without a primary account, the additional ones decide.
    func test_chatGPTWithOnlyACodexLogin_isAnnouncedOnlyWhenItWorks() async throws {
        let user = "user-synthetic-0001"
        let chatGPT = SwitchableChatGPTService(works: false)
        let usage = SwitchableUsageService()
        await usage.setWorking(true)
        let notices = NotificationServiceSpy()
        let messages = MessageLog()
        let appModel = makeAppModel(
            broker: try makeService(), usageService: usage, notifications: notices,
            chatGPT: chatGPT, logins: Self.codexLogins(user), messages: messages
        ) { _ in }
        defer {
            appModel.browserRecoveryWatchTask?.cancel()
            appModel.chatGPTPollRetryTask?.cancel()
        }
        appModel.settings.isChatGPTUsageShown = true
        appModel.settings.chatGPTAccounts = [
            ChatGPTAccount(id: user, label: "ChatGPT", keychainAccount: user, origin: .cliLogin)
        ]
        await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
        XCTAssertNotNil(appModel.chatGPTAccountErrors[user])
        XCTAssertNil(appModel.chatGPTErrorMessage)

        await appModel.reconnectBrowserSession(for: .chatGPT)
        XCTAssertEqual(messages.events, ["open chatGPT"])
        XCTAssertEqual(notices.sentReconnectedProviders, [])

        await chatGPT.setWorking(true)
        await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
        await waitUntil { !notices.sentReconnectedProviders.isEmpty }
        XCTAssertEqual(notices.sentReconnectedProviders, [.chatGPT])
        XCTAssertEqual(messages.events, ["open chatGPT", "close chatGPT"])
    }

    func test_recheckAndReconnect_shareOneNotice() async throws {
        let usage = SwitchableUsageService()
        let notices = NotificationServiceSpy()
        let gate = SleepGate()
        let appModel = makeAppModel(
            broker: try makeService(), usageService: usage, notifications: notices,
            watchSleep: { _ in try await gate.wait() }
        ) { _ in }
        await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
        let watch = try XCTUnwrap(appModel.browserRecoveryWatchTask)
        await usage.setWorking(true)
        await usage.setHeld(true)
        await gate.letOneRoundRun()
        await waitUntil { appModel.isRefreshing }

        let reconnect = Task { await appModel.reconnectBrowserSession(for: .claude) }
        try await Task.sleep(for: .milliseconds(50))
        await usage.setHeld(false)
        await reconnect.value
        let finished = await finishes(within: 10) { await watch.value }

        XCTAssertTrue(finished)
        XCTAssertEqual(notices.sentReconnectedProviders, [.claude])
    }

    /// A missing credential is a failure that was seen, although no poll ran.
    /// A saved one is no recovery until a poll finishes.
    func test_missingCredential_isAnnouncedOnceAPollWorks() async throws {
        let usage = SwitchableUsageService()
        await usage.setFailure(AppError.networkError(.networkUnavailable))
        let notices = NotificationServiceSpy()
        let appModel = makeAppModel(broker: try makeService(), usageService: usage, notifications: notices) { _ in }
        defer { appModel.browserRecoveryWatchTask?.cancel() }
        appModel.isSetupComplete = false
        appModel.settings.claudeAccounts = [Self.claudeAccount()]
        appModel.claudeCredentialState = Self.claudeState(.missing)
        await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
        XCTAssertNotNil(appModel.browserRecoveryWatchTask)

        let saved = try await appModel.validateAndSaveSessionKey(Self.sessionKey)
        XCTAssertTrue(saved)
        XCTAssertTrue(appModel.claudeCredentialState.isUsable)
        await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
        XCTAssertEqual(notices.sentReconnectedProviders, [])

        await usage.setWorking(true)
        await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
        await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
        await waitUntil { !notices.sentReconnectedProviders.isEmpty }
        XCTAssertEqual(notices.sentReconnectedProviders, [.claude])
    }

    func test_removingTheFailingAccount_isNoReconnection() async throws {
        let usage = SwitchableUsageService()
        await usage.setWorking(true)
        await usage.setAccount("secondary", works: false)
        let notices = NotificationServiceSpy()
        let messages = MessageLog()
        let appModel = makeAppModel(
            broker: try makeService(), usageService: usage, notifications: notices, messages: messages
        ) { _ in }
        defer { appModel.browserRecoveryWatchTask?.cancel() }
        appModel.settings.claudeAccounts = [Self.claudeAccount(), Self.secondaryAccount]
        appModel.claudeCredentialState = Self.claudeState(.valid)
        await appModel.reconnectBrowserSession(for: .claude)
        XCTAssertEqual(messages.events, ["open claude"])

        try await appModel.removeClaudeAccount(id: "secondary")
        await appModel.refreshConfiguredUsageProviders(forceRefresh: true)

        XCTAssertEqual(messages.events, ["open claude", "close claude"])
        XCTAssertEqual(notices.sentReconnectedProviders, [])
    }

    /// The primary was seen failing and works again, but the removal is what
    /// ends the wait. That is not a recovery.
    func test_removingTheLastFailingAccount_isNoReconnection() async throws {
        let usage = SwitchableUsageService()
        let notices = NotificationServiceSpy()
        let messages = MessageLog()
        let appModel = makeAppModel(
            broker: try makeService(), usageService: usage, notifications: notices, messages: messages
        ) { _ in }
        defer { appModel.browserRecoveryWatchTask?.cancel() }
        appModel.settings.claudeAccounts = [Self.claudeAccount(), Self.secondaryAccount]
        await usage.setAccount("secondary", works: false)
        await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
        await usage.setWorking(true)
        await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
        XCTAssertEqual(messages.events, ["open claude"], "the second account still fails")

        try await appModel.removeClaudeAccount(id: "secondary")
        XCTAssertEqual(messages.events, ["open claude", "close claude"])
        await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(notices.sentReconnectedProviders, [])
    }

    /// The poll of the removed primary is refused after another account took
    /// its place. That says nothing about the new primary.
    func test_pollOfARemovedPrimary_isNotChargedToItsSuccessor() async throws {
        let usage = SwitchableUsageService()
        let keychain = KeychainRepositoryFake()
        try await keychain.save(sessionKey: Self.sessionKey, account: "successor")
        let messages = MessageLog()
        let appModel = makeAppModel(
            broker: try makeService(), usageService: usage, messages: messages, keychain: keychain
        ) { _ in }
        defer { appModel.browserRecoveryWatchTask?.cancel() }
        let removed = ClaudeAccount(
            id: "removed", label: "Removed", organizationId: UUID(),
            keychainAccount: ClaudeAccount.primaryKeychainAccount
        )
        let successor = ClaudeAccount(
            id: Self.claudeAccount().id, label: "Successor",
            organizationId: SwitchableUsageService.organizationId, keychainAccount: "successor"
        )
        appModel.settings.claudeAccounts = [removed, successor]
        appModel.claudeCredentialState = Self.claudeState(.valid)
        let poll = await startHeldPoll(appModel, usage)
        await waitUntil { await usage.requests == 1 }

        try await appModel.removeClaudeAccount(id: "removed")
        await usage.setHeld(false)
        await poll.value

        XCTAssertEqual(appModel.settings.claudeAccounts.map(\.id), [successor.id])
        XCTAssertTrue(appModel.claudeCredentialState.isUsable)
        XCTAssertNil(appModel.errorMessage)
        XCTAssertEqual(messages.events, [])
    }

    /// The new primary starts without the removed account's failure, and is
    /// polled with its own session.
    func test_chatGPTSuccessor_startsWithoutTheRemovedAccountsFailure() async throws {
        let usage = SwitchableUsageService()
        await usage.setWorking(true)
        let notices = NotificationServiceSpy()
        let messages = MessageLog()
        let appModel = makeAppModel(
            broker: try makeService(), usageService: usage, notifications: notices,
            chatGPT: SwitchableChatGPTService(works: true),
            chatGPTSessions: ChatGPTSessionRepositoryFake(account: "successor"), messages: messages
        ) { _ in }
        defer { appModel.browserRecoveryWatchTask?.cancel() }
        appModel.settings.isChatGPTUsageShown = true
        appModel.settings.chatGPTAccounts = [
            ChatGPTAccount(id: "removed", label: "Removed", keychainAccount: ChatGPTAccount.primaryKeychainAccount),
            ChatGPTAccount(id: "successor", label: "Successor", keychainAccount: "successor"),
        ]
        appModel.hasChatGPTSessionCookie = false
        appModel.chatGPTCredentialState = Self.chatGPTState(.missing)
        await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
        XCTAssertEqual(messages.events, ["open chatGPT"])

        try await appModel.removeChatGPTAccount(id: "removed")

        XCTAssertTrue(appModel.chatGPTCredentialState.isUsable)
        XCTAssertNotNil(appModel.chatGPTUsageData)
        XCTAssertEqual(messages.events, ["open chatGPT", "close chatGPT"])
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(notices.sentReconnectedProviders, [])
    }

    /// A poll of the removed account that begins while the removal still runs
    /// is not charged to the successor either.
    func test_chatGPTPollDuringTheRemoval_isNotChargedToTheSuccessor() async throws {
        let user = "user-synthetic-0001"
        let usage = SwitchableUsageService()
        await usage.setWorking(true)
        let chatGPT = SwitchableChatGPTService(works: true)
        let sessions = ChatGPTSessionRepositoryFake(account: "successor")
        let appModel = makeAppModel(
            broker: try makeService(), usageService: usage, chatGPT: chatGPT, chatGPTSessions: sessions,
            logins: Self.codexLogins(user)
        ) { _ in }
        defer { appModel.chatGPTPollRetryTask?.cancel() }
        appModel.settings.isChatGPTUsageShown = true
        appModel.settings.chatGPTAccounts = [
            ChatGPTAccount(id: user, label: "Removed", keychainAccount: ChatGPTAccount.primaryKeychainAccount),
            ChatGPTAccount(id: "successor", label: "Successor", keychainAccount: "successor"),
        ]
        await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
        XCTAssertNil(appModel.chatGPTErrorMessage)

        await sessions.setHoldingClears(true)
        let removal = Task { try await appModel.removeChatGPTAccount(id: user) }
        await waitUntil { await sessions.isClearing }
        await chatGPT.setHeld(true)
        let poll = Task { await appModel.refreshChatGPTUsage() }
        await waitUntil { appModel.isRefreshingChatGPT }
        await sessions.setHoldingClears(false)
        try await removal.value
        await chatGPT.setWorking(false)
        await chatGPT.setHeld(false)
        await poll.value

        XCTAssertEqual(appModel.settings.chatGPTAccounts.map(\.id), ["successor"])
        XCTAssertNil(appModel.chatGPTErrorMessage)
        XCTAssertTrue(appModel.chatGPTCredentialState.isUsable)
    }

    /// The Codex login goes away while its last poll still runs. That poll
    /// works, but the next refresh has nothing left to poll with.
    func test_chatGPTWithoutAnyLogin_asksAlthoughTheLastPollWorked() async throws {
        let user = "user-synthetic-0001"
        let usage = SwitchableUsageService()
        await usage.setWorking(true)
        let chatGPT = SwitchableChatGPTService(works: true)
        let logins = Self.codexLogins(user)
        let messages = MessageLog()
        let appModel = makeAppModel(
            broker: try makeService(), usageService: usage, chatGPT: chatGPT, logins: logins, messages: messages
        ) { _ in }
        defer { appModel.browserRecoveryWatchTask?.cancel() }
        appModel.settings.isChatGPTUsageShown = true
        appModel.settings.chatGPTAccounts = [
            ChatGPTAccount(id: user, label: "ChatGPT", keychainAccount: ChatGPTAccount.primaryKeychainAccount)
        ]
        await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
        XCTAssertTrue(appModel.chatGPTCredentialState.isUsable)

        await chatGPT.setHeld(true)
        let poll = Task { await appModel.refreshChatGPTUsage() }
        await waitUntil { appModel.isRefreshingChatGPT }
        await logins.setSnapshot(.empty)
        await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
        await chatGPT.setHeld(false)
        await poll.value

        await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
        await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
        XCTAssertEqual(messages.events, ["open chatGPT"])
    }

    /// After launch, the stored session is missing and the first Codex poll is
    /// slow. A second refresh cannot tell yet whether the login works, so only
    /// the result of that poll opens the message.
    func test_slowFirstCodexPoll_asksOnlyIfItFails() async throws {
        for works in [true, false] {
            let user = "user-synthetic-0001"
            let usage = SwitchableUsageService()
            await usage.setWorking(true)
            let chatGPT = SwitchableChatGPTService(works: true)
            let scans = Self.emptyScan()
            let notices = NotificationServiceSpy()
            let messages = MessageLog()
            let appModel = makeAppModel(
                broker: try makeService(), usageService: usage, importService: scans, notifications: notices,
                chatGPT: chatGPT, logins: Self.codexLogins(user), messages: messages
            ) { _ in }
            defer {
                appModel.browserRecoveryWatchTask?.cancel()
                appModel.chatGPTPollRetryTask?.cancel()
            }
            appModel.settings.isChatGPTUsageShown = true
            appModel.settings.chatGPTAccounts = [
                ChatGPTAccount(id: user, label: "ChatGPT", keychainAccount: ChatGPTAccount.primaryKeychainAccount)
            ]
            appModel.chatGPTCredentialState = Self.chatGPTState(.missing)

            await chatGPT.setHeld(true)
            let first = Task { await appModel.refreshConfiguredUsageProviders(forceRefresh: true) }
            await waitUntil { appModel.isRefreshingChatGPT }
            await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
            XCTAssertTrue(appModel.isRefreshingChatGPT, "the first poll still runs")
            XCTAssertEqual(appModel.chatGPTCredentialState.failureCategory, .missing)
            XCTAssertEqual(messages.events, [])
            let scanned = await scans.requestedSources
            XCTAssertTrue(scanned.isEmpty)

            await chatGPT.setWorking(works)
            await chatGPT.setHeld(false)
            await first.value
            await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertEqual(messages.events, works ? [] : ["open chatGPT"])
            XCTAssertEqual(notices.sentReconnectedProviders, [])
        }
    }

    /// Neither a stored session nor a Codex login exists after launch.
    func test_chatGPTWithNoLoginAfterLaunch_asksOnTheFirstRefresh() async throws {
        let usage = SwitchableUsageService()
        await usage.setWorking(true)
        let messages = MessageLog()
        let appModel = makeAppModel(
            broker: try makeService(), usageService: usage, chatGPT: SwitchableChatGPTService(works: true),
            messages: messages
        ) { _ in }
        defer { appModel.browserRecoveryWatchTask?.cancel() }
        appModel.settings.isChatGPTUsageShown = true
        appModel.settings.chatGPTAccounts = [.legacyPrimary(customLabel: nil)]
        appModel.chatGPTCredentialState = Self.chatGPTState(.missing)

        await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
        XCTAssertEqual(messages.events, ["open chatGPT"])
        await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
        XCTAssertEqual(messages.events, ["open chatGPT"])
    }

    /// Reconnect while the first Codex poll is slow says nothing until that poll
    /// fails (#509).
    func test_reconnectDuringTheFirstCodexPoll_asksOnlyIfItFails() async throws {
        for works in [true, false] {
            let user = "user-synthetic-0001"
            let usage = SwitchableUsageService()
            await usage.setWorking(true)
            let chatGPT = SwitchableChatGPTService(works: true)
            let notices = NotificationServiceSpy()
            let messages = MessageLog()
            let appModel = makeAppModel(
                broker: try makeService(), usageService: usage, notifications: notices,
                chatGPT: chatGPT, logins: Self.codexLogins(user), messages: messages
            ) { _ in }
            defer {
                appModel.browserRecoveryWatchTask?.cancel()
                appModel.chatGPTPollRetryTask?.cancel()
            }
            appModel.settings.isChatGPTUsageShown = true
            appModel.settings.chatGPTAccounts = [
                ChatGPTAccount(id: user, label: "ChatGPT", keychainAccount: ChatGPTAccount.primaryKeychainAccount)
            ]
            appModel.chatGPTCredentialState = Self.chatGPTState(.missing)

            await chatGPT.setHeld(true)
            let first = Task { await appModel.refreshConfiguredUsageProviders(forceRefresh: true) }
            await waitUntil { appModel.isRefreshingChatGPT }
            await appModel.reconnectBrowserSession(for: .chatGPT)
            XCTAssertTrue(appModel.isRefreshingChatGPT, "the first poll still runs")
            XCTAssertEqual(messages.events, [])

            await chatGPT.setWorking(works)
            await chatGPT.setHeld(false)
            await first.value
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertEqual(Self.opened(messages), works ? [] : ["open chatGPT"])
            XCTAssertEqual(notices.sentReconnectedProviders, [])

            await chatGPT.setWorking(true)
            await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertEqual(Self.opened(messages), works ? [] : ["open chatGPT"])
            XCTAssertEqual(notices.sentReconnectedProviders, works ? [] : [.chatGPT])
        }
    }

    /// Hiding ChatGPT and showing it again drops the running first poll. The
    /// Codex login is still untried then (#509).
    func test_hidingAndShowingChatGPTDuringTheFirstPoll_asksOnlyIfTheNextFails() async throws {
        for works in [true, false] {
            let user = "user-synthetic-0001"
            let usage = SwitchableUsageService()
            await usage.setWorking(true)
            let chatGPT = SwitchableChatGPTService(works: true)
            let notices = NotificationServiceSpy()
            let messages = MessageLog()
            let appModel = makeAppModel(
                broker: try makeService(), usageService: usage, notifications: notices,
                chatGPT: chatGPT, logins: Self.codexLogins(user), messages: messages
            ) { _ in }
            defer {
                appModel.browserRecoveryWatchTask?.cancel()
                appModel.chatGPTPollRetryTask?.cancel()
            }
            appModel.settings.isChatGPTUsageShown = true
            appModel.settings.chatGPTAccounts = [
                ChatGPTAccount(id: user, label: "ChatGPT", keychainAccount: ChatGPTAccount.primaryKeychainAccount)
            ]
            appModel.chatGPTCredentialState = Self.chatGPTState(.missing)

            await chatGPT.setHeld(true)
            let first = Task { await appModel.refreshConfiguredUsageProviders(forceRefresh: true) }
            await waitUntil { appModel.isRefreshingChatGPT }
            appModel.settings.isChatGPTUsageShown = false
            appModel.settings.isChatGPTUsageShown = true
            await appModel.refreshChatGPTUsage() // What the Settings toggle does.
            await chatGPT.setWorking(works)
            await chatGPT.setHeld(false)
            await first.value
            XCTAssertEqual(messages.events, [], "the dropped poll decides nothing")

            await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertEqual(messages.events, works ? [] : ["open chatGPT"])
            XCTAssertEqual(notices.sentReconnectedProviders, [])

            await chatGPT.setWorking(true)
            await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertEqual(notices.sentReconnectedProviders, works ? [] : [.chatGPT])
        }
    }

    /// Without a primary account the first poll of the additional one decides,
    /// for a second refresh and for Reconnect. Reconnect still shows its message
    /// when only command-line logins exist and the poll fails (#509).
    func test_additionalAccountsOnly_askOnlyIfTheirFirstCodexPollFails() async throws {
        for (works, origin) in [
            (true, AccountOrigin.cliLogin), (false, .cliLogin), (true, nil), (false, nil),
        ] as [(Bool, AccountOrigin?)] {
            let user = "user-synthetic-0001"
            let usage = SwitchableUsageService()
            await usage.setWorking(true)
            let chatGPT = SwitchableChatGPTService(works: true)
            let notices = NotificationServiceSpy()
            let messages = MessageLog()
            let appModel = makeAppModel(
                broker: try makeService(), usageService: usage, notifications: notices,
                chatGPT: chatGPT, logins: Self.codexLogins(user), messages: messages
            ) { _ in }
            defer {
                appModel.browserRecoveryWatchTask?.cancel()
                appModel.chatGPTPollRetryTask?.cancel()
            }
            appModel.settings.isChatGPTUsageShown = true
            appModel.settings.chatGPTAccounts = [
                ChatGPTAccount(id: user, label: "ChatGPT", keychainAccount: user, origin: origin)
            ]
            appModel.chatGPTCredentialState = Self.chatGPTState(.missing)

            await chatGPT.setHeld(true)
            let first = Task { await appModel.refreshConfiguredUsageProviders(forceRefresh: true) }
            await waitUntil { appModel.isRefreshingAdditionalChatGPTAccounts }
            await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
            XCTAssertEqual(messages.events, [], "a second refresh")
            await appModel.reconnectBrowserSession(for: .chatGPT)
            XCTAssertTrue(appModel.isRefreshingAdditionalChatGPTAccounts, "the first poll still runs")
            XCTAssertEqual(messages.events, [], "Reconnect")

            await chatGPT.setWorking(works)
            await chatGPT.setHeld(false)
            await first.value
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertEqual(Self.opened(messages), works ? [] : ["open chatGPT"])
            XCTAssertEqual(notices.sentReconnectedProviders, [])

            await chatGPT.setWorking(true)
            await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertEqual(notices.sentReconnectedProviders, works ? [] : [.chatGPT])
        }
    }

    /// The login that the first poll was sent with expires or changes while that
    /// poll runs. The poll still decides (#509).
    func test_codexLoginThatGoesDuringTheFirstPoll_leavesThatPollToDecide() async throws {
        let user = "user-synthetic-0001"
        for (slot, works) in [
            (ChatGPTAccount.primaryKeychainAccount, true), (ChatGPTAccount.primaryKeychainAccount, false),
            (user, true), (user, false),
        ] {
            let usage = SwitchableUsageService()
            await usage.setWorking(true)
            let chatGPT = SwitchableChatGPTService(works: true)
            let logins = Self.codexLogins(user)
            let notices = NotificationServiceSpy()
            let messages = MessageLog()
            let appModel = makeAppModel(
                broker: try makeService(), usageService: usage, notifications: notices,
                chatGPT: chatGPT, logins: logins, messages: messages
            ) { _ in }
            defer {
                appModel.browserRecoveryWatchTask?.cancel()
                appModel.chatGPTPollRetryTask?.cancel()
            }
            appModel.settings.isChatGPTUsageShown = true
            appModel.settings.chatGPTAccounts = [ChatGPTAccount(id: user, label: "ChatGPT", keychainAccount: slot)]
            appModel.chatGPTCredentialState = Self.chatGPTState(.missing)

            await chatGPT.setHeld(true)
            let first = Task { await appModel.refreshConfiguredUsageProviders(forceRefresh: true) }
            await waitUntil { await chatGPT.codexRequests == 1 }
            await logins.setSnapshot(.empty)
            await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
            await appModel.reconnectBrowserSession(for: .chatGPT)
            XCTAssertEqual(messages.events, [])

            await chatGPT.setWorking(works)
            await chatGPT.setHeld(false)
            await first.value
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertEqual(Self.opened(messages), works ? [] : ["open chatGPT"], "slot: \(slot)")
            XCTAssertEqual(notices.sentReconnectedProviders, [])
        }
    }

    /// The browser sign-in saves the account in the primary slot, so another slot
    /// than the one that failed works. That is still one recovery, whether the
    /// click's own scan finds the sign-in or a later one does.
    func test_browserSignInAfterAHeldBackMessage_isAnnouncedOnce() async throws {
        for foundByTheFirstScan in [true, false] {
            let user = "user-synthetic-0001"
            let usage = SwitchableUsageService()
            await usage.setWorking(true)
            let chatGPT = SwitchableChatGPTService(works: true)
            await chatGPT.setCookieUser(user)
            let scan = ChatGPTScan()
            let notices = NotificationServiceSpy()
            let messages = MessageLog()
            let appModel = makeAppModel(
                broker: try makeService(), usageService: usage, importService: scan, notifications: notices,
                chatGPT: chatGPT, logins: Self.codexLogins(user), messages: messages
            ) { _ in }
            defer {
                appModel.browserRecoveryWatchTask?.cancel()
                appModel.chatGPTPollRetryTask?.cancel()
            }
            appModel.settings.isChatGPTUsageShown = true
            appModel.settings.chatGPTAccounts = [ChatGPTAccount(id: user, label: "ChatGPT", keychainAccount: user)]
            appModel.chatGPTCredentialState = Self.chatGPTState(.missing)
            if !foundByTheFirstScan {
                await scan.setSignedIn(false)
                await scan.finish()
            }

            await chatGPT.setHeld(true)
            let first = Task { await appModel.refreshConfiguredUsageProviders(forceRefresh: true) }
            await waitUntil { appModel.isRefreshingAdditionalChatGPTAccounts }
            let click = Task { await appModel.reconnectBrowserSession(for: .chatGPT) }
            if foundByTheFirstScan {
                await waitUntil { await scan.isWaiting }
            } else {
                await click.value
            }
            XCTAssertEqual(messages.events, [])
            await chatGPT.setWorking(false)
            await chatGPT.setHeld(false)
            await first.value

            await chatGPT.setWorking(true)
            if foundByTheFirstScan {
                await scan.finish()
                await click.value
            } else {
                XCTAssertEqual(messages.events, ["open chatGPT"])
                await scan.setSignedIn(true)
                await appModel.reconnectBrowserSession(for: .chatGPT)
            }
            try await Task.sleep(for: .milliseconds(50))

            XCTAssertEqual(appModel.settings.chatGPTAccounts.map(\.keychainAccount),
                           [ChatGPTAccount.primaryKeychainAccount])
            XCTAssertEqual(Self.opened(messages), foundByTheFirstScan ? [] : ["open chatGPT"])
            XCTAssertEqual(messages.events.last, "close chatGPT")
            XCTAssertEqual(notices.sentReconnectedProviders, [.chatGPT])
        }
    }

    /// Only command-line logins are left, and they fail. The app would ask for
    /// no browser sign-in then, so the open message closes without a notice. A
    /// removal that leaves a browser account keeps it (#509).
    func test_removalThatLeavesOnlyCommandLineLogins_closesTheMessage() async throws {
        for provider in [CredentialProvider.claude, .chatGPT] {
            let user = "user-synthetic-0001"
            let usage = SwitchableUsageService()
            await usage.setWorking(provider == .chatGPT)
            let claudeCode = SwitchableClaudeCodeService()
            await claudeCode.setFailure(.networkUnavailable)
            let notices = NotificationServiceSpy()
            let messages = MessageLog()
            let appModel = makeAppModel(
                broker: try makeService(), usageService: usage, notifications: notices,
                chatGPT: SwitchableChatGPTService(works: false),
                logins: provider == .chatGPT ? Self.codexLogins(user) : nil,
                claudeCode: provider == .claude ? claudeCode : nil, messages: messages
            ) { _ in }
            defer {
                appModel.browserRecoveryWatchTask?.cancel()
                appModel.chatGPTPollRetryTask?.cancel()
            }
            if provider == .claude {
                appModel.isSetupComplete = false
                appModel.settings.claudeAccounts = [
                    Self.secondaryAccount,
                    ClaudeAccount(id: "other", label: "Other", organizationId: UUID(), keychainAccount: "other"),
                    ClaudeAccount(
                        id: "cli", label: "CLI", organizationId: SwitchableUsageService.organizationId,
                        keychainAccount: "cli", origin: .cliLogin
                    ),
                ]
                appModel.claudeCredentialState = Self.claudeState(.missing)
            } else {
                appModel.settings.isChatGPTUsageShown = true
                appModel.settings.chatGPTAccounts = [
                    ChatGPTAccount(id: "browser", label: "Browser", keychainAccount: ChatGPTAccount.primaryKeychainAccount),
                    ChatGPTAccount(id: "other", label: "Other", keychainAccount: "other"),
                    ChatGPTAccount(id: user, label: "CLI", keychainAccount: user, origin: .cliLogin),
                ]
                appModel.chatGPTCredentialState = Self.chatGPTState(.missing)
            }
            let open = "open \(provider.rawValue)"
            let close = "close \(provider.rawValue)"
            await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
            XCTAssertEqual(messages.events, [open])

            if provider == .claude {
                try await appModel.removeClaudeAccount(id: "other")
                XCTAssertEqual(messages.events, [open], "a browser account is left")
                try await appModel.removeClaudeAccount(id: "secondary")
            } else {
                try await appModel.removeChatGPTAccount(id: "other")
                XCTAssertEqual(messages.events, [open], "a browser account is left")
                try await appModel.removeChatGPTAccount(id: "browser")
            }
            XCTAssertEqual(messages.events, [open, close])

            await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertEqual(messages.events, [open, close])
            XCTAssertEqual(notices.sentReconnectedProviders, [])
            XCTAssertNotNil(
                provider == .claude ? appModel.claudeAccountErrors["cli"] : appModel.chatGPTAccountErrors[user],
                "Settings still shows the failed login"
            )
        }
    }

    /// A removal or a hide ends only its own provider's sign-in. Claude's message,
    /// which Reconnect opened with only Claude Code's login, stays.
    func test_hidingChatGPT_leavesClaudesMessageOpen() async throws {
        let claudeCode = SwitchableClaudeCodeService()
        await claudeCode.setFailure(.networkUnavailable)
        let messages = MessageLog()
        let appModel = makeAppModel(
            broker: try makeService(), usageService: SwitchableUsageService(),
            claudeCode: claudeCode, messages: messages
        ) { _ in }
        defer { appModel.browserRecoveryWatchTask?.cancel() }
        appModel.isSetupComplete = false
        appModel.settings.claudeAccounts = [
            ClaudeAccount(
                id: "cli", label: "CLI", organizationId: SwitchableUsageService.organizationId,
                keychainAccount: "cli", origin: .cliLogin
            )
        ]
        await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
        await appModel.reconnectBrowserSession(for: .claude)
        XCTAssertEqual(messages.events, ["open claude"])

        appModel.settings.isChatGPTUsageShown = true
        appModel.settings.isChatGPTUsageShown = false
        XCTAssertEqual(messages.events, ["open claude"])
    }

    /// The last browser account goes while a refresh scans for its sign-in.
    func test_removalDuringAScan_thatLeavesOnlyCommandLineLogins_asksNothing() async throws {
        let scan = HeldEmptyScan()
        let claudeCode = SwitchableClaudeCodeService()
        await claudeCode.setFailure(.networkUnavailable)
        let messages = MessageLog()
        let appModel = makeAppModel(
            broker: try makeService(), usageService: SwitchableUsageService(), importService: scan,
            claudeCode: claudeCode, messages: messages
        ) { _ in }
        defer { appModel.browserRecoveryWatchTask?.cancel() }
        appModel.isSetupComplete = false
        appModel.settings.claudeAccounts = [
            Self.secondaryAccount,
            ClaudeAccount(
                id: "cli", label: "CLI", organizationId: SwitchableUsageService.organizationId,
                keychainAccount: "cli", origin: .cliLogin
            ),
        ]
        appModel.claudeCredentialState = Self.claudeState(.missing)
        let refresh = Task { await appModel.refreshConfiguredUsageProviders(forceRefresh: true) }
        await waitUntil { await scan.isWaiting }

        try await appModel.removeClaudeAccount(id: "secondary")
        await scan.finish()
        await refresh.value

        XCTAssertEqual(messages.events, [])
        XCTAssertNil(appModel.browserRecoveryWatchTask)
    }

    /// Without a primary account there is nothing to charge a missing login to:
    /// the additional account alone decides about the message and the notice.
    func test_chatGPTWithoutAPrimaryAccount_followsTheAdditionalOne() async throws {
        let usage = SwitchableUsageService()
        await usage.setWorking(true)
        let chatGPT = SwitchableChatGPTService(works: true)
        let notices = NotificationServiceSpy()
        let messages = MessageLog()
        let appModel = makeAppModel(
            broker: try makeService(), usageService: usage, notifications: notices, chatGPT: chatGPT, messages: messages
        ) { _ in }
        defer {
            appModel.browserRecoveryWatchTask?.cancel()
            appModel.chatGPTPollRetryTask?.cancel()
        }
        appModel.settings.isChatGPTUsageShown = true
        appModel.settings.chatGPTAccounts = [
            ChatGPTAccount(id: "additional", label: "Additional", keychainAccount: "additional")
        ]
        appModel.chatGPTCredentialState = Self.chatGPTState(.missing)
        XCTAssertFalse(appModel.isChatGPTUsageConfigured)
        await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
        await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
        XCTAssertEqual(messages.events, [])

        await chatGPT.setWorking(false)
        await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
        XCTAssertEqual(messages.events, ["open chatGPT"])
        XCTAssertEqual(notices.sentReconnectedProviders, [])

        await chatGPT.setWorking(true)
        await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
        await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
        await waitUntil { !notices.sentReconnectedProviders.isEmpty }
        XCTAssertEqual(messages.events, ["open chatGPT", "close chatGPT"])
        XCTAssertEqual(notices.sentReconnectedProviders, [.chatGPT])
    }

    /// A second refresh skips its own poll while the Codex one runs, and that
    /// one ends during the second refresh's Keychain check. The login works.
    func test_chatGPTPollThatEndsDuringTheKeychainCheck_isNoMissingLogin() async throws {
        let user = "user-synthetic-0001"
        let usage = SwitchableUsageService()
        await usage.setWorking(true)
        let chatGPT = SwitchableChatGPTService(works: true)
        let sessions = ChatGPTSessionRepositoryFake()
        let notices = NotificationServiceSpy()
        let messages = MessageLog()
        let appModel = makeAppModel(
            broker: try makeService(), usageService: usage, notifications: notices, chatGPT: chatGPT,
            chatGPTSessions: sessions, logins: Self.codexLogins(user), messages: messages
        ) { _ in }
        defer { appModel.browserRecoveryWatchTask?.cancel() }
        appModel.settings.isChatGPTUsageShown = true
        appModel.settings.chatGPTAccounts = [
            ChatGPTAccount(id: user, label: "ChatGPT", keychainAccount: ChatGPTAccount.primaryKeychainAccount)
        ]
        await appModel.refreshConfiguredUsageProviders(forceRefresh: true)

        await chatGPT.setHeld(true)
        let poll = Task { await appModel.refreshChatGPTUsage() }
        await waitUntil { appModel.isRefreshingChatGPT }
        await sessions.setHoldingChecks(true)
        let refresh = Task { await appModel.refreshConfiguredUsageProviders(forceRefresh: true) }
        await waitUntil { await sessions.isChecking }
        await chatGPT.setHeld(false)
        await poll.value
        await sessions.setHoldingChecks(false)
        await refresh.value
        await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(messages.events, [])
        XCTAssertEqual(notices.sentReconnectedProviders, [])
    }

    /// The Codex login returns during the Keychain check, and its poll starts
    /// and finishes before the check does.
    func test_chatGPTPollWithinTheKeychainCheck_isNoMissingLogin() async throws {
        let user = "user-synthetic-0001"
        let sessions = ChatGPTSessionRepositoryFake()
        let logins = CLILoginReaderFake()
        let appModel = makeAppModel(
            broker: try makeService(), chatGPT: SwitchableChatGPTService(works: true),
            chatGPTSessions: sessions, logins: logins
        ) { _ in }
        appModel.settings.isChatGPTUsageShown = true
        appModel.settings.chatGPTAccounts = [
            ChatGPTAccount(id: user, label: "ChatGPT", keychainAccount: ChatGPTAccount.primaryKeychainAccount)
        ]
        await sessions.setHoldingChecks(true)
        let refresh = Task { await appModel.refreshChatGPTUsage() }
        await waitUntil { await sessions.isChecking }

        await logins.setSnapshot(Self.codexSnapshot(user))
        await appModel.refreshCLILoginSnapshot()
        await appModel.refreshChatGPTUsage()
        XCTAssertNotNil(appModel.chatGPTUsageData)
        await sessions.setHoldingChecks(false)
        await refresh.value

        await appModel.browserSignInOpened(for: .chatGPT)
        XCTAssertNil(appModel.browserRecoveryWatchTask, "the last poll worked, so there is nothing to recheck")
    }

    /// During the removal, the primary slot already holds the successor's
    /// session. A poll that works with it is no recovery of the removed account,
    /// whether the episode opened before the removal or during it.
    func test_chatGPTPollWithinTheRemoval_isNoReconnection() async throws {
        for opensBefore in [true, false] {
            let usage = SwitchableUsageService()
            await usage.setWorking(true)
            let sessions = ChatGPTSessionRepositoryFake(account: "successor")
            let notices = NotificationServiceSpy()
            let messages = MessageLog()
            let appModel = makeAppModel(
                broker: try makeService(), usageService: usage, notifications: notices,
                chatGPT: SwitchableChatGPTService(works: true), chatGPTSessions: sessions, messages: messages
            ) { _ in }
            defer { appModel.browserRecoveryWatchTask?.cancel() }
            appModel.settings.isChatGPTUsageShown = true
            appModel.settings.chatGPTAccounts = [
                ChatGPTAccount(id: "removed", label: "Removed", keychainAccount: ChatGPTAccount.primaryKeychainAccount),
                ChatGPTAccount(id: "successor", label: "Successor", keychainAccount: "successor"),
            ]
            appModel.chatGPTCredentialState = Self.chatGPTState(.missing)
            if opensBefore { await appModel.refreshConfiguredUsageProviders(forceRefresh: true) }

            await sessions.setHoldingClears(true)
            let removal = Task { try await appModel.removeChatGPTAccount(id: "removed") }
            await waitUntil { await sessions.isClearing }
            if opensBefore {
                await appModel.refreshChatGPTUsage()
            } else {
                await appModel.reconnectBrowserSession(for: .chatGPT)
            }
            XCTAssertNotNil(appModel.chatGPTUsageData, "the poll within the removal worked")
            XCTAssertEqual(messages.events, ["open chatGPT"], "opens before: \(opensBefore)")
            await sessions.setHoldingClears(false)
            try await removal.value
            try await Task.sleep(for: .milliseconds(50))

            XCTAssertEqual(messages.events, ["open chatGPT", "close chatGPT"], "opens before: \(opensBefore)")
            XCTAssertEqual(notices.sentReconnectedProviders, [], "opens before: \(opensBefore)")
        }
    }

    /// Hiding ends the episode at once. The poll that began before it no longer
    /// counts, even when ChatGPT is shown again.
    func test_hidingChatGPT_closesItsMessageWithoutANotice() async throws {
        let chatGPT = SwitchableChatGPTService(works: false)
        let notices = NotificationServiceSpy()
        let messages = MessageLog()
        let appModel = makeAppModel(
            broker: try makeService(), notifications: notices, chatGPT: chatGPT, messages: messages
        ) { _ in }
        defer { appModel.browserRecoveryWatchTask?.cancel() }
        appModel.settings.isChatGPTUsageShown = true
        appModel.hasChatGPTSessionCookie = true
        appModel.chatGPTCredentialState = Self.chatGPTState(.valid)
        await appModel.reconnectBrowserSession(for: .chatGPT)
        await chatGPT.setHeld(true)
        let poll = Task { await appModel.refreshChatGPTUsage() }
        await waitUntil { appModel.isRefreshingChatGPT }

        appModel.settings.isChatGPTUsageShown = false
        XCTAssertEqual(messages.events, ["open chatGPT", "close chatGPT"])

        appModel.settings.isChatGPTUsageShown = true
        await appModel.reconnectBrowserSession(for: .chatGPT)
        await chatGPT.setWorking(true)
        await chatGPT.setHeld(false)
        await poll.value
        XCTAssertEqual(messages.events, ["open chatGPT", "close chatGPT", "open chatGPT"])
        XCTAssertEqual(notices.sentReconnectedProviders, [])
    }

    /// The user hides ChatGPT while a refresh scans the browser for it. The
    /// session that the scan finds does not bring it back.
    func test_hidingChatGPTDuringAScan_keepsItHidden() async throws {
        let scan = ChatGPTScan()
        let notices = NotificationServiceSpy()
        let messages = MessageLog()
        let usage = SwitchableUsageService()
        await usage.setWorking(true)
        let appModel = makeAppModel(
            broker: try makeService(), usageService: usage, importService: scan, notifications: notices,
            chatGPT: SwitchableChatGPTService(works: true), messages: messages
        ) { _ in }
        defer { appModel.browserRecoveryWatchTask?.cancel() }
        appModel.settings.isChatGPTUsageShown = true
        appModel.settings.chatGPTAccounts = [.legacyPrimary(customLabel: nil)]
        appModel.hasChatGPTSessionCookie = false
        appModel.chatGPTCredentialState = Self.chatGPTState(.missing)
        let refresh = Task { await appModel.refreshConfiguredUsageProviders(forceRefresh: true) }
        await waitUntil { await scan.isWaiting }

        appModel.settings.isChatGPTUsageShown = false
        await scan.finish()
        await refresh.value
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertFalse(appModel.settings.isChatGPTUsageShown)
        XCTAssertEqual(messages.events, [])
        XCTAssertEqual(notices.sentReconnectedProviders, [])
    }

    /// The saved sign-in is refused, but Claude Code's login serves the account:
    /// no message, and Settings still shows the refusal. The message opens once
    /// when that login fails too, and closes when it works again.
    func test_refusedSignIn_asksOnlyWhileNoOtherLoginWorks() async throws {
        for failure in [CLIUsageFetchError.networkUnavailable, .rejected] {
            let claudeCode = SwitchableClaudeCodeService()
            let scans = Self.emptyScan()
            let notices = NotificationServiceSpy()
            let messages = MessageLog()
            let appModel = makeAppModel(
                broker: try makeService(), usageService: SwitchableUsageService(), importService: scans,
                notifications: notices, claudeCode: claudeCode, messages: messages
            ) { _ in }
            defer { appModel.browserRecoveryWatchTask?.cancel() }
            appModel.settings.claudeAccounts = [Self.claudeAccount()]
            appModel.claudeCredentialState = Self.claudeState(.invalid)

            await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
            XCTAssertEqual(messages.events, [])
            let scanned = await scans.requestedSources
            XCTAssertTrue(scanned.isEmpty)
            XCTAssertEqual(appModel.claudeCredentialState.failureCategory, .providerRejected)

            await claudeCode.setFailure(failure)
            await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
            XCTAssertEqual(messages.events, ["open claude"], "\(failure)")
            await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
            XCTAssertEqual(messages.events, ["open claude"], "\(failure)")

            await claudeCode.setFailure(nil)
            await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
            await waitUntil { !notices.sentReconnectedProviders.isEmpty }
            XCTAssertEqual(messages.events, ["open claude", "close claude"])
            XCTAssertEqual(notices.sentReconnectedProviders, [.claude])
            XCTAssertEqual(appModel.claudeCredentialState.failureCategory, .providerRejected)
        }
    }

    /// A cached reading (`nil`) and the last saved one after a failed request
    /// (`false`) prove no recovery, for the primary and for another account.
    func test_savedReadings_areNoRecovery() async throws {
        for account in ["primary", "secondary"] {
            for worked in [nil, false] as [Bool?] {
                let usage = SwitchableUsageService()
                let notices = NotificationServiceSpy()
                let messages = MessageLog()
                let appModel = makeAppModel(
                    broker: try makeService(), usageService: usage, notifications: notices, messages: messages
                ) { _ in }
                defer { appModel.browserRecoveryWatchTask?.cancel() }
                appModel.settings.claudeAccounts = [Self.claudeAccount(), Self.secondaryAccount]
                appModel.claudeCredentialState = Self.claudeState(.valid)
                await usage.setWorking(account != "primary")
                await usage.setAccount("secondary", works: account != "secondary")
                await appModel.reconnectBrowserSession(for: .claude)
                XCTAssertEqual(messages.events, ["open claude"])

                await usage.setWorking(true)
                await usage.setAccount("secondary", works: true)
                await usage.setReading(of: account, worked: worked)
                await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
                XCTAssertEqual(messages.events, ["open claude"], "\(account), \(String(describing: worked))")
                XCTAssertEqual(appModel.claudeCredentialState.isUsable, account != "primary")

                await usage.setReading(of: account, worked: true)
                await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
                await waitUntil { !notices.sentReconnectedProviders.isEmpty }
                XCTAssertEqual(messages.events, ["open claude", "close claude"])
                XCTAssertEqual(notices.sentReconnectedProviders, [.claude])
            }
        }
    }

    func test_recoveryAfterTheRecheckEnded_isAnnounced() async throws {
        let usage = SwitchableUsageService()
        let notices = NotificationServiceSpy()
        let appModel = makeAppModel(
            broker: try makeService(), usageService: usage, notifications: notices,
            watchPolicy: .init(interval: .milliseconds(1), maxAttempts: 1), watchSleep: { _ in }
        ) { _ in }
        await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
        let watch = try XCTUnwrap(appModel.browserRecoveryWatchTask)
        let ended = await finishes(within: 10) { await watch.value }
        XCTAssertTrue(ended)
        XCTAssertEqual(notices.sentReconnectedProviders, [])

        await usage.setWorking(true)
        await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
        await waitUntil { !notices.sentReconnectedProviders.isEmpty }
        XCTAssertEqual(notices.sentReconnectedProviders, [.claude])
        XCTAssertEqual(appModel.browserRecoveryWatchTask, watch, "no new recheck")
    }

    func test_openingASite_opensItAndReportsItsProvider() throws {
        let presenter = MessagePanelPresenter()
        var opened: [URL] = []
        let posted = expectation(forNotification: .browserSignInOpened, object: nil) {
            $0.object as? CredentialProvider == .chatGPT
        }
        SessionKeyImportPromptCoordinator.presentBrowserLoginRequired(
            provider: .chatGPT, presenter: presenter, openSite: { opened.append($0) }
        )

        try XCTUnwrap(presenter.panel(id: SessionKeyImportPromptCoordinator.loginPanelID(for: .chatGPT))).choose(0)

        wait(for: [posted], timeout: 1)
        XCTAssertEqual(opened.map(\.absoluteString), ["https://chatgpt.com/auth/login"])
    }

    func test_keychainMessage_offersNoGrantAndIsShownOnce() throws {
        let presenter = MessagePanelPresenter()
        let id = SessionKeyImportPromptCoordinator.keychainPanelID
        SessionKeyImportPromptCoordinator.presentKeychainContext(label: "Chrome Safe Storage", presenter: presenter)
        let first = try XCTUnwrap(presenter.panel(id: id))
        SessionKeyImportPromptCoordinator.presentKeychainContext(label: "Chrome Safe Storage", presenter: presenter)

        XCTAssertTrue(presenter.panel(id: id) === first)
        XCTAssertTrue(first.content.choices.isEmpty, "only the macOS prompt grants access")
        XCTAssertTrue(first.content.message.contains("Chrome Safe Storage"))

        SessionKeyImportPromptCoordinator.withdrawKeychainContext(presenter: presenter)
        XCTAssertNil(presenter.panel(id: id), "the message ends with the scan that needed it")
    }

    /// A modal run loop on the main actor is the cause of #497, wherever it is.
    func test_noSourceRunsAModalLoop() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Pinemeter")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThan(files.count, 50)
        for file in files {
            for line in try String(contentsOf: file, encoding: .utf8).split(separator: "\n") {
                let code = line.trimmingCharacters(in: .whitespaces)
                guard !code.hasPrefix("//") else { continue }
                XCTAssertFalse(code.contains("runModal"), "\(file.lastPathComponent): \(code)")
            }
        }
    }

    // MARK: - Helpers

    private nonisolated static func never() async {
        try? await Task.sleep(for: .seconds(3600))
    }

    private nonisolated static let degradedDecide: BrokerService.DecideFunction = {
        role, caller, _, _, _, _, _, _, _, _, _, _, _ in
        BrokerDecision(
            role: role, caller: caller ?? BrokerPolicy.defaultCaller, model: model, route: .codex,
            agentModel: nil, invocation: .codexExec(model: "gpt-6-astra"), reason: "oracle stale",
            source: .policy, oracle: .absent, degraded: true, degradedReason: "oracle stale",
            retryable: true, candidatesTried: []
        )
    }

    private func answer(from service: BrokerService, within limit: TimeInterval) async -> BrokerDecision? {
        let pick = Task { try? await service.pick(role: "review", caller: nil) }
        return await BoundedWait.value(of: pick, within: limit).flatMap { $0 }
    }

    private func finishes(within limit: TimeInterval, _ work: @escaping @MainActor () async -> Void) async -> Bool {
        let task = Task { @MainActor in
            await work()
            return true
        }
        return await BoundedWait.value(of: task, within: limit) ?? false
    }

    private static func content(
        message: String = "Message", action: @escaping @MainActor () -> Void = {}
    ) -> MessagePanelContent {
        MessagePanelContent(
            title: "Title", message: message,
            choices: [.init(title: "Act", action: action)], dismissTitle: "Dismiss"
        )
    }

    private func makeService(
        pickRefreshWait: TimeInterval = BrokerService.defaultPickRefreshWait,
        refreshLimit: TimeInterval = BrokerService.defaultRefreshLimit,
        clock: TestClock? = nil,
        extra: [BrokerCandidate] = [],
        decide: BrokerService.DecideFunction? = nil
    ) throws -> BrokerService {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PromptBlockingTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }

        let candidates = [BrokerCandidate(route: .codex, model: "gpt-6-astra")] + extra
        var policy = BrokerPolicy.bundledDefault
        policy.roles = ["review": candidates]
        policy.callers = [:]
        policy.t3Instances = []
        policy.usageLanes = Dictionary(uniqueKeysWithValues: candidates.map { ($0.id, .chatGPT(labelContains: nil)) })
        policy.thresholds.preferExpiringQuota = false

        let engine: BrokerService.DecideFunction = {
            try BrokerEngine.decide(role: $0, caller: $1, policy: $2, oracle: $3, cooldowns: $4, now: $5, t3: $6,
                                    demand: $7, health: $8, local: $9, residency: $10, executionContext: $11,
                                    constraints: $12)
        }
        return BrokerService(
            policy: policy,
            cooldownStore: BrokerCooldownStore(
                storeDirectory: directory, cliCooldownsURL: directory.appendingPathComponent("cli.json")
            ),
            auditStore: BrokerAuditStore(storeDirectory: directory),
            outcomeStore: BrokerOutcomeStore(storeDirectory: directory),
            instructionCheckStore: InstructionCheckStore(storeDirectory: directory),
            livenessChecker: NoLiveness(),
            pickRefreshWait: pickRefreshWait,
            refreshLimit: refreshLimit,
            now: { clock?.now ?? Date() },
            decide: decide ?? engine
        )
    }

    /// The messages that opened, without the closes.
    private static func opened(_ messages: MessageLog) -> [String] {
        messages.events.filter { $0.hasPrefix("open") }
    }

    private static func emptyScan() -> SessionKeyImportServiceStub {
        SessionKeyImportServiceStub(result: .failure(SessionKeyImportError.noSessionKeyFound))
    }

    /// A Claude poll that stays in flight until the test releases it.
    private func startHeldPoll(_ appModel: AppModel, _ usage: SwitchableUsageService) async -> Task<Void, Never> {
        await usage.setHeld(true)
        let poll = Task { await appModel.refreshUsage(forceRefresh: true) }
        await waitUntil { appModel.isRefreshing }
        return poll
    }

    private func waitUntil(
        _ condition: @escaping @MainActor () async -> Bool, file: StaticString = #filePath, line: UInt = #line
    ) async {
        let deadline = Date().addingTimeInterval(10)
        while await !condition() {
            guard Date() < deadline else {
                XCTFail("the condition was not met in time", file: file, line: line)
                return
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    private nonisolated static let sessionKey = "sk-ant-synthetic-00000000001"

    private static func claudeAccount() -> ClaudeAccount {
        ClaudeAccount(
            id: SwitchableUsageService.organizationId.uuidString, label: "Primary",
            organizationId: SwitchableUsageService.organizationId, keychainAccount: ClaudeAccount.primaryKeychainAccount
        )
    }

    private static func codexSnapshot(_ user: String) -> CLILoginSnapshot {
        CLILoginSnapshot(
            codex: CLILoginReaderFake.codexLogin(
                chatgptUserId: user, accountId: "00000000-0000-0000-0000-0000000000a1", expiresIn: 3600
            ),
            claude: []
        )
    }

    private static func codexLogins(_ user: String) -> CLILoginReaderFake {
        CLILoginReaderFake(snapshot: codexSnapshot(user))
    }

    private static let secondaryAccount = ClaudeAccount(
        id: "secondary", label: "Secondary", organizationId: UUID(), keychainAccount: "secondary"
    )

    /// A model whose browser scan always finds one Claude session.
    private func makeScanningModel(
        _ usage: SwitchableUsageService, _ notices: NotificationServiceSpy, _ messages: MessageLog
    ) throws -> AppModel {
        let appModel = makeAppModel(
            broker: try makeService(), usageService: usage,
            importService: SessionKeyImportServiceStub(
                result: .success(ImportedSessionKey(value: Self.sessionKey, sourceDescription: "Chrome"))
            ),
            notifications: notices, messages: messages
        ) { _ in }
        appModel.settings.claudeAccounts = [Self.claudeAccount()]
        return appModel
    }

    private static func claudeState(_ health: CredentialHealthState) -> CredentialState {
        CredentialState(
            identity: CredentialIdentity(provider: .claude, kind: .sessionKey), health: health,
            failureCategory: health == .missing ? .missing : health == .invalid ? .providerRejected : nil
        )
    }

    private static func chatGPTState(_ health: CredentialHealthState) -> CredentialState {
        CredentialState(
            identity: CredentialIdentity(provider: .chatGPT, kind: .sessionCookie),
            health: health, failureCategory: health == .missing ? .missing : nil
        )
    }

    private static func show(in presenter: MessagePanelPresenter) -> ([CredentialProvider]) -> Void {
        { providers in
            MainActor.assumeIsolated {
                for provider in providers {
                    SessionKeyImportPromptCoordinator.presentBrowserLoginRequired(
                        provider: provider, presenter: presenter
                    )
                }
            }
        }
    }

    private static func close(in presenter: MessagePanelPresenter) -> (CredentialProvider) -> Void {
        { provider in
            MainActor.assumeIsolated {
                SessionKeyImportPromptCoordinator.withdrawBrowserLoginRequired(
                    provider: provider, presenter: presenter
                )
            }
        }
    }

    private func signInChoices(_ presenter: MessagePanelPresenter, _ provider: CredentialProvider) -> [String]? {
        presenter.panel(id: SessionKeyImportPromptCoordinator.loginPanelID(for: provider))?
            .content.choices.map(\.title)
    }

    private func closeSignInMessages(_ presenter: MessagePanelPresenter) {
        for provider in CredentialProvider.allCases {
            presenter.panel(id: SessionKeyImportPromptCoordinator.loginPanelID(for: provider))?.dismiss()
        }
    }

    private func makeAppModel(
        broker: BrokerService,
        usageService: any UsageServiceProtocol = UsageServiceStub(
            fetchUsageResult: .failure(AppError.sessionKeyInvalid)
        ),
        importService: any SessionKeyImportServiceProtocol = SessionKeyImportServiceStub(
            result: .failure(SessionKeyImportError.noSessionKeyFound)
        ),
        notifications: NotificationServiceSpy? = nil,
        recoveryLimit: TimeInterval = AppModel.defaultBrowserRecoveryRefreshLimit,
        watchPolicy: BrowserRecoveryWatchPolicy = .standard,
        watchSleep: @escaping @Sendable (Duration) async throws -> Void = { _ in
            try await Task.sleep(for: .seconds(3600))
        },
        chatGPT: SwitchableChatGPTService? = nil,
        chatGPTSessions: any ChatGPTSessionRepositoryProtocol = ChatGPTSessionRepositoryFake(),
        logins: CLILoginReaderFake? = nil,
        claudeCode: SwitchableClaudeCodeService? = nil,
        messages: MessageLog? = nil,
        keychain: KeychainRepositoryFake = KeychainRepositoryFake(),
        closePrompt: ((CredentialProvider) -> Void)? = nil,
        prompt: @escaping ([CredentialProvider]) -> Void
    ) -> AppModel {
        let claudeLogins = claudeCode == nil ? [] : [
            CLILoginReaderFake.claudeLogin(organizationId: SwitchableUsageService.organizationId, expiresIn: 3600)
        ]
        let appModel = AppModel(
            settingsRepository: SettingsRepositoryFake(),
            keychainRepository: keychain,
            usageService: usageService,
            chatGPTUsageService: chatGPT,
            chatGPTSessionRepository: chatGPTSessions,
            chatGPTUsageCacheRepository: ChatGPTUsageCacheRepositoryFake(),
            notificationService: notifications ?? NotificationServiceSpy(),
            sessionKeyImportService: importService,
            runningBrowserSources: { [.chrome] },
            browserLoginPrompt: { providers in
                messages?.events += providers.map { "open \($0.rawValue)" }
                prompt(providers)
            },
            closeBrowserLoginPrompt: { provider in
                messages?.events.append("close \(provider.rawValue)")
                closePrompt?(provider)
            },
            browserRecoveryRefreshLimit: recoveryLimit,
            browserRecoveryWatchPolicy: watchPolicy,
            browserRecoveryWatchSleep: watchSleep,
            chatGPTPollRetrySleep: { _ in try await Task.sleep(for: .seconds(3600)) },
            brokerService: broker,
            t3InstanceDiscovery: T3InstanceDiscoveryFake(),
            cliLoginReader: logins ?? CLILoginReaderFake(snapshot: CLILoginSnapshot(codex: nil, claude: claudeLogins)),
            claudeOAuthUsageService: claudeCode
        )
        appModel.isSetupComplete = true
        return appModel
    }

    private static func oracle(used: Double, age: TimeInterval, creditBalance: Double = 100) -> OracleSnapshot {
        let read = Date().addingTimeInterval(-age)
        let credits = BrokerCreditsStatus(hasCredits: true, unlimited: false, balance: creditBalance, burnPerHour: nil,
                                          exhaustsAt: nil, peakBalance: 100)
        return OracleSnapshot(
            generatedAt: read, accounts: [], chatGPTState: .fresh,
            chatGPTRows: [.init(label: "Codex weekly", usedPercent: used, resetAt: Date().addingTimeInterval(48 * 3600),
                                windowRole: .chatGPTWeekly, account: "Workspace A", credits: credits)],
            chatGPTLastUpdated: read, chatGPTConfigured: true)
    }
}

private struct NoLiveness: T3LivenessCheckerProtocol {
    func checkLiveness(instances: [T3InstanceConfig]) async -> [String: T3Liveness] { [:] }
}

/// Stands for a scan parked behind a macOS Keychain prompt.
private actor HangingImportService: SessionKeyImportServiceProtocol {
    func importSessionKey() async throws -> ImportedSessionKey {
        try await importSessionKey(from: .defaultBrowser)
    }

    func importSessionKey(from source: BrowserImportSource) async throws -> ImportedSessionKey {
        try await Task.sleep(for: .seconds(3600))
        throw SessionKeyImportError.noSessionKeyFound
    }

    func importChatGPTSessionCookie() async throws -> ImportedChatGPTSessionCookie {
        throw SessionKeyImportError.noChatGPTSessionCookieFound
    }

    func importChatGPTSessionCookie(from source: BrowserImportSource) async throws -> ImportedChatGPTSessionCookie {
        throw SessionKeyImportError.noChatGPTSessionCookieFound
    }

    func repairSavedSessionKey(account: String) async -> CredentialState {
        CredentialState(identity: CredentialIdentity(provider: .claude, kind: .sessionKey), health: .valid)
    }
}

/// Claude's usage requests, which the test makes work or fail.
private actor SwitchableUsageService: UsageServiceProtocol {
    static let organizationId = UUID()
    private var works = false
    private var held = false
    private var worksAfterValidation = false
    private var failure: Error = AppError.sessionKeyInvalid
    /// Set for an account that does not follow `works`.
    private var accountWorks: [String: Bool] = [:]
    /// What a reading reports, by account. The primary one is "primary".
    private var readingWorked: [String: Bool?] = [:]
    private var holdsAccountsAfterValidation = false
    private var holdsAccounts = false
    private(set) var heldAccountRequests = 0
    private(set) var interruptedRequests = 0
    private(set) var requests = 0

    func setWorking(_ works: Bool) { self.works = works }
    /// Requests work once the next session key has been validated.
    func setWorkingAfterValidation(holdingAccounts: Bool = false) {
        worksAfterValidation = true
        holdsAccountsAfterValidation = holdingAccounts
    }
    func releaseAccounts() {
        holdsAccounts = false
        holdsAccountsAfterValidation = false
    }
    func setFailure(_ failure: Error) { self.failure = failure }
    func setAccount(_ account: String, works: Bool) { accountWorks[account] = works }
    func setReading(of account: String, worked: Bool?) { readingWorked.updateValue(worked, forKey: account) }
    /// While held, a request stays in flight.
    func setHeld(_ held: Bool) { self.held = held }

    func fetchUsage(forceRefresh: Bool) async throws -> UsageData {
        requests += 1
        while held {
            do {
                try await Task.sleep(for: .milliseconds(5))
            } catch {
                interruptedRequests += 1
                throw error
            }
        }
        guard works else { throw failure }
        return Self.reading()
    }

    static func reading() -> UsageData {
        let limit = UsageLimit(utilization: 10, resetAt: Date().addingTimeInterval(3600))
        return UsageData(sessionUsage: limit, weeklyUsage: limit, sonnetUsage: nil, lastUpdated: Date())
    }

    func fetchUsage(account: String, organizationId: UUID, forceRefresh: Bool) async throws -> UsageData {
        if holdsAccounts { heldAccountRequests += 1 }
        while holdsAccounts { try await Task.sleep(for: .milliseconds(5)) }
        guard let works = accountWorks[account] else { return try await fetchUsage(forceRefresh: forceRefresh) }
        guard works else { throw failure }
        return Self.reading()
    }

    func fetchReading(forceRefresh: Bool) async throws -> UsageReading {
        UsageReading(data: try await fetchUsage(forceRefresh: forceRefresh), worked: readingWorked["primary"] ?? true)
    }

    func fetchReading(account: String, organizationId: UUID, forceRefresh: Bool) async throws -> UsageReading {
        let data = try await fetchUsage(account: account, organizationId: organizationId, forceRefresh: forceRefresh)
        return UsageReading(data: data, worked: readingWorked[account] ?? true)
    }

    func fetchOrganizations() async throws -> [Organization] {
        [Organization(id: 1, uuid: Self.organizationId.uuidString, name: "Primary", capabilities: ["chat"])]
    }

    func fetchOrganizations(sessionKey: SessionKey) async throws -> [Organization] {
        try await fetchOrganizations()
    }

    func validateSessionKey(_ sessionKey: SessionKey) async throws -> Bool {
        if worksAfterValidation { works = true }
        if holdsAccountsAfterValidation { holdsAccounts = true }
        return true
    }
}

/// ChatGPT's usage requests, by session cookie and by Codex CLI login.
private actor SwitchableChatGPTService: ChatGPTUsageServiceProtocol {
    private var works: Bool
    private var held = false

    init(works: Bool) { self.works = works }

    func setWorking(_ works: Bool) { self.works = works }
    func setHeld(_ held: Bool) { self.held = held }
    /// Who a session cookie belongs to; unknown until set.
    func setCookieUser(_ user: String) { cookieUser = user }
    private var cookieUser: String?
    private(set) var codexRequests = 0

    func fetchUsageAndIdentity(
        sessionCookie: String
    ) async throws -> (usage: ChatGPTUsageData, identity: ChatGPTAccountIdentity) {
        let identity = ChatGPTAccountIdentity(userId: cookieUser, accountId: nil, email: nil, planType: nil)
        return (try await fetchUsage(), identity)
    }

    func fetchUsage() async throws -> ChatGPTUsageData {
        while held { try await Task.sleep(for: .milliseconds(5)) }
        guard works else { throw ChatGPTUsageError.networkUnavailable }
        return ChatGPTUsageData(
            rows: [.init(label: "Codex Tasks", usedPercent: 10, resetAt: Date().addingTimeInterval(3600))],
            lastUpdated: Date()
        )
    }

    func fetchUsage(sessionCookie: String) async throws -> ChatGPTUsageData { try await fetchUsage() }

    func fetchUsageAndIdentity(
        codexCLILogin: CodexCLILogin
    ) async throws -> (usage: ChatGPTUsageData, identity: ChatGPTAccountIdentity) {
        codexRequests += 1
        guard works else { throw CLIUsageFetchError.networkUnavailable }
        return (try await fetchUsage(), .unidentified)
    }

    func validateSessionCookie(_ sessionCookie: String) async throws -> Bool { true }
}

/// Keeps which accounts have a session, at first `account` or none.
private actor ChatGPTSessionRepositoryFake: ChatGPTSessionRepositoryProtocol {
    private var accounts: Set<String>
    private var holdsClears = false
    private(set) var isClearing = false
    private var holdsChecks = false
    private(set) var isChecking = false

    init(account: String? = nil) { accounts = account.map { [$0] } ?? [] }

    /// While held, a refresh stays suspended at its Keychain check.
    func setHoldingChecks(_ holds: Bool) { holdsChecks = holds }

    /// While held, a removal stays suspended at its first clear.
    func setHoldingClears(_ holds: Bool) { holdsClears = holds }

    func save(_ session: ChatGPTSession, account: String) async throws { accounts.insert(account) }
    func load(account: String) async throws -> ChatGPTSession {
        guard accounts.contains(account) else { throw ChatGPTSessionRepositoryError.notFound }
        return ChatGPTSession(sessionCookie: "synthetic-cookie")
    }
    func validate(account: String) async -> ChatGPTSessionAcquisitionStatus {
        isChecking = true
        while holdsChecks { try? await Task.sleep(for: .milliseconds(5)) }
        return accounts.contains(account)
            ? ChatGPTSessionAcquisitionStatus(state: .available, lastErrorCategory: nil)
            : ChatGPTSessionAcquisitionStatus(state: .missing, lastErrorCategory: .notFound)
    }
    func clear(account: String) async throws {
        accounts.remove(account)
        isClearing = true
        while holdsClears { try await Task.sleep(for: .milliseconds(5)) }
    }
}

/// Claude's usage requests with a Claude Code login.
private actor SwitchableClaudeCodeService: ClaudeOAuthUsageServiceProtocol {
    private var failure: CLIUsageFetchError?

    func setFailure(_ failure: CLIUsageFetchError?) { self.failure = failure }

    func fetchUsage(accessToken: CLIAccessToken) async throws -> UsageData {
        if let failure { throw failure }
        return SwitchableUsageService.reading()
    }

    func fetchProfileOrganization(accessToken: CLIAccessToken) async throws -> ClaudeOAuthProfileOrganization {
        throw CLIUsageFetchError.invalidResponse
    }
}

/// A browser scan that finds a ChatGPT session once the test lets it finish.
private actor ChatGPTScan: SessionKeyImportServiceProtocol {
    private(set) var isWaiting = false
    private var isFinished = false
    private var isSignedIn = true

    func finish() { isFinished = true }
    func setSignedIn(_ signedIn: Bool) { isSignedIn = signedIn }

    func importSessionKey() async throws -> ImportedSessionKey {
        throw SessionKeyImportError.noSessionKeyFound
    }

    func importSessionKey(from source: BrowserImportSource) async throws -> ImportedSessionKey {
        throw SessionKeyImportError.noSessionKeyFound
    }

    func importChatGPTSessionCookie() async throws -> ImportedChatGPTSessionCookie {
        try await importChatGPTSessionCookie(from: .defaultBrowser)
    }

    func importChatGPTSessionCookie(from source: BrowserImportSource) async throws -> ImportedChatGPTSessionCookie {
        isWaiting = true
        while !isFinished { try await Task.sleep(for: .milliseconds(5)) }
        guard isSignedIn else { throw SessionKeyImportError.noChatGPTSessionCookieFound }
        return ImportedChatGPTSessionCookie(cookieHeader: "synthetic-cookie", sourceDescription: "Chrome")
    }

    func repairSavedSessionKey(account: String) async -> CredentialState {
        CredentialState(identity: CredentialIdentity(provider: .claude, kind: .sessionKey), health: .valid)
    }
}

/// A browser scan that finds nothing, once the test lets it.
private actor HeldEmptyScan: SessionKeyImportServiceProtocol {
    private(set) var isWaiting = false
    private var isFinished = false

    func finish() { isFinished = true }

    func importSessionKey() async throws -> ImportedSessionKey {
        try await importSessionKey(from: .defaultBrowser)
    }

    func importSessionKey(from source: BrowserImportSource) async throws -> ImportedSessionKey {
        isWaiting = true
        while !isFinished { try await Task.sleep(for: .milliseconds(5)) }
        throw SessionKeyImportError.noSessionKeyFound
    }

    func importChatGPTSessionCookie() async throws -> ImportedChatGPTSessionCookie {
        throw SessionKeyImportError.noChatGPTSessionCookieFound
    }

    func importChatGPTSessionCookie(from source: BrowserImportSource) async throws -> ImportedChatGPTSessionCookie {
        throw SessionKeyImportError.noChatGPTSessionCookieFound
    }

    func repairSavedSessionKey(account: String) async -> CredentialState {
        CredentialState(identity: CredentialIdentity(provider: .claude, kind: .sessionKey), health: .valid)
    }
}

/// The sign-in messages that opened and closed, in order.
private final class MessageLog {
    var events: [String] = []
}

/// Holds the recheck's sleep until the test lets a round run.
private actor SleepGate {
    /// How many sleeps have begun: one more than the finished rounds.
    private(set) var waits = 0
    private var rounds = 0

    func letOneRoundRun() { rounds += 1 }

    func wait() async throws {
        waits += 1
        while rounds == 0 { try await Task.sleep(for: .milliseconds(5)) }
        rounds -= 1
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func increment() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
}

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Date(timeIntervalSince1970: 1_800_000_000)
    var now: Date { lock.withLock { value } }
    func advance(_ seconds: TimeInterval) { lock.withLock { value.addTimeInterval(seconds) } }
}
