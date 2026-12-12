//
//  BrokerAppModelTests.swift
//  PinemeterTests
//
//  AppModel's broker wiring (07-04): DI'd fakes for BrokerLifecycleProtocol,
//  BrokerLoopbackServerProtocol and T3LivenessCheckerProtocol so these tests
//  never bind a real socket.
//

import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import Pinemeter

@MainActor
final class BrokerAppModelTests: XCTestCase {
    // MARK: - Test 1: bootstrap pushes policy and starts/does-not-start the server

    func test_localProberFollowsEnablementAndPolicyChanges() async throws {
        let prober = LocalModelLoadSpy()
        let model = AppModel(settingsRepository: SettingsRepositoryFake(), keychainRepository: KeychainRepositoryFake(),
            notificationService: NotificationServiceSpy(), brokerService: FakeBrokerService(), localModelLoadService: prober,
            brokerServerFactory: { _, _, _ in FakeBrokerLoopbackServer() }, t3InstanceDiscovery: T3InstanceDiscoveryFake())
        model.settings.broker.isEnabled = true
        await model.applyBrokerSettingsChange()
        var starts = await prober.starts
        XCTAssertEqual(starts, 0)
        model.settings.broker.policy.localRoutes = [BrokerLocalRouteTests.route()]
        await model.applyBrokerSettingsChange()
        starts = await prober.starts
        XCTAssertEqual(starts, 1)
        var changed = BrokerLocalRouteTests.route(); changed.preset = "other-model"
        model.settings.broker.policy.localRoutes = [changed]
        await model.applyBrokerSettingsChange()
        let configurations = await prober.configurations
        XCTAssertEqual(configurations.last, [changed])
        let before = await prober.stops
        model.settings.broker.isEnabled = false
        await model.applyBrokerSettingsChange()
        let after = await prober.stops
        XCTAssertEqual(after, before + 1)
        let events = await prober.events
        XCTAssertEqual(Array(events.suffix(2)), ["stop", "configure"])
    }

    func test_appModelDeinitStopsLocalProber() async throws {
        let prober = LocalModelLoadSpy()
        var model: AppModel? = AppModel(
            settingsRepository: SettingsRepositoryFake(), keychainRepository: KeychainRepositoryFake(),
            notificationService: NotificationServiceSpy(), brokerService: FakeBrokerService(),
            localModelLoadService: prober,
            brokerServerFactory: { _, _, _ in FakeBrokerLoopbackServer() },
            t3InstanceDiscovery: T3InstanceDiscoveryFake())
        model!.settings.broker.isEnabled = true
        model!.settings.broker.policy.localRoutes = [BrokerLocalRouteTests.route()]
        await model!.applyBrokerSettingsChange()
        let starts = await prober.starts
        XCTAssertEqual(starts, 1)
        model = nil
        for _ in 0..<100 {
            if await prober.stops > 0 { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        let stops = await prober.stops
        XCTAssertEqual(stops, 1, "Releasing AppModel must stop its background network reader.")
    }

    func test_bootstrap_withBrokerEnabled_pushesPersistedPolicyAndStartsServer() async throws {
        let settingsRepository = SettingsRepositoryFake()
        var settings = AppSettings.default
        settings.broker.isEnabled = true
        settings.broker.port = 43117
        try await settingsRepository.save(settings)

        let fakeBroker = FakeBrokerService()
        let fakeServer = FakeBrokerLoopbackServer(startResult: .success(43117))

        let appModel = AppModel(
            settingsRepository: settingsRepository,
            keychainRepository: KeychainRepositoryFake(),
            usageService: UsageServiceStub(fetchUsageResult: .failure(TestError(message: "no key"))),
            notificationService: NotificationServiceSpy(),
            brokerService: fakeBroker,
            brokerServerFactory: { _, _, _ in fakeServer },
            t3LivenessChecker: BrokerAppModelFakeT3LivenessChecker(),
            t3InstanceDiscovery: T3InstanceDiscoveryFake()
        )

        await appModel.bootstrap()

        let policies = await fakeBroker.updatedPolicies
        XCTAssertEqual(policies.last, settings.broker.policy)
        let startCount = await fakeServer.startCallCount
        XCTAssertEqual(startCount, 1)
        let serverStates = await fakeBroker.serverStates
        XCTAssertEqual(serverStates.last, .running(port: 43117))
    }

    func test_bootstrap_withBrokerDisabled_neverStartsServer() async throws {
        // Default settings: broker.isEnabled == false.
        let settingsRepository = SettingsRepositoryFake()
        let fakeBroker = FakeBrokerService()
        let fakeServer = FakeBrokerLoopbackServer()

        let appModel = AppModel(
            settingsRepository: settingsRepository,
            keychainRepository: KeychainRepositoryFake(),
            usageService: UsageServiceStub(fetchUsageResult: .failure(TestError(message: "no key"))),
            notificationService: NotificationServiceSpy(),
            brokerService: fakeBroker,
            brokerServerFactory: { _, _, _ in fakeServer },
            t3LivenessChecker: BrokerAppModelFakeT3LivenessChecker(),
            t3InstanceDiscovery: T3InstanceDiscoveryFake()
        )

        await appModel.bootstrap()

        let startCount = await fakeServer.startCallCount
        XCTAssertEqual(startCount, 0)
        // The policy is still pushed on every bootstrap, independent of the
        // enable toggle, so a later enable-without-restart never serves a
        // stale policy.
        let policies = await fakeBroker.updatedPolicies
        XCTAssertEqual(policies.last, BrokerPolicy.bundledDefault)
    }

    func test_bootstrap_forwardsControllerUIStateToAppModel() async throws {
        let fakeBroker = FakeBrokerService()
        let appModel = AppModel(
            settingsRepository: SettingsRepositoryFake(),
            keychainRepository: KeychainRepositoryFake(),
            usageService: UsageServiceStub(fetchUsageResult: .failure(TestError(message: "no key"))),
            notificationService: NotificationServiceSpy(),
            brokerService: fakeBroker,
            brokerServerFactory: { _, _, _ in FakeBrokerLoopbackServer() },
            t3LivenessChecker: BrokerAppModelFakeT3LivenessChecker(),
            t3InstanceDiscovery: T3InstanceDiscoveryFake()
        )

        await appModel.bootstrap()
        await fakeBroker.updateServerState(.failed(message: "forwarded"))
        for _ in 0..<100 {
            if appModel.brokerUIState?.serverState == .failed(message: "forwarded") { break }
            await Task.yield()
        }

        XCTAssertEqual(appModel.brokerUIState?.serverState, .failed(message: "forwarded"))
    }

    func testBrokerOnlyConfigurationStartsScheduledRefreshWhenT3Unavailable() async throws {
        let settingsRepository = SettingsRepositoryFake()
        var settings = AppSettings.default
        settings.broker.isEnabled = true
        try await settingsRepository.save(settings)
        let t3Usage = BrokerAppModelT3UsageServiceFake(
            result: .init(availability: .usageUnavailable(reason: .authenticationRequired), freshSnapshot: nil)
        )

        let appModel = AppModel(
            settingsRepository: settingsRepository,
            keychainRepository: KeychainRepositoryFake(),
            usageService: UsageServiceStub(fetchUsageResult: .failure(TestError(message: "no key"))),
            notificationService: NotificationServiceSpy(),
            brokerService: FakeBrokerService(),
            brokerServerFactory: { _, _, _ in FakeBrokerLoopbackServer() },
            t3LivenessChecker: BrokerAppModelFakeT3LivenessChecker(),
            t3InstanceDiscovery: T3InstanceDiscoveryFake(),
            t3UsageService: t3Usage
        )

        await appModel.bootstrap()

        XCTAssertTrue(appModel.isRefreshLoopRunning)
        let t3UsageCallCount = await t3Usage.callCount
        XCTAssertEqual(t3UsageCallCount, 1)
    }

    func testAllRefreshTriggersConvergeAndRuntimeBrokerTogglesLoop() async throws {
        let fakeBroker = FakeBrokerService()
        let fakeServer = FakeBrokerLoopbackServer()
        let t3Usage = BrokerAppModelT3UsageServiceFake(
            result: .init(availability: .usageUnavailable(reason: .authenticationRequired), freshSnapshot: nil)
        )
        let appModel = AppModel(
            settingsRepository: SettingsRepositoryFake(),
            keychainRepository: KeychainRepositoryFake(),
            usageService: UsageServiceStub(fetchUsageResult: .failure(TestError(message: "no key"))),
            chatGPTSessionRepository: BrokerTestChatGPTSessionRepositoryFake(),
            geminiAPIKeyRepository: BrokerTestGeminiAPIKeyRepositoryFake(),
            notificationService: NotificationServiceSpy(),
            brokerService: fakeBroker,
            brokerServerFactory: { _, _, _ in fakeServer },
            t3LivenessChecker: BrokerAppModelFakeT3LivenessChecker(),
            t3InstanceDiscovery: T3InstanceDiscoveryFake(),
            t3UsageService: t3Usage
        )

        await appModel.bootstrap()
        try await fakeBroker.invokeRefreshHandler()
        await appModel.performScheduledRefreshTick()
        await appModel.performWakeRefresh()

        let triggerCallCount = await t3Usage.callCount
        XCTAssertEqual(triggerCallCount, 4)
        XCTAssertFalse(appModel.isRefreshLoopRunning)

        appModel.settings.broker.isEnabled = true
        await appModel.applyBrokerSettingsChange()
        XCTAssertTrue(appModel.isRefreshLoopRunning)

        appModel.settings.broker.isEnabled = false
        await appModel.applyBrokerSettingsChange()
        XCTAssertFalse(appModel.isRefreshLoopRunning)
        let startCallCount = await fakeServer.startCallCount
        let stopCallCount = await fakeServer.stopCallCount
        XCTAssertEqual(startCallCount, 1)
        XCTAssertEqual(stopCallCount, 1)
    }

    func testBrokerRefreshUsesTheProbedLivenessForTelemetry() async throws {
        let settingsRepository = SettingsRepositoryFake()
        var settings = AppSettings.default
        settings.broker.isEnabled = true
        try await settingsRepository.save(settings)
        let fakeBroker = FakeBrokerService()
        await fakeBroker.setLivenessResult([
            "claudeAgent": T3Liveness(reachable: true, why: "reachable")
        ])
        let t3Usage = BrokerAppModelT3UsageServiceFake(
            result: .init(availability: .usageUnavailable(reason: .authenticationRequired), freshSnapshot: nil)
        )
        let appModel = AppModel(
            settingsRepository: settingsRepository,
            keychainRepository: KeychainRepositoryFake(),
            usageService: UsageServiceStub(fetchUsageResult: .failure(TestError(message: "no key"))),
            notificationService: NotificationServiceSpy(),
            brokerService: fakeBroker,
            brokerServerFactory: { _, _, _ in FakeBrokerLoopbackServer() },
            t3InstanceDiscovery: T3InstanceDiscoveryFake(),
            t3UsageService: t3Usage
        )

        await appModel.bootstrap()
        var availability = await t3Usage.availabilities.last
        XCTAssertEqual(availability, .reachable)

        await fakeBroker.setLivenessResult([
            "claudeAgent": T3Liveness(reachable: false, why: "unreachable")
        ])
        try await fakeBroker.refresh()

        availability = await t3Usage.availabilities.last
        let liveness = await fakeBroker.t3LivenessSnapshot()
        XCTAssertEqual(availability, .unreachable)
        XCTAssertEqual(liveness["claudeAgent"]?.why, "unreachable")
    }

    func testPolicyRemovalStopsStaleReachableInstanceFromEnablingTelemetry() async throws {
        let settingsRepository = SettingsRepositoryFake()
        var settings = AppSettings.default
        settings.broker.isEnabled = true
        settings.broker.policy.t3Instances = [
            T3InstanceConfig(id: "removed", name: "Removed"),
            T3InstanceConfig(id: "current", name: "Current"),
        ]
        try await settingsRepository.save(settings)
        let fakeBroker = FakeBrokerService()
        await fakeBroker.setLivenessResult([
            "removed": T3Liveness(reachable: true, why: "reachable")
        ])
        let t3Usage = BrokerAppModelT3UsageServiceFake(
            result: .init(availability: .usageUnavailable(reason: .authenticationRequired), freshSnapshot: nil)
        )
        let appModel = AppModel(
            settingsRepository: settingsRepository,
            keychainRepository: KeychainRepositoryFake(),
            usageService: UsageServiceStub(fetchUsageResult: .failure(TestError(message: "no key"))),
            notificationService: NotificationServiceSpy(),
            brokerService: fakeBroker,
            brokerServerFactory: { _, _, _ in FakeBrokerLoopbackServer() },
            t3InstanceDiscovery: T3InstanceDiscoveryFake(),
            t3UsageService: t3Usage
        )

        await appModel.bootstrap()
        var availability = await t3Usage.availabilities.last
        XCTAssertEqual(availability, .reachable)

        appModel.settings.broker.policy.t3Instances = [
            T3InstanceConfig(id: "current", name: "Current")
        ]
        await appModel.applyBrokerSettingsChange()
        await appModel.refreshConfiguredUsageProviders()

        availability = await t3Usage.availabilities.last
        XCTAssertEqual(availability, .unreachable)
    }

    func test_bootstrap_withPortAlreadyInUse_surfacesFailedServerState() async throws {
        let settingsRepository = SettingsRepositoryFake()
        var settings = AppSettings.default
        settings.broker.isEnabled = true
        settings.broker.port = 43117
        try await settingsRepository.save(settings)

        let fakeBroker = FakeBrokerService()
        let fakeServer = FakeBrokerLoopbackServer(
            startResult: .failure(LoopbackHTTPServerError.addressInUse(port: 43117))
        )

        let appModel = AppModel(
            settingsRepository: settingsRepository,
            keychainRepository: KeychainRepositoryFake(),
            usageService: UsageServiceStub(fetchUsageResult: .failure(TestError(message: "no key"))),
            notificationService: NotificationServiceSpy(),
            brokerService: fakeBroker,
            brokerServerFactory: { _, _, _ in fakeServer },
            t3LivenessChecker: BrokerAppModelFakeT3LivenessChecker(),
            t3InstanceDiscovery: T3InstanceDiscoveryFake()
        )

        await appModel.bootstrap()

        let serverStates = await fakeBroker.serverStates
        guard case .failed(let message) = serverStates.last else {
            XCTFail("expected a failed server state, got \(String(describing: serverStates.last))")
            return
        }
        XCTAssertTrue(message.contains("43117"))

        appModel.settings.broker.isEnabled = false
        await appModel.applyBrokerSettingsChange()
        let disabledServerState = await fakeBroker.serverStates.last
        XCTAssertEqual(disabledServerState, .stopped)
    }

    func test_bootstrap_afterObservedSettingsStart_doesNotRestartBrokerServer() async throws {
        let settingsRepository = SettingsRepositoryFake()
        var settings = AppSettings.default
        settings.broker.isEnabled = true
        settings.broker.port = 43117
        try await settingsRepository.save(settings)

        let fakeBroker = FakeBrokerService()
        let fakeServer = FakeBrokerLoopbackServer(startResult: .success(43117))
        let appModel = AppModel(
            settingsRepository: settingsRepository,
            keychainRepository: KeychainRepositoryFake(),
            usageService: UsageServiceStub(fetchUsageResult: .failure(TestError(message: "no key"))),
            notificationService: NotificationServiceSpy(),
            brokerService: fakeBroker,
            brokerServerFactory: { _, _, _ in fakeServer },
            t3LivenessChecker: BrokerAppModelFakeT3LivenessChecker(),
            t3InstanceDiscovery: T3InstanceDiscoveryFake()
        )

        appModel.settings.broker = settings.broker
        await appModel.applyBrokerSettingsChange()
        await appModel.bootstrap()

        let startCount = await fakeServer.startCallCount
        XCTAssertEqual(startCount, 1)
        let stopCount = await fakeServer.stopCallCount
        XCTAssertEqual(stopCount, 0)
        let serverStates = await fakeBroker.serverStates
        XCTAssertEqual(serverStates.last, .running(port: 43117))
    }

    // MARK: - Test 2: every export-triggering refresh path also pushes an OracleSnapshot

    func test_refreshUsage_pushesOracleSnapshotMatchingTheExportAssembly() async throws {
        let expectedUsage = makeBrokerTestUsageData(sessionPercentage: 42, weeklyPercentage: 17)
        let usageService = UsageServiceStub(fetchUsageResult: .success(expectedUsage))
        let settingsRepository = SettingsRepositoryFake()
        let keychainRepository = KeychainRepositoryFake()
        let fakeBroker = FakeBrokerService()

        let appModel = AppModel(
            settingsRepository: settingsRepository,
            keychainRepository: keychainRepository,
            usageService: usageService,
            notificationService: NotificationServiceSpy(),
            brokerService: fakeBroker,
            brokerServerFactory: { _, _, _ in FakeBrokerLoopbackServer() },
            t3LivenessChecker: BrokerAppModelFakeT3LivenessChecker(),
            t3InstanceDiscovery: T3InstanceDiscoveryFake()
        )

        try? await keychainRepository.save(sessionKey: TestConstants.sessionKeyValue, account: "default")

        await appModel.bootstrap()

        let pushed = await fakeBroker.pushedOracleSnapshots
        guard let snapshot = pushed.last.flatMap({ $0 }) else {
            XCTFail("expected a pushed OracleSnapshot")
            return
        }

        XCTAssertEqual(snapshot.accounts.count, 1)
        let row = try XCTUnwrap(snapshot.accounts.first)
        XCTAssertTrue(row.isPrimary)
        XCTAssertEqual(row.state, .fresh)
        XCTAssertEqual(row.session, expectedUsage.sessionUsage?.percentage)
        XCTAssertEqual(row.weekly, expectedUsage.weeklyUsage.percentage)
    }

    func test_refreshUsage_withoutSessionWindowPushesZeroSessionAndNoSessionReset() async throws {
        let usage = UsageData(
            sessionUsage: nil,
            weeklyUsage: UsageLimit(utilization: 42, resetAt: Date().addingTimeInterval(3600)),
            sonnetUsage: nil,
            lastUpdated: Date()
        )
        let keychainRepository = KeychainRepositoryFake()
        try await keychainRepository.save(sessionKey: TestConstants.sessionKeyValue, account: "default")
        let fakeBroker = FakeBrokerService()
        let appModel = AppModel(
            settingsRepository: SettingsRepositoryFake(),
            keychainRepository: keychainRepository,
            usageService: UsageServiceStub(fetchUsageResult: .success(usage)),
            notificationService: NotificationServiceSpy(),
            brokerService: fakeBroker,
            brokerServerFactory: { _, _, _ in FakeBrokerLoopbackServer() },
            t3LivenessChecker: BrokerAppModelFakeT3LivenessChecker(),
            t3InstanceDiscovery: T3InstanceDiscoveryFake()
        )

        await appModel.bootstrap()

        let pushed = await fakeBroker.pushedOracleSnapshots
        let snapshot = try XCTUnwrap(pushed.last.flatMap { $0 })
        XCTAssertEqual(snapshot.accounts.count, 1)
        let row = try XCTUnwrap(snapshot.accounts.first)
        XCTAssertTrue(row.isPrimary)
        XCTAssertEqual(row.state, .fresh)
        XCTAssertEqual(row.session, 0)
        XCTAssertNil(row.sessionResetAt)
        XCTAssertEqual(row.weekly, 42)
        XCTAssertEqual(row.weeklyResetAt, usage.weeklyUsage.resetAt)
    }

    func test_refreshChatGPTUsage_pushesOracleSnapshotWithChatGPTRows() async throws {
        let settingsRepository = SettingsRepositoryFake()
        let keychainRepository = KeychainRepositoryFake()
        let chatGPTSessionRepository = BrokerTestChatGPTSessionRepositoryFake()
        try await chatGPTSessionRepository.save(
            ChatGPTSession(sessionCookie: "chatgpt-session-redacted"),
            account: ChatGPTUsageService.defaultSessionAccount
        )
        let chatGPTUsage = ChatGPTUsageData(
            rows: [
                ChatGPTUsageData.LimitRow(label: "Codex weekly", usedPercent: 64, resetAt: nil)
            ],
            lastUpdated: Date()
        )
        let chatGPTUsageService = BrokerTestChatGPTUsageServiceStub(fetchUsageResult: .success(chatGPTUsage))
        let fakeBroker = FakeBrokerService()

        var settings = AppSettings.default
        settings.isChatGPTUsageShown = true
        try await settingsRepository.save(settings)

        let appModel = AppModel(
            settingsRepository: settingsRepository,
            keychainRepository: keychainRepository,
            usageService: UsageServiceStub(fetchUsageResult: .failure(TestError(message: "no key"))),
            chatGPTUsageService: chatGPTUsageService,
            chatGPTSessionRepository: chatGPTSessionRepository,
            notificationService: NotificationServiceSpy(),
            brokerService: fakeBroker,
            brokerServerFactory: { _, _, _ in FakeBrokerLoopbackServer() },
            t3LivenessChecker: BrokerAppModelFakeT3LivenessChecker(),
            t3InstanceDiscovery: T3InstanceDiscoveryFake()
        )

        await appModel.bootstrap()

        let pushed = await fakeBroker.pushedOracleSnapshots
        guard let snapshot = pushed.last.flatMap({ $0 }) else {
            XCTFail("expected a pushed OracleSnapshot")
            return
        }
        XCTAssertEqual(snapshot.chatGPTRows.map(\.label), ["Codex weekly"])
        XCTAssertEqual(snapshot.chatGPTRows.map(\.usedPercent), [64])
        XCTAssertEqual(snapshot.chatGPTState, .fresh)
    }

    func testOracleProjectionCarriesAllClaudeAndChatGPTRowResets() async throws {
        let settingsRepository = SettingsRepositoryFake()
        let keychainRepository = KeychainRepositoryFake()
        let chatGPTSessionRepository = BrokerTestChatGPTSessionRepositoryFake()
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        var claudeUsage = UsageData(
            sessionUsage: UsageLimit(utilization: 10, resetAt: base.addingTimeInterval(1)),
            weeklyUsage: UsageLimit(utilization: 20, resetAt: base.addingTimeInterval(2)),
            sonnetUsage: UsageLimit(utilization: 30, resetAt: base.addingTimeInterval(3)),
            lastUpdated: Date()
        )
        claudeUsage.fableUsage = UsageLimit(utilization: 40, resetAt: base.addingTimeInterval(4))
        let chatGPTRows = [
            ChatGPTUsageData.LimitRow(
                label: "Codex 5h",
                usedPercent: 50,
                resetAt: base.addingTimeInterval(5),
                menuBarRole: .chatGPT5h
            ),
            ChatGPTUsageData.LimitRow(
                label: "Unknown",
                usedPercent: 60,
                resetAt: base.addingTimeInterval(6)
            ),
        ]
        try await keychainRepository.save(sessionKey: TestConstants.sessionKeyValue, account: "default")
        try await chatGPTSessionRepository.save(
            ChatGPTSession(sessionCookie: "chatgpt-session-redacted"),
            account: ChatGPTUsageService.defaultSessionAccount
        )
        var settings = AppSettings.default
        settings.isChatGPTUsageShown = true
        try await settingsRepository.save(settings)
        let fakeBroker = FakeBrokerService()
        let appModel = AppModel(
            settingsRepository: settingsRepository,
            keychainRepository: keychainRepository,
            usageService: UsageServiceStub(fetchUsageResult: .success(claudeUsage)),
            chatGPTUsageService: BrokerTestChatGPTUsageServiceStub(
                fetchUsageResult: .success(ChatGPTUsageData(rows: chatGPTRows, lastUpdated: Date()))
            ),
            chatGPTSessionRepository: chatGPTSessionRepository,
            notificationService: NotificationServiceSpy(),
            brokerService: fakeBroker,
            brokerServerFactory: { _, _, _ in FakeBrokerLoopbackServer() },
            t3LivenessChecker: BrokerAppModelFakeT3LivenessChecker(),
            t3InstanceDiscovery: T3InstanceDiscoveryFake()
        )

        await appModel.bootstrap()

        let pushed = await fakeBroker.pushedOracleSnapshots
        let snapshot = try XCTUnwrap(pushed.last.flatMap { $0 })
        let account = try XCTUnwrap(snapshot.accounts.first)
        XCTAssertEqual(account.sessionResetAt, base.addingTimeInterval(1))
        XCTAssertEqual(account.weeklyResetAt, base.addingTimeInterval(2))
        XCTAssertEqual(account.sonnetResetAt, base.addingTimeInterval(3))
        XCTAssertEqual(account.fableResetAt, base.addingTimeInterval(4))
        XCTAssertEqual(snapshot.chatGPTRows.map(\.resetAt), chatGPTRows.map(\.resetAt))
        XCTAssertEqual(snapshot.chatGPTRows.map(\.windowRole), [.chatGPT5h, nil])
    }

    // MARK: - Test 3: the wired refresh handler forces a real provider re-poll

    func test_refreshHandler_invokesRefreshConfiguredUsageProvidersForced() async throws {
        let usageService = UsageServiceStub(fetchUsageResult: .success(makeBrokerTestUsageData(sessionPercentage: 10, weeklyPercentage: 5)))
        let settingsRepository = SettingsRepositoryFake()
        let keychainRepository = KeychainRepositoryFake()
        let fakeBroker = FakeBrokerService()

        let appModel = AppModel(
            settingsRepository: settingsRepository,
            keychainRepository: keychainRepository,
            usageService: usageService,
            notificationService: NotificationServiceSpy(),
            brokerService: fakeBroker,
            brokerServerFactory: { _, _, _ in FakeBrokerLoopbackServer() },
            t3LivenessChecker: BrokerAppModelFakeT3LivenessChecker(),
            t3InstanceDiscovery: T3InstanceDiscoveryFake()
        )
        try? await keychainRepository.save(sessionKey: TestConstants.sessionKeyValue, account: "default")

        await appModel.bootstrap()

        let refreshHandlerSetCount = await fakeBroker.refreshHandlerSetCount
        XCTAssertEqual(refreshHandlerSetCount, 1)

        let callsBefore = await usageService.fetchUsageCallCount
        try await fakeBroker.invokeRefreshHandler()
        let callsAfter = await usageService.fetchUsageCallCount

        XCTAssertGreaterThan(callsAfter, callsBefore)
        let forceValues = await usageService.forceRefreshValues
        XCTAssertEqual(forceValues.last, true)
    }

    func test_bootstrap_installsRefreshHandlerBeforeStartingServer() async throws {
        let settingsRepository = SettingsRepositoryFake()
        var settings = AppSettings.default
        settings.broker.isEnabled = true
        try await settingsRepository.save(settings)

        let fakeBroker = FakeBrokerService()
        let expectedLiveness = ["claudeAgent": T3Liveness(reachable: true, why: "ready")]
        await fakeBroker.setLivenessResult(expectedLiveness)
        let fakeServer = FakeBrokerLoopbackServer(
            onStart: {
                let liveness = await fakeBroker.t3LivenessSnapshot()
                XCTAssertEqual(liveness, expectedLiveness)
                try await fakeBroker.invokeRefreshHandler()
            }
        )
        let appModel = AppModel(
            settingsRepository: settingsRepository,
            keychainRepository: KeychainRepositoryFake(),
            usageService: UsageServiceStub(fetchUsageResult: .failure(TestError(message: "no key"))),
            notificationService: NotificationServiceSpy(),
            brokerService: fakeBroker,
            brokerServerFactory: { _, _, _ in fakeServer },
            t3LivenessChecker: BrokerAppModelFakeT3LivenessChecker(),
            t3InstanceDiscovery: T3InstanceDiscoveryFake()
        )

        await appModel.bootstrap()

        let refreshHandlerInvokeCount = await fakeBroker.refreshHandlerInvokeCount
        let serverStates = await fakeBroker.serverStates
        XCTAssertEqual(refreshHandlerInvokeCount, 1)
        XCTAssertEqual(serverStates.last, .running(port: 43117))
    }

    // MARK: - Test 4: applyBrokerSettingsChange stop/restart/push matrix

    func test_controllerOwnsBrokerLifecycleTransitions() async throws {
        let fakeBroker = FakeBrokerService()
        let factory = RecordingBrokerLoopbackServerFactory()
        let keychain = KeychainRepositoryFake()
        try await keychain.save(sessionKey: "pm_existing", account: BrokerAccessPolicy.keychainAccount)
        let controller = BrokerLifecycleController(
            brokerService: fakeBroker,
            keychainRepository: keychain,
            serverFactory: { _, port, policy in factory.make(port: port, policy: policy) }
        )
        var settings = BrokerSettings.default
        settings.isEnabled = true
        settings.apiKeyMode = .none

        let started = await controller.apply(settings)
        settings.port = 50000
        let restarted = await controller.apply(settings)
        settings.isEnabled = false
        let stopped = await controller.apply(settings)

        let firstStopCount = await factory.servers[0].stopCallCount
        let secondStopCount = await factory.servers[1].stopCallCount
        let lastServerState = await fakeBroker.serverStates.last

        XCTAssertTrue(started)
        XCTAssertTrue(restarted)
        XCTAssertTrue(stopped)
        XCTAssertEqual(factory.ports, [43117, 50000])
        let firstPolicy = try XCTUnwrap(factory.policies.first)
        XCTAssertTrue(firstPolicy.authorizes(headers: [:], isLoopbackPeer: true))
        XCTAssertTrue(firstPolicy.authenticatesKey(headers: ["Authorization": "Bearer pm_existing"]))
        XCTAssertEqual(firstStopCount, 1)
        XCTAssertEqual(secondStopCount, 1)
        XCTAssertEqual(lastServerState, .stopped)
    }

    func test_overlappingBrokerStarts_leaveLatestEnabledServerRunning() async throws {
        let fakeBroker = FakeBrokerService()
        let firstServer = SuspendingFakeBrokerLoopbackServer()
        let secondServer = CollisionAwareFakeBrokerLoopbackServer(previous: firstServer)
        let serverFactory = FakeBrokerLoopbackServerFactory(servers: [firstServer, secondServer])
        let appModel = AppModel(
            settingsRepository: SettingsRepositoryFake(),
            keychainRepository: KeychainRepositoryFake(),
            usageService: UsageServiceStub(fetchUsageResult: .failure(TestError(message: "no key"))),
            notificationService: NotificationServiceSpy(),
            brokerService: fakeBroker,
            brokerServerFactory: { _, _, _ in serverFactory.next() },
            t3LivenessChecker: BrokerAppModelFakeT3LivenessChecker(),
            t3InstanceDiscovery: T3InstanceDiscoveryFake()
        )
        appModel.settings.broker.isEnabled = true

        let firstApply = Task { await appModel.applyBrokerSettingsChange() }
        await firstServer.waitUntilStartCalled()
        let secondApply = Task { await appModel.applyBrokerSettingsChange() }

        await secondApply.value
        await firstApply.value

        let firstStopCount = await firstServer.stopCallCount
        let secondStartCount = await secondServer.startCallCount
        let secondStopCount = await secondServer.stopCallCount
        let serverStates = await fakeBroker.serverStates
        XCTAssertEqual(firstStopCount, 2)
        XCTAssertEqual(secondStartCount, 1)
        XCTAssertEqual(secondStopCount, 0)
        XCTAssertEqual(serverStates.last, .running(port: 43117))
    }

    func test_disableDuringBrokerStart_endsStopped() async throws {
        let fakeBroker = FakeBrokerService()
        let fakeServer = SuspendingFakeBrokerLoopbackServer()
        let appModel = AppModel(
            settingsRepository: SettingsRepositoryFake(),
            keychainRepository: KeychainRepositoryFake(),
            usageService: UsageServiceStub(fetchUsageResult: .failure(TestError(message: "no key"))),
            notificationService: NotificationServiceSpy(),
            brokerService: fakeBroker,
            brokerServerFactory: { _, _, _ in fakeServer },
            t3LivenessChecker: BrokerAppModelFakeT3LivenessChecker(),
            t3InstanceDiscovery: T3InstanceDiscoveryFake()
        )
        appModel.settings.broker.isEnabled = true

        let startApply = Task { await appModel.applyBrokerSettingsChange() }
        await fakeServer.waitUntilStartCalled()
        appModel.settings.broker.isEnabled = false
        let disableApply = Task { await appModel.applyBrokerSettingsChange() }

        await disableApply.value
        await fakeServer.finishStart()
        await startApply.value

        let stopCallCount = await fakeServer.stopCallCount
        let serverStates = await fakeBroker.serverStates
        XCTAssertGreaterThanOrEqual(stopCallCount, 1)
        XCTAssertEqual(serverStates.last, .stopped)
    }

    func test_applyBrokerSettingsChange_stopsRestartsAndPushesPolicyAppropriately() async throws {
        let settingsRepository = SettingsRepositoryFake()
        var settings = AppSettings.default
        settings.broker.isEnabled = true
        settings.broker.port = 43117
        try await settingsRepository.save(settings)

        let fakeBroker = FakeBrokerService()
        let firstServer = FakeBrokerLoopbackServer(startResult: .success(43117))
        let secondServer = FakeBrokerLoopbackServer(startResult: .success(50000))

        let appModel = AppModel(
            settingsRepository: settingsRepository,
            keychainRepository: KeychainRepositoryFake(),
            usageService: UsageServiceStub(fetchUsageResult: .failure(TestError(message: "no key"))),
            notificationService: NotificationServiceSpy(),
            brokerService: fakeBroker,
            brokerServerFactory: { _, port, _ in port == 43117 ? firstServer : secondServer },
            t3LivenessChecker: BrokerAppModelFakeT3LivenessChecker(),
            t3InstanceDiscovery: T3InstanceDiscoveryFake()
        )

        await appModel.bootstrap()
        let firstStartAfterBootstrap = await firstServer.startCallCount
        XCTAssertEqual(firstStartAfterBootstrap, 1)

        // Policy-only change: the new policy is pushed, no restart happens.
        appModel.settings.broker.policy.roles["planning"] = [
            BrokerCandidate(route: .native, model: "claude-opus-5")
        ]
        await appModel.applyBrokerSettingsChange()
        let firstStopAfterPolicyChange = await firstServer.stopCallCount
        XCTAssertEqual(firstStopAfterPolicyChange, 0, "a policy-only change must not restart the server")
        let policyCountAfterPolicyChange = await fakeBroker.updatedPolicies.count
        XCTAssertGreaterThanOrEqual(policyCountAfterPolicyChange, 2)

        // Port change: stop the old server, start on the new port.
        appModel.settings.broker.port = 50000
        await appModel.applyBrokerSettingsChange()
        let firstStopAfterPortChange = await firstServer.stopCallCount
        XCTAssertEqual(firstStopAfterPortChange, 1)
        let secondStart = await secondServer.startCallCount
        XCTAssertEqual(secondStart, 1)

        // Disabling stops the running server.
        appModel.settings.broker.isEnabled = false
        await appModel.applyBrokerSettingsChange()
        let secondStop = await secondServer.stopCallCount
        XCTAssertEqual(secondStop, 1)
        let serverStates = await fakeBroker.serverStates
        XCTAssertEqual(serverStates.last, .stopped)
    }

    // MARK: - Test 5: the refresh-loop tick probes T3 liveness and pushes it

    func test_scheduledRefreshTick_probesT3LivenessForConfiguredInstancesAndPushesResults() async throws {
        let settingsRepository = SettingsRepositoryFake()
        let fakeBroker = FakeBrokerService()
        let expectedLiveness: [String: T3Liveness] = [
            "claudeAgent": T3Liveness(reachable: true, why: "200")
        ]
        await fakeBroker.setLivenessResult(expectedLiveness)

        let appModel = AppModel(
            settingsRepository: settingsRepository,
            keychainRepository: KeychainRepositoryFake(),
            usageService: UsageServiceStub(fetchUsageResult: .failure(TestError(message: "no key"))),
            notificationService: NotificationServiceSpy(),
            brokerService: fakeBroker,
            brokerServerFactory: { _, _, _ in FakeBrokerLoopbackServer() },
            t3InstanceDiscovery: T3InstanceDiscoveryFake()
        )

        await appModel.bootstrap()
        await appModel.performScheduledRefreshTick()

        let callCount = await fakeBroker.livenessRefreshCallCount
        XCTAssertEqual(callCount, 1)
        let lastInstances = await fakeBroker.lastLivenessInstances
        XCTAssertEqual(lastInstances, BrokerPolicy.bundledDefault.t3Instances)

        let pushedLiveness = await fakeBroker.pushedLiveness
        XCTAssertEqual(pushedLiveness.last, expectedLiveness)
    }

    func testScheduledRefreshRecoversWhenT3RuntimeFileAppears() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pointer = directory.appendingPathComponent("server-runtime.json")
        let origin = "http://127.0.0.1:43119"
        let model = "claude-fable-5-2"
        let candidate = "t3:alpha/\(model)"
        let probe: T3LivenessChecker.ProbeFunction = { (actual: String) async -> (status: Int?, errorText: String?) in
            guard actual == origin else { return (nil, "unexpected origin") }
            return (200, nil)
        }
        let checker = T3LivenessChecker(pointerFileURL: pointer, probeFn: probe)
        let policy = BrokerFixture.policy(
            roles: ["planning": [candidate]],
            t3Instances: [.init(id: "alpha", name: "Alpha", boundAccountId: "acct-primary", detectedModels: [model])]
        )
        let service = BrokerService(
            policy: policy,
            cooldownStore: BrokerCooldownStore(storeDirectory: directory, cliCooldownsURL: directory.appendingPathComponent("cli.json")),
            auditStore: BrokerAuditStore(storeDirectory: directory),
            outcomeStore: BrokerOutcomeStore(storeDirectory: directory),
            instructionCheckStore: InstructionCheckStore(storeDirectory: directory),
            livenessChecker: checker
        )
        let appModel = AppModel(
            settingsRepository: SettingsRepositoryFake(),
            keychainRepository: KeychainRepositoryFake(),
            usageService: UsageServiceStub(fetchUsageResult: .failure(TestError(message: "no key"))),
            chatGPTSessionRepository: BrokerTestChatGPTSessionRepositoryFake(),
            geminiAPIKeyRepository: BrokerTestGeminiAPIKeyRepositoryFake(),
            notificationService: NotificationServiceSpy(),
            brokerService: service,
            brokerServerFactory: { _, _, _ in FakeBrokerLoopbackServer() },
            t3InstanceDiscovery: T3InstanceDiscoveryFake(),
            t3UsageService: BrokerAppModelT3UsageServiceFake(
                result: .init(availability: .usageUnavailable(reason: .authenticationRequired), freshSnapshot: nil))
        )
        appModel.settings.broker.isEnabled = true
        appModel.settings.broker.policy = policy
        await appModel.applyBrokerSettingsChange()
        XCTAssertTrue(appModel.isRefreshLoopRunning)
        try await service.down(target: candidate, minutes: 5)
        try await service.down(target: "t3", minutes: 10)
        let before: BrokerStatus = await service.status()
        let beforeHealth: BrokerStatus.RouteHealth = try XCTUnwrap(before.t3.first { $0.instanceId == "alpha" })
        XCTAssertFalse(beforeHealth.reachable)
        XCTAssertEqual(beforeHealth.why, "no server-runtime.json")
        XCTAssertEqual(Set(before.cooldowns.map { $0.key }), Set([candidate, "t3"]))

        try JSONSerialization.data(withJSONObject: ["origin": origin]).write(to: pointer, options: .atomic)
        await appModel.performScheduledRefreshTick()

        let after = await service.status()
        XCTAssertEqual(after.t3.first { $0.instanceId == "alpha" }?.reachable, true)
        XCTAssertEqual(after.cooldowns, before.cooldowns)
        XCTAssertEqual(appModel.settings.broker.policy.t3Instances.first?.boundAccountId, "acct-primary")
    }

    // MARK: - Test 6: T3 discovery reconciliation (260814-pz4)

    func test_bootstrap_withDiscoveredInstanceNotInSeeds_pushesReconciledPolicyContainingIt() async throws {
        let settingsRepository = SettingsRepositoryFake()
        var settings = AppSettings.default
        settings.broker.isEnabled = true // discovery only runs while enabled (WR-06)
        try await settingsRepository.save(settings)
        let fakeBroker = FakeBrokerService()
        let discoveryFake = T3InstanceDiscoveryFake()
        await discoveryFake.setResult([
            DiscoveredT3Instance(
                instanceId: "cursor",
                driver: "cursor",
                displayName: "Cursor",
                installed: true,
                checkedAt: Date(),
                modelSlugs: ["cursor-model"]
            )
        ])

        let appModel = AppModel(
            settingsRepository: settingsRepository,
            keychainRepository: KeychainRepositoryFake(),
            usageService: UsageServiceStub(fetchUsageResult: .failure(TestError(message: "no key"))),
            notificationService: NotificationServiceSpy(),
            brokerService: fakeBroker,
            brokerServerFactory: { _, _, _ in FakeBrokerLoopbackServer() },
            t3LivenessChecker: BrokerAppModelFakeT3LivenessChecker(),
            t3InstanceDiscovery: discoveryFake
        )

        await appModel.bootstrap()

        let policies = await fakeBroker.updatedPolicies
        let pushedIds = policies.last?.t3Instances.map(\.id) ?? []
        XCTAssertTrue(pushedIds.contains("cursor"), "a discovered instance not in the seeds must reach the pushed policy")
    }

    func test_scheduledRefreshTick_runsDiscoveryBeforeLiveness_soLivenessSeesTheNewInstance() async throws {
        let settingsRepository = SettingsRepositoryFake()
        var settings = AppSettings.default
        settings.broker.isEnabled = true // discovery only runs while enabled (WR-06)
        try await settingsRepository.save(settings)
        let fakeBroker = FakeBrokerService()
        let discoveryFake = T3InstanceDiscoveryFake()

        let appModel = AppModel(
            settingsRepository: settingsRepository,
            keychainRepository: KeychainRepositoryFake(),
            usageService: UsageServiceStub(fetchUsageResult: .failure(TestError(message: "no key"))),
            notificationService: NotificationServiceSpy(),
            brokerService: fakeBroker,
            brokerServerFactory: { _, _, _ in FakeBrokerLoopbackServer() },
            t3InstanceDiscovery: discoveryFake
        )

        // No instance discovered at bootstrap.
        await appModel.bootstrap()

        // A new instance appears in the next scan, before the tick runs.
        await discoveryFake.setResult([
            DiscoveredT3Instance(
                instanceId: "grok",
                driver: "grok",
                displayName: "Grok",
                installed: true,
                checkedAt: Date(),
                modelSlugs: []
            )
        ])

        await appModel.performScheduledRefreshTick()

        let lastInstances = await fakeBroker.lastLivenessInstances
        XCTAssertTrue(
            lastInstances.contains { $0.id == "grok" },
            "discovery must run before liveness within the same tick so a newly discovered instance is probed immediately"
        )

        let policies = await fakeBroker.updatedPolicies
        XCTAssertTrue(
            policies.last?.t3Instances.contains { $0.id == "grok" } ?? false,
            "a changed reconciliation result must reach updatePolicy so the MCP tools never resolve against the pre-discovery instance set"
        )
    }

    func test_probeAgain_refreshesStaleDiscoveryBeforeLiveness() async throws {
        let settingsRepository = SettingsRepositoryFake()
        var settings = AppSettings.default
        settings.broker.isEnabled = true
        let checkedAt = Date()
        settings.broker.policy.t3Instances = [
            T3InstanceConfig(
                id: "pi",
                name: "Local models",
                origin: .detected,
                driver: "pi",
                lastSeenAt: checkedAt.addingTimeInterval(-3600)
            )
        ]
        try await settingsRepository.save(settings)
        let fakeBroker = FakeBrokerService()
        let discoveryFake = T3InstanceDiscoveryFake()
        let appModel = AppModel(
            settingsRepository: settingsRepository,
            keychainRepository: KeychainRepositoryFake(),
            usageService: UsageServiceStub(fetchUsageResult: .failure(TestError(message: "no key"))),
            notificationService: NotificationServiceSpy(),
            brokerService: fakeBroker,
            brokerServerFactory: { _, _, _ in FakeBrokerLoopbackServer() },
            t3InstanceDiscovery: discoveryFake
        )

        await appModel.bootstrap()
        await discoveryFake.setResult([
            DiscoveredT3Instance(
                instanceId: "pi",
                driver: "pi",
                installed: true,
                checkedAt: checkedAt
            )
        ])

        await appModel.probeT3Instances()

        let instance = try XCTUnwrap(appModel.settings.broker.policy.t3Instances.first)
        XCTAssertEqual(instance.lastSeenAt, checkedAt)
        XCTAssertEqual(instance.status(now: checkedAt, stalenessSeconds: 1200), .detected)
        let pushedInstance = await fakeBroker.updatedPolicies.last?.t3Instances.first
        XCTAssertEqual(pushedInstance?.lastSeenAt, checkedAt)
        let probedInstances = await fakeBroker.lastLivenessInstances
        XCTAssertEqual(probedInstances.first?.lastSeenAt, checkedAt)
    }

    func test_scheduledRefreshTick_failedDiscoveryScan_leavesPolicyUnchangedAndPushesNoNewPolicy() async throws {
        let settingsRepository = SettingsRepositoryFake()
        var settings = AppSettings.default
        settings.broker.isEnabled = true // discovery only runs while enabled (WR-06)
        try await settingsRepository.save(settings)
        let fakeBroker = FakeBrokerService()
        let fakeLivenessChecker = BrokerAppModelFakeT3LivenessChecker()
        let discoveryFake = T3InstanceDiscoveryFake() // nil result: scan failure

        let appModel = AppModel(
            settingsRepository: settingsRepository,
            keychainRepository: KeychainRepositoryFake(),
            usageService: UsageServiceStub(fetchUsageResult: .failure(TestError(message: "no key"))),
            notificationService: NotificationServiceSpy(),
            brokerService: fakeBroker,
            brokerServerFactory: { _, _, _ in FakeBrokerLoopbackServer() },
            t3LivenessChecker: fakeLivenessChecker,
            t3InstanceDiscovery: discoveryFake
        )

        await appModel.bootstrap()
        let policyBeforeTick = appModel.settings.broker.policy
        let policyCountBeforeTick = await fakeBroker.updatedPolicies.count

        await appModel.performScheduledRefreshTick()

        XCTAssertEqual(appModel.settings.broker.policy, policyBeforeTick, "a failed scan (nil) must leave the saved policy untouched (R-05)")
        let policyCountAfterTick = await fakeBroker.updatedPolicies.count
        XCTAssertEqual(policyCountAfterTick, policyCountBeforeTick, "a failed scan must push no new policy")
    }

    func test_brokerDisabled_discoveryNeverScansOrRewritesSettings() async throws {
        // Review WR-06: a user who has the broker turned off must get no
        // `~/.t3` file access and no settings mutation from discovery.
        let settingsRepository = SettingsRepositoryFake()
        let fakeBroker = FakeBrokerService()
        let discoveryFake = T3InstanceDiscoveryFake(result: [
            DiscoveredT3Instance(instanceId: "cursor", driver: "cursor", installed: true)
        ])

        let appModel = AppModel(
            settingsRepository: settingsRepository,
            keychainRepository: KeychainRepositoryFake(),
            usageService: UsageServiceStub(fetchUsageResult: .failure(TestError(message: "no key"))),
            notificationService: NotificationServiceSpy(),
            brokerService: fakeBroker,
            brokerServerFactory: { _, _, _ in FakeBrokerLoopbackServer() },
            t3LivenessChecker: BrokerAppModelFakeT3LivenessChecker(),
            t3InstanceDiscovery: discoveryFake
        )

        await appModel.bootstrap()
        await appModel.performScheduledRefreshTick()

        let scanCallCount = await discoveryFake.scanCallCount
        XCTAssertEqual(scanCallCount, 0, "discovery must not scan while the broker is disabled")
        XCTAssertFalse(
            appModel.settings.broker.policy.t3Instances.contains { $0.id == "cursor" },
            "a disabled broker must never gain rows from discovery"
        )
    }

    // MARK: - Instruction re-check reminder

    private static func makeT3Client(transport: @escaping T3DispatchClient.Transport) -> T3DispatchClient {
        T3DispatchClient(transport: { request in
            if request.url?.path == "/api/auth/websocket-ticket" {
                return (Data(#"{"ticket":"test-ticket"}"#.utf8), T3DispatchRequestRecorder.response(status: 200, request: request))
            }
            return try await transport(request)
        }, webSocketTransport: { request, payload in
            var request = request
            request.httpBody = payload
            let (data, response) = try await transport(request)
            return try T3DispatchClient.classify(response, data: data)
        })
    }

    private func makeRecheckAppModel(
        settings: AppSettings,
        broker: FakeBrokerService,
        notificationService: NotificationServiceSpy,
        keychainRepository: KeychainRepositoryFake = KeychainRepositoryFake(),
        releaseCheckService: (any ReleaseCheckServiceProtocol)? = nil,
        presetManifestService: (any PresetManifestServiceProtocol)? = nil,
        t3DispatchClient: T3DispatchClient = T3DispatchClient(),
        t3DispatchNow: @escaping @Sendable () -> Date = { Date() },
        t3DispatchPointerOrigin: @escaping @Sendable () async -> String? = {
            "http://127.0.0.1:3773"
        }
    ) -> AppModel {
        let appModel = AppModel(
            settingsRepository: SettingsRepositoryFake(),
            keychainRepository: keychainRepository,
            usageService: UsageServiceStub(fetchUsageResult: .failure(TestError(message: "no key"))),
            notificationService: notificationService,
            releaseCheckService: releaseCheckService,
            presetManifestService: presetManifestService,
            brokerService: broker,
            brokerServerFactory: { _, _, _ in FakeBrokerLoopbackServer() },
            t3LivenessChecker: BrokerAppModelFakeT3LivenessChecker(),
            t3DispatchClient: t3DispatchClient,
            t3DispatchNow: t3DispatchNow,
            t3DispatchPointerOrigin: t3DispatchPointerOrigin,
            t3InstanceDiscovery: T3InstanceDiscoveryFake()
        )
        appModel.settings = settings
        return appModel
    }

    private func recheckSettings() -> AppSettings {
        var settings = AppSettings.default
        settings.broker.isEnabled = true
        settings.hasNotificationsEnabled = true
        return settings
    }

    /// Graded by the running build, so only its age can make it due.
    private func recordedCheck(at date: Date) -> InstructionCheck {
        InstructionCheck(
            runID: "run-1",
            caller: "claude-code",
            checkedAt: date,
            gradedBy: BrokerMCPServer.appVersion,
            sources: [InstructionCheckSource(path: "a.md", status: .pass, findings: [])]
        )
    }

    private func t3DispatchDecision() -> BrokerDecision {
        BrokerDecision(
            role: "standard",
            caller: "claude-code",
            model: "t3:claudeAgent/claude-fable-5",
            route: .t3,
            agentModel: nil,
            invocation: .t3Dispatch(model: "claude-fable-5", instanceId: "claudeAgent"),
            reason: "configured",
            source: .policy,
            oracle: .absent,
            degraded: false,
            candidatesTried: []
        )
    }

    private func makeAutomaticDispatchAppModel(
        check: InstructionCheck?,
        now: Date,
        automaticEnabled: Bool = true,
        credentialExpiresAt: Date? = nil,
        dispatchStatus: Int = 200,
        releaseCheckService: (any ReleaseCheckServiceProtocol)? = nil,
        presetManifestService: (any PresetManifestServiceProtocol)? = nil,
        preparationGate: T3DispatchGate? = nil,
        configurePick: Bool = true,
        threadState: String = "running",
        threadStatus: Int = 200
    ) async throws -> (
        appModel: AppModel,
        broker: FakeBrokerService,
        notifications: NotificationServiceSpy,
        recorder: T3DispatchRequestRecorder
    ) {
        let keychain = KeychainRepositoryFake()
        try await keychain.save(
            sessionKey: try T3DispatchCredential(
                accessToken: "stored-token",
                expiresAt: credentialExpiresAt ?? now.addingTimeInterval(60 * 24 * 60 * 60),
                scope: "orchestration:read orchestration:operate"
            ).encoded(),
            account: T3DispatchCredential.keychainAccount
        )
        let recorder = T3DispatchRequestRecorder()
        let client = Self.makeT3Client(transport: { request in
            await recorder.append(request)
            switch request.url?.path {
            case "/api/projects":
                if let preparationGate { await preparationGate.suspendResponse() }
                let data = Data(#"{"projects":[{"id":"project-1","title":"Project One","workspaceRoot":"/tmp/project","defaultModelSelection":null,"deletedAt":null}]}"#.utf8)
                return (data, T3DispatchRequestRecorder.response(status: 200, request: request))
            case let path where path?.hasPrefix("/api/orchestration/threads/") == true:
                let threadID = request.url!.lastPathComponent
                let data = Data("{\"snapshotSequence\":12,\"thread\":{\"id\":\"\(threadID)\",\"deletedAt\":null,\"session\":{\"status\":\"\(threadState)\"},\"latestTurn\":{\"state\":\"\(threadState)\"}}}".utf8)
                return (data, T3DispatchRequestRecorder.response(status: threadStatus, request: request))
            case "/ws":
                let data = dispatchStatus == 200
                    ? Data(#"{"sequence":12}"#.utf8)
                    : Data(#"{"code":"internal_error","reason":"orchestration_dispatch_failed"}"#.utf8)
                return (data, T3DispatchRequestRecorder.response(status: dispatchStatus, request: request))
            default:
                return (Data(), T3DispatchRequestRecorder.response(status: 404, request: request))
            }
        })
        let broker = FakeBrokerService()
        await broker.setInstructionCheck(check)
        if configurePick { await broker.setPickDecision(t3DispatchDecision()) }
        let notifications = NotificationServiceSpy()
        var settings = recheckSettings()
        settings.broker.instructionDispatch.t3ProjectID = "project-1"
        settings.broker.instructionDispatch.t3ProjectTitle = "Project One"
        settings.broker.instructionDispatch.isAutomaticDispatchEnabled = automaticEnabled
        let appModel = makeRecheckAppModel(
            settings: settings,
            broker: broker,
            notificationService: notifications,
            keychainRepository: keychain,
            releaseCheckService: releaseCheckService,
            presetManifestService: presetManifestService,
            t3DispatchClient: client,
            t3DispatchNow: { now }
        )
        await appModel.t3Dispatch.loadStoredConnection()
        return (appModel, broker, notifications, recorder)
    }

    func test_recheckReminder_notifiesOnceWhenDueThenWaitsOutTheInterval() async throws {
        let checkedAt = Date(timeIntervalSince1970: 1_760_000_000)
        let broker = FakeBrokerService()
        await broker.setInstructionCheck(recordedCheck(at: checkedAt))
        let notifications = NotificationServiceSpy()
        let appModel = makeRecheckAppModel(
            settings: recheckSettings(), broker: broker, notificationService: notifications
        )

        let due = checkedAt.addingTimeInterval(InstructionRecheck.interval + 1)
        await appModel.sendInstructionRecheckReminderIfNeeded(now: due)
        XCTAssertEqual(notifications.sentRecheckReasons, [.stale])
        XCTAssertEqual(appModel.settings.lastInstructionRecheckNotifiedAt, due)

        // Still due, still the same record: nudging again the next day is
        // nagging, not information.
        await appModel.sendInstructionRecheckReminderIfNeeded(now: due.addingTimeInterval(86_400))
        XCTAssertEqual(notifications.sentRecheckReasons, [.stale])

        let nextNudge = due.addingTimeInterval(InstructionRecheck.interval)
        await appModel.sendInstructionRecheckReminderIfNeeded(now: nextNudge)
        XCTAssertEqual(notifications.sentRecheckReasons, [.stale, .stale])
        XCTAssertEqual(appModel.settings.lastInstructionRecheckNotifiedAt, nextNudge)
    }

    /// A check recorded since the last reminder re-arms it: the user acted,
    /// and the reminder now speaks about what they ran rather than repeating
    /// itself about a record that is gone.
    func test_recheckReminder_isReArmedByANewerCheck() async throws {
        let checkedAt = Date(timeIntervalSince1970: 1_760_000_000)
        let broker = FakeBrokerService()
        await broker.setInstructionCheck(recordedCheck(at: checkedAt))
        let notifications = NotificationServiceSpy()
        let appModel = makeRecheckAppModel(
            settings: recheckSettings(), broker: broker, notificationService: notifications
        )

        let due = checkedAt.addingTimeInterval(InstructionRecheck.interval + 1)
        await appModel.sendInstructionRecheckReminderIfNeeded(now: due)
        XCTAssertEqual(notifications.sentRecheckReasons, [.stale])

        // Re-run on a build that is not this one: fresh, and still due.
        let reRunAt = due.addingTimeInterval(60)
        await broker.setInstructionCheck(
            InstructionCheck(
                runID: "run-2",
                caller: "claude-code",
                checkedAt: reRunAt,
                gradedBy: "0.0.1-ancient",
                sources: [InstructionCheckSource(path: "a.md", status: .pass, findings: [])]
            )
        )

        await appModel.sendInstructionRecheckReminderIfNeeded(now: reRunAt.addingTimeInterval(60))
        XCTAssertEqual(notifications.sentRecheckReasons, [.stale, .contractMayHaveChanged])
    }

    func test_recheckReminder_saysNothingAboutAMachineThatHasNeverBeenChecked() async throws {
        let notifications = NotificationServiceSpy()
        let appModel = makeRecheckAppModel(
            settings: recheckSettings(),
            broker: FakeBrokerService(),
            notificationService: notifications
        )

        await appModel.sendInstructionRecheckReminderIfNeeded(now: Date(timeIntervalSince1970: 1_760_000_000))

        XCTAssertTrue(notifications.sentRecheckReasons.isEmpty)
        XCTAssertNil(appModel.settings.lastInstructionRecheckNotifiedAt)
    }

    func test_recheckReminder_respectsItsToggleTheBrokerToggleAndNotificationState() async throws {
        let checkedAt = Date(timeIntervalSince1970: 1_760_000_000)
        let due = checkedAt.addingTimeInterval(InstructionRecheck.interval + 1)

        func sentReasons(
            configure: (inout AppSettings) -> Void,
            hasPermission: Bool = true
        ) async -> [InstructionRecheck.Reason] {
            let broker = FakeBrokerService()
            await broker.setInstructionCheck(recordedCheck(at: checkedAt))
            let notifications = NotificationServiceSpy()
            notifications.hasPermission = hasPermission
            var settings = recheckSettings()
            configure(&settings)
            let appModel = makeRecheckAppModel(
                settings: settings, broker: broker, notificationService: notifications
            )
            await appModel.sendInstructionRecheckReminderIfNeeded(now: due)
            return notifications.sentRecheckReasons
        }

        let reminderOff = await sentReasons { $0.broker.recheckReminderEnabled = false }
        XCTAssertTrue(reminderOff.isEmpty)

        let brokerOff = await sentReasons { $0.broker.isEnabled = false }
        XCTAssertTrue(brokerOff.isEmpty)

        let notificationsOff = await sentReasons { $0.hasNotificationsEnabled = false }
        XCTAssertTrue(notificationsOff.isEmpty)

        let permissionDenied = await sentReasons(configure: { _ in }, hasPermission: false)
        XCTAssertTrue(permissionDenied.isEmpty)

        let allowed = await sentReasons { _ in }
        XCTAssertEqual(allowed, [.stale])
    }

    /// Simulates saved provenance, including records written by a previous app version.
    private func withDispatchProvenance(
        _ settings: BrokerInstructionDispatchSettings,
        version: String,
        revision: Int
    ) throws -> BrokerInstructionDispatchSettings {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(
            with: JSONEncoder().encode(settings)
        ) as? [String: Any])
        let provenance: [String: Any] = ["version": version, "setup_revision": revision]
        object["last_dispatch_provenance"] = provenance
        object["last_automatic_dispatch_provenance"] = provenance
        return try JSONDecoder().decode(
            BrokerInstructionDispatchSettings.self,
            from: JSONSerialization.data(withJSONObject: object)
        )
    }

    func test_automaticDispatch_missingAuditRecoversAfterFourteenDays() async throws {
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let harness = try await makeAutomaticDispatchAppModel(
            check: recordedCheck(at: now.addingTimeInterval(-InstructionRecheck.interval - 1)),
            now: now
        )
        await harness.appModel.dispatchInstructionRecheckAutomaticallyIfNeeded(now: now)
        let firstThread = harness.appModel.settings.broker.instructionDispatch.lastDispatchThreadID
        XCTAssertEqual(
            harness.appModel.settings.broker.instructionDispatch.lastDispatchProvenance,
            InstructionDispatchProvenance(version: BrokerMCPServer.appVersion, setupRevision: 0)
        )
        XCTAssertEqual(
            harness.appModel.settings.broker.instructionDispatch.lastAutomaticDispatchProvenance,
            harness.appModel.settings.broker.instructionDispatch.lastDispatchProvenance
        )
        await harness.broker.setInstructionCheck(InstructionCheck(
            runID: "unrelated-run", caller: "codex", checkedAt: now.addingTimeInterval(60),
            gradedBy: BrokerMCPServer.appVersion, setupRevision: 0,
            sources: [InstructionCheckSource(path: "a.md", status: .pass, findings: [])]
        ))
        await harness.appModel.dispatchInstructionRecheckAutomaticallyIfNeeded(
            now: now.addingTimeInterval(InstructionRecheck.interval + 61)
        )
        let commands = await harness.recorder.commands(type: "thread.create")
        XCTAssertEqual(commands.count, 2)
        XCTAssertNotEqual(harness.appModel.settings.broker.instructionDispatch.lastDispatchThreadID, firstThread)
    }

    func test_automaticDispatch_changedVersionStartsExactlyOneRunInsideCooldown() async throws {
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let harness = try await makeAutomaticDispatchAppModel(
            check: recordedCheck(at: now.addingTimeInterval(-InstructionRecheck.interval - 1)),
            now: now
        )
        var saved = harness.appModel.settings.broker.instructionDispatch
        saved.lastDispatchedAt = now.addingTimeInterval(-60)
        saved.lastAutomaticDispatchAt = saved.lastDispatchedAt
        saved.lastDispatchThreadID = "previous-version-thread"
        harness.appModel.settings.broker.instructionDispatch = try withDispatchProvenance(
            saved, version: "previous-version", revision: 0
        )
        await harness.appModel.dispatchInstructionRecheckAutomaticallyIfNeeded(now: now)
        await harness.appModel.dispatchInstructionRecheckAutomaticallyIfNeeded(now: now.addingTimeInterval(1))
        let commands = await harness.recorder.commands(type: "thread.create")
        XCTAssertEqual(commands.count, 1)
        XCTAssertNotEqual(harness.appModel.settings.broker.instructionDispatch.lastDispatchThreadID, "previous-version-thread")
    }

    func test_automaticDispatch_changedSetupStartsExactlyOneRunInsideCooldown() async throws {
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let harness = try await makeAutomaticDispatchAppModel(check: recordedCheck(at: now), now: now)
        var saved = harness.appModel.settings.broker.instructionDispatch
        saved.lastDispatchedAt = now.addingTimeInterval(-60)
        saved.lastAutomaticDispatchAt = saved.lastDispatchedAt
        saved.lastDispatchThreadID = "previous-setup-thread"
        harness.appModel.settings.broker.instructionDispatch = try withDispatchProvenance(
            saved, version: BrokerMCPServer.appVersion, revision: 0
        )
        harness.appModel.settings.broker.presetManifest.sources[0].cachedAgentSetup = BrokerAgentSetupNotice(
            revision: 1, changedAt: "2026-10-30", summary: "Setup changed."
        )
        await harness.appModel.dispatchInstructionRecheckAutomaticallyIfNeeded(now: now)
        await harness.appModel.dispatchInstructionRecheckAutomaticallyIfNeeded(now: now.addingTimeInterval(1))
        let commands = await harness.recorder.commands(type: "thread.create")
        XCTAssertEqual(commands.count, 1)
        XCTAssertEqual(
            harness.appModel.settings.broker.instructionDispatch.lastDispatchProvenance,
            InstructionDispatchProvenance(version: BrokerMCPServer.appVersion, setupRevision: 1)
        )
    }

    func test_manualDispatch_unfinishedMatchingRunStillCreatesNewThread() async throws {
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let harness = try await makeAutomaticDispatchAppModel(
            check: recordedCheck(at: now.addingTimeInterval(-InstructionRecheck.interval - 1)), now: now
        )
        await harness.appModel.dispatchInstructionRecheckAutomaticallyIfNeeded(now: now)
        let firstThread = harness.appModel.settings.broker.instructionDispatch.lastDispatchThreadID
        await harness.appModel.dispatchInstructionRecheck(trigger: .manual, now: now.addingTimeInterval(1))
        let commands = await harness.recorder.commands(type: "thread.create")
        XCTAssertEqual(commands.count, 2)
        XCTAssertNotEqual(harness.appModel.settings.broker.instructionDispatch.lastDispatchThreadID, firstThread)
        XCTAssertEqual(
            harness.appModel.settings.broker.instructionDispatch.lastDispatchProvenance,
            InstructionDispatchProvenance(version: BrokerMCPServer.appVersion, setupRevision: 0)
        )
        XCTAssertEqual(harness.appModel.settings.broker.instructionDispatch.lastAutomaticDispatchAt, now)
    }

    func test_automaticDispatch_completedRunWaitsFourteenDaysDespiteNewerAudit() async throws {
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let harness = try await makeAutomaticDispatchAppModel(check: recordedCheck(at: now), now: now)
        var saved = harness.appModel.settings.broker.instructionDispatch
        saved.lastDispatchedAt = now.addingTimeInterval(-60)
        saved.lastAutomaticDispatchAt = saved.lastDispatchedAt
        saved.lastDispatchThreadID = "completed-thread"
        harness.appModel.settings.broker.instructionDispatch = try withDispatchProvenance(
            saved, version: BrokerMCPServer.appVersion, revision: 0
        )
        await harness.broker.setInstructionCheck(InstructionCheck(
            runID: "completed-thread", caller: "codex", checkedAt: now,
            gradedBy: BrokerMCPServer.appVersion, setupRevision: 0,
            sources: [InstructionCheckSource(path: "a.md", status: .pass, findings: [])]
        ))
        // The audit becomes stale before the dispatch cooldown expires.
        let due = now.addingTimeInterval(InstructionRecheck.interval + 1)
        harness.appModel.settings.broker.instructionDispatch.lastAutomaticDispatchAt = now.addingTimeInterval(120)
        await harness.appModel.dispatchInstructionRecheckAutomaticallyIfNeeded(now: due)
        let before = await harness.recorder.commands(type: "thread.create")
        XCTAssertEqual(before.count, 0)
        await harness.appModel.dispatchInstructionRecheckAutomaticallyIfNeeded(
            now: now.addingTimeInterval(InstructionRecheck.interval + 120)
        )
        let after = await harness.recorder.commands(type: "thread.create")
        XCTAssertEqual(after.count, 1)
    }

    func test_automaticDispatch_failedOrDeletedThreadReleasesManualRunHold() async throws {
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        for (state, status) in [("error", 200), ("running", 404)] {
            let harness = try await makeAutomaticDispatchAppModel(
                check: recordedCheck(at: now.addingTimeInterval(-InstructionRecheck.interval - 1)),
                now: now, threadState: state, threadStatus: status
            )
            await harness.appModel.dispatchInstructionRecheck(trigger: .manual, now: now)
            await harness.appModel.dispatchInstructionRecheckAutomaticallyIfNeeded(now: now.addingTimeInterval(1))
            let commands = await harness.recorder.commands(type: "thread.create")
            XCTAssertEqual(commands.count, 2, "Terminal/deleted thread must release the hold")
        }
    }

    func test_automaticDispatch_unreadableThreadHoldsUntilBoundThenStartsOnlyOneRun() async throws {
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let harness = try await makeAutomaticDispatchAppModel(
            check: recordedCheck(at: now.addingTimeInterval(-InstructionRecheck.interval - 1)),
            now: now, threadStatus: 403
        )
        await harness.appModel.dispatchInstructionRecheck(trigger: .manual, now: now)
        await harness.appModel.dispatchInstructionRecheckAutomaticallyIfNeeded(now: now.addingTimeInterval(86_399))
        let before = await harness.recorder.commands(type: "thread.create")
        XCTAssertEqual(before.count, 1)
        await harness.appModel.dispatchInstructionRecheckAutomaticallyIfNeeded(now: now.addingTimeInterval(86_400))
        await harness.appModel.dispatchInstructionRecheckAutomaticallyIfNeeded(now: now.addingTimeInterval(86_401))
        let after = await harness.recorder.commands(type: "thread.create")
        XCTAssertEqual(after.count, 2)
    }

    func test_automaticDispatch_completedAThenUnrelatedBStartsExactlyOneRunAfterCooldown() async throws {
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let harness = try await makeAutomaticDispatchAppModel(
            check: recordedCheck(at: now.addingTimeInterval(-InstructionRecheck.interval - 1)), now: now
        )
        await harness.appModel.dispatchInstructionRecheckAutomaticallyIfNeeded(now: now)
        let threadID = try XCTUnwrap(harness.appModel.settings.broker.instructionDispatch.lastDispatchThreadID)
        await harness.broker.setInstructionCheck(InstructionCheck(
            runID: threadID, caller: "codex", checkedAt: now.addingTimeInterval(1),
            gradedBy: BrokerMCPServer.appVersion, setupRevision: 0,
            sources: [InstructionCheckSource(path: "a.md", status: .pass, findings: [])]
        ))
        await harness.broker.setInstructionCheck(InstructionCheck(
            runID: "unrelated-B", caller: "codex", checkedAt: now.addingTimeInterval(2),
            gradedBy: BrokerMCPServer.appVersion, setupRevision: 0,
            sources: [InstructionCheckSource(path: "b.md", status: .pass, findings: [])]
        ))
        let completed = await harness.broker.instructionDispatchRun()
        XCTAssertEqual(completed?.runID, threadID)
        XCTAssertEqual(completed?.completedAt, now.addingTimeInterval(1))
        // B becomes stale before the most recent automatic attempt's cooldown ends.
        harness.appModel.settings.broker.instructionDispatch.lastAutomaticDispatchAt = now.addingTimeInterval(120)
        await harness.appModel.dispatchInstructionRecheckAutomaticallyIfNeeded(
            now: now.addingTimeInterval(InstructionRecheck.interval + 3)
        )
        let before = await harness.recorder.commands(type: "thread.create")
        XCTAssertEqual(before.count, 1)
        let due = now.addingTimeInterval(InstructionRecheck.interval + 120)
        await harness.appModel.dispatchInstructionRecheckAutomaticallyIfNeeded(now: due)
        await harness.appModel.dispatchInstructionRecheckAutomaticallyIfNeeded(now: due.addingTimeInterval(1))
        let after = await harness.recorder.commands(type: "thread.create")
        XCTAssertEqual(after.count, 2)
    }

    func test_automaticDispatch_settingOffStartsNoRun() async throws {
        let checkedAt = Date(timeIntervalSince1970: 1_760_000_000)
        let now = checkedAt.addingTimeInterval(InstructionRecheck.interval + 1)
        let harness = try await makeAutomaticDispatchAppModel(
            check: recordedCheck(at: checkedAt),
            now: now,
            automaticEnabled: false
        )

        await harness.appModel.dispatchInstructionRecheckAutomaticallyIfNeeded(now: now)

        let dispatchCount = await harness.recorder.requests(path: "/ws").count
        XCTAssertEqual(dispatchCount, 0)
        XCTAssertNil(harness.appModel.settings.broker.instructionDispatch.lastAutomaticDispatchAt)
    }

    func test_automaticDispatch_updateCheckEntryPointFiresOnceThenWaitsOutTheInterval() async throws {
        let checkedAt = Date(timeIntervalSince1970: 1_760_000_000)
        let now = checkedAt.addingTimeInterval(InstructionRecheck.interval + 1)
        let harness = try await makeAutomaticDispatchAppModel(
            check: recordedCheck(at: checkedAt),
            now: now,
            releaseCheckService: RecheckReleaseCheckService()
        )

        await harness.appModel.checkForUpdatesIfNeeded(now: now)
        await harness.appModel.checkForUpdatesIfNeeded(
            now: now.addingTimeInterval(86_400)
        )

        let dispatchCount = await harness.recorder.commands(type: "message.dispatch").count
        XCTAssertEqual(dispatchCount, 1)
        XCTAssertEqual(
            harness.appModel.settings.broker.instructionDispatch.lastAutomaticDispatchAt,
            now
        )
    }

    func test_automaticDispatch_hourlyTickBetweenDailyUpdateChecksStartsRun() async throws {
        let checkedAt = Date(timeIntervalSince1970: 1_760_000_000)
        let now = checkedAt.addingTimeInterval(InstructionRecheck.interval + 1)
        let harness = try await makeAutomaticDispatchAppModel(
            check: recordedCheck(at: checkedAt),
            now: now,
            releaseCheckService: RecheckReleaseCheckService()
        )
        harness.appModel.settings.lastUpdateCheckAt = now.addingTimeInterval(-60 * 60)

        await harness.appModel.checkForUpdatesIfNeeded(now: now)

        let dispatchCount = await harness.recorder.commands(type: "message.dispatch").count
        XCTAssertEqual(dispatchCount, 1)
        XCTAssertEqual(harness.appModel.settings.lastUpdateCheckAt, now.addingTimeInterval(-60 * 60))
    }

    func test_automaticDispatch_unresolvedModelConsumesTheIntervalAfterOnePick() async throws {
        let checkedAt = Date(timeIntervalSince1970: 1_760_000_000)
        let now = checkedAt.addingTimeInterval(InstructionRecheck.interval + 1)
        let harness = try await makeAutomaticDispatchAppModel(
            check: recordedCheck(at: checkedAt),
            now: now,
            configurePick: false
        )

        await harness.appModel.dispatchInstructionRecheckAutomaticallyIfNeeded(now: now)
        await harness.appModel.dispatchInstructionRecheckAutomaticallyIfNeeded(
            now: now.addingTimeInterval(60 * 60)
        )

        let pickCount = await harness.broker.pickCalls.count
        XCTAssertEqual(pickCount, 1)
        let dispatchCount = await harness.recorder.requests(path: "/ws").count
        XCTAssertEqual(dispatchCount, 0)
        XCTAssertEqual(
            harness.appModel.settings.broker.instructionDispatch.lastAutomaticDispatchAt,
            now
        )
        XCTAssertEqual(
            harness.appModel.settings.broker.instructionDispatch.lastDispatchFailure,
            BrokerLifecycleText.sanitizedFailureReason(T3DispatchFailure.noModelResolvable.message)
        )
    }

    func test_automaticDispatch_missingProjectRetriesWithoutAPick() async throws {
        let checkedAt = Date(timeIntervalSince1970: 1_760_000_000)
        let now = checkedAt.addingTimeInterval(InstructionRecheck.interval + 1)
        let harness = try await makeAutomaticDispatchAppModel(
            check: recordedCheck(at: checkedAt),
            now: now
        )
        harness.appModel.settings.broker.instructionDispatch.t3ProjectID = "deleted-project"

        await harness.appModel.dispatchInstructionRecheckAutomaticallyIfNeeded(now: now)
        await harness.appModel.dispatchInstructionRecheckAutomaticallyIfNeeded(
            now: now.addingTimeInterval(60 * 60)
        )

        let pickCount = await harness.broker.pickCalls.count
        XCTAssertEqual(pickCount, 0)
        let shellCount = await harness.recorder.requests(path: "/api/projects").count
        XCTAssertEqual(shellCount, 2)
        XCTAssertNil(harness.appModel.settings.broker.instructionDispatch.lastAutomaticDispatchAt)
        XCTAssertEqual(
            harness.appModel.settings.broker.instructionDispatch.lastDispatchFailure,
            BrokerLifecycleText.sanitizedFailureReason(T3DispatchFailure.projectGone.message)
        )
    }

    func test_automaticDispatch_manifestSetupEntryPointStartsRun() async throws {
        let now = Date()
        let notice = BrokerAgentSetupNotice(
            revision: 1,
            changedAt: "2026-09-22",
            summary: "Agent setup changed."
        )
        let harness = try await makeAutomaticDispatchAppModel(
            check: InstructionCheck(
                runID: "run-1",
                caller: "claude-code",
                checkedAt: now,
                gradedBy: BrokerMCPServer.appVersion,
                setupRevision: 0,
                sources: [InstructionCheckSource(path: "a.md", status: .pass, findings: [])]
            ),
            now: now,
            presetManifestService: SequentialPresetManifestService(manifests: [
                BrokerPresetManifest(schemaVersion: 1, presets: [], agentSetup: notice)
            ])
        )

        harness.appModel.settings.broker.presetManifest.sources[0].urlString = "https://example.com/setup.json"
        await harness.appModel.refreshPresetManifest(force: true)

        let dispatchCount = await harness.recorder.commands(type: "message.dispatch").count
        XCTAssertEqual(dispatchCount, 1)
        XCTAssertEqual(harness.appModel.settings.broker.effectiveAgentSetup, notice)
    }

    func test_automaticDispatch_optOutDuringPreparationStartsNoRunOrStamp() async throws {
        let checkedAt = Date(timeIntervalSince1970: 1_760_000_000)
        let now = checkedAt.addingTimeInterval(InstructionRecheck.interval + 1)
        let gate = T3DispatchGate()
        let harness = try await makeAutomaticDispatchAppModel(
            check: recordedCheck(at: checkedAt),
            now: now,
            preparationGate: gate
        )

        let dispatch = Task {
            await harness.appModel.dispatchInstructionRecheckAutomaticallyIfNeeded(now: now)
        }
        await gate.waitUntilSuspended()
        harness.appModel.settings.broker.instructionDispatch.isAutomaticDispatchEnabled = false
        await gate.resumeResponse()
        await dispatch.value

        let dispatchCount = await harness.recorder.requests(path: "/ws").count
        XCTAssertEqual(dispatchCount, 0)
        let pickCount = await harness.broker.pickCalls.count
        XCTAssertEqual(pickCount, 0)
        XCTAssertNil(harness.appModel.settings.broker.instructionDispatch.lastAutomaticDispatchAt)
        XCTAssertNil(harness.appModel.settings.broker.instructionDispatch.lastDispatchedAt)
    }

    func test_automaticDispatch_optOutDuringThePickStartsNoRunAndRestoresTheStamp() async throws {
        let checkedAt = Date(timeIntervalSince1970: 1_760_000_000)
        let now = checkedAt.addingTimeInterval(InstructionRecheck.interval + 1)
        let gate = T3DispatchGate()
        let harness = try await makeAutomaticDispatchAppModel(check: recordedCheck(at: checkedAt), now: now)
        await harness.broker.setPickGate(gate)

        let dispatch = Task {
            await harness.appModel.dispatchInstructionRecheckAutomaticallyIfNeeded(now: now)
        }
        await gate.waitUntilSuspended()
        harness.appModel.settings.broker.instructionDispatch.isAutomaticDispatchEnabled = false
        await gate.resumeResponse()
        await dispatch.value

        let dispatchCount = await harness.recorder.requests(path: "/ws").count
        XCTAssertEqual(dispatchCount, 0)
        let pickCount = await harness.broker.pickCalls.count
        XCTAssertEqual(pickCount, 1)
        XCTAssertNil(harness.appModel.settings.broker.instructionDispatch.lastAutomaticDispatchAt)
    }

    func test_automaticDispatch_optOutDuringRunRegistrationStartsNoRunOrStamp() async throws {
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let gate = T3DispatchGate()
        let harness = try await makeAutomaticDispatchAppModel(
            check: recordedCheck(at: now.addingTimeInterval(-InstructionRecheck.interval - 1)), now: now
        )
        await harness.broker.setDispatchRegistrationGate(gate)
        let dispatch = Task {
            await harness.appModel.dispatchInstructionRecheckAutomaticallyIfNeeded(now: now)
        }
        await gate.waitUntilSuspended()
        harness.appModel.settings.broker.instructionDispatch.isAutomaticDispatchEnabled = false
        await gate.resumeResponse()
        await dispatch.value
        let commands = await harness.recorder.commands(type: "thread.create")
        XCTAssertTrue(commands.isEmpty)
        XCTAssertNil(harness.appModel.settings.broker.instructionDispatch.lastAutomaticDispatchAt)
        XCTAssertNil(harness.appModel.settings.broker.instructionDispatch.lastDispatchedAt)
    }

    func test_dispatch_fullAccessOptOutDuringRegistrationUsesApprovalRequired() async throws {
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let gate = T3DispatchGate()
        let harness = try await makeAutomaticDispatchAppModel(check: recordedCheck(at: now), now: now)
        harness.appModel.settings.broker.instructionDispatch.fullAccessForAllRuns = true
        await harness.broker.setDispatchRegistrationGate(gate)
        let dispatch = Task {
            await harness.appModel.dispatchInstructionRecheck(trigger: .manual, now: now)
        }
        await gate.waitUntilSuspended()
        harness.appModel.settings.broker.instructionDispatch.fullAccessForAllRuns = false
        await gate.resumeResponse()
        await dispatch.value
        let commands = await harness.recorder.commands(type: "thread.create")
        XCTAssertEqual(commands.count, 1)
        let body = commands.first?.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        XCTAssertEqual(body?["runtimeMode"] as? String, "approval-required")
    }

    func test_automaticDispatch_newerCheckDoesNotReArmBeforeTheInterval() async throws {
        let checkedAt = Date(timeIntervalSince1970: 1_760_000_000)
        let firstDispatchAt = checkedAt.addingTimeInterval(InstructionRecheck.interval + 1)
        let harness = try await makeAutomaticDispatchAppModel(
            check: recordedCheck(at: checkedAt),
            now: firstDispatchAt
        )
        await harness.appModel.dispatchInstructionRecheckAutomaticallyIfNeeded(now: firstDispatchAt)

        let newerCheckAt = firstDispatchAt.addingTimeInterval(60)
        await harness.broker.setInstructionCheck(
            InstructionCheck(
                runID: "run-2",
                caller: "claude-code",
                checkedAt: newerCheckAt,
                gradedBy: "0.0.1-ancient",
                sources: [InstructionCheckSource(path: "a.md", status: .pass, findings: [])]
            )
        )
        let secondDispatchAt = newerCheckAt.addingTimeInterval(60)
        await harness.appModel.dispatchInstructionRecheckAutomaticallyIfNeeded(now: secondDispatchAt)

        let dispatchCount = await harness.recorder.commands(type: "message.dispatch").count
        XCTAssertEqual(dispatchCount, 1)
        XCTAssertEqual(
            harness.appModel.settings.broker.instructionDispatch.lastAutomaticDispatchAt,
            firstDispatchAt
        )
    }

    func test_automaticDispatch_neverCheckedStartsNoRun() async throws {
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let harness = try await makeAutomaticDispatchAppModel(check: nil, now: now)

        await harness.appModel.dispatchInstructionRecheckAutomaticallyIfNeeded(now: now)

        let dispatchCount = await harness.recorder.requests(path: "/ws").count
        XCTAssertEqual(dispatchCount, 0)
        XCTAssertNil(harness.appModel.settings.broker.instructionDispatch.lastAutomaticDispatchAt)
    }

    func test_automaticDispatch_lapsedCredentialSkipsSilently() async throws {
        let checkedAt = Date(timeIntervalSince1970: 1_760_000_000)
        let now = checkedAt.addingTimeInterval(InstructionRecheck.interval + 1)
        let harness = try await makeAutomaticDispatchAppModel(
            check: recordedCheck(at: checkedAt),
            now: now,
            credentialExpiresAt: now
        )

        await harness.appModel.dispatchInstructionRecheckAutomaticallyIfNeeded(now: now)

        let dispatchCount = await harness.recorder.requests(path: "/ws").count
        XCTAssertEqual(dispatchCount, 0)
        XCTAssertTrue(harness.notifications.sentRecheckReasons.isEmpty)
        XCTAssertNil(harness.appModel.settings.broker.instructionDispatch.lastAutomaticDispatchAt)
        XCTAssertNil(harness.appModel.settings.broker.instructionDispatch.lastDispatchFailure)
    }

    func test_automaticDispatch_failureDoesNotSuppressTheReminder() async throws {
        let checkedAt = Date(timeIntervalSince1970: 1_760_000_000)
        let now = checkedAt.addingTimeInterval(InstructionRecheck.interval + 1)
        let harness = try await makeAutomaticDispatchAppModel(
            check: recordedCheck(at: checkedAt),
            now: now,
            dispatchStatus: 500,
            releaseCheckService: RecheckReleaseCheckService()
        )

        await harness.appModel.dispatchInstructionRecheckAutomaticallyIfNeeded(now: now)
        XCTAssertTrue(harness.notifications.sentRecheckReasons.isEmpty)

        let reminderAt = now.addingTimeInterval(1)
        await harness.appModel.checkForUpdatesIfNeeded(now: reminderAt)

        let dispatchCount = await harness.recorder.requests(path: "/ws").count
        XCTAssertEqual(dispatchCount, 1)
        XCTAssertEqual(harness.notifications.sentRecheckReasons, [.stale])
        XCTAssertEqual(harness.appModel.settings.lastInstructionRecheckNotifiedAt, reminderAt)
        XCTAssertEqual(
            harness.appModel.settings.broker.instructionDispatch.lastAutomaticDispatchAt,
            now
        )
        XCTAssertNotNil(harness.appModel.settings.broker.instructionDispatch.lastDispatchFailure)
    }

    // MARK: - T3 instruction dispatch connection

    func test_connectT3_persistsOnlyTheExchangedEnvelopeAndPublishesExpiry() async throws {
        let keychain = KeychainRepositoryFake()
        let recorder = T3DispatchRequestRecorder()
        let client = Self.makeT3Client(transport: { request in
            await recorder.append(request)
            let data = Data(#"{"access_token":"exchanged-token","token_type":"Bearer","expires_in":3600,"scope":"orchestration:read orchestration:operate"}"#.utf8)
            return (data, T3DispatchRequestRecorder.response(status: 200, request: request))
        })
        let appModel = makeRecheckAppModel(
            settings: recheckSettings(),
            broker: FakeBrokerService(),
            notificationService: NotificationServiceSpy(),
            keychainRepository: keychain,
            t3DispatchClient: client
        )

        let before = Date()
        await appModel.connectT3(pastedText: "  one-time-pairing-secret  ")
        let after = Date()

        let stored = try await keychain.retrieve(account: T3DispatchCredential.keychainAccount)
        let envelope = try T3DispatchCredential.decode(stored)
        XCTAssertEqual(envelope.accessToken, "exchanged-token")
        XCTAssertEqual(envelope.scope, "orchestration:read orchestration:operate")
        XCTAssertGreaterThanOrEqual(envelope.expiresAt, before.addingTimeInterval(3539))
        XCTAssertLessThanOrEqual(envelope.expiresAt, after.addingTimeInterval(3540))
        XCTAssertFalse(stored.contains("one-time-pairing-secret"))
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(appModel.settings), as: UTF8.self).contains("one-time-pairing-secret"))
        guard case .connected(let expiresAt, let scope) = appModel.t3Dispatch.connection else {
            return XCTFail("Expected connected state")
        }
        XCTAssertEqual(expiresAt, envelope.expiresAt)
        XCTAssertEqual(scope, envelope.scope)
        let requestCount = await recorder.count
        XCTAssertEqual(requestCount, 1)
    }

    func test_connectT3_unauthorizedPreservesStoredEnvelopeWithoutRetry() async throws {
        let keychain = KeychainRepositoryFake()
        try await keychain.save(
            sessionKey: try T3DispatchCredential(
                accessToken: "old-token",
                expiresAt: Date().addingTimeInterval(3600),
                scope: "orchestration:read orchestration:operate"
            ).encoded(),
            account: T3DispatchCredential.keychainAccount
        )
        let recorder = T3DispatchRequestRecorder()
        let client = Self.makeT3Client(transport: { request in
            await recorder.append(request)
            return (Data(), T3DispatchRequestRecorder.response(status: 401, request: request))
        })
        let appModel = makeRecheckAppModel(
            settings: recheckSettings(),
            broker: FakeBrokerService(),
            notificationService: NotificationServiceSpy(),
            keychainRepository: keychain,
            t3DispatchClient: client
        )

        await appModel.t3Dispatch.loadStoredConnection()
        await appModel.connectT3(pastedText: "revoked-pairing-secret")

        let tokenExists = await keychain.exists(account: T3DispatchCredential.keychainAccount)
        XCTAssertTrue(tokenExists)
        let storedEnvelope = try await keychain.retrieve(account: T3DispatchCredential.keychainAccount)
        XCTAssertEqual(try T3DispatchCredential.decode(storedEnvelope).accessToken, "old-token")
        guard case .connected = appModel.t3Dispatch.connection else {
            return XCTFail("Expected stored connection to remain connected")
        }
        XCTAssertEqual(
            appModel.t3Dispatch.lastFailure,
            .credentialRejected
        )
        let requestCount = await recorder.count
        XCTAssertEqual(requestCount, 1)
    }

    func test_instructionDispatchCard_connectedStateLoadsProjects() async {
        let loaded = expectation(description: "connected card loads projects")
        let client = Self.makeT3Client(transport: { request in
            let data: Data
            if request.url?.path == "/oauth/token" {
                data = Data(#"{"access_token":"token","token_type":"Bearer","expires_in":3600,"scope":"orchestration:read orchestration:operate"}"#.utf8)
            } else {
                data = Data(#"{"projects":[{"id":"project-1","title":"Project One","workspaceRoot":"/tmp/project","defaultModelSelection":null,"deletedAt":null}]}"#.utf8)
                loaded.fulfill()
            }
            return (data, T3DispatchRequestRecorder.response(status: 200, request: request))
        })
        let appModel = makeRecheckAppModel(
            settings: recheckSettings(),
            broker: FakeBrokerService(),
            notificationService: NotificationServiceSpy(),
            t3DispatchClient: client
        )
        await appModel.connectT3(pastedText: "pairing-secret")

        // Hosted offscreen and ordered out rather than closed, for the same
        // reason the snapshot harness does it: closing a window whose AppKit
        // transform animation is still in flight segfaults the test host in
        // `-[_NSWindowTransformAnimation dealloc]` during the next CA commit,
        // and the failure lands on whichever test was running at the time.
        let hostingView = NSHostingView(rootView: BrokerInstructionDispatchCard(appModel: appModel))
        let window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 700, height: 500),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.autorecalculatesKeyViewLoop = false
        window.contentView = hostingView
        window.orderBack(nil)
        defer {
            window.orderOut(nil)
            window.contentView = nil
        }
        await fulfillment(of: [loaded], timeout: 5)
        for _ in 0..<100 {
            if !appModel.t3Dispatch.projects.isEmpty { break }
            await Task.yield()
        }

        XCTAssertEqual(appModel.t3Dispatch.projects.map(\.id), ["project-1"])
    }

    func test_selectT3Project_preservesPersistedFallbackTitleUntilAProjectMatches() async {
        var settings = recheckSettings()
        settings.broker.instructionDispatch.t3ProjectID = "missing-project"
        settings.broker.instructionDispatch.t3ProjectTitle = "Persisted title"
        let appModel = makeRecheckAppModel(
            settings: settings,
            broker: FakeBrokerService(),
            notificationService: NotificationServiceSpy()
        )

        appModel.selectT3Project(id: "missing-project")

        XCTAssertEqual(appModel.settings.broker.instructionDispatch.t3ProjectTitle, "Persisted title")
    }

    func test_selectT3Project_usesFetchedTitleForMatchingID() async {
        let client = Self.makeT3Client(transport: { request in
            let data = request.url?.path == "/oauth/token"
                ? Data(#"{"access_token":"token","token_type":"Bearer","expires_in":3600,"scope":"orchestration:read orchestration:operate"}"#.utf8)
                : Data(#"{"projects":[{"id":"project-1","title":"Fetched title","workspaceRoot":"/tmp/project","defaultModelSelection":null,"deletedAt":null}]}"#.utf8)
            return (data, T3DispatchRequestRecorder.response(status: 200, request: request))
        })
        let appModel = makeRecheckAppModel(
            settings: recheckSettings(),
            broker: FakeBrokerService(),
            notificationService: NotificationServiceSpy(),
            t3DispatchClient: client
        )
        await appModel.connectT3(pastedText: "pairing-secret")
        await appModel.loadT3Projects()

        appModel.selectT3Project(id: "project-1")

        XCTAssertEqual(appModel.settings.broker.instructionDispatch.t3ProjectID, "project-1")
        XCTAssertEqual(appModel.settings.broker.instructionDispatch.t3ProjectTitle, "Fetched title")
    }

    func test_selectT3Project_emptyIDClearsSelection() {
        var settings = recheckSettings()
        settings.broker.instructionDispatch.t3ProjectID = "project-1"
        settings.broker.instructionDispatch.t3ProjectTitle = "Persisted title"
        let appModel = makeRecheckAppModel(
            settings: settings,
            broker: FakeBrokerService(),
            notificationService: NotificationServiceSpy()
        )

        appModel.selectT3Project(id: "")

        XCTAssertNil(appModel.settings.broker.instructionDispatch.t3ProjectID)
        XCTAssertNil(appModel.settings.broker.instructionDispatch.t3ProjectTitle)
    }

    func test_loadT3Projects_refreshesAStalePersistedProjectTitleWhenTheProjectMatches() async {
        var settings = recheckSettings()
        settings.broker.instructionDispatch.t3ProjectID = "project-1"
        settings.broker.instructionDispatch.t3ProjectTitle = "Stale title"
        let client = Self.makeT3Client(transport: { request in
            let data: Data
            if request.url?.path == "/oauth/token" {
                data = Data(#"{"access_token":"token","token_type":"Bearer","expires_in":3600,"scope":"orchestration:read orchestration:operate"}"#.utf8)
            } else {
                data = Data(#"{"projects":[{"id":"project-1","title":"Current title","workspaceRoot":"/tmp/project","defaultModelSelection":null,"deletedAt":null}]}"#.utf8)
            }
            return (data, T3DispatchRequestRecorder.response(status: 200, request: request))
        })
        let appModel = makeRecheckAppModel(
            settings: settings,
            broker: FakeBrokerService(),
            notificationService: NotificationServiceSpy(),
            t3DispatchClient: client
        )
        await appModel.connectT3(pastedText: "pairing-secret")

        await appModel.loadT3Projects()

        XCTAssertEqual(appModel.settings.broker.instructionDispatch.t3ProjectTitle, "Current title")
    }

    func test_bootstrap_publishesStoredT3Connection() async throws {
        let expiresAt = Date(timeIntervalSince1970: 1_900_000_000)
        let keychain = KeychainRepositoryFake()
        try await keychain.save(
            sessionKey: try T3DispatchCredential(
                accessToken: "stored-token",
                expiresAt: expiresAt,
                scope: "orchestration:read orchestration:operate"
            ).encoded(),
            account: T3DispatchCredential.keychainAccount
        )
        let appModel = makeRecheckAppModel(
            settings: recheckSettings(),
            broker: FakeBrokerService(),
            notificationService: NotificationServiceSpy(),
            keychainRepository: keychain,
            t3DispatchNow: { Date(timeIntervalSince1970: 1_800_000_000) }
        )

        await appModel.bootstrap()

        XCTAssertEqual(
            appModel.t3Dispatch.connection,
            .connected(expiresAt: expiresAt, scope: "orchestration:read orchestration:operate")
        )
    }

    func test_instructionDispatch_sendsOneTurnStartCarryingTheSetupPrompt() async throws {
        let now = Date()
        let keychain = KeychainRepositoryFake()
        let recorder = T3DispatchRequestRecorder()
        let client = Self.makeT3Client(transport: { request in
            await recorder.append(request)
            let data: Data
            switch request.url?.path {
            case "/oauth/token":
                data = Data(#"{"access_token":"exchanged-token","token_type":"Bearer","expires_in":3600,"scope":"orchestration:read orchestration:operate"}"#.utf8)
            case "/api/projects":
                data = Data(#"{"projects":[{"id":"project-1","title":"Project One","workspaceRoot":"/tmp/project","defaultModelSelection":null,"deletedAt":null}]}"#.utf8)
            case "/ws":
                data = Data(#"{"sequence":12}"#.utf8)
            default:
                return (Data(), T3DispatchRequestRecorder.response(status: 404, request: request))
            }
            return (data, T3DispatchRequestRecorder.response(status: 200, request: request))
        })
        let broker = FakeBrokerService()
        await broker.setPickDecision(t3DispatchDecision())
        let appModel = makeRecheckAppModel(
            settings: recheckSettings(),
            broker: broker,
            notificationService: NotificationServiceSpy(),
            keychainRepository: keychain,
            t3DispatchClient: client,
            t3DispatchNow: { now }
        )

        await appModel.connectT3(pastedText: "pairing-secret")
        await appModel.loadT3Projects()
        appModel.settings.broker.instructionDispatch.t3ProjectID = "project-1"
        appModel.settings.broker.instructionDispatch.t3ProjectTitle = "Stale title"
        await appModel.dispatchInstructionRecheck(trigger: .manual, now: now)

        let dispatchRequests = await recorder.commands(type: "message.dispatch")
        XCTAssertEqual(dispatchRequests.count, 1)
        let body = try XCTUnwrap(dispatchRequests.first?.httpBody)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let message = root
        XCTAssertEqual(root["type"] as? String, "message.dispatch")
        XCTAssertEqual(
            message["text"] as? String,
            BrokerSetupPrompt.text(port: 43117, origin: .pasteboard)
                + "\n\nFor this instruction check, pass `run_id`: `\(try XCTUnwrap(root["threadId"] as? String))` on every `audit` call."
        )
        XCTAssertEqual(appModel.settings.broker.instructionDispatch.lastDispatchedAt, now)
        XCTAssertEqual(appModel.settings.broker.instructionDispatch.lastDispatchThreadID, root["threadId"] as? String)
        XCTAssertEqual(appModel.settings.broker.instructionDispatch.t3ProjectTitle, "Project One")
        XCTAssertFalse(
            String(decoding: try JSONEncoder().encode(appModel.settings), as: UTF8.self)
                .contains("exchanged-token")
        )
        XCTAssertTrue(appModel.t3Dispatch.hasOutstandingRun)

        await broker.setInstructionCheck(recordedCheck(at: now.addingTimeInterval(1)))
        _ = await appModel.brokerLatestInstructionCheck()

        XCTAssertFalse(appModel.t3Dispatch.hasOutstandingRun)
        let finalDispatchRequests = await recorder.commands(type: "message.dispatch")
        XCTAssertEqual(finalDispatchRequests.count, 1)
    }

    func test_instructionDispatch_unauthorizedDeletesEnvelopeWithoutRetry() async throws {
        let now = Date()
        let keychain = KeychainRepositoryFake()
        let recorder = T3DispatchRequestRecorder()
        let client = Self.makeT3Client(transport: { request in
            await recorder.append(request)
            switch request.url?.path {
            case "/oauth/token":
                let data = Data(#"{"access_token":"revoked-token","token_type":"Bearer","expires_in":3600,"scope":"orchestration:read orchestration:operate"}"#.utf8)
                return (data, T3DispatchRequestRecorder.response(status: 200, request: request))
            case "/api/projects":
                let data = Data(#"{"projects":[{"id":"project-1","title":"Project One","workspaceRoot":"/tmp/project","defaultModelSelection":null,"deletedAt":null}]}"#.utf8)
                return (data, T3DispatchRequestRecorder.response(status: 200, request: request))
            default:
                return (Data(), T3DispatchRequestRecorder.response(status: 401, request: request))
            }
        })
        let broker = FakeBrokerService()
        await broker.setPickDecision(t3DispatchDecision())
        let appModel = makeRecheckAppModel(
            settings: recheckSettings(),
            broker: broker,
            notificationService: NotificationServiceSpy(),
            keychainRepository: keychain,
            t3DispatchClient: client,
            t3DispatchNow: { now }
        )
        await appModel.connectT3(pastedText: "pairing-secret")
        appModel.settings.broker.instructionDispatch.t3ProjectID = "project-1"

        await appModel.dispatchInstructionRecheck(trigger: .manual, now: now)

        let tokenExists = await keychain.exists(account: T3DispatchCredential.keychainAccount)
        XCTAssertFalse(tokenExists)
        XCTAssertEqual(appModel.t3Dispatch.connection, .notConnected)
        let dispatchRequests = await recorder.requests(path: "/ws")
        XCTAssertEqual(dispatchRequests.count, 1)
    }

    func test_instructionDispatch_cannotStartTwoRunsFromOnePress() async throws {
        let firstNow = Date(timeIntervalSince1970: 1_758_476_700)
        let secondNow = firstNow.addingTimeInterval(1)
        let originGate = T3PointerOriginGate()
        let keychain = KeychainRepositoryFake()
        let recorder = T3DispatchRequestRecorder()
        let client = Self.makeT3Client(transport: { request in
            await recorder.append(request)
            let data: Data
            switch request.url?.path {
            case "/oauth/token":
                data = Data(#"{"access_token":"token","token_type":"Bearer","expires_in":3600,"scope":"orchestration:read orchestration:operate"}"#.utf8)
            case "/api/projects":
                data = Data(#"{"projects":[{"id":"project-1","title":"Project One","workspaceRoot":"/tmp/project","defaultModelSelection":null,"deletedAt":null}]}"#.utf8)
            default:
                data = Data(#"{"sequence":12}"#.utf8)
            }
            return (data, T3DispatchRequestRecorder.response(status: 200, request: request))
        })
        let broker = FakeBrokerService()
        await broker.setPickDecision(t3DispatchDecision())
        let appModel = makeRecheckAppModel(
            settings: recheckSettings(),
            broker: broker,
            notificationService: NotificationServiceSpy(),
            keychainRepository: keychain,
            t3DispatchClient: client,
            t3DispatchNow: { firstNow },
            t3DispatchPointerOrigin: { await originGate.origin() }
        )
        await appModel.connectT3(pastedText: "pairing-secret")
        appModel.settings.broker.instructionDispatch.t3ProjectID = "project-1"

        let first = Task { await appModel.dispatchInstructionRecheck(trigger: .manual, now: firstNow) }
        await originGate.waitUntilDispatchLookupIsBlocked()
        XCTAssertTrue(appModel.t3Dispatch.isDispatching)
        let second = Task { await appModel.dispatchInstructionRecheck(trigger: .manual, now: secondNow) }
        await second.value
        await originGate.resumeDispatchLookup()
        await first.value
        XCTAssertFalse(appModel.t3Dispatch.isDispatching)

        let requests = await recorder.commands(type: "message.dispatch")
        let request = try XCTUnwrap(requests.first)
        let body = try XCTUnwrap(request.httpBody)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(appModel.settings.broker.instructionDispatch.lastDispatchedAt, firstNow)
        XCTAssertEqual(appModel.settings.broker.instructionDispatch.lastDispatchThreadID, root["threadId"] as? String)
    }

    func test_instructionDispatch_preservesUserEditableSettingsChangedWhileRequestIsInFlight() async throws {
        let now = Date()
        let gate = T3DispatchGate()
        let dispatchStarted = expectation(description: "dispatch request started")
        let keychain = KeychainRepositoryFake()
        let client = Self.makeT3Client(transport: { request in
            switch request.url?.path {
            case "/oauth/token":
                let data = Data(#"{"access_token":"token","token_type":"Bearer","expires_in":3600,"scope":"orchestration:read orchestration:operate"}"#.utf8)
                return (data, T3DispatchRequestRecorder.response(status: 200, request: request))
            case "/api/projects":
                let data = Data(#"{"projects":[{"id":"project-1","title":"Project One","workspaceRoot":"/tmp/project","defaultModelSelection":null,"deletedAt":null}]}"#.utf8)
                return (data, T3DispatchRequestRecorder.response(status: 200, request: request))
            default:
                if Self.commandType(of: request) == "thread.create" {
                    dispatchStarted.fulfill()
                    await gate.suspendResponse()
                }
                return (
                    Data(#"{"sequence":12}"#.utf8),
                    T3DispatchRequestRecorder.response(status: 200, request: request)
                )
            }
        })
        let broker = FakeBrokerService()
        await broker.setPickDecision(t3DispatchDecision())
        let appModel = makeRecheckAppModel(
            settings: recheckSettings(),
            broker: broker,
            notificationService: NotificationServiceSpy(),
            keychainRepository: keychain,
            t3DispatchClient: client,
            t3DispatchNow: { now }
        )
        await appModel.connectT3(pastedText: "pairing-secret")
        appModel.settings.broker.instructionDispatch.t3ProjectID = "project-1"
        appModel.settings.broker.instructionDispatch.t3ProjectTitle = "Project One"

        let dispatch = Task { await appModel.dispatchInstructionRecheck(trigger: .manual, now: now) }
        await fulfillment(of: [dispatchStarted], timeout: 5)
        appModel.settings.broker.instructionDispatch.t3ProjectID = "project-2"
        appModel.settings.broker.instructionDispatch.t3ProjectTitle = "Project Two"
        appModel.settings.broker.instructionDispatch.harness = .t3
        appModel.settings.broker.instructionDispatch.isAutomaticDispatchEnabled = true
        await gate.resumeResponse()
        await dispatch.value

        XCTAssertEqual(appModel.settings.broker.instructionDispatch.t3ProjectID, "project-2")
        XCTAssertEqual(appModel.settings.broker.instructionDispatch.t3ProjectTitle, "Project Two")
        XCTAssertEqual(appModel.settings.broker.instructionDispatch.harness, .t3)
        XCTAssertTrue(appModel.settings.broker.instructionDispatch.isAutomaticDispatchEnabled)
        XCTAssertEqual(appModel.settings.broker.instructionDispatch.lastDispatchedAt, now)
    }

    private nonisolated static func commandType(of request: URLRequest) -> String? {
        guard let body = request.httpBody,
              let root = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return nil }
        return root["type"] as? String
    }

    func test_loadT3Projects_insufficientScopeNamesRequiredScope() async {
        let client = Self.makeT3Client(transport: { request in
            if request.url?.path == "/oauth/token" {
                let data = Data(#"{"access_token":"token","token_type":"Bearer","expires_in":3600,"scope":"orchestration:read orchestration:operate"}"#.utf8)
                return (data, T3DispatchRequestRecorder.response(status: 200, request: request))
            }
            return (
                Data(#"{"requiredScope":"orchestration:read"}"#.utf8),
                T3DispatchRequestRecorder.response(status: 403, request: request)
            )
        })
        let appModel = makeRecheckAppModel(
            settings: recheckSettings(),
            broker: FakeBrokerService(),
            notificationService: NotificationServiceSpy(),
            t3DispatchClient: client
        )
        await appModel.connectT3(pastedText: "pairing-secret")

        await appModel.loadT3Projects()

        XCTAssertEqual(
            appModel.t3Dispatch.lastFailure,
            .insufficientScope("orchestration:read")
        )
    }

    // MARK: - Routing update notifications

    private func routingSettings(lastChecked: Bool = true) -> AppSettings {
        var settings = AppSettings.default
        settings.broker.isEnabled = true
        settings.hasNotificationsEnabled = true
        settings.broker.applyProfile(id: BrokerAgentProfile.balancedID)
        settings.broker.seenRemotePresetIDs = lastChecked
            ? Set(BrokerAgentProfile.builtIns.map(\.id))
            : []
        settings.broker.presetManifest.sources = [BrokerPresetManifestSource(
            urlString: "https://example.com/presets.json",
            lastCheckedAt: lastChecked ? Date(timeIntervalSince1970: 1_760_000_000) : nil
        )]
        return settings
    }

    private func updatedBalanced(model: String) -> BrokerAgentProfile {
        var rules = BrokerAgentProfile.balanced.rules
        rules.roles["planning"] = [BrokerCandidate(route: .auto, model: model)]
        return BrokerAgentProfile(
            id: BrokerAgentProfile.balancedID,
            name: "Ignored",
            detail: "",
            symbolName: "leaf",
            rules: rules
        )
    }

    private func makeRoutingAppModel(
        settings: AppSettings,
        manifests: [BrokerPresetManifest],
        notifications: NotificationServiceSpy,
        broker: FakeBrokerService = FakeBrokerService(),
        historyStore: BrokerManifestHistoryStore? = nil
    ) -> AppModel {
        let officialDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: officialDirectory) }
        let model = AppModel(
            settingsRepository: SettingsRepositoryFake(),
            keychainRepository: KeychainRepositoryFake(),
            usageService: UsageServiceStub(fetchUsageResult: .failure(TestError(message: "not used"))),
            notificationService: notifications,
            presetManifestService: SequentialPresetManifestService(manifests: manifests),
            presetManifestHistoryStore: historyStore,
            officialPresetStore: BrokerOfficialPresetStore(storeDirectory: officialDirectory),
            officialPresetKeys: try! PresetSigningFixture.keys,
            officialPresetNow: { PresetSigningFixture.now },
            brokerService: broker,
            brokerServerFactory: { _, _, _ in FakeBrokerLoopbackServer() },
            t3InstanceDiscovery: T3InstanceDiscoveryFake()
        )
        model.settings = settings
        return model
    }

    func test_manifestHistoryChangedFetchPublishesDurableStateWithoutMutatingPolicy() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BrokerAppModelTests-history-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let historyStore = BrokerManifestHistoryStore(storeDirectory: directory)
        let settings = routingSettings()
        let source = try XCTUnwrap(settings.broker.presetManifest.sources.first)
        let policyBefore = settings.broker.policy
        let manifest = BrokerPresetManifest(
            schemaVersion: 1,
            presets: [updatedBalanced(model: "history-model")],
            manifestRevision: 14,
            publishedAt: Date(timeIntervalSince1970: 1_760_000_000),
            summary: "Safer mixed-provider fallback."
        )
        let model = makeRoutingAppModel(
            settings: settings,
            manifests: [manifest],
            notifications: NotificationServiceSpy(),
            historyStore: historyStore
        )

        await model.refreshPresetManifest(force: true)

        guard case .loaded(let revisions) = model.manifestHistoryState(for: source) else {
            return XCTFail("Expected loaded manifest history")
        }
        XCTAssertEqual(revisions.map(\.manifestRevision), [14])
        XCTAssertEqual(model.settings.broker.policy, policyBefore, "fetching history must never apply rules")

        let restarted = BrokerManifestHistoryStore(storeDirectory: directory)
        guard case .loaded(let persisted) = await restarted.load(
            sourceID: source.id,
            urlString: source.urlString
        ) else {
            return XCTFail("Expected persisted history after restart")
        }
        XCTAssertEqual(persisted.map(\.manifestRevision), [14])
    }

    func test_manifestHistorySourceURLChangeDuringFetchCannotPublishOldURLRows() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BrokerAppModelTests-url-race-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let service = SuspendedPresetManifestService()
        let historyStore = BrokerManifestHistoryStore(storeDirectory: directory)
        var settings = routingSettings()
        let source = try XCTUnwrap(settings.broker.presetManifest.sources.first)
        settings.broker.presetManifest.sources[0].urlString = "https://example.com/old.json"
        let model = AppModel(
            settingsRepository: SettingsRepositoryFake(),
            keychainRepository: KeychainRepositoryFake(),
            usageService: UsageServiceStub(fetchUsageResult: .failure(TestError(message: "not used"))),
            notificationService: NotificationServiceSpy(),
            presetManifestService: service,
            presetManifestHistoryStore: historyStore,
            brokerService: FakeBrokerService(),
            brokerServerFactory: { _, _, _ in FakeBrokerLoopbackServer() },
            t3InstanceDiscovery: T3InstanceDiscoveryFake()
        )
        model.settings = settings

        let refresh = Task { await model.refreshPresetManifest(force: true) }
        await service.waitUntilFetchStarts()
        model.settings.broker.presetManifest.sources[0].urlString = "https://example.com/new.json"
        model.presetManifestURLChanged(sourceID: source.id)
        await service.resume(with: BrokerPresetManifest(
            schemaVersion: 1,
            presets: [updatedBalanced(model: "stale-response")],
            manifestRevision: 1
        ))
        await refresh.value

        let oldURLHistory = await historyStore.load(
            sourceID: source.id,
            urlString: "https://example.com/old.json"
        )
        XCTAssertTrue(oldURLHistory.revisions.isEmpty)
        XCTAssertTrue(model.settings.broker.remotePresets.isEmpty)
    }

    func test_manifestHistoryRemovalDuringStoreWriteCannotRepublishRemovedSource() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BrokerAppModelTests-removal-race-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let settings = routingSettings()
        let source = try XCTUnwrap(settings.broker.presetManifest.sources.first)
        let initialStore = BrokerManifestHistoryStore(storeDirectory: directory)
        _ = try await initialStore.seedIfNeeded(
            sourceID: source.id,
            urlString: source.urlString,
            presets: [],
            agentSetup: nil,
            recordedAt: Date(timeIntervalSince1970: 1_760_000_000)
        )
        let writer = BlockingHistoryWriter()
        let historyStore = BrokerManifestHistoryStore(
            storeDirectory: directory,
            writer: writer.write
        )
        let model = makeRoutingAppModel(
            settings: settings,
            manifests: [BrokerPresetManifest(
                schemaVersion: 1,
                presets: [updatedBalanced(model: "removed-source")],
                manifestRevision: 1
            )],
            notifications: NotificationServiceSpy(),
            historyStore: historyStore
        )

        let refresh = Task { await model.refreshPresetManifest(force: true) }
        await writer.waitUntilWriteStarts()
        model.removePresetManifestSource(id: source.id)
        writer.resume()
        await refresh.value

        XCTAssertTrue(model.settings.broker.presetManifest.sources.isEmpty)
        XCTAssertFalse(model.presetManifestHistory.keys.contains { $0.sourceID == source.id })
    }

    func test_routingUpdate_activeBuiltInNotifiesOnceThenRearmsAfterApplyAndChange() async {
        let first = updatedBalanced(model: "first-model")
        let second = updatedBalanced(model: "second-model")
        let notifications = NotificationServiceSpy()
        let fakeBroker = FakeBrokerService()
        let model = makeRoutingAppModel(
            settings: routingSettings(),
            manifests: [
                BrokerPresetManifest(schemaVersion: 1, presets: [first]),
                BrokerPresetManifest(schemaVersion: 1, presets: [first]),
                BrokerPresetManifest(schemaVersion: 1, presets: [second]),
            ],
            notifications: notifications,
            broker: fakeBroker
        )

        await model.refreshPresetManifest(force: true)
        await model.refreshPresetManifest(force: true)

        XCTAssertEqual(notifications.sentRoutingUpdates.count, 1)
        XCTAssertEqual(notifications.sentRoutingUpdates.first?.profileName, "Balanced")
        model.applyRoutingUpdate(profileID: BrokerAgentProfile.balancedID)
        XCTAssertFalse(model.settings.broker.activeProfileHasUpdatedRules)
        // Apply fires with Settings closed, so it must push the policy to the
        // running broker itself rather than rely on the Broker window.
        await model.routingUpdateApplyTask?.value
        let pushed = await fakeBroker.updatedPolicies.last
        XCTAssertEqual(pushed?.roles["planning"]?.first?.model, "first-model")

        await model.refreshPresetManifest(force: true)

        XCTAssertEqual(notifications.sentRoutingUpdates.count, 2)
        XCTAssertEqual(model.settings.broker.policy.roles["planning"]?.first?.model, "first-model")
    }

    func test_routingUpdate_staleCacheCannotRemoveMigratedLegalRole() async throws {
        for hasOtherUpdate in [false, true] {
            var settings = routingSettings()
            settings.broker.autoApplyPublishedRoutingUpdates = true
            settings.broker.policy.roles.removeValue(forKey: "legal-review")
            settings.broker.activeProfileRules = settings.broker.policy.ruleSet
            settings.broker.appliedRoutingMigrations.remove(BrokerSettings.legalReviewMigrationID)
            var stale = BrokerAgentProfile.balanced
            stale.rules = settings.broker.policy.ruleSet
            if hasOtherUpdate {
                stale.rules.roles["planning"] = [BrokerCandidate(route: .auto, model: "published")]
            }
            settings.broker.remotePresets = [stale]
            settings.broker.presetManifest.sources[0].urlString = BrokerPresetManifestConfig.defaultURLString
            settings.broker.presetManifest.sources[0].cachedPresets = [stale]
            settings.broker = try JSONDecoder().decode(BrokerSettings.self,
                from: JSONEncoder().encode(settings.broker))
            let migrated = try XCTUnwrap(settings.broker.policy.roles["legal-review"])
            let broker = FakeBrokerService()
            let model = makeRoutingAppModel(settings: settings, manifests: [],
                notifications: NotificationServiceSpy(), broker: broker)

            // A failed fetch leaves the pre-role cache available for review but
            // cannot automatically apply it, even when another rule changes.
            await model.refreshPresetManifest(force: true)
            await model.routingUpdateApplyTask?.value

            XCTAssertEqual(model.settings.broker.policy.roles["legal-review"], migrated)
            XCTAssertEqual(model.settings.broker.activeProfileRules?.roles["legal-review"], migrated)
            XCTAssertEqual(model.settings.broker.activeProfileHasUpdatedRules, hasOtherUpdate)
            XCTAssertFalse(model.settings.broker.canUndoRoutingUpdate)
            if hasOtherUpdate {
                let pushed = await broker.updatedPolicies.last
                XCTAssertNil(pushed)
                XCTAssertNotEqual(model.settings.broker.policy.roles["planning"]?.first?.model, "published")
            }
        }
    }

    func test_routingUpdate_autoAppliesOfficialBuiltInOnlyWithoutLocalEdits() async {
        var settings = routingSettings()
        settings.broker.autoApplyPublishedRoutingUpdates = true
        settings.broker.presetManifest.sources[0].urlString = BrokerPresetManifestConfig.defaultURLString
        let broker = FakeBrokerService()
        let model = makeRoutingAppModel(
            settings: settings,
            manifests: [BrokerPresetManifest(schemaVersion: 1, presets: [updatedBalanced(model: "published")])],
            notifications: NotificationServiceSpy(),
            broker: broker
        )

        await model.refreshPresetManifest(force: true)
        await model.routingUpdateApplyTask?.value

        XCTAssertEqual(model.settings.broker.policy.roles["planning"]?.first?.model, "published")
        XCTAssertFalse(model.settings.broker.activeProfileHasUpdatedRules)
        XCTAssertTrue(model.settings.broker.canUndoRoutingUpdate)
        let pushed = await broker.updatedPolicies.last
        XCTAssertEqual(pushed?.roles["planning"]?.first?.model, "published")
    }

    func test_routingUpdate_autoAppliesQualityTablesToPrePhaseBuiltIn() async {
        var settings = routingSettings()
        settings.broker.autoApplyPublishedRoutingUpdates = true
        settings.broker.presetManifest.sources[0].urlString = BrokerPresetManifestConfig.defaultURLString
        settings.broker.policy.scoring = .empty
        settings.broker.activeProfileRules?.scoring = .empty
        var legacy = BrokerAgentProfile.balanced
        legacy.rules.scoring = .empty
        settings.broker.remotePresets = [legacy]
        settings.broker.presetManifest.sources[0].cachedPresets = [legacy]
        XCTAssertFalse(settings.broker.hasUnsavedProfileEdits)
        XCTAssertEqual(settings.broker.routingChanges(from: legacy.rules, to: BrokerAgentProfile.balanced.rules), [.qualityTables])
        let broker = FakeBrokerService()
        let model = makeRoutingAppModel(settings: settings,
            manifests: [BrokerPresetManifest(schemaVersion: 2, presets: [BrokerAgentProfile.balanced])],
            notifications: NotificationServiceSpy(), broker: broker)
        await model.refreshPresetManifest(force: true)
        await model.routingUpdateApplyTask?.value
        XCTAssertEqual(model.settings.broker.policy.scoring, BrokerAgentProfile.balanced.rules.scoring)
        XCTAssertFalse(model.settings.broker.activeProfileHasUpdatedRules)
        XCTAssertTrue(model.settings.broker.canUndoRoutingUpdate)
        XCTAssertFalse(model.settings.broker.hasUnsavedProfileEdits)
        let pushed = await broker.updatedPolicies.last
        XCTAssertEqual(pushed?.scoring, BrokerAgentProfile.balanced.rules.scoring)
    }

    func test_routingUpdate_autoApplyPreservesLocalEditsAndCustomSources() async {
        for customSource in [false, true] {
            var settings = routingSettings()
            settings.broker.autoApplyPublishedRoutingUpdates = true
            if !customSource {
                settings.broker.presetManifest.sources[0].urlString = BrokerPresetManifestConfig.defaultURLString
                settings.broker.policy.roles["planning"] = [BrokerCandidate(route: .auto, model: "local-edit")]
            }
            let model = makeRoutingAppModel(
                settings: settings,
                manifests: ["published", "newer"].map {
                    BrokerPresetManifest(schemaVersion: 1, presets: [updatedBalanced(model: $0)])
                },
                notifications: NotificationServiceSpy()
            )

            await model.refreshPresetManifest(force: true)

            XCTAssertTrue(model.settings.broker.activeProfileHasUpdatedRules)
            XCTAssertTrue(model.hasUndismissedRoutingUpdate)
            model.settings.broker.dismissedRoutingUpdateFingerprint = model.routingUpdateBannerFingerprint
            XCTAssertFalse(model.hasUndismissedRoutingUpdate)
            await model.refreshPresetManifest(force: true)
            XCTAssertTrue(model.hasUndismissedRoutingUpdate, "a new revision shows a new notice")
            XCTAssertEqual(
                model.settings.broker.policy.roles["planning"]?.first?.model,
                customSource ? BrokerPolicy.bundledDefault.roles["planning"]?.first?.model : "local-edit"
            )
        }
    }

    func test_routingUpdate_autoApplyRespectsUndoUntilPublishedRulesChange() async {
        var settings = routingSettings()
        settings.broker.autoApplyPublishedRoutingUpdates = true
        settings.broker.presetManifest.sources[0].urlString = BrokerPresetManifestConfig.defaultURLString
        let original = settings.broker.policy.roles["planning"]?.first?.model
        let model = makeRoutingAppModel(
            settings: settings,
            manifests: ["first", "first", "second"].map {
                BrokerPresetManifest(schemaVersion: 1, presets: [updatedBalanced(model: $0)])
            },
            notifications: NotificationServiceSpy()
        )

        await model.refreshPresetManifest(force: true)
        XCTAssertEqual(model.settings.broker.policy.roles["planning"]?.first?.model, "first")
        XCTAssertTrue(model.undoRoutingUpdate())
        await model.routingUpdateApplyTask?.value
        await model.refreshPresetManifest(force: true)
        XCTAssertEqual(model.settings.broker.policy.roles["planning"]?.first?.model, original)
        XCTAssertTrue(model.settings.broker.activeProfileHasUpdatedRules)

        await model.refreshPresetManifest(force: true)
        XCTAssertEqual(model.settings.broker.policy.roles["planning"]?.first?.model, "second")
    }

    func test_routingUpdate_updatedProfileWithNewPresetNotifiesOnceAcrossRepeatRefreshes() async {
        let updated = updatedBalanced(model: "published-model")
        let preset = BrokerAgentProfile(
            id: UUID(), name: "New", detail: "", symbolName: "leaf", rules: .default
        )
        let manifest = BrokerPresetManifest(schemaVersion: 1, presets: [updated, preset])
        let notifications = NotificationServiceSpy()
        let model = makeRoutingAppModel(
            settings: routingSettings(),
            manifests: [manifest, manifest, manifest],
            notifications: notifications
        )

        await model.refreshPresetManifest(force: true)
        await model.refreshPresetManifest(force: true)
        await model.refreshPresetManifest(force: true)

        // The first refresh carries both signals in one notification. The
        // repeats carry the same update with no new presets, which is not
        // news, so they must not notify again.
        XCTAssertEqual(notifications.sentRoutingUpdates.count, 1)
        XCTAssertEqual(notifications.sentRoutingUpdates.first?.profileName, "Balanced")
        XCTAssertEqual(notifications.sentRoutingUpdates.first?.newPresetCount, 1)
        XCTAssertEqual(
            model.settings.broker.seenRemotePresetIDs,
            Set(model.settings.broker.remotePresets.map(\.id)),
            "the seen-set tracks exactly what the manifests still publish"
        )
    }

    func test_routingUpdate_userProfilePinNeverNotifies() async {
        var settings = routingSettings()
        let profileID = settings.broker.createProfile(named: "Mine")
        let index = settings.broker.profiles.firstIndex { $0.id == profileID }!
        settings.broker.profiles[index].rules.roles["planning"] = [
            BrokerCandidate(route: .auto, model: "changed-elsewhere"),
        ]
        XCTAssertTrue(settings.broker.activeProfileHasUpdatedRules)
        let notifications = NotificationServiceSpy()
        let model = makeRoutingAppModel(
            settings: settings,
            manifests: [BrokerPresetManifest(schemaVersion: 1, presets: [])],
            notifications: notifications
        )

        await model.refreshPresetManifest(force: true)

        XCTAssertTrue(notifications.sentRoutingUpdates.isEmpty)
    }

    func test_routingUpdate_newPresetNotifiesThenBecomesSeenAndFirstRunSeedsSilently() async {
        let preset = BrokerAgentProfile(
            id: UUID(), name: "New", detail: "", symbolName: "leaf", rules: .default
        )
        let manifest = BrokerPresetManifest(schemaVersion: 1, presets: [preset])
        let notifications = NotificationServiceSpy()
        let model = makeRoutingAppModel(
            settings: routingSettings(),
            manifests: [manifest, manifest],
            notifications: notifications
        )

        await model.refreshPresetManifest(force: true)
        await model.refreshPresetManifest(force: true)

        XCTAssertEqual(notifications.sentRoutingUpdates.map(\.newPresetCount), [1])
        XCTAssertTrue(model.settings.broker.seenRemotePresetIDs.contains(preset.id))

        let firstRunNotifications = NotificationServiceSpy()
        let firstRun = makeRoutingAppModel(
            settings: routingSettings(lastChecked: false),
            manifests: [manifest],
            notifications: firstRunNotifications
        )
        await firstRun.refreshPresetManifest(force: true)
        XCTAssertTrue(firstRunNotifications.sentRoutingUpdates.isEmpty)
        XCTAssertTrue(firstRun.settings.broker.seenRemotePresetIDs.contains(preset.id))
    }

    func test_routingUpdate_respectsEveryGate() async {
        let manifest = BrokerPresetManifest(
            schemaVersion: 1,
            presets: [updatedBalanced(model: "new-model")]
        )

        func sends(
            configure: (inout AppSettings) -> Void,
            hasPermission: Bool = true
        ) async -> Int {
            var settings = routingSettings()
            configure(&settings)
            let notifications = NotificationServiceSpy()
            notifications.hasPermission = hasPermission
            let model = makeRoutingAppModel(
                settings: settings,
                manifests: [manifest],
                notifications: notifications
            )
            await model.refreshPresetManifest(force: true)
            return notifications.sentRoutingUpdates.count
        }

        let brokerDisabled = await sends { $0.broker.isEnabled = false }
        let notificationsDisabled = await sends { $0.hasNotificationsEnabled = false }
        let routingNotificationsDisabled = await sends {
            $0.broker.routingUpdateNotificationsEnabled = false
        }
        let permissionDenied = await sends(configure: { _ in }, hasPermission: false)
        let allowed = await sends { _ in }

        XCTAssertEqual(brokerDisabled, 0)
        XCTAssertEqual(notificationsDisabled, 0)
        XCTAssertEqual(routingNotificationsDisabled, 0)
        XCTAssertEqual(permissionDenied, 0)
        XCTAssertEqual(allowed, 1)
    }

    func test_routingUpdate_failedSendDoesNotStoreFingerprint() async {
        let notifications = NotificationServiceSpy()
        notifications.routingUpdateError = TestError(message: "send failed")
        let model = makeRoutingAppModel(
            settings: routingSettings(),
            manifests: [BrokerPresetManifest(
                schemaVersion: 1,
                presets: [updatedBalanced(model: "new-model")]
            )],
            notifications: notifications
        )

        await model.refreshPresetManifest(force: true)

        XCTAssertNil(model.settings.broker.lastRoutingUpdateNotifiedFingerprint)
    }

    func test_routingUpdateApplyPreservesLocalEditsUntilExplicitlyConfirmed() {
        var settings = routingSettings()
        settings.broker.updateRemotePresets([updatedBalanced(model: "published-model")])
        settings.broker.policy.roles["planning"] = [BrokerCandidate(route: .auto, model: "local-model")]
        let model = makeRoutingAppModel(settings: settings, manifests: [], notifications: NotificationServiceSpy())
        model.applyRoutingUpdate(profileID: BrokerAgentProfile.balancedID)
        XCTAssertEqual(model.settings.broker.policy.roles["planning"]?.first?.model, "local-model")
        XCTAssertTrue(model.settings.broker.activeProfileHasUpdatedRules)
        XCTAssertTrue(model.applyRoutingUpdate(profileID: BrokerAgentProfile.balancedID, discardingEdits: true))
        XCTAssertEqual(model.settings.broker.policy.roles["planning"]?.first?.model, "published-model")
        XCTAssertFalse(model.settings.broker.activeProfileHasUpdatedRules)
        XCTAssertTrue(model.undoRoutingUpdate())
        XCTAssertEqual(model.settings.broker.policy.roles["planning"]?.first?.model, "local-model")
        XCTAssertNotNil(model.routingUpdateApplyTask)
        XCTAssertFalse(model.undoRoutingUpdate())
    }

    func test_revisionRestoreRequiresConsentRevalidatesSelectionAndPushesPolicy() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BrokerAppModelTests-restore-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let broker = FakeBrokerService()
        var initial = routingSettings()
        initial.broker.policy.thresholds.weeklyPct = 71
        let source = try XCTUnwrap(initial.broker.presetManifest.sources.first)
        let model = makeRoutingAppModel(
            settings: initial,
            manifests: [BrokerPresetManifest(schemaVersion: 1, presets: [updatedBalanced(model: "claude-fable-5")])],
            notifications: NotificationServiceSpy(), broker: broker,
            historyStore: BrokerManifestHistoryStore(storeDirectory: directory)
        )
        await model.refreshPresetManifest(force: true)
        guard case .loaded(let revisions) = model.manifestHistoryState(for: source) else {
            return XCTFail("Expected loaded history")
        }
        let revision = try XCTUnwrap(revisions.first)
        let selection = BrokerRevisionSelection(
            namespace: BrokerManifestHistoryNamespace(sourceID: source.id, urlString: source.urlString),
            snapshot: revision, profileID: BrokerAgentProfile.balancedID
        )
        let before = model.settings.broker
        XCTAssertFalse(model.restoreProfileRules(selection: selection))
        XCTAssertEqual(model.settings.broker, before)
        XCTAssertTrue(model.restoreProfileRules(selection: selection, discardingEdits: true))
        await model.routingUpdateApplyTask?.value
        let restoredPolicies = await broker.updatedPolicies
        XCTAssertEqual(restoredPolicies.last?.ruleSet, revision.profile(id: selection.profileID)?.rules)
        XCTAssertTrue(model.undoRoutingUpdate())
        await model.routingUpdateApplyTask?.value
        let undonePolicies = await broker.updatedPolicies
        XCTAssertEqual(undonePolicies.last?.ruleSet, before.policy.ruleSet)
        XCTAssertEqual(model.settings.broker.activeProfileRules, before.activeProfileRules)

        model.settings.broker.activeProfileID = BrokerAgentProfile.maxQualityID
        let switched = model.settings.broker
        XCTAssertFalse(model.restoreProfileRules(selection: selection, discardingEdits: true))
        XCTAssertEqual(model.settings.broker, switched)
        model.settings.broker = before
        // Reusing a digest does not authorize an altered snapshot payload.
        var presets = revision.presets
        presets.removeAll { $0.id == selection.profileID }
        let missingProfile = BrokerManifestHistorySnapshot(
            id: revision.id, recordedAt: revision.recordedAt,
            contentDigest: revision.contentDigest, presets: presets,
            agentSetup: revision.agentSetup, manifestRevision: revision.manifestRevision,
            publishedAt: revision.publishedAt, summary: revision.summary
        )
        let invalidSelection = BrokerRevisionSelection(
            namespace: selection.namespace, snapshot: missingProfile, profileID: selection.profileID
        )
        let unchanged = model.settings.broker
        XCTAssertFalse(model.restoreProfileRules(selection: invalidSelection, discardingEdits: true))
        XCTAssertEqual(model.settings.broker, unchanged)
        model.settings.broker = before
        model.settings.broker.presetManifest.sources[0].urlString = "https://example.com/replaced.json"
        let changedSource = model.settings.broker
        XCTAssertFalse(model.restoreProfileRules(selection: selection, discardingEdits: true))
        XCTAssertEqual(model.settings.broker, changedSource)
    }

    func test_routingUpdateApplyActionOnlyAppliesTheStillActiveProfile() {
        var settings = routingSettings()
        let published = updatedBalanced(model: "published-model")
        settings.broker.updateRemotePresets([published])
        let model = makeRoutingAppModel(
            settings: settings,
            manifests: [],
            notifications: NotificationServiceSpy()
        )
        let notificationService = NotificationService(
            settingsRepository: SettingsRepositoryFake(),
            notificationCenter: NotificationCenterSpy()
        )

        notificationService.handleNotificationResponse(
            categoryIdentifier: "broker.routingUpdate",
            actionIdentifier: "broker.routingUpdate.apply",
            userInfo: ["profile_id": BrokerAgentProfile.balancedID.uuidString]
        )
        XCTAssertEqual(
            model.settings.broker.policy.roles["planning"]?.first?.model,
            "published-model"
        )

        model.settings.broker.applyProfile(id: BrokerAgentProfile.maxQualityID)
        let currentRules = model.settings.broker.policy.ruleSet
        notificationService.handleNotificationResponse(
            categoryIdentifier: "broker.routingUpdate",
            actionIdentifier: "broker.routingUpdate.apply",
            userInfo: ["profile_id": BrokerAgentProfile.balancedID.uuidString]
        )
        XCTAssertEqual(model.settings.broker.policy.ruleSet, currentRules)
    }

    func test_manifestSetupRevisionTriggersImmediateRecheckReminder() async {
        let broker = FakeBrokerService()
        await broker.setInstructionCheck(InstructionCheck(
            runID: "old",
            caller: "claude-code",
            checkedAt: Date(),
            gradedBy: BrokerMCPServer.appVersion,
            setupRevision: 0,
            sources: [InstructionCheckSource(path: "a.md", status: .pass, findings: [])]
        ))
        let notice = BrokerAgentSetupNotice(
            revision: 1,
            changedAt: "2026-09-03",
            summary: "Roles changed."
        )
        let notifications = NotificationServiceSpy()
        let model = makeRoutingAppModel(
            settings: routingSettings(),
            manifests: [BrokerPresetManifest(
                schemaVersion: 1,
                presets: [],
                agentSetup: notice
            )],
            notifications: notifications,
            broker: broker
        )

        await model.refreshPresetManifest(force: true)

        XCTAssertEqual(notifications.sentRecheckReasons, [.setupContractChanged])
        XCTAssertEqual(notifications.sentRecheckNotices, [notice])
        let revisions = await broker.setupRevisions
        XCTAssertEqual(revisions.last ?? nil, 1)
    }

    // MARK: - Network access and API key provisioning

    func test_changingNetworkAccessWhileRunning_restartsTheServerWithTheNewPolicy() async throws {
        let settingsRepository = SettingsRepositoryFake()
        var settings = AppSettings.default
        settings.broker.isEnabled = true
        settings.broker.apiKeyMode = .none
        try await settingsRepository.save(settings)

        let factory = RecordingBrokerLoopbackServerFactory()
        let appModel = AppModel(
            settingsRepository: settingsRepository,
            keychainRepository: KeychainRepositoryFake(),
            usageService: UsageServiceStub(fetchUsageResult: .failure(TestError(message: "no key"))),
            notificationService: NotificationServiceSpy(),
            brokerService: FakeBrokerService(),
            brokerServerFactory: { _, port, policy in factory.make(port: port, policy: policy) },
            t3LivenessChecker: BrokerAppModelFakeT3LivenessChecker(),
            t3InstanceDiscovery: T3InstanceDiscoveryFake()
        )

        await appModel.bootstrap()
        XCTAssertEqual(factory.policies.map(\.networkAccess), [.loopback])

        appModel.settings.broker.networkAccess = .network
        await appModel.applyBrokerSettingsChange()

        XCTAssertEqual(factory.policies.map(\.networkAccess), [.loopback, .network])
        let firstStops = await factory.servers[0].stopCallCount
        XCTAssertEqual(firstStops, 1, "the loopback-bound listener must be torn down before rebinding")
        let secondStarts = await factory.servers[1].startCallCount
        XCTAssertEqual(secondStarts, 1)
    }

    func test_reapplyingIdenticalNetworkSettings_doesNotRestartTheServer() async throws {
        let settingsRepository = SettingsRepositoryFake()
        var settings = AppSettings.default
        settings.broker.isEnabled = true
        try await settingsRepository.save(settings)

        let factory = RecordingBrokerLoopbackServerFactory()
        let appModel = AppModel(
            settingsRepository: settingsRepository,
            keychainRepository: KeychainRepositoryFake(),
            usageService: UsageServiceStub(fetchUsageResult: .failure(TestError(message: "no key"))),
            notificationService: NotificationServiceSpy(),
            brokerService: FakeBrokerService(),
            brokerServerFactory: { _, port, policy in factory.make(port: port, policy: policy) },
            t3LivenessChecker: BrokerAppModelFakeT3LivenessChecker(),
            t3InstanceDiscovery: T3InstanceDiscoveryFake()
        )

        await appModel.bootstrap()
        await appModel.applyBrokerSettingsChange()

        XCTAssertEqual(factory.policies.count, 1, "an unchanged access policy must not rebind the socket")
    }

    func test_enablingAnAPIKeyMode_generatesStoresAndServesTheKey() async throws {
        let settingsRepository = SettingsRepositoryFake()
        var settings = AppSettings.default
        settings.broker.isEnabled = true
        settings.broker.apiKeyMode = .none
        try await settingsRepository.save(settings)

        let keychain = KeychainRepositoryFake()
        let factory = RecordingBrokerLoopbackServerFactory()
        let appModel = AppModel(
            settingsRepository: settingsRepository,
            keychainRepository: keychain,
            usageService: UsageServiceStub(fetchUsageResult: .failure(TestError(message: "no key"))),
            notificationService: NotificationServiceSpy(),
            brokerService: FakeBrokerService(),
            brokerServerFactory: { _, port, policy in factory.make(port: port, policy: policy) },
            t3LivenessChecker: BrokerAppModelFakeT3LivenessChecker(),
            t3InstanceDiscovery: T3InstanceDiscoveryFake()
        )

        await appModel.bootstrap()
        XCTAssertNil(appModel.brokerAPIKey, "no key is provisioned while none is required")

        appModel.settings.broker.apiKeyMode = .all
        await appModel.ensureBrokerAPIKey()

        let stored = try await keychain.retrieve(account: BrokerAccessPolicy.keychainAccount)
        let published = try XCTUnwrap(appModel.brokerAPIKey)
        XCTAssertEqual(stored, published)
        XCTAssertTrue(published.hasPrefix("pm_"))

        // The running server must be rebuilt around the new key, not left
        // comparing against nothing.
        let lastPolicy = try XCTUnwrap(factory.policies.last)
        XCTAssertEqual(lastPolicy.apiKeyMode, .all)
        XCTAssertEqual(lastPolicy.apiKey, published)
    }

    func test_ensureBrokerAPIKey_withNoKeyRequired_provisionsNothing() async throws {
        let keychain = KeychainRepositoryFake()
        let appModel = AppModel(
            settingsRepository: SettingsRepositoryFake(),
            keychainRepository: keychain,
            usageService: UsageServiceStub(fetchUsageResult: .failure(TestError(message: "no key"))),
            notificationService: NotificationServiceSpy(),
            brokerService: FakeBrokerService(),
            brokerServerFactory: { _, _, _ in FakeBrokerLoopbackServer() },
            t3LivenessChecker: BrokerAppModelFakeT3LivenessChecker(),
            t3InstanceDiscovery: T3InstanceDiscoveryFake()
        )

        await appModel.bootstrap()
        appModel.settings.broker.apiKeyMode = .none
        await appModel.ensureBrokerAPIKey()

        let exists = await keychain.exists(account: BrokerAccessPolicy.keychainAccount)
        XCTAssertFalse(exists)
        XCTAssertNil(appModel.brokerAPIKey)
    }

    func test_ensureBrokerAPIKey_keepsAnAlreadyStoredKey() async throws {
        let keychain = KeychainRepositoryFake()
        try await keychain.save(sessionKey: "pm_existing", account: BrokerAccessPolicy.keychainAccount)

        let settingsRepository = SettingsRepositoryFake()
        var settings = AppSettings.default
        settings.broker.apiKeyMode = .all
        try await settingsRepository.save(settings)

        let appModel = AppModel(
            settingsRepository: settingsRepository,
            keychainRepository: keychain,
            usageService: UsageServiceStub(fetchUsageResult: .failure(TestError(message: "no key"))),
            notificationService: NotificationServiceSpy(),
            brokerService: FakeBrokerService(),
            brokerServerFactory: { _, _, _ in FakeBrokerLoopbackServer() },
            t3LivenessChecker: BrokerAppModelFakeT3LivenessChecker(),
            t3InstanceDiscovery: T3InstanceDiscoveryFake()
        )

        await appModel.bootstrap()
        XCTAssertEqual(appModel.brokerAPIKey, "pm_existing", "bootstrap must publish the stored key")

        await appModel.ensureBrokerAPIKey()

        let stored = try await keychain.retrieve(account: BrokerAccessPolicy.keychainAccount)
        XCTAssertEqual(stored, "pm_existing", "an existing key must never be silently rotated")
    }

    func test_ensureBrokerAPIKey_reportsKeychainSaveFailureWithoutPublishingAKey() async throws {
        let settingsRepository = SettingsRepositoryFake()
        var settings = AppSettings.default
        settings.broker.apiKeyMode = .all
        try await settingsRepository.save(settings)

        let appModel = AppModel(
            settingsRepository: settingsRepository,
            keychainRepository: BrokerKeyWriteFailingRepository(),
            usageService: UsageServiceStub(fetchUsageResult: .failure(TestError(message: "no key"))),
            notificationService: NotificationServiceSpy(),
            brokerService: FakeBrokerService(),
            brokerServerFactory: { _, _, _ in FakeBrokerLoopbackServer() },
            t3LivenessChecker: BrokerAppModelFakeT3LivenessChecker(),
            t3InstanceDiscovery: T3InstanceDiscoveryFake()
        )

        await appModel.bootstrap()
        let succeeded = await appModel.ensureBrokerAPIKey()

        XCTAssertFalse(succeeded)
        XCTAssertNil(appModel.brokerAPIKey)
        XCTAssertEqual(
            appModel.brokerAPIKeyErrorMessage,
            "Could not save the broker API key in Keychain. Check Keychain access and try again."
        )
    }

    func test_regenerateBrokerAPIKey_replacesTheKeyAndRestartsTheServer() async throws {
        let keychain = KeychainRepositoryFake()
        try await keychain.save(sessionKey: "pm_old", account: BrokerAccessPolicy.keychainAccount)

        let settingsRepository = SettingsRepositoryFake()
        var settings = AppSettings.default
        settings.broker.isEnabled = true
        settings.broker.apiKeyMode = .all
        try await settingsRepository.save(settings)

        let factory = RecordingBrokerLoopbackServerFactory()
        let appModel = AppModel(
            settingsRepository: settingsRepository,
            keychainRepository: keychain,
            usageService: UsageServiceStub(fetchUsageResult: .failure(TestError(message: "no key"))),
            notificationService: NotificationServiceSpy(),
            brokerService: FakeBrokerService(),
            brokerServerFactory: { _, port, policy in factory.make(port: port, policy: policy) },
            t3LivenessChecker: BrokerAppModelFakeT3LivenessChecker(),
            t3InstanceDiscovery: T3InstanceDiscoveryFake()
        )

        await appModel.bootstrap()
        XCTAssertEqual(factory.policies.last?.apiKey, "pm_old")

        await appModel.regenerateBrokerAPIKey()

        let published = try XCTUnwrap(appModel.brokerAPIKey)
        XCTAssertNotEqual(published, "pm_old")
        let stored = try await keychain.retrieve(account: BrokerAccessPolicy.keychainAccount)
        XCTAssertEqual(stored, published)

        XCTAssertEqual(factory.policies.count, 2, "the running server must be rebuilt around the new key")
        XCTAssertEqual(factory.policies.last?.apiKey, published)
        let firstStops = await factory.servers[0].stopCallCount
        XCTAssertEqual(firstStops, 1)
    }

    func test_APIKeyModeChange_onSaveFailureRestoresModeAndKeepsServer() async throws {
        let repository = SettingsRepositoryFake()
        var settings = AppSettings.default
        settings.broker.isEnabled = true
        settings.broker.apiKeyMode = .none
        try await repository.save(settings)
        let factory = RecordingBrokerLoopbackServerFactory()
        let model = AppModel(
            settingsRepository: repository,
            keychainRepository: BrokerKeyWriteFailingRepository(),
            usageService: UsageServiceStub(fetchUsageResult: .failure(TestError(message: "no key"))),
            notificationService: NotificationServiceSpy(),
            brokerService: FakeBrokerService(),
            brokerServerFactory: { _, port, policy in factory.make(port: port, policy: policy) },
            t3LivenessChecker: BrokerAppModelFakeT3LivenessChecker(),
            t3InstanceDiscovery: T3InstanceDiscoveryFake()
        )
        await model.bootstrap()
        model.settings.broker.apiKeyMode = .all
        await model.applyBrokerAPIKeyModeChange(from: .none)
        XCTAssertEqual(model.settings.broker.apiKeyMode, .none)
        XCTAssertNil(model.brokerAPIKey)
        XCTAssertNotNil(model.brokerAPIKeyErrorMessage)
        XCTAssertEqual(factory.policies.count, 1)
        // SwiftUI observes the rollback too. It must not clear its explanation.
        await model.applyBrokerAPIKeyModeChange(from: .all)
        XCTAssertNotNil(model.brokerAPIKeyErrorMessage)
        XCTAssertEqual(factory.policies.count, 1)
    }

    func test_regenerateBrokerAPIKey_onKeychainFailureKeepsTheOldKeyAndServer() async throws {
        let settingsRepository = SettingsRepositoryFake()
        var settings = AppSettings.default
        settings.broker.isEnabled = true
        settings.broker.apiKeyMode = .all
        try await settingsRepository.save(settings)

        let factory = RecordingBrokerLoopbackServerFactory()
        let appModel = AppModel(
            settingsRepository: settingsRepository,
            keychainRepository: BrokerKeyWriteFailingRepository(storedKey: "pm_old"),
            usageService: UsageServiceStub(fetchUsageResult: .failure(TestError(message: "no key"))),
            notificationService: NotificationServiceSpy(),
            brokerService: FakeBrokerService(),
            brokerServerFactory: { _, port, policy in factory.make(port: port, policy: policy) },
            t3LivenessChecker: BrokerAppModelFakeT3LivenessChecker(),
            t3InstanceDiscovery: T3InstanceDiscoveryFake()
        )

        await appModel.bootstrap()
        let succeeded = await appModel.regenerateBrokerAPIKey()

        XCTAssertFalse(succeeded)
        XCTAssertEqual(appModel.brokerAPIKey, "pm_old")
        XCTAssertEqual(factory.policies.count, 1, "a failed rotation must not restart the server")
        XCTAssertEqual(
            appModel.brokerAPIKeyErrorMessage,
            "Could not save the broker API key in Keychain. Check Keychain access and try again."
        )
    }

    // MARK: - Test 11: active-cooldown detection behind the degraded-pick alert

    func test_hasActiveBrokerCooldowns_withOnlyExpiredEntries_isFalse() async throws {
        let fakeBroker = FakeBrokerService()
        await fakeBroker.setCooldowns([
            BrokerStatus.CooldownEntry(key: "t3:claudeAgent", availableAt: Date().addingTimeInterval(-60))
        ])
        let appModel = makeCooldownProbeAppModel(broker: fakeBroker)

        let hasActive = await appModel.hasActiveBrokerCooldowns()

        XCTAssertFalse(
            hasActive,
            "an entry whose availableAt has already passed gates nothing, so it must not offer the action"
        )
    }

    func test_hasActiveBrokerCooldowns_withAFutureEntry_isTrue() async throws {
        let fakeBroker = FakeBrokerService()
        await fakeBroker.setCooldowns([
            BrokerStatus.CooldownEntry(key: "t3:claudeAgent", availableAt: Date().addingTimeInterval(-60)),
            BrokerStatus.CooldownEntry(key: "codex", availableAt: Date().addingTimeInterval(600))
        ])
        let appModel = makeCooldownProbeAppModel(broker: fakeBroker)

        let hasActive = await appModel.hasActiveBrokerCooldowns()

        XCTAssertTrue(hasActive)
    }

    func test_hasActiveBrokerCooldowns_withNoEntries_isFalse() async throws {
        let appModel = makeCooldownProbeAppModel(broker: FakeBrokerService())

        let hasActive = await appModel.hasActiveBrokerCooldowns()

        XCTAssertFalse(hasActive)
    }

    // MARK: - Test 12: the modal's cause title reads the same oracle the broker does

    func test_brokerProviderFault_beforeAnyOraclePush_isNil() async throws {
        // `codex/gpt-5.6-sol` on purpose: it is in `BrokerPolicy.bundledDefault`
        // and resolves to a real ChatGPT lane, so the absent oracle is the ONLY
        // thing that can produce nil here. An unmapped candidate would return
        // nil at the lane lookup and the test would pass without ever reaching
        // the behaviour it claims to cover.
        let appModel = makeCooldownProbeAppModel(broker: FakeBrokerService())
        let candidate = try XCTUnwrap(BrokerCandidate(id: "codex/gpt-5.6-sol"))
        XCTAssertNotNil(
            appModel.settings.broker.policy.usageLane(for: candidate),
            "fixture precondition: this candidate must map to a lane, or the assertion below is vacuous"
        )

        XCTAssertNil(
            appModel.brokerProviderFault(for: Self.degradedCodexDecision()),
            "during the launch window nothing has polled yet; announcing a disconnect then would send "
                + "the operator to reconnect an account that is fine"
        )
    }

    func test_brokerProviderFault_readsTheSnapshotItPushedToTheBroker() async throws {
        let settingsRepository = SettingsRepositoryFake()
        var settings = AppSettings.default
        settings.broker.isEnabled = true
        settings.broker.policy.usageLanes["codex/gpt-5.6-sol"] = .chatGPT(labelContains: nil)
        try await settingsRepository.save(settings)

        let fakeBroker = FakeBrokerService()
        let appModel = AppModel(
            settingsRepository: settingsRepository,
            keychainRepository: KeychainRepositoryFake(),
            usageService: UsageServiceStub(fetchUsageResult: .failure(TestError(message: "no key"))),
            notificationService: NotificationServiceSpy(),
            brokerService: fakeBroker,
            brokerServerFactory: { _, _, _ in FakeBrokerLoopbackServer(startResult: .success(43117)) },
            t3LivenessChecker: BrokerAppModelFakeT3LivenessChecker(),
            t3InstanceDiscovery: T3InstanceDiscoveryFake()
        )

        await appModel.bootstrap()

        let pushed = await fakeBroker.pushedOracleSnapshots.compactMap { $0 }.last
        XCTAssertNotNil(pushed, "bootstrap must push a snapshot for this test to mean anything")
        XCTAssertEqual(
            appModel.retainedOracleSnapshotForTesting, pushed,
            "the modal and the broker must judge a provider from the same reading, or the title can "
                + "contradict the decision reason shown beneath it"
        )
    }

    private static func degradedCodexDecision() -> BrokerDecision {
        BrokerDecision(
            role: "heavy",
            caller: "codex",
            model: "codex/gpt-5.6-sol",
            route: .codex,
            agentModel: nil,
            invocation: .codexExec(model: "gpt-5.6-sol"),
            reason: "failing open",
            source: .policy,
            oracle: .absent,
            degraded: true,
            degradedReason: "failing open",
            retryable: true,
            candidatesTried: []
        )
    }

    private func makeCooldownProbeAppModel(broker: FakeBrokerService) -> AppModel {
        AppModel(
            settingsRepository: SettingsRepositoryFake(),
            keychainRepository: KeychainRepositoryFake(),
            usageService: UsageServiceStub(fetchUsageResult: .failure(TestError(message: "no key"))),
            notificationService: NotificationServiceSpy(),
            brokerService: broker,
            brokerServerFactory: { _, _, _ in FakeBrokerLoopbackServer(startResult: .success(43117)) },
            t3LivenessChecker: BrokerAppModelFakeT3LivenessChecker(),
            t3InstanceDiscovery: T3InstanceDiscoveryFake()
        )
    }
}

// MARK: - Test doubles

private actor T3DispatchRequestRecorder {
    private var requests: [URLRequest] = []

    var count: Int { requests.count }

    func append(_ request: URLRequest) {
        requests.append(request)
    }

    func requests(path: String) -> [URLRequest] {
        requests.filter { $0.url?.path == path }
    }

    /// Dispatch-path requests whose JSON body names this command type. A run
    /// posts a `thread.create` and then a `message.dispatch`.
    func commands(type: String) -> [URLRequest] {
        requests.filter { request in
            guard request.url?.path == "/ws",
                  let body = request.httpBody,
                  let root = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
                return false
            }
            return root["type"] as? String == type
        }
    }

    nonisolated static func response(status: Int, request: URLRequest) -> HTTPURLResponse {
        HTTPURLResponse(
            url: request.url!,
            statusCode: status,
            httpVersion: nil,
            headerFields: nil
        )!
    }
}

private actor T3DispatchGate {
    private var resumeRequested = false
    private var isSuspended = false
    private var suspendedContinuation: CheckedContinuation<Void, Never>?
    private var responseContinuation: CheckedContinuation<Void, Never>?

    func suspendResponse() async {
        isSuspended = true
        suspendedContinuation?.resume()
        suspendedContinuation = nil
        if resumeRequested { return }
        await withCheckedContinuation { responseContinuation = $0 }
    }

    func waitUntilSuspended() async {
        if isSuspended { return }
        await withCheckedContinuation { suspendedContinuation = $0 }
    }

    func resumeResponse() {
        if let responseContinuation {
            responseContinuation.resume()
            self.responseContinuation = nil
        } else {
            resumeRequested = true
        }
    }
}

private actor RecheckReleaseCheckService: ReleaseCheckServiceProtocol {
    func latestRelease() async throws -> AvailableUpdate {
        AvailableUpdate(version: "0")
    }
}

private actor T3PointerOriginGate {
    private var callCount = 0
    private var isDispatchLookupBlocked = false
    private var blockedContinuation: CheckedContinuation<Void, Never>?
    private var responseContinuation: CheckedContinuation<Void, Never>?

    func origin() async -> String? {
        callCount += 1
        guard callCount == 2 else { return "http://127.0.0.1:3773" }
        isDispatchLookupBlocked = true
        blockedContinuation?.resume()
        blockedContinuation = nil
        await withCheckedContinuation { responseContinuation = $0 }
        return "http://127.0.0.1:3773"
    }

    func waitUntilDispatchLookupIsBlocked() async {
        if isDispatchLookupBlocked { return }
        await withCheckedContinuation { blockedContinuation = $0 }
    }

    func resumeDispatchLookup() {
        responseContinuation?.resume()
        responseContinuation = nil
    }
}

private actor BrokerKeyWriteFailingRepository: KeychainRepositoryProtocol {
    private let storedKey: String?

    init(storedKey: String? = nil) {
        self.storedKey = storedKey
    }

    func save(sessionKey: String, account: String) async throws {
        throw KeychainError.saveFailed(OSStatus: OSStatus(errSecInteractionNotAllowed))
    }

    func repairClaudeSessionKey(
        _ sessionKey: String,
        account: String
    ) async throws -> ClaudeCredentialRepairResult {
        throw KeychainError.saveFailed(OSStatus: OSStatus(errSecInteractionNotAllowed))
    }

    func retrieve(account: String) async throws -> String {
        guard let storedKey else { throw KeychainError.notFound }
        return storedKey
    }

    func update(sessionKey: String, account: String) async throws {
        throw KeychainError.updateFailed(OSStatus: OSStatus(errSecInteractionNotAllowed))
    }

    func delete(account: String) async throws {}

    func exists(account: String) async -> Bool {
        storedKey != nil
    }
}

private actor SequentialPresetManifestService: PresetManifestServiceProtocol {
    private let manifests: [BrokerPresetManifest]
    private var index = 0

    init(manifests: [BrokerPresetManifest]) {
        self.manifests = manifests
    }

    func fetch(from url: URL, etag: String?) async throws -> PresetManifestFetchOutcome {
        .updated(manifest: try nextManifest(), etag: nil)
    }

    func fetchSigned(etag: String?) async throws -> PresetManifestSignedFetchOutcome {
        let manifest = try nextManifest()
        return .updated(line: try PresetSigningFixture.line(manifest: manifest, seq: UInt64(index)), etag: nil)
    }

    private func nextManifest() throws -> BrokerPresetManifest {
        guard !manifests.isEmpty else {
            throw TestError(message: "no manifest configured")
        }
        let manifest = manifests[min(index, manifests.count - 1)]
        index += 1
        return manifest
    }
}

private actor SuspendedPresetManifestService: PresetManifestServiceProtocol {
    private var fetchStarted = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var response: CheckedContinuation<PresetManifestFetchOutcome, Never>?

    func fetch(from url: URL, etag: String?) async throws -> PresetManifestFetchOutcome {
        fetchStarted = true
        startWaiters.forEach { $0.resume() }
        startWaiters.removeAll()
        return await withCheckedContinuation { response = $0 }
    }

    func waitUntilFetchStarts() async {
        guard !fetchStarted else { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func resume(with manifest: BrokerPresetManifest) {
        response?.resume(returning: .updated(manifest: manifest, etag: nil))
        response = nil
    }
}

private extension BrokerManifestHistoryLoadResult {
    var revisions: [BrokerManifestHistorySnapshot] {
        guard case .loaded(let revisions) = self else { return [] }
        return revisions
    }
}

private final class BlockingHistoryWriter: @unchecked Sendable {
    private let started = DispatchSemaphore(value: 0)
    private let resumeWrite = DispatchSemaphore(value: 0)

    func write(_ data: Data, to url: URL) throws {
        started.signal()
        resumeWrite.wait()
        try data.write(to: url, options: .atomic)
    }

    func waitUntilWriteStarts() async {
        await Task.detached { self.started.wait() }.value
    }

    func resume() {
        resumeWrite.signal()
    }
}

/// Records every call AppModel makes across the broker's tool surface
/// (`BrokerServiceProtocol`) and lifecycle seams (`BrokerLifecycleProtocol`),
/// without touching a real socket, cooldown file or T3 pointer file.
actor FakeBrokerService: BrokerLifecycleProtocol {
    private(set) var updatedPolicies: [BrokerPolicy] = []
    private(set) var setupRevisions: [Int?] = []
    private(set) var pushedOracleSnapshots: [OracleSnapshot?] = []
    private(set) var pushedLiveness: [[String: T3Liveness]] = []
    private(set) var serverStates: [BrokerUIState.ServerState] = []
    private(set) var refreshHandlerSetCount = 0
    private(set) var refreshHandlerInvokeCount = 0
    private var refreshHandler: (@Sendable () async throws -> Void)?
    private(set) var livenessRefreshCallCount = 0
    private(set) var lastLivenessInstances: [T3InstanceConfig] = []
    private var liveness: [String: T3Liveness] = [:]
    private var nextLiveness: [String: T3Liveness] = [:]

    private(set) var pickCalls: [(role: String, caller: String?)] = []
    private(set) var downCalls: [(target: String, minutes: Int?)] = []
    private(set) var upCalls: [String] = []
    private(set) var refreshCallCount = 0
    private var cooldowns: [BrokerStatus.CooldownEntry] = []

    private var uiState = BrokerUIState.initial
    private var continuations: [UUID: AsyncStream<BrokerUIState>.Continuation] = [:]

    /// The stored check AppModel's re-check reminder reads. Set directly
    /// rather than recorded, so a test can date a record without driving the
    /// store's merge rules.
    private var instructionCheck: InstructionCheck?
    private var dispatchedRun: InstructionDispatchRun?
    private var dispatchRegistrationGate: T3DispatchGate?
    private var pickDecision: BrokerDecision?
    private var pickGate: T3DispatchGate?

    func setInstructionCheck(_ check: InstructionCheck?) {
        instructionCheck = check
        if let check, dispatchedRun?.completedAt == nil, dispatchedRun?.matches(check) == true {
            dispatchedRun?.completedAt = check.checkedAt
        }
    }

    func setPickDecision(_ decision: BrokerDecision) {
        pickDecision = decision
    }

    fileprivate func setPickGate(_ gate: T3DispatchGate) {
        pickGate = gate
    }

    func latestInstructionCheck() async -> InstructionCheck? { instructionCheck }
    func instructionDispatchRun() async -> InstructionDispatchRun? { dispatchedRun }
    fileprivate func setDispatchRegistrationGate(_ gate: T3DispatchGate) {
        dispatchRegistrationGate = gate
    }
    func recordInstructionDispatch(_ run: InstructionDispatchRun) async {
        if let dispatchRegistrationGate { await dispatchRegistrationGate.suspendResponse() }
        dispatchedRun = run
    }

    // MARK: BrokerServiceProtocol

    func pickForT3(role: String, caller: String?) async throws -> BrokerDecision {
        try await pick(role: role, caller: caller, residency: nil)
    }

    func pick(role: String, caller: String?, residency: BrokerResidency?) async throws -> BrokerDecision {
        pickCalls.append((role, caller))
        if let pickGate { await pickGate.suspendResponse() }
        if let pickDecision { return pickDecision }
        throw BrokerError.configError("FakeBrokerService.pick is unconfigured")
    }

    func setCooldowns(_ entries: [BrokerStatus.CooldownEntry]) {
        cooldowns = entries
    }

    func status() async -> BrokerStatus {
        BrokerStatus(
            running: false,
            port: nil,
            oracle: BrokerStatus.OracleFreshness(present: false, stale: false, ageSeconds: nil, accounts: []),
            cooldowns: cooldowns,
            t3: [],
            roles: [],
            recentPicksCount: 0
        )
    }

    func down(target: String, minutes: Int?) async throws {
        downCalls.append((target, minutes))
    }

    func up(target: String) async throws {
        upCalls.append(target)
    }

    func refresh() async throws {
        refreshCallCount += 1
        _ = await refreshT3Liveness()
        try await invokeRefreshHandler()
    }

    // MARK: BrokerLifecycleProtocol

    func updatePolicy(_ policy: BrokerPolicy) async {
        updatedPolicies.append(policy)
    }

    func updateSetupRevision(_ revision: Int?) async {
        setupRevisions.append(revision)
    }

    func updateOracleSnapshot(_ oracle: OracleSnapshot?) async {
        pushedOracleSnapshots.append(oracle)
    }

    func updateT3Liveness(_ liveness: [String: T3Liveness]) async {
        self.liveness = liveness
        pushedLiveness.append(liveness)
    }

    func setLivenessResult(_ liveness: [String: T3Liveness]) {
        nextLiveness = liveness
    }

    func refreshT3Liveness() async -> [String: T3Liveness] {
        livenessRefreshCallCount += 1
        lastLivenessInstances = updatedPolicies.last?.t3Instances ?? []
        liveness = nextLiveness
        pushedLiveness.append(liveness)
        return liveness
    }

    func t3LivenessSnapshot() async -> [String: T3Liveness] { liveness }

    func updateServerState(_ state: BrokerUIState.ServerState) async {
        serverStates.append(state)
        uiState.serverState = state
        publish()
    }

    func setRefreshHandler(_ handler: @escaping @Sendable () async throws -> Void) {
        refreshHandler = handler
        refreshHandlerSetCount += 1
    }

    func uiStateUpdates() async -> AsyncStream<BrokerUIState> {
        AsyncStream { continuation in
            let id = UUID()
            continuations[id] = continuation
            continuation.yield(uiState)
        }
    }

    /// Test helper: invokes the handler AppModel wired via `setRefreshHandler`.
    func invokeRefreshHandler() async throws {
        guard let refreshHandler else {
            throw TestError(message: "refresh handler is not installed")
        }
        refreshHandlerInvokeCount += 1
        try await refreshHandler()
    }

    private func publish() {
        for continuation in continuations.values {
            continuation.yield(uiState)
        }
    }
}

/// Hands out a fresh `FakeBrokerLoopbackServer` per start and records the port
/// and access policy each one was built with, so a test can assert *what* the
/// server was rebound with rather than only that it restarted.
private final class RecordingBrokerLoopbackServerFactory: @unchecked Sendable {
    private let lock = NSLock()
    private var recordedPorts: [UInt16] = []
    private var recordedPolicies: [BrokerAccessPolicy] = []
    private var madeServers: [FakeBrokerLoopbackServer] = []

    var ports: [UInt16] { lock.withLock { recordedPorts } }
    var policies: [BrokerAccessPolicy] { lock.withLock { recordedPolicies } }
    var servers: [FakeBrokerLoopbackServer] { lock.withLock { madeServers } }

    func make(port: UInt16, policy: BrokerAccessPolicy) -> any BrokerLoopbackServerProtocol {
        let server = FakeBrokerLoopbackServer(startResult: .success(port == 0 ? 43117 : port))
        lock.withLock {
            recordedPorts.append(port)
            recordedPolicies.append(policy)
            madeServers.append(server)
        }
        return server
    }
}

/// Records `start`/`stop` calls without binding a real `NWListener`.
actor FakeBrokerLoopbackServer: BrokerLoopbackServerProtocol {
    private(set) var startCallCount = 0
    private(set) var stopCallCount = 0
    private let startResult: Result<UInt16, Error>
    private let onStart: (@Sendable () async throws -> Void)?

    init(
        startResult: Result<UInt16, Error> = .success(43117),
        onStart: (@Sendable () async throws -> Void)? = nil
    ) {
        self.startResult = startResult
        self.onStart = onStart
    }

    func start() async throws -> UInt16 {
        startCallCount += 1
        try await onStart?()
        return try startResult.get()
    }

    func stop() async {
        stopCallCount += 1
    }
}

private actor SuspendingFakeBrokerLoopbackServer: BrokerLoopbackServerProtocol {
    private(set) var startCallCount = 0
    private(set) var stopCallCount = 0
    private var startContinuation: CheckedContinuation<UInt16, Never>?
    private var startWaiters: [CheckedContinuation<Void, Never>] = []

    func start() async throws -> UInt16 {
        startCallCount += 1
        let waiters = startWaiters
        startWaiters.removeAll()
        waiters.forEach { $0.resume() }
        return await withCheckedContinuation { startContinuation = $0 }
    }

    func stop() {
        stopCallCount += 1
        finishStart()
    }

    func waitUntilStartCalled() async {
        guard startCallCount == 0 else { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func finishStart() {
        startContinuation?.resume(returning: 43117)
        startContinuation = nil
    }
}

private actor CollisionAwareFakeBrokerLoopbackServer: BrokerLoopbackServerProtocol {
    private(set) var startCallCount = 0
    private(set) var stopCallCount = 0
    private let previous: SuspendingFakeBrokerLoopbackServer

    init(previous: SuspendingFakeBrokerLoopbackServer) {
        self.previous = previous
    }

    func start() async throws -> UInt16 {
        startCallCount += 1
        guard await previous.stopCallCount > 0 else {
            throw LoopbackHTTPServerError.addressInUse(port: 43117)
        }
        return 43117
    }

    func stop() {
        stopCallCount += 1
    }
}

private final class FakeBrokerLoopbackServerFactory: @unchecked Sendable {
    private let lock = NSLock()
    private var servers: [any BrokerLoopbackServerProtocol]

    init(servers: [any BrokerLoopbackServerProtocol]) {
        self.servers = servers
    }

    func next() -> any BrokerLoopbackServerProtocol {
        lock.withLock { servers.removeFirst() }
    }
}

/// Records every `checkLiveness` call, returning a configurable canned result.
private actor BrokerAppModelFakeT3LivenessChecker: T3LivenessCheckerProtocol {
    private(set) var callCount = 0
    private(set) var lastInstances: [T3InstanceConfig] = []
    private var result: [String: T3Liveness] = [:]

    func setResult(_ result: [String: T3Liveness]) {
        self.result = result
    }

    func checkLiveness(instances: [T3InstanceConfig]) async -> [String: T3Liveness] {
        callCount += 1
        lastInstances = instances
        return result
    }
}

private actor BrokerAppModelT3UsageServiceFake: T3UsageServiceProtocol {
    private let result: T3UsageRefreshResult
    private(set) var callCount = 0
    private(set) var availabilities: [T3UsageInstanceAvailability] = []

    init(result: T3UsageRefreshResult) {
        self.result = result
    }

    func refresh(
        instanceAvailability: T3UsageInstanceAvailability,
        request: T3UsageRequest,
        quota: UsageTelemetryQuotaSnapshot
    ) -> T3UsageRefreshResult {
        callCount += 1
        availabilities.append(instanceAvailability)
        return result
    }
}

/// Minimal ChatGPT session repository double, local to this file (the
/// project has no shared TestDoubles entry for it yet).
private actor BrokerTestChatGPTSessionRepositoryFake: ChatGPTSessionRepositoryProtocol {
    private var sessions: [String: ChatGPTSession] = [:]
    private var status = ChatGPTSessionAcquisitionStatus(state: .missing, lastErrorCategory: .notFound)

    func save(_ session: ChatGPTSession, account: String) async throws {
        sessions[account] = session
        status = ChatGPTSessionAcquisitionStatus(state: .available, lastErrorCategory: nil)
    }

    func load(account: String) async throws -> ChatGPTSession {
        guard let session = sessions[account] else {
            throw ChatGPTSessionRepositoryError.notFound
        }
        return session
    }

    func validate(account: String) async -> ChatGPTSessionAcquisitionStatus {
        status
    }

    func clear(account: String) async throws {
        sessions[account] = nil
        status = ChatGPTSessionAcquisitionStatus(state: .missing, lastErrorCategory: .notFound)
    }
}

private actor BrokerTestGeminiAPIKeyRepositoryFake: GeminiAPIKeyRepositoryProtocol {
    func save(_ apiKey: GeminiAPIKey, account: String) {}
    func load(account: String) throws -> GeminiAPIKey { throw GeminiAPIKeyRepositoryError.notFound }
    func validate(account: String) -> GeminiAPIKeyAcquisitionStatus {
        .init(state: .missing, lastErrorCategory: .notFound)
    }
    func clear(account: String) {}
}

private actor BrokerTestChatGPTUsageServiceStub: ChatGPTUsageServiceProtocol {
    let fetchUsageResult: Result<ChatGPTUsageData, Error>

    init(fetchUsageResult: Result<ChatGPTUsageData, Error>) {
        self.fetchUsageResult = fetchUsageResult
    }

    func fetchUsage() async throws -> ChatGPTUsageData {
        try fetchUsageResult.get()
    }

    func fetchUsage(sessionCookie: String) async throws -> ChatGPTUsageData {
        try fetchUsageResult.get()
    }

    func validateSessionCookie(_ sessionCookie: String) async throws -> Bool {
        true
    }
}

private func makeBrokerTestUsageData(sessionPercentage: Double, weeklyPercentage: Double) -> UsageData {
    let resetDate = Date().addingTimeInterval(TestConstants.oneHourInterval)
    return UsageData(
        sessionUsage: UsageLimit(utilization: sessionPercentage, resetAt: resetDate),
        weeklyUsage: UsageLimit(utilization: weeklyPercentage, resetAt: resetDate),
        sonnetUsage: nil,
        lastUpdated: Date()
    )
}

private actor LocalModelLoadSpy: LocalModelLoadServiceProtocol {
    var configurations: [[BrokerLocalRoute]] = []
    var starts = 0
    var stops = 0
    var refreshes = 0
    var events: [String] = []
    func configure(routes: [BrokerLocalRoute]) { configurations.append(routes); events.append("configure") }
    func start(publish: @escaping @Sendable (BrokerLocalLoad) async -> Void) { starts += 1; events.append("start") }
    func stop() { stops += 1; events.append("stop") }
    func requestCycle() { refreshes += 1 }
}
