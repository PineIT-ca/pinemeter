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

    /// The message outlives the recovery, a later refusal of the same provider
    /// opens no second one, and only the user closes it.
    func test_signInMessage_staysUntilTheUserClosesIt() async throws {
        let presenter = MessagePanelPresenter()
        let id = SessionKeyImportPromptCoordinator.loginPanelID(for: .claude)
        let usage = SwitchableUsageService()
        let appModel = makeAppModel(broker: try makeService(), usageService: usage, prompt: Self.show(in: presenter))
        defer { appModel.browserRecoveryWatchTask?.cancel() }

        await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
        let message = try XCTUnwrap(presenter.panel(id: id))
        XCTAssertNotNil(appModel.browserSignInRefusedAt(.claude))

        await usage.setWorking(true)
        await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
        XCTAssertTrue(appModel.claudeCredentialState.isUsable)
        XCTAssertNil(appModel.browserSignInRefusedAt(.claude))
        XCTAssertTrue(presenter.panel(id: id) === message)

        await usage.setWorking(false)
        await appModel.refreshConfiguredUsageProviders(forceRefresh: true)
        XCTAssertTrue(presenter.panel(id: id) === message)
        XCTAssertTrue(message.window.isVisible)

        message.dismiss()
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

    /// A poll clears the last error when it starts, so a click has to wait for
    /// its result, in both directions.
    func test_buttons_waitForARunningPoll() async throws {
        let usage = SwitchableUsageService()
        await usage.setWorking(true)
        let scans = Self.emptyScan()
        let notices = NotificationServiceSpy()
        let appModel = makeAppModel(
            broker: try makeService(), usageService: usage, importService: scans, notifications: notices,
            pollWaitLimit: 30
        ) { _ in }
        defer { appModel.browserRecoveryWatchTask?.cancel() }
        await appModel.refreshUsage(forceRefresh: true)

        var poll = await startHeldPoll(appModel, usage)
        let reconnect = Task { await appModel.reconnectBrowserSession(for: .claude) }
        let signIn = Task { await appModel.browserSignInOpened(for: .claude) }
        try await Task.sleep(for: .milliseconds(100))
        await usage.setHeld(false)
        await poll.value
        await reconnect.value
        await signIn.value
        let scanned = await scans.requestedSources
        XCTAssertTrue(scanned.isEmpty)
        XCTAssertNil(appModel.browserRecoveryWatchTask)
        XCTAssertEqual(notices.sentReconnectedProviders, [])

        poll = await startHeldPoll(appModel, usage)
        let failing = Task { await appModel.browserSignInOpened(for: .claude) }
        await usage.setWorking(false)
        try await Task.sleep(for: .milliseconds(100))
        await usage.setHeld(false)
        await poll.value
        await failing.value
        XCTAssertNotNil(appModel.browserRecoveryWatchTask)
    }

    func test_buttons_actWithoutANotice_whenAPollNeverFinishes() async throws {
        let usage = SwitchableUsageService()
        await usage.setWorking(true)
        let scans = Self.emptyScan()
        let notices = NotificationServiceSpy()
        let appModel = makeAppModel(
            broker: try makeService(), usageService: usage, importService: scans, notifications: notices,
            pollWaitLimit: 0.1, watchPolicy: .init(interval: .milliseconds(1), maxAttempts: 2), watchSleep: { _ in }
        ) { _ in }
        await appModel.refreshUsage(forceRefresh: true)
        let poll = await startHeldPoll(appModel, usage)

        let reconnected = await finishes(within: 10) { await appModel.reconnectBrowserSession(for: .claude) }
        XCTAssertTrue(reconnected)
        let afterReconnect = await scans.requestedSources.count
        XCTAssertGreaterThan(afterReconnect, 0, "Reconnect must still scan")

        let opened = await finishes(within: 10) { await appModel.browserSignInOpened(for: .claude) }
        XCTAssertTrue(opened)
        await appModel.browserRecoveryWatchTask?.value
        let afterSignIn = await scans.requestedSources.count
        XCTAssertGreaterThan(afterSignIn, afterReconnect, "the recheck must still scan")

        XCTAssertTrue(appModel.isRefreshing, "the poll is still running")
        XCTAssertEqual(notices.sentReconnectedProviders, [])
        await usage.setHeld(false)
        await poll.value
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
                pollWaitLimit: 0.1, watchSleep: { _ in try await gate.wait() }
            ) { _ in }
            await appModel.refreshUsage(forceRefresh: true)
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
            pollWaitLimit: 0.1, watchSleep: { _ in try await gate.wait() }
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

    /// ChatGPT joins while the round polls Claude, and looks healthy when the
    /// round ends. That round did not check it, so only the next one may.
    func test_providerThatJoinsDuringARound_waitsForTheNextRound() async throws {
        let usage = SwitchableUsageService()
        let notices = NotificationServiceSpy()
        let gate = SleepGate()
        let appModel = makeAppModel(
            broker: try makeService(), usageService: usage, notifications: notices,
            watchSleep: { _ in try await gate.wait() }
        ) { _ in }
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
        pollWaitLimit: TimeInterval = AppModel.defaultBrowserPollWaitLimit,
        watchPolicy: BrowserRecoveryWatchPolicy = .standard,
        watchSleep: @escaping @Sendable (Duration) async throws -> Void = { _ in
            try await Task.sleep(for: .seconds(3600))
        },
        prompt: @escaping ([CredentialProvider]) -> Void
    ) -> AppModel {
        let appModel = AppModel(
            settingsRepository: SettingsRepositoryFake(),
            keychainRepository: KeychainRepositoryFake(),
            usageService: usageService,
            notificationService: notifications ?? NotificationServiceSpy(),
            sessionKeyImportService: importService,
            runningBrowserSources: { [.chrome] },
            browserLoginPrompt: prompt,
            browserRecoveryRefreshLimit: recoveryLimit,
            browserPollWaitLimit: pollWaitLimit,
            browserRecoveryWatchPolicy: watchPolicy,
            browserRecoveryWatchSleep: watchSleep,
            brokerService: broker,
            t3InstanceDiscovery: T3InstanceDiscoveryFake()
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
    private(set) var interruptedRequests = 0

    func setWorking(_ works: Bool) { self.works = works }
    /// While held, a request stays in flight.
    func setHeld(_ held: Bool) { self.held = held }

    func fetchUsage(forceRefresh: Bool) async throws -> UsageData {
        while held {
            do {
                try await Task.sleep(for: .milliseconds(5))
            } catch {
                interruptedRequests += 1
                throw error
            }
        }
        guard works else { throw AppError.sessionKeyInvalid }
        let limit = UsageLimit(utilization: 10, resetAt: Date().addingTimeInterval(3600))
        return UsageData(sessionUsage: limit, weeklyUsage: limit, sonnetUsage: nil, lastUpdated: Date())
    }

    func fetchUsage(account: String, organizationId: UUID, forceRefresh: Bool) async throws -> UsageData {
        try await fetchUsage(forceRefresh: forceRefresh)
    }

    func fetchOrganizations() async throws -> [Organization] {
        [Organization(id: 1, uuid: Self.organizationId.uuidString, name: "Primary", capabilities: ["chat"])]
    }

    func fetchOrganizations(sessionKey: SessionKey) async throws -> [Organization] {
        try await fetchOrganizations()
    }

    func validateSessionKey(_ sessionKey: SessionKey) async throws -> Bool { true }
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
