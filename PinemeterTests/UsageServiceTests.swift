//
//  UsageServiceTests.swift
//  PinemeterTests
//
//  Created by Edd on 2026-01-09.
//

import XCTest
@testable import Pinemeter

final class UsageServiceTests: XCTestCase {
    func test_retryDelay_isJitteredAndSkipsFinalAttempt() {
        for attempt in 0..<(Constants.Network.maxRetries - 1) {
            let base = Constants.Network.backoffBase
            let unjittered = pow(base, Double(attempt))
            let delay = UsageService.retryDelay(attempt: attempt, base: base)

            XCTAssertNotNil(delay)
            XCTAssertGreaterThanOrEqual(delay ?? 0, unjittered * 0.8)
            XCTAssertLessThanOrEqual(delay ?? 0, unjittered * 1.2)
        }
        XCTAssertNil(
            UsageService.retryDelay(
                attempt: Constants.Network.maxRetries - 1,
                base: Constants.Network.backoffBase
            )
        )
    }

    func test_usageFetch_requiresSessionKey() async {
        let networkService = NetworkServiceStub(responseData: Data())
        let cacheRepository = CacheRepositoryFake()
        let keychainRepository = KeychainRepositoryFake()
        let settingsRepository = SettingsRepositoryFake()

        let service = UsageService(
            networkService: networkService,
            cacheRepository: cacheRepository,
            keychainRepository: keychainRepository,
            settingsRepository: settingsRepository
        )

        do {
            _ = try await service.fetchUsage(forceRefresh: false)
            XCTFail("Expected noSessionKey error")
        } catch AppError.noSessionKey {
            // Expected
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    /// Only a fresh reading is a poll that worked (#502).
    func test_reading_reportsWhatThePollShowed() async throws {
        let saved = makeUsageData(percentage: TestConstants.sessionPercentage)
        let account = "00000000-0000-0000-0000-0000000000a1"
        let keychain = KeychainRepositoryFake()
        try await keychain.save(sessionKey: TestConstants.sessionKeyValue, account: "default")
        try await keychain.save(sessionKey: TestConstants.sessionKeyValue, account: account)
        let settings = SettingsRepositoryFake()
        var stored = await settings.load()
        stored.cachedOrganizationId = UUID()
        try await settings.save(stored)

        let cache = CacheRepositoryFake()
        await cache.set(saved)
        let offline = UsageService(
            networkService: NetworkServiceStub(responseData: Data(), error: NetworkError.networkUnavailable),
            cacheRepository: cache, keychainRepository: keychain, settingsRepository: settings
        )
        let cached = try await offline.fetchReading(forceRefresh: false)
        XCTAssertNil(cached.worked)
        let afterFailure = try await offline.fetchReading(forceRefresh: true)
        XCTAssertEqual(afterFailure.data, saved)
        XCTAssertEqual(afterFailure.worked, false)

        let online = UsageService(
            networkService: NetworkServiceStub(responseData: try makeUsageResponseData(
                sessionUtilization: TestConstants.sessionPercentage,
                weeklyUtilization: TestConstants.weeklyPercentage,
                sessionResetAt: TestConstants.sessionResetDateString,
                weeklyResetAt: TestConstants.weeklyResetDateString,
                sonnetUtilization: nil,
                sonnetResetAt: nil
            )),
            cacheRepository: CacheRepositoryFake(), keychainRepository: keychain, settingsRepository: settings
        )
        let fresh = try await online.fetchReading(forceRefresh: true)
        XCTAssertEqual(fresh.worked, true)
        let first = try await online.fetchReading(account: account, organizationId: UUID(), forceRefresh: false)
        XCTAssertEqual(first.worked, true)
        let second = try await online.fetchReading(account: account, organizationId: UUID(), forceRefresh: false)
        XCTAssertNil(second.worked)
    }

    func test_userWithCachedUsage_seesCachedValueWithoutNetworkCall() async throws {
        let expectedUsage = makeUsageData(percentage: TestConstants.sessionPercentage)
        let networkService = NetworkServiceStub(responseData: Data())
        let cacheRepository = CacheRepositoryFake()
        let keychainRepository = KeychainRepositoryFake()
        let settingsRepository = SettingsRepositoryFake()

        let service = UsageService(
            networkService: networkService,
            cacheRepository: cacheRepository,
            keychainRepository: keychainRepository,
            settingsRepository: settingsRepository
        )

        try await keychainRepository.save(
            sessionKey: TestConstants.sessionKeyValue,
            account: "default"
        )
        await cacheRepository.set(expectedUsage)

        let usageData = try await service.fetchUsage(forceRefresh: false)
        let requestCount = await networkService.requestCount
        let lastEndpoint = await networkService.lastEndpoint

        XCTAssertEqual(usageData, expectedUsage)
        XCTAssertEqual(requestCount, 0)
        XCTAssertNil(lastEndpoint)
    }

    func test_userForcesRefresh_bypassesCacheAndUpdatesCache() async throws {
        let cachedUsage = makeUsageData(percentage: TestConstants.cachedPercentage)
        let responseData = try makeUsageResponseData(
            sessionUtilization: TestConstants.sessionPercentage,
            weeklyUtilization: TestConstants.weeklyPercentage,
            sessionResetAt: TestConstants.sessionResetDateString,
            weeklyResetAt: TestConstants.weeklyResetDateString,
            sonnetUtilization: nil,
            sonnetResetAt: nil
        )
        let expectedSessionPercentage = TestConstants.sessionPercentage
        let expectedWeeklyPercentage = TestConstants.weeklyPercentage
        let networkService = NetworkServiceStub(responseData: responseData)
        let cacheRepository = CacheRepositoryFake()
        let keychainRepository = KeychainRepositoryFake()
        let settingsRepository = SettingsRepositoryFake()

        let service = UsageService(
            networkService: networkService,
            cacheRepository: cacheRepository,
            keychainRepository: keychainRepository,
            settingsRepository: settingsRepository
        )

        try await keychainRepository.save(
            sessionKey: TestConstants.sessionKeyValue,
            account: "default"
        )
        var settings = AppSettings.default
        settings.cachedOrganizationId = UUID(uuidString: TestConstants.organizationUUIDString)
        try await settingsRepository.save(settings)
        await cacheRepository.set(cachedUsage)

        let usageData = try await service.fetchUsage(forceRefresh: true)
        let cachedData = await cacheRepository.cachedData
        let requestCount = await networkService.requestCount

        XCTAssertEqual(usageData.sessionUsage?.utilization, expectedSessionPercentage)
        XCTAssertEqual(usageData.weeklyUsage.utilization, expectedWeeklyPercentage)
        XCTAssertEqual(cachedData?.sessionUsage?.utilization, expectedSessionPercentage)
        XCTAssertEqual(cachedData?.weeklyUsage.utilization, expectedWeeklyPercentage)
        XCTAssertEqual(requestCount, 1)
    }

    func test_userWithCachedOrganization_fetchesUsageFromCachedOrg() async throws {
        let responseData = try makeUsageResponseData(
            sessionUtilization: TestConstants.sessionPercentage,
            weeklyUtilization: TestConstants.weeklyPercentage,
            sessionResetAt: TestConstants.sessionResetDateString,
            weeklyResetAt: TestConstants.weeklyResetDateString,
            sonnetUtilization: nil,
            sonnetResetAt: nil
        )

        let networkService = NetworkServiceStub(responseData: responseData)
        let cacheRepository = CacheRepositoryFake()
        let keychainRepository = KeychainRepositoryFake()
        let settingsRepository = SettingsRepositoryFake()

        let service = UsageService(
            networkService: networkService,
            cacheRepository: cacheRepository,
            keychainRepository: keychainRepository,
            settingsRepository: settingsRepository
        )

        try await keychainRepository.save(
            sessionKey: TestConstants.sessionKeyValue,
            account: "default"
        )
        var settings = AppSettings.default
        settings.cachedOrganizationId = UUID(uuidString: TestConstants.organizationUUIDString)
        try await settingsRepository.save(settings)

        _ = try await service.fetchUsage(forceRefresh: true)
        let lastEndpoint = await networkService.lastEndpoint

        let expectedPath = "/organizations/\(TestConstants.organizationUUIDString)/usage"
        XCTAssertTrue(lastEndpoint?.contains(expectedPath) == true)
    }

    func test_usageFetch_showsUsageFromApiResponse() async throws {
        let responseData = try makeUsageResponseData(
            sessionUtilization: TestConstants.sessionPercentage,
            weeklyUtilization: TestConstants.weeklyPercentage,
            sessionResetAt: TestConstants.sessionResetDateString,
            weeklyResetAt: TestConstants.weeklyResetDateString,
            sonnetUtilization: nil,
            sonnetResetAt: nil
        )

        let networkService = NetworkServiceStub(responseData: responseData)
        let cacheRepository = CacheRepositoryFake()
        let keychainRepository = KeychainRepositoryFake()
        let settingsRepository = SettingsRepositoryFake()

        let service = UsageService(
            networkService: networkService,
            cacheRepository: cacheRepository,
            keychainRepository: keychainRepository,
            settingsRepository: settingsRepository
        )

        try await keychainRepository.save(
            sessionKey: TestConstants.sessionKeyValue,
            account: "default"
        )

        var settings = AppSettings.default
        settings.cachedOrganizationId = UUID(uuidString: TestConstants.organizationUUIDString)
        try await settingsRepository.save(settings)

        let usageData = try await service.fetchUsage(forceRefresh: true)

        XCTAssertEqual(usageData.sessionUsage?.utilization, TestConstants.sessionPercentage)
        XCTAssertEqual(usageData.weeklyUsage.utilization, TestConstants.weeklyPercentage)
        assertDate(usageData.sessionUsage!.resetAt, equalsIso8601String: TestConstants.sessionResetDateString)
        assertDate(usageData.weeklyUsage.resetAt, equalsIso8601String: TestConstants.weeklyResetDateString)
    }

    func test_usageFetch_withMissingResetAt_usesFallbackWindow() async throws {
        let responseData = try makeUsageResponseData(
            sessionUtilization: 0,
            weeklyUtilization: TestConstants.weeklyPercentage,
            sessionResetAt: nil,
            weeklyResetAt: TestConstants.weeklyResetDateString,
            sonnetUtilization: nil,
            sonnetResetAt: nil
        )

        let networkService = NetworkServiceStub(responseData: responseData)
        let cacheRepository = CacheRepositoryFake()
        let keychainRepository = KeychainRepositoryFake()
        let settingsRepository = SettingsRepositoryFake()

        let service = UsageService(
            networkService: networkService,
            cacheRepository: cacheRepository,
            keychainRepository: keychainRepository,
            settingsRepository: settingsRepository
        )

        try await keychainRepository.save(
            sessionKey: TestConstants.sessionKeyValue,
            account: "default"
        )

        var settings = AppSettings.default
        settings.cachedOrganizationId = UUID(uuidString: TestConstants.organizationUUIDString)
        try await settingsRepository.save(settings)

        let usageData = try await service.fetchUsage(forceRefresh: true)

        XCTAssertEqual(usageData.sessionUsage?.utilization, 0)
        XCTAssertGreaterThan(usageData.sessionUsage!.resetAt.timeIntervalSinceNow, 0)
        XCTAssertLessThanOrEqual(
            usageData.sessionUsage!.resetAt.timeIntervalSinceNow,
            Constants.Pacing.sessionWindow + 5
        )
    }

    /// A malformed reset timestamp must not cost the user their utilization
    /// numbers: it degrades to the synthetic pacing window instead of failing
    /// the whole response.
    func test_usageFetch_withMalformedResetAt_keepsUtilizationAndFallsBack() async throws {
        let responseData = try makeUsageResponseData(
            sessionUtilization: TestConstants.sessionPercentage,
            weeklyUtilization: TestConstants.weeklyPercentage,
            sessionResetAt: "not-a-date",
            weeklyResetAt: TestConstants.weeklyResetDateString,
            sonnetUtilization: nil,
            sonnetResetAt: nil
        )

        let networkService = NetworkServiceStub(responseData: responseData)
        let cacheRepository = CacheRepositoryFake()
        let keychainRepository = KeychainRepositoryFake()
        let settingsRepository = SettingsRepositoryFake()

        let service = UsageService(
            networkService: networkService,
            cacheRepository: cacheRepository,
            keychainRepository: keychainRepository,
            settingsRepository: settingsRepository
        )

        try await keychainRepository.save(
            sessionKey: TestConstants.sessionKeyValue,
            account: "default"
        )

        var settings = AppSettings.default
        settings.cachedOrganizationId = UUID(uuidString: TestConstants.organizationUUIDString)
        try await settingsRepository.save(settings)

        let usageData = try await service.fetchUsage(forceRefresh: true)

        XCTAssertEqual(usageData.sessionUsage?.utilization, TestConstants.sessionPercentage)
        XCTAssertEqual(usageData.weeklyUsage.utilization, TestConstants.weeklyPercentage)
        // The unparseable session timestamp fell back to the pacing window.
        XCTAssertEqual(
            usageData.sessionUsage!.resetAt.timeIntervalSinceNow,
            Constants.Pacing.sessionWindow,
            accuracy: 5
        )
        // The well-formed weekly timestamp is untouched.
        assertDate(usageData.weeklyUsage.resetAt, equalsIso8601String: TestConstants.weeklyResetDateString)
    }

    func test_usageFetch_withSonnetUsage_showsSonnetUsage() async throws {
        let responseData = try makeUsageResponseData(
            sessionUtilization: TestConstants.sessionPercentage,
            weeklyUtilization: TestConstants.weeklyPercentage,
            sessionResetAt: TestConstants.sessionResetDateString,
            weeklyResetAt: TestConstants.weeklyResetDateString,
            sonnetUtilization: TestConstants.sonnetPercentage,
            sonnetResetAt: TestConstants.sonnetResetDateString
        )

        let networkService = NetworkServiceStub(responseData: responseData)
        let cacheRepository = CacheRepositoryFake()
        let keychainRepository = KeychainRepositoryFake()
        let settingsRepository = SettingsRepositoryFake()

        let service = UsageService(
            networkService: networkService,
            cacheRepository: cacheRepository,
            keychainRepository: keychainRepository,
            settingsRepository: settingsRepository
        )

        try await keychainRepository.save(
            sessionKey: TestConstants.sessionKeyValue,
            account: "default"
        )

        var settings = AppSettings.default
        settings.cachedOrganizationId = UUID(uuidString: TestConstants.organizationUUIDString)
        try await settingsRepository.save(settings)

        let usageData = try await service.fetchUsage(forceRefresh: true)

        XCTAssertEqual(usageData.sonnetUsage?.utilization, TestConstants.sonnetPercentage)
        if let resetAt = usageData.sonnetUsage?.resetAt {
            assertDate(resetAt, equalsIso8601String: TestConstants.sonnetResetDateString)
        } else {
            XCTFail("Expected sonnet usage reset date")
        }
    }

    func test_usageResponse_mapsModelScopedFableLimit() throws {
        var response = UsageAPIResponse(
            fiveHour: UsageLimitResponse(
                utilization: TestConstants.sessionPercentage,
                resetsAt: TestConstants.sessionResetDateString
            ),
            sevenDay: UsageLimitResponse(
                utilization: TestConstants.weeklyPercentage,
                resetsAt: TestConstants.weeklyResetDateString
            ),
            sevenDaySonnet: nil
        )
        response.memberDashboardAvailable = false
        response.limits = [
            ScopedUsageLimitResponse(
                percent: 31,
                resetsAt: TestConstants.weeklyResetDateString,
                scope: .init(model: .init(displayName: "Fable 5"))
            )
        ]

        let usageData = try response.toDomain()

        XCTAssertEqual(usageData.fableUsage?.utilization, 31)
        let resetAt = try XCTUnwrap(usageData.fableUsage?.resetAt)
        assertDate(resetAt, equalsIso8601String: TestConstants.weeklyResetDateString)
    }

    /// Migrated accounts null out the flat keys; every meter must come from
    /// the `limits` array alone.
    func test_usageResponse_mapsMigratedLimitsOnlyShape() throws {
        let json = """
        {
            "five_hour": null,
            "seven_day": null,
            "seven_day_sonnet": null,
            "member_dashboard_available": false,
            "limits": [
                {
                    "kind": "session",
                    "group": "session",
                    "percent": 12,
                    "resets_at": "\(TestConstants.sessionResetDateString)",
                    "scope": null,
                    "is_active": false
                },
                {
                    "kind": "weekly_all",
                    "group": "weekly",
                    "percent": 31,
                    "resets_at": "\(TestConstants.weeklyResetDateString)",
                    "scope": null,
                    "is_active": false
                },
                {
                    "kind": "weekly_scoped",
                    "group": "weekly",
                    "percent": 54,
                    "resets_at": "\(TestConstants.weeklyResetDateString)",
                    "scope": { "model": { "id": null, "display_name": "Fable" }, "surface": null },
                    "is_active": true
                }
            ]
        }
        """
        let response = try JSONDecoder().decode(UsageAPIResponse.self, from: Data(json.utf8))

        let usageData = try response.toDomain()

        XCTAssertEqual(usageData.sessionUsage?.utilization, 12)
        assertDate(usageData.sessionUsage!.resetAt, equalsIso8601String: TestConstants.sessionResetDateString)
        XCTAssertEqual(usageData.weeklyUsage.utilization, 31)
        XCTAssertEqual(usageData.fableUsage?.utilization, 54)
    }

    /// Higher-tier plans have no 5-hour window. The response must map with
    /// no session meter instead of failing the whole fetch.
    func test_usageResponse_mapsPlanWithoutSessionWindow() throws {
        let json = """
        {
            "five_hour": null,
            "seven_day": { "utilization": 31, "resets_at": "\(TestConstants.weeklyResetDateString)" },
            "limits": [
                {
                    "kind": "weekly_all",
                    "group": "weekly",
                    "percent": 31,
                    "resets_at": "\(TestConstants.weeklyResetDateString)",
                    "scope": null
                }
            ]
        }
        """
        let response = try JSONDecoder().decode(UsageAPIResponse.self, from: Data(json.utf8))

        let usageData = try response.toDomain()

        XCTAssertNil(usageData.sessionUsage)
        XCTAssertEqual(usageData.weeklyUsage.utilization, 31)
        XCTAssertEqual(usageData.primaryUsage, usageData.weeklyUsage)
        XCTAssertEqual(usageData.oracleSessionPercentage, 0)
    }

    func test_usageResponse_stillRequiresWeeklyWindow() throws {
        let json = """
        { "five_hour": null, "seven_day": null, "limits": [] }
        """
        let response = try JSONDecoder().decode(UsageAPIResponse.self, from: Data(json.utf8))

        XCTAssertThrowsError(try response.toDomain()) { error in
            guard case MappingError.missingCriticalField(let field) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertEqual(field, "seven_day")
        }
    }

    func test_usageResponse_reportsUnavailableDashboard() throws {
        let json = """
        {
            "five_hour": null,
            "seven_day": null,
            "limits": [],
            "member_dashboard_available": false
        }
        """
        let response = try JSONDecoder().decode(UsageAPIResponse.self, from: Data(json.utf8))

        XCTAssertThrowsError(try response.toDomain()) { error in
            guard case MappingError.usageUnavailable = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
    }

    /// `display_name` is a rename-prone label; the stable model id must also
    /// match, including the Mythos alias of the same underlying model.
    func test_usageResponse_mapsFableLimitByModelId() throws {
        var response = UsageAPIResponse(
            fiveHour: UsageLimitResponse(
                utilization: TestConstants.sessionPercentage,
                resetsAt: TestConstants.sessionResetDateString
            ),
            sevenDay: UsageLimitResponse(
                utilization: TestConstants.weeklyPercentage,
                resetsAt: TestConstants.weeklyResetDateString
            ),
            sevenDaySonnet: nil
        )
        response.limits = [
            ScopedUsageLimitResponse(
                kind: "weekly_scoped",
                group: "weekly",
                percent: 47,
                resetsAt: TestConstants.weeklyResetDateString,
                scope: .init(model: .init(id: "claude-fable-5", displayName: nil))
            )
        ]

        XCTAssertEqual(try response.toDomain().fableUsage?.utilization, 47)
    }

    /// Flat `seven_day_fable` (present on some cohorts) wins over `limits`.
    func test_usageResponse_prefersFlatFableKey() throws {
        var response = UsageAPIResponse(
            fiveHour: UsageLimitResponse(
                utilization: TestConstants.sessionPercentage,
                resetsAt: TestConstants.sessionResetDateString
            ),
            sevenDay: UsageLimitResponse(
                utilization: TestConstants.weeklyPercentage,
                resetsAt: TestConstants.weeklyResetDateString
            ),
            sevenDaySonnet: nil
        )
        response.sevenDayFable = UsageLimitResponse(utilization: 22, resetsAt: TestConstants.weeklyResetDateString)
        response.limits = [
            ScopedUsageLimitResponse(
                percent: 99,
                resetsAt: TestConstants.weeklyResetDateString,
                scope: .init(model: .init(displayName: "Fable"))
            )
        ]

        XCTAssertEqual(try response.toDomain().fableUsage?.utilization, 22)
    }

    /// Reset timestamps without fractional seconds must parse, and a
    /// malformed fable reset date must not fail the whole response.
    func test_usageResponse_toleratesDateFormatDrift() throws {
        var response = UsageAPIResponse(
            fiveHour: UsageLimitResponse(
                utilization: TestConstants.sessionPercentage,
                resetsAt: "2026-07-31T06:10:00+00:00"
            ),
            sevenDay: UsageLimitResponse(
                utilization: TestConstants.weeklyPercentage,
                resetsAt: "2026-08-02T08:59:59Z"
            ),
            sevenDaySonnet: nil
        )
        response.limits = [
            ScopedUsageLimitResponse(
                percent: 54,
                resetsAt: "not-a-date",
                scope: .init(model: .init(displayName: "Fable"))
            )
        ]

        let usageData = try response.toDomain()

        assertDate(usageData.sessionUsage!.resetAt, equalsIso8601String: "2026-07-31T06:10:00+00:00")
        XCTAssertEqual(usageData.fableUsage?.utilization, 54)
        // Malformed date degrades to the weekly pacing fallback (a future date).
        XCTAssertGreaterThan(try XCTUnwrap(usageData.fableUsage?.resetAt), Date())
    }
}

// MARK: - Helpers

private func makeUsageResponseData(
    sessionUtilization: Double,
    weeklyUtilization: Double,
    sessionResetAt: String?,
    weeklyResetAt: String?,
    sonnetUtilization: Double?,
    sonnetResetAt: String?
) throws -> Data {
    let sonnetUsage = sonnetUtilization.map {
        UsageLimitResponse(
            utilization: $0,
            resetsAt: sonnetResetAt
        )
    }

    let response = UsageAPIResponse(
        fiveHour: UsageLimitResponse(
            utilization: sessionUtilization,
            resetsAt: sessionResetAt
        ),
        sevenDay: UsageLimitResponse(
            utilization: weeklyUtilization,
            resetsAt: weeklyResetAt
        ),
        sevenDaySonnet: sonnetUsage
    )

    return try JSONEncoder().encode(response)
}

private func makeUsageData(percentage: Double) -> UsageData {
    let resetDate = Date().addingTimeInterval(TestConstants.oneHourInterval)
    let sessionUsage = UsageLimit(utilization: percentage, resetAt: resetDate)
    let weeklyUsage = UsageLimit(utilization: TestConstants.weeklyPercentage, resetAt: resetDate)

    return UsageData(
        sessionUsage: sessionUsage,
        weeklyUsage: weeklyUsage,
        sonnetUsage: nil,
        lastUpdated: Date()
    )
}

private func assertDate(_ date: Date, equalsIso8601String isoString: String) {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let plainFormatter = ISO8601DateFormatter()
    plainFormatter.formatOptions = [.withInternetDateTime]

    guard let expectedDate = formatter.date(from: isoString) ?? plainFormatter.date(from: isoString) else {
        XCTFail("Invalid ISO8601 test date: \(isoString)")
        return
    }

    XCTAssertEqual(date.timeIntervalSince1970, expectedDate.timeIntervalSince1970, accuracy: 0.001)
}
