//
//  RefreshTickRestartTests.swift
//  PinemeterTests
//
//  A restart of the refresh loop must not cancel the tick that is running
//  (#525). The tick's own policy write leads to such a restart while the
//  Broker window observes the policy, and the Claude CLI read then died in
//  the millisecond it started.
//

import XCTest
@testable import Pinemeter

@MainActor
final class RefreshTickRestartTests: XCTestCase {
    private let organizationId = UUID()
    private let firstCheck = Date(timeIntervalSince1970: 1_700_000_000)
    private let secondCheck = Date(timeIntervalSince1970: 1_700_000_600)

    func test_restartDuringATickThatChangesThePolicyLetsTheTickFinish() async throws {
        let fixture = try await startedFixture()
        let model = fixture.model
        let started = await fixture.sleeper.durations.count

        await fixture.holdNextTick(checkedAt: secondCheck)
        XCTAssertEqual(lastSeenAt(model), secondCheck, "the tick changed the policy itself")

        // What the Broker window does when it sees that change, and a new interval.
        await model.applyBrokerSettingsChange()
        model.settings.refreshInterval = 120
        for _ in 0..<50 { await Task.yield() }
        var sleeps = await fixture.sleeper.durations
        XCTAssertEqual(sleeps.count, started, "the new loop waits for the running tick")

        await fixture.oauth.release()
        await waitUntil { await fixture.sleeper.durations.count == started + 1 }

        sleeps = await fixture.sleeper.durations
        XCTAssertEqual(sleeps.last, .seconds(120))
        let cancelled = await fixture.oauth.cancelledReads
        XCTAssertEqual(cancelled, 0)
        XCTAssertEqual(model.claudeAccountUsage[organizationId.uuidString]?.sessionUsage?.utilization, 42)
    }

    func test_signingOutStillCancelsTheRunningTickAndRecordsTheRead() async throws {
        let fixture = try await startedFixture()

        let started = await fixture.sleeper.durations.count
        await fixture.holdNextTick(checkedAt: secondCheck)
        try await fixture.model.clearSessionKey()
        await fixture.oauth.release()
        await waitUntil { await fixture.sleeper.durations.count == started + 1 }

        let cancelled = await fixture.oauth.cancelledReads
        XCTAssertEqual(cancelled, 1)
        let pushed = await fixture.broker.pushedOracleSnapshots
        let row = pushed.last??.accounts.first { $0.id == organizationId.uuidString }
        XCTAssertEqual(row?.lastFailedRead?.outcome, .cancelled)
    }

    /// The sign-out's own export runs before the cancelled read returns, and
    /// nothing later in this tick exports.
    func test_signingOutDuringACodexReadStillReportsTheCancelledRead() async throws {
        let codex = HeldCodexUsage()
        let fixture = try await startedFixture(codex: codex)

        let started = await fixture.sleeper.durations.count
        await codex.holdNextRead()
        await fixture.sleeper.wake()
        await waitUntil { await codex.isHolding }
        try await fixture.model.clearSessionKey()
        await codex.release()
        await waitUntil { await fixture.sleeper.durations.count == started + 1 }

        let pushed = await fixture.broker.pushedOracleSnapshots
        XCTAssertEqual(pushed.last??.chatGPTReads.first?.lastFailedRead?.outcome, .cancelled)
    }

    /// The restart no longer cancels the tick, so its reading of the
    /// organization that left the primary slot has to be dropped.
    func test_aReadOfTheReplacedPrimaryOrganizationIsNotKept() async throws {
        let otherOrganizationId = UUID()
        let fixture = try await startedFixture(
            primary: true,
            organizations: [Organization(
                id: 1, uuid: otherOrganizationId.uuidString, name: "Other", capabilities: ["chat"]
            )]
        )

        let started = await fixture.sleeper.durations.count
        await fixture.holdNextTick(checkedAt: secondCheck)
        _ = try await fixture.model.validateAndSaveSessionKey("sk-ant-fake-test-key-1234567890")
        await fixture.oauth.release()
        await waitUntil { await fixture.sleeper.durations.count == started + 1 }

        XCTAssertNotEqual(fixture.model.usageData?.sessionUsage?.utilization, 42)
    }

    // MARK: - Fixture

    @MainActor
    private struct Fixture {
        let model: AppModel
        let broker: FakeBrokerService
        let discovery: T3InstanceDiscoveryFake
        let oauth: HeldOAuthUsage
        let sleeper: HeldSleep

        /// Wakes the loop and returns once its tick is inside the CLI read.
        func holdNextTick(checkedAt: Date) async {
            await discovery.setResult([RefreshTickRestartTests.instance(checkedAt: checkedAt)])
            await oauth.holdNextRead()
            await sleeper.wake()
            await RefreshTickRestartTests.waitUntil { await oauth.isHolding }
        }
    }

    /// One Claude account with a CLI login, or with `codex` one ChatGPT
    /// account with a Codex login instead.
    private func startedFixture(
        primary: Bool = false,
        codex: HeldCodexUsage? = nil,
        organizations: [Organization] = []
    ) async throws -> Fixture {
        let chatGPTUserId = "user-synthetic-0001"
        let keychain = KeychainRepositoryFake()
        var settings = AppSettings.default
        settings.broker.isEnabled = true
        if codex == nil {
            settings.claudeAccounts = [ClaudeAccount(
                id: organizationId.uuidString, label: "Account", organizationId: organizationId,
                keychainAccount: primary ? ClaudeAccount.primaryKeychainAccount : "second",
                origin: primary ? nil : .cliLogin
            )]
        } else {
            settings.isChatGPTUsageShown = true
            settings.chatGPTAccounts = [ChatGPTAccount(
                id: chatGPTUserId, label: "ChatGPT", keychainAccount: ChatGPTAccount.primaryKeychainAccount
            )]
        }
        if primary {
            settings.isFirstLaunch = false
            settings.cachedOrganizationId = organizationId
            try await keychain.save(
                sessionKey: "sk-ant-fake-test-key-0000000000", account: ClaudeAccount.primaryKeychainAccount
            )
        }
        let repository = SettingsRepositoryFake()
        try await repository.save(settings)
        let broker = FakeBrokerService()
        let discovery = T3InstanceDiscoveryFake(result: [Self.instance(checkedAt: firstCheck)])
        let oauth = HeldOAuthUsage()
        let sleeper = HeldSleep()
        let model = AppModel(
            settingsRepository: repository,
            keychainRepository: keychain,
            usageService: UsageServiceStub(
                fetchUsageResult: .failure(TestError(message: "no key")), organizations: organizations
            ),
            chatGPTUsageService: codex ?? HeldCodexUsage(),
            chatGPTSessionRepository: NoChatGPTSession(),
            chatGPTUsageCacheRepository: ChatGPTUsageCacheRepositoryFake(),
            geminiAPIKeyRepository: NoGeminiKey(),
            notificationService: NotificationServiceSpy(),
            runningBrowserSources: { [] },
            codexWorkspaceResolver: { nil },
            browserLoginPrompt: { _ in },
            brokerService: broker,
            brokerServerFactory: { _, _, _ in FakeBrokerLoopbackServer() },
            t3InstanceDiscovery: discovery,
            t3UsageService: IdleT3UsageService(),
            cliLoginReader: CLILoginReaderFake(snapshot: CLILoginSnapshot(
                codex: codex == nil ? nil : CLILoginReaderFake.codexLogin(
                    chatgptUserId: chatGPTUserId, accountId: "00000000-0000-0000-0000-0000000000a1",
                    expiresIn: 3600
                ),
                claude: codex == nil
                    ? [CLILoginReaderFake.claudeLogin(organizationId: organizationId, expiresIn: 3600)]
                    : []
            )),
            claudeOAuthUsageService: oauth,
            refreshSleep: { try await sleeper.sleep($0) }
        )
        await model.bootstrap()
        await waitUntil { await sleeper.durations.count >= 1 }
        return Fixture(model: model, broker: broker, discovery: discovery, oauth: oauth, sleeper: sleeper)
    }

    nonisolated static func instance(checkedAt: Date) -> DiscoveredT3Instance {
        DiscoveredT3Instance(instanceId: "claudeAgent", driver: "claudeAgent", installed: true, checkedAt: checkedAt)
    }

    private func lastSeenAt(_ model: AppModel) -> Date? {
        model.settings.broker.policy.t3Instances.first { $0.id == "claudeAgent" }?.lastSeenAt
    }

    private func waitUntil(_ condition: () async -> Bool) async {
        await Self.waitUntil(condition)
    }

    static func waitUntil(_ condition: () async -> Bool) async {
        for _ in 0..<1_000 {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("the condition was not met")
    }
}

/// The loop's sleep: it ends only when the test wakes it or the loop is cancelled.
private actor HeldSleep {
    private(set) var durations: [Duration] = []
    private var sleepers: [UUID: CheckedContinuation<Void, any Error>] = [:]

    func sleep(_ duration: Duration) async throws {
        let id = UUID()
        durations.append(duration)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    sleepers[id] = continuation
                }
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    func wake() {
        for sleeper in sleepers.values { sleeper.resume() }
        sleepers = [:]
    }

    private func cancel(_ id: UUID) {
        sleepers.removeValue(forKey: id)?.resume(throwing: CancellationError())
    }
}

/// A CLI usage read that can be held, and that fails as `URLSession` does
/// when its task was cancelled.
private actor HeldOAuthUsage: ClaudeOAuthUsageServiceProtocol {
    private(set) var isHolding = false
    private(set) var cancelledReads = 0
    private var holdsNextRead = false
    private var held: CheckedContinuation<Void, Never>?

    func holdNextRead() { holdsNextRead = true }

    func release() {
        held?.resume()
        held = nil
    }

    func fetchUsage(accessToken: CLIAccessToken) async throws -> UsageData {
        var percentage = 10.0
        if holdsNextRead {
            holdsNextRead = false
            percentage = 42
            await withCheckedContinuation {
                held = $0
                isHolding = true
            }
        }
        if Task.isCancelled {
            cancelledReads += 1
            throw CancellationError()
        }
        return UsageData(
            sessionUsage: UsageLimit(utilization: percentage, resetAt: Date().addingTimeInterval(3600)),
            weeklyUsage: UsageLimit(utilization: percentage, resetAt: Date().addingTimeInterval(86400)),
            sonnetUsage: nil,
            lastUpdated: Date()
        )
    }

    func fetchProfileOrganization(accessToken: CLIAccessToken) async throws -> ClaudeOAuthProfileOrganization {
        throw CLIUsageFetchError.invalidResponse
    }
}

/// A Codex usage read that can be held, like `HeldOAuthUsage`.
private actor HeldCodexUsage: ChatGPTUsageServiceProtocol {
    private(set) var isHolding = false
    private var holdsNextRead = false
    private var held: CheckedContinuation<Void, Never>?

    func holdNextRead() { holdsNextRead = true }

    func release() {
        held?.resume()
        held = nil
    }

    func fetchUsageAndIdentity(
        codexCLILogin: CodexCLILogin
    ) async throws -> (usage: ChatGPTUsageData, identity: ChatGPTAccountIdentity) {
        if holdsNextRead {
            holdsNextRead = false
            await withCheckedContinuation {
                held = $0
                isHolding = true
            }
        }
        if Task.isCancelled { throw CancellationError() }
        return (try await fetchUsage(), .unidentified)
    }

    func fetchUsage() async throws -> ChatGPTUsageData {
        ChatGPTUsageData(
            rows: [.init(label: "Codex Tasks", usedPercent: 10, resetAt: Date().addingTimeInterval(3600))],
            lastUpdated: Date()
        )
    }

    func fetchUsage(sessionCookie: String) async throws -> ChatGPTUsageData { try await fetchUsage() }
    func validateSessionCookie(_ sessionCookie: String) async throws -> Bool { true }
}

private actor IdleT3UsageService: T3UsageServiceProtocol {
    func refresh(
        instanceAvailability: T3UsageInstanceAvailability,
        request: T3UsageRequest,
        quota: UsageTelemetryQuotaSnapshot
    ) -> T3UsageRefreshResult {
        .init(availability: .usageUnavailable(reason: .authenticationRequired), freshSnapshot: nil)
    }
}

private actor NoChatGPTSession: ChatGPTSessionRepositoryProtocol {
    func save(_ session: ChatGPTSession, account: String) {}
    func load(account: String) throws -> ChatGPTSession { throw ChatGPTSessionRepositoryError.notFound }
    func validate(account: String) -> ChatGPTSessionAcquisitionStatus {
        .init(state: .missing, lastErrorCategory: .notFound)
    }
    func clear(account: String) {}
}

private actor NoGeminiKey: GeminiAPIKeyRepositoryProtocol {
    func save(_ apiKey: GeminiAPIKey, account: String) {}
    func load(account: String) throws -> GeminiAPIKey { throw GeminiAPIKeyRepositoryError.notFound }
    func validate(account: String) -> GeminiAPIKeyAcquisitionStatus {
        .init(state: .missing, lastErrorCategory: .notFound)
    }
    func clear(account: String) {}
}
