import XCTest
@testable import Pinemeter

final class SecurityInvariantTests: XCTestCase {
    private let forbiddenCredentialFragments = [
        "sk-ant-test-synthetic-session-key",
        "__Secure-next-auth.session-token=synthetic-cookie",
        "Cookie:",
        "Bearer synthetic-access-token",
        "access-token-synthetic-secret",
        "gemini-api-key-redaction-sentinel"
    ]

    private let prohibitedT3CredentialPathLiterals = [
        "settings.json", // <!-- planner-discipline-allow: settings.json -->
        "clerk-tokens", // <!-- planner-discipline-allow: clerk-tokens -->
        "state.sqlite", // <!-- planner-discipline-allow: state.sqlite -->
        "secrets/" // <!-- planner-discipline-allow: secrets/ -->
    ]

    func test_appSettingsPersistenceDoesNotEncodeCredentialMaterial() async throws {
        let suiteName = "SecurityInvariantTests.\(UUID().uuidString)"
        let userDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { userDefaults.removePersistentDomain(forName: suiteName) }

        var settings = AppSettings.default
        settings.refreshInterval = 300
        settings.hasNotificationsEnabled = false
        settings.isFirstLaunch = false
        settings.cachedOrganizationId = UUID(uuidString: "00000000-0000-0000-0000-000000000001")
        settings.isFableUsageShown = false
        settings.isChatGPTUsageShown = true
        settings.iconStyle = .dualBar
        settings.isColoredIcon = false

        let repository = SettingsRepository(userDefaults: userDefaults)
        try await repository.save(settings)

        let persistedData = try XCTUnwrap(userDefaults.data(forKey: "app_settings"))
        let persistedPayload = try XCTUnwrap(String(data: persistedData, encoding: .utf8))

        assertNoCredentialPersistenceFragments(in: persistedPayload)
    }

    func test_appSettingsCodingKeysDoNotPersistCredentialStateBoundaryFields() throws {
        let encodedSettings = try JSONEncoder().encode(AppSettings.default)
        let persistedPayload = try XCTUnwrap(String(data: encodedSettings, encoding: .utf8))

        let credentialBoundaryFragments = [
            "CredentialState",
            "CredentialIdentity",
            "CredentialHealthState",
            "ProviderCredentialStatus",
            "credential_status",
            "credential_state",
            "credential_identity",
            "failure_category",
            "checked_at",
            "session_key",
            "session_cookie",
            "access_token"
        ]

        for forbiddenFragment in credentialBoundaryFragments {
            XCTAssertFalse(
                persistedPayload.contains(forbiddenFragment),
                "AppSettings persistence must stay credential-state free: \(forbiddenFragment)"
            )
        }
    }

    func test_chatGPTAcquisitionStatusPersistenceIsSanitizedAndSeparateFromAppSettings() async throws {
        let suiteName = "SecurityInvariantTests.ChatGPTStatus.\(UUID().uuidString)"
        let userDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { userDefaults.removePersistentDomain(forName: suiteName) }

        let account = "SecurityInvariantTests.ChatGPTStatus.\(UUID().uuidString)"
        let repository = ChatGPTSessionRepository(userDefaults: userDefaults)

        try await repository.save(
            ChatGPTSession(
                sessionCookie: "__Secure-next-auth.session-token=synthetic-cookie-redaction-sentinel; cf_clearance=synthetic-cookie-redaction-sentinel",
                accessToken: "Bearer synthetic-access-token-redaction-sentinel"
            ),
            account: account
        )

        let status = await repository.validate(account: account)
        XCTAssertEqual(status.state, .available)
        XCTAssertNil(status.lastErrorCategory)

        let persistedDomain = userDefaults.persistentDomain(forName: suiteName) ?? [:]
        let persistedDiagnosticPayload = String(describing: persistedDomain)
        let persistedAppSettingsPayload = userDefaults.data(forKey: "app_settings")
            .flatMap { String(data: $0, encoding: .utf8) }

        XCTAssertNil(persistedAppSettingsPayload, "ChatGPT acquisition diagnostics must not be stored inside AppSettings persistence.")
        assertNoChatGPTCredentialDisclosure(in: [String(describing: status), status.debugDescription, persistedDiagnosticPayload])

        try await repository.clear(account: account)
    }

    func test_chatGPTInvalidAcquisitionDiagnosticsPersistOnlyFailureCategory() async throws {
        let suiteName = "SecurityInvariantTests.ChatGPTInvalidStatus.\(UUID().uuidString)"
        let userDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { userDefaults.removePersistentDomain(forName: suiteName) }

        let account = "SecurityInvariantTests.ChatGPTInvalidStatus.\(UUID().uuidString)"
        let repository = ChatGPTSessionRepository(userDefaults: userDefaults)
        do {
            try await repository.save(
                ChatGPTSession(
                    sessionCookie: "   ",
                    accessToken: "Bearer synthetic-access-token-redaction-sentinel"
                ),
                account: account
            )
            XCTFail("Expected blank ChatGPT session cookie to be rejected")
        } catch ChatGPTSessionRepositoryError.invalidSessionCookie {
            // Expected.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let status = await repository.validate(account: account)
        XCTAssertEqual(status.state, .invalid)
        XCTAssertEqual(status.lastErrorCategory, .invalidSessionCookie)

        let persistedDomain = userDefaults.persistentDomain(forName: suiteName) ?? [:]
        assertNoChatGPTCredentialDisclosure(in: [String(describing: status), status.debugDescription, String(describing: persistedDomain)])
    }

    func test_geminiAcquisitionStatusPersistenceIsSanitizedAndSeparateFromAppSettings() async throws {
        let suiteName = "SecurityInvariantTests.GeminiStatus.\(UUID().uuidString)"
        let userDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { userDefaults.removePersistentDomain(forName: suiteName) }

        let account = "SecurityInvariantTests.GeminiStatus.\(UUID().uuidString)"
        let repository = GeminiAPIKeyRepository(userDefaults: userDefaults)

        try await repository.save(try GeminiAPIKey("gemini-api-key-redaction-sentinel"), account: account)

        let status = await repository.validate(account: account)
        XCTAssertEqual(status.state, .available)
        XCTAssertNil(status.lastErrorCategory)

        let persistedDomain = userDefaults.persistentDomain(forName: suiteName) ?? [:]
        let persistedDiagnosticPayload = String(describing: persistedDomain)
        let persistedAppSettingsPayload = userDefaults.data(forKey: "app_settings")
            .flatMap { String(data: $0, encoding: .utf8) }

        XCTAssertNil(persistedAppSettingsPayload, "Gemini acquisition diagnostics must not be stored inside AppSettings persistence.")
        assertNoCredentialDisclosure(in: [String(describing: status), status.debugDescription, persistedDiagnosticPayload])

        try await repository.clear(account: account)
    }

    func test_userFacingGeminiErrorDescriptionsDoNotDiscloseCredentialShapedFragments() {
        let errors: [LocalizedError] = [
            GeminiUsageError.missingAPIKey,
            GeminiUsageError.invalidAPIKey,
            GeminiUsageError.quotaUnavailable,
            GeminiUsageError.invalidResponse,
            GeminiUsageError.httpError(statusCode: 403),
            GeminiUsageError.networkUnavailable
        ]

        assertNoCredentialDisclosure(in: errors.map { $0.localizedDescription })
    }

    func test_aggregateQuotaSnapshotContainsOnlyNormalizedQuotaFields() throws {
        let usage = UsageData(
            sessionUsage: UsageLimit(utilization: 42, resetAt: .now),
            weeklyUsage: UsageLimit(utilization: 10, resetAt: .now),
            sonnetUsage: nil,
            lastUpdated: .now
        )
        let snapshot = AggregateQuotaSnapshot(
            generatedAt: .now,
            primaryUsage: usage,
            claudeAccounts: [ClaudeAccountQuotaSnapshot(id: "account", label: "Claude", isPrimary: true, state: .error, usage: usage)],
            chatGPT: ChatGPTQuotaSnapshot(label: "ChatGPT", state: .error, lastUpdated: nil, rows: []),
            gemini: GeminiQuotaSnapshot(label: "Gemini", state: .unavailable, quota: nil)
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let payload = try XCTUnwrap(String(data: encoder.encode(snapshot), encoding: .utf8))

        for forbiddenField in ["credential", "session_key", "session_cookie", "access_token", "error_message", "error_description", "raw_response"] {
            XCTAssertFalse(payload.contains(forbiddenField), "Aggregate snapshot must not expose \(forbiddenField).")
        }
    }

    /// D-07: the broker `status` tool discloses only labels, percentages, ISO
    /// timestamps and candidate/instance ids — never keychain account names,
    /// session keys, or cookie fragments, even with a realistic ClaudeAccount
    /// label and organization-shaped id flowing through the oracle block.
    func test_brokerStatusPayload_containsOnlyWhitelistedFieldsAndNoCredentialMaterial() throws {
        let status = BrokerStatus(
            running: true,
            port: 4123,
            oracle: BrokerStatus.OracleFreshness(
                present: true,
                stale: false,
                ageSeconds: 12,
                accounts: [
                    BrokerStatus.AccountFreshness(
                        id: "org-00000000-0000-0000-0000-000000000001",
                        label: "Claude (second account)",
                        state: "fresh"
                    ),
                ]
            ),
            cooldowns: [
                BrokerStatus.CooldownEntry(key: "t3:claude_secondary/claude-fable-5", availableAt: .now),
            ],
            t3: [
                BrokerStatus.RouteHealth(instanceId: "claude_secondary", reachable: true, why: "http 200"),
            ],
            roles: ["planning", "execution"],
            recentPicksCount: 3,
            pricing: BrokerPricingStatus(
                enabled: true, historyDays: 3, historySufficient: true,
                roles: [.init(role: "standard", decisionsPerHourMilli: 1000)],
                pools: [.init(pool: "claude:account-a:weekly", label: "Account A weekly",
                    usedBp: 2000, capBp: 8500, headroomBp: 6500,
                    resetAt: Date(timeIntervalSince1970: 1_700_000_000), secondsToReset: 3600,
                    forecast: .init(state: "ok", rateMilli: 1000, windowDecisions: 10,
                        ledgerDecisions: 10, decisionsUntilReset: 1, demandBp: 200), price: 75, priceLevel: 0)]
            )
        )

        let payload = try status.jsonString()
        assertNoCredentialDisclosure(in: [payload])
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any])
        let pricing = try XCTUnwrap(root["pricing"] as? [String: Any])
        XCTAssertEqual(Set(pricing.keys), Set(["enabled", "historyDays", "historySufficient", "roles", "pools"]))
        let roles = try XCTUnwrap(pricing["roles"] as? [[String: Any]])
        XCTAssertEqual(Set(try XCTUnwrap(roles.first).keys), Set(["role", "decisionsPerHourMilli"]))
        let pools = try XCTUnwrap(pricing["pools"] as? [[String: Any]])
        let pool = try XCTUnwrap(pools.first)
        XCTAssertEqual(Set(pool.keys), Set(["pool", "label", "usedBp", "capBp", "headroomBp", "resetAt",
                                           "secondsToReset", "forecast", "price", "priceLevel"]))
        let forecast = try XCTUnwrap(pool["forecast"] as? [String: Any])
        XCTAssertEqual(Set(forecast.keys), Set(["state", "rateMilli", "windowDecisions", "ledgerDecisions",
                                               "decisionsUntilReset", "demandBp"]))
        XCTAssertEqual(pool["resetAt"] as? String, "2023-11-14T22:13:20Z")
    }

    func test_brokerPricingSources_referenceNoNetworkingOrRefresh() throws {
        for name in ["Pinemeter/Services/Broker/BrokerPoolPricing.swift",
                     "Pinemeter/Services/Broker/BrokerDemandForecast.swift",
                     "Pinemeter/Models/BrokerScoring.swift",
                     "Pinemeter/Services/Broker/BrokerScoringEngine.swift"] {
            let source = try sourceContents(relativePath: name)
            let code = source.split(separator: "\n").map {
                String($0.components(separatedBy: "//").first ?? "")
            }.joined(separator: "\n")
            for forbidden in ["URLSession", "URLRequest", "Process(", "FileManager", "Data(contentsOf:", "refreshIfAllowed"] {
                XCTAssertFalse(code.contains(forbidden), "\(name) references \(forbidden)")
            }
        }
    }

    /// D-07: the broker `pick` tool's decision JSON — including the full
    /// candidatesTried audit trail and reason strings — discloses only
    /// labels, percentages, ISO timestamps and candidate ids.
    func test_brokerPickDecisionPayload_containsOnlyWhitelistedFieldsAndNoCredentialMaterial() throws {
        let decision = BrokerDecision(
            role: "planning",
            caller: "claude-code",
            model: "t3:claude_secondary/claude-fable-5",
            route: .t3,
            agentModel: nil,
            invocation: .t3Dispatch(model: "claude-fable-5", instanceId: "claude_secondary"),
            reason: "t3:claude_secondary/claude-fable-5 account \"Claude (second account)\" weekly 42% < 85% ok",
            source: .policy,
            oracle: BrokerOracleBlock(
                present: true, stale: false, ageSeconds: 12, session: 10, weekly: 42, sonnet: nil, fable: nil
            ),
            degraded: false,
            candidatesTried: [
                BrokerCandidateTried(
                    candidate: "native/claude-fable-5",
                    available: false,
                    why: "native weekly 91% >= 85%"
                ),
                BrokerCandidateTried(
                    candidate: "t3:claude_secondary/claude-fable-5",
                    available: true,
                    why: "t3:claude_secondary/claude-fable-5 account \"Claude (second account)\" weekly 42% < 85% ok"
                ),
            ]
        )

        let payload = try decision.jsonString()
        assertNoCredentialDisclosure(in: [payload])
    }

    /// D-07: the hand-rolled broker HTTP parser must never log request bodies
    /// — a request line/status/method log is fine, the body variable itself
    /// (which can carry a `pick`/`down` tool call's arguments) must not be.
    func test_loopbackHTTPServerDoesNotLogRequestBodies() throws {
        let source = try sourceContents(relativePath: "Pinemeter/Services/Broker/LoopbackHTTPServer.swift")

        let loggerLines = source
            .split(separator: "\n", omittingEmptySubsequences: false)
            .filter { $0.contains("logger.") }
        for loggerLine in loggerLines {
            XCTAssertFalse(
                loggerLine.contains("body"),
                "LoopbackHTTPServer must never log a request body: \(loggerLine)"
            )
        }
    }

    func test_webViewNetworkServiceDoesNotLogResponseBodies() throws {
        let source = try sourceContents(relativePath: "Pinemeter/Services/WebViewNetworkService.swift")

        for prohibitedPattern in ["responseBody", "\\nResponse:", "String(data: data"] {
            XCTAssertFalse(
                source.contains(prohibitedPattern),
                "WebViewNetworkService must not construct or log response bodies: \(prohibitedPattern)"
            )
        }
        XCTAssertTrue(source.contains("bytes=\\(data.count"))
    }

    func test_settingsRepositoryDoesNotReferenceCredentialStateOrCredentialMaterial() throws {
        let source = try sourceContents(relativePath: "Pinemeter/Repositories/SettingsRepository.swift")
        let forbiddenRepositoryFragments = [
            "CredentialState",
            "ProviderCredentialStatus",
            "CredentialStatusService",
            "sessionKey",
            "sessionCookie",
            "accessToken",
            "Bearer",
            "Cookie",
            "__Secure-next-auth",
            "sk-ant-"
        ]

        for forbiddenFragment in forbiddenRepositoryFragments {
            XCTAssertFalse(
                source.contains(forbiddenFragment),
                "SettingsRepository must remain free of credential state and credential material: \(forbiddenFragment)"
            )
        }
    }

    func test_settingsViewDoesNotOfferManualCredentialEntry() throws {
        let source = try sourceContents(relativePath: "Pinemeter/Views/Settings/SettingsView.swift")
        let forbiddenSettingsFragments = [
            "TextField(\"sk-ant-",
            "__Secure-next-auth.session-token",
            "chatGPTSessionTokenPart",
            "chatGPTFullCookieHeader",
            "paste your Claude session",
            "Paste a ChatGPT session cookie",
            "validateAndSaveChatGPTSessionCookie"
        ]

        for forbiddenFragment in forbiddenSettingsFragments {
            XCTAssertFalse(
                source.contains(forbiddenFragment),
                "Settings must use browser/provider credential actions instead of manual credential entry: \(forbiddenFragment)"
            )
        }

        // Cookie-scan providers (Claude/ChatGPT) stay scan-only. Gemini is the
        // sole deliberate exception: its Google AI Studio API key has no browser
        // cookie to scan, so exactly one SecureField (the Gemini key) is allowed.
        let secureFieldCount = source.components(separatedBy: "SecureField(").count - 1
        XCTAssertEqual(secureFieldCount, 1)
        XCTAssertTrue(source.contains("SecureField(\"API key\", text: $geminiAPIKeyDraft)"))
    }

    func test_setupWizardUsesOpenBrowserScan() throws {
        let setupSource = try sourceContents(relativePath: "Pinemeter/Views/Setup/SetupWizardView.swift")
        let importSource = try sourceContents(relativePath: "Pinemeter/Services/Protocols/SessionKeyImportServiceProtocol.swift")

        XCTAssertTrue(setupSource.contains("scanOpenBrowsers"))
        XCTAssertTrue(importSource.contains("scanTargets"))
        XCTAssertTrue(importSource.contains("Chrome"))
        XCTAssertTrue(importSource.contains("Safari"))
        XCTAssertTrue(importSource.contains("Firefox"))
        XCTAssertFalse(setupSource.contains("Open Claude Sign In"))
        XCTAssertFalse(setupSource.contains("Open ChatGPT Sign In"))
        XCTAssertFalse(setupSource.contains("Import Claude from"))
        XCTAssertFalse(setupSource.contains("Import ChatGPT from"))
    }

    func test_userFacingAppErrorDescriptionsDoNotDiscloseCredentialShapedFragments() {
        let errors: [LocalizedError] = [
            AppError.noSessionKey,
            AppError.networkError(.authenticationFailed),
            AppError.networkError(.httpError(statusCode: 401)),
            AppError.networkError(.decodingFailed(underlyingError: SyntheticCredentialError())),
            AppError.keychainError(.saveFailed(OSStatus: -34018)),
            AppError.keychainError(.updateFailed(OSStatus: -50)),
            AppError.sessionKeyInvalid,
            AppError.apiResponseInvalid,
            AppError.organizationNotFound,
            AppError.cacheCorrupted
        ]

        assertNoCredentialDisclosure(in: errors.map { $0.localizedDescription })
    }

    func test_userFacingChatGPTErrorDescriptionsDoNotDiscloseCredentialShapedFragments() {
        let errors: [LocalizedError] = [
            ChatGPTUsageError.missingSessionCookie,
            ChatGPTUsageError.invalidSessionCookie,
            ChatGPTUsageError.invalidResponse,
            ChatGPTUsageError.httpError(statusCode: 403),
            ChatGPTUsageError.networkUnavailable,
            ChatGPTUsageError.secureStorageUnavailable
        ]

        assertNoCredentialDisclosure(in: errors.map { $0.localizedDescription })
    }

    func test_userFacingNetworkAndKeychainDescriptionsDoNotDiscloseCredentialShapedFragments() {
        let errors: [LocalizedError] = [
            NetworkError.invalidURL,
            NetworkError.invalidResponse,
            NetworkError.authenticationFailed,
            NetworkError.rateLimitExceeded,
            NetworkError.httpError(statusCode: 500),
            NetworkError.decodingFailed(underlyingError: SyntheticCredentialError()),
            NetworkError.networkUnavailable,
            NetworkError.timeout,
            KeychainError.saveFailed(OSStatus: -34018),
            KeychainError.notFound,
            KeychainError.updateFailed(OSStatus: -50),
            KeychainError.deleteFailed(OSStatus: -25300)
        ]

        assertNoCredentialDisclosure(in: errors.map { $0.localizedDescription })
    }

    func test_keychainServiceIdentifierIsThePineitCredentialInvariant() throws {
        let source = try sourceContents(relativePath: "Pinemeter/Repositories/KeychainRepository.swift")

        XCTAssertTrue(
            source.contains("ca.pineit.pinemeter.sessionkey"),
            "The Keychain service identifier is a credential invariant. Renaming it orphans every stored Claude session key."
        )
        XCTAssertFalse(
            source.contains("com.claudemeter"),
            "Legacy ClaudeMeter credential identifiers were deliberately retired; do not reintroduce them."
        )
    }

    /// The Claude session key is injected as a WebView cookie on every
    /// request. A persistent data store writes that credential to disk in
    /// WebKit's cookie jar, outside the Keychain, where nothing purges it on
    /// disconnect. Keychain must remain the only at-rest home for it.
    func test_webViewSessionCookieStoreIsNonPersistent() throws {
        let source = try sourceContents(relativePath: "Pinemeter/Services/WebViewNetworkService.swift")

        XCTAssertTrue(
            source.contains("WKWebsiteDataStore.nonPersistent()"),
            "The WebView must use a non-persistent data store so the injected sessionKey cookie never reaches disk."
        )
        XCTAssertFalse(
            source.contains("config.websiteDataStore = WKWebsiteDataStore.default()"),
            "Assigning the persistent default store to the WebView config writes the sessionKey cookie to disk."
        )
        XCTAssertTrue(
            source.contains("purgeLegacyPersistentSessionKeyCookie"),
            "Installs upgrading from a persistent-store build need their on-disk sessionKey cookie purged."
        )
    }

    func test_keychainAccessGroupIsThePineitCredentialInvariant() throws {
        let source = try sourceContents(relativePath: "Pinemeter/Resources/Pinemeter.entitlements")

        XCTAssertTrue(
            source.contains("$(AppIdentifierPrefix)ca.pineit.Pinemeter"),
            "The Keychain access group is a credential invariant. Renaming it orphans every stored credential."
        )
        XCTAssertFalse(
            source.contains("com.claudemeter"),
            "Legacy ClaudeMeter access groups were deliberately retired; do not reintroduce them."
        )
    }

    func test_signedPinemeterBuildsUseDeveloperIDIdentityForClaudeKeychainRepair() throws {
        // The exact signing identity and team are pinned by the private
        // release pipeline, not by unit tests, so the public repo builds with
        // any Developer ID. This test only guards against ad-hoc defaults.
        let project = try sourceContents(relativePath: "Pinemeter.xcodeproj/project.pbxproj")

        XCTAssertTrue(
            project.contains("CODE_SIGN_STYLE = Manual;"),
            "Signed Pinemeter builds must use an explicit identity so Claude Keychain repair runs under a stable trusted app identity."
        )
        XCTAssertTrue(
            project.contains("CODE_SIGN_IDENTITY = \"Developer ID Application"),
            "Claude Keychain repair depends on re-saving credentials under a Developer ID signed app identity, not an ad-hoc or local identity."
        )
        XCTAssertFalse(
            project.contains("CODE_SIGN_IDENTITY = \"-\";"),
            "Ad-hoc signing must not be the project default for builds that exercise Claude Keychain repair."
        )
    }

    func test_claudeSessionRepairKeepsLegacyServiceIdentifierAndAvoidsAccessGroupRewrite() throws {
        let source = try sourceContents(relativePath: "Pinemeter/Repositories/KeychainRepository.swift")
        let repairBody = try XCTUnwrap(
            source.range(of: "func repairClaudeSessionKey")
                .flatMap { startRange in
                    source.range(of: "    /// Retrieve session key from Keychain", range: startRange.lowerBound..<source.endIndex)
                        .map { endRange in String(source[startRange.lowerBound..<endRange.lowerBound]) }
                }
        )

        XCTAssertTrue(
            repairBody.contains("kSecAttrService as String: serviceName"),
            "Claude credential repair must re-save under the existing legacy service identifier so old prompt-triggering items remain repairable."
        )
        XCTAssertFalse(
            repairBody.contains("kSecAttrAccessGroup"),
            "Repair must not rewrite credentials into a new hard-coded access group; the signed app identity and entitlements should scope access."
        )
        XCTAssertFalse(
            repairBody.contains("SecItemDelete"),
            "Repair must not delete broad Keychain state while recovering from an ad-hoc-to-official signing prompt path."
        )
    }

    func test_credentialLifecycleSourcesKeepSyntheticCredentialMaterialOutOfDiagnostics() throws {
        let lifecycleSources = [
            try sourceContents(relativePath: "Pinemeter/App/AppModel.swift"),
            try sourceContents(relativePath: "Pinemeter/Services/ChatGPTUsageService.swift"),
            try sourceContents(relativePath: "Pinemeter/Repositories/KeychainRepository.swift")
        ].joined(separator: "\n")
        let syntheticCredentialFragments = [
            "synthetic-chatgpt-session-cookie",
            "sk-ant-test-session-key",
            "Bearer synthetic-access-token"
        ]

        for forbiddenFragment in syntheticCredentialFragments {
            XCTAssertFalse(
                lifecycleSources.contains(forbiddenFragment),
                "Credential lifecycle code must not bake credential-shaped test material into diagnostics: \(forbiddenFragment)"
            )
        }
    }

    func test_providerCredentialResetSourcesStayScopedToSafeRepositoryBoundaries() throws {
        let appModelSource = try sourceContents(relativePath: "Pinemeter/App/AppModel.swift")
        let settingsSource = try sourceContents(relativePath: "Pinemeter/Views/Settings/SettingsView.swift")
        let setupSource = try sourceContents(relativePath: "Pinemeter/Views/Setup/SetupWizardView.swift")

        XCTAssertTrue(
            appModelSource.contains("case (.claude, .clear):\n            try await clearSessionKey()"),
            "Claude reset must stay routed through AppModel.clearSessionKey so automated checks can use synthetic repository accounts."
        )
        XCTAssertTrue(
            appModelSource.contains("case (.chatGPT, .clear):\n            try await clearChatGPTSessionCookie()"),
            "ChatGPT reset must stay routed through AppModel.clearChatGPTSessionCookie so automated checks never delete unrelated credentials."
        )

        let claudeResetBody = try functionBody(
            named: "clearSessionKey",
            in: appModelSource,
            endingBefore: "    // MARK: - Notifications"
        )
        XCTAssertTrue(
            claudeResetBody.contains("try await keychainRepository.delete(account: \"default\")"),
            "Claude reset should delete only the app's selected Claude account through the repository abstraction."
        )
        XCTAssertFalse(
            claudeResetBody.contains("SecItemDelete"),
            "Claude reset tests must not rely on broad Keychain deletion APIs."
        )

        let chatGPTResetBody = try functionBody(
            named: "clearChatGPTSessionCookie",
            in: appModelSource,
            endingBefore: "    // MARK: - Session Key"
        )
        XCTAssertTrue(
            chatGPTResetBody.contains("try await chatGPTSessionRepository.clear(account: ChatGPTAccount.primaryKeychainAccount)"),
            "ChatGPT reset should delete only the app's selected ChatGPT account through the repository abstraction."
        )
        XCTAssertFalse(
            chatGPTResetBody.contains("keychainRepository.delete"),
            "ChatGPT reset must not delete Claude session key state."
        )
        XCTAssertFalse(
            chatGPTResetBody.contains("SecItemDelete"),
            "ChatGPT reset tests must not rely on broad Keychain deletion APIs."
        )

        for uiSource in [settingsSource, setupSource] {
            XCTAssertFalse(uiSource.contains("keychainRepository.delete"))
            XCTAssertFalse(uiSource.contains("chatGPTSessionRepository.clear"))
            XCTAssertFalse(uiSource.contains("SecItemDelete"))
            XCTAssertFalse(uiSource.contains("removePersistentDomain"))
        }
    }

    func test_networkServiceDiagnosticsDoNotLogResponseBodiesOrCredentialFragments() throws {
        let testFile = URL(fileURLWithPath: #filePath)
        let repositoryRoot = testFile.deletingLastPathComponent().deletingLastPathComponent()
        let networkServiceURL = repositoryRoot
            .appendingPathComponent("Pinemeter")
            .appendingPathComponent("Services")
            .appendingPathComponent("NetworkService.swift")
        let source = try String(contentsOf: networkServiceURL, encoding: .utf8)

        let prohibitedBodyLoggingPatterns = [
            "responseBody",
            "Response:",
            "String(data: data"
        ]

        for prohibitedPattern in prohibitedBodyLoggingPatterns {
            XCTAssertFalse(
                source.contains(prohibitedPattern),
                "NetworkService diagnostics must not log or construct response bodies: \(prohibitedPattern)"
            )
        }

        let diagnosticLines = source
            .split(separator: "\n", omittingEmptySubsequences: false)
            .filter { $0.contains("logger.") }
        let prohibitedDiagnosticFragments = [
            "Cookie:",
            "sessionKey",
            "Bearer",
            "responseBody"
        ]

        for diagnosticLine in diagnosticLines {
            for prohibitedFragment in prohibitedDiagnosticFragments {
                XCTAssertFalse(
                    diagnosticLine.contains(prohibitedFragment),
                    "NetworkService diagnostic logs must not include credential-shaped fragments or response bodies: \(prohibitedFragment)"
                )
            }
        }
    }

    // MARK: - T3 discovery trust boundary (260814-pz4, T-pz4-01/02/03)

    func test_t3InstanceDiscoveryServiceSource_neverReferencesCredentialBearingT3Paths() throws {
        let source = try sourceContents(relativePath: "Pinemeter/Services/Broker/T3InstanceDiscoveryService.swift")
        for prohibited in prohibitedT3CredentialPathLiterals {
            XCTAssertFalse(
                source.contains(prohibited),
                "T3InstanceDiscoveryService must never reference a credential-bearing T3 path: \(prohibited)"
            )
        }
    }

    func test_t3InstanceDiscoveryServiceSource_loggerLinesCarryOnlyCountsNeverDecodedContents() throws {
        let source = try sourceContents(relativePath: "Pinemeter/Services/Broker/T3InstanceDiscoveryService.swift")
        let loggerLines = source
            .split(separator: "\n", omittingEmptySubsequences: false)
            .filter { $0.contains("logger.") }

        XCTAssertFalse(loggerLines.isEmpty, "expected at least one logger call to audit")

        let prohibitedInterpolationFragments = [
            "instanceId", "displayName", "driver", "auth", "email",
            "checkedAt", "modelSlugs", "discovered.", "raw.", "\\(url"
        ]
        for line in loggerLines {
            for fragment in prohibitedInterpolationFragments {
                XCTAssertFalse(
                    line.contains(fragment),
                    "T3 discovery logger lines must carry only counts, never decoded file contents: \(fragment) in '\(line)'"
                )
            }
        }
    }

    func test_discoverySlugCharsetIsDistinctFromInstanceIdentifiers() throws {
        XCTAssertTrue(T3InstanceConfig.isValidModelSlug("lab/qwen-27b"))
        XCTAssertTrue(T3InstanceConfig.isValidModelSlug("lab/qwen:27b"))
        XCTAssertFalse(T3InstanceConfig.isValidId("a/b"))
        XCTAssertFalse(T3InstanceConfig.isValidId("a:b"))
        let source = try sourceContents(relativePath: "Pinemeter/Services/Broker/T3InstanceDiscoveryService.swift")
        XCTAssertTrue(source.contains("T3InstanceConfig.isValidModelSlug($0)"))
        XCTAssertFalse(source.contains("localRoutes ="))
        XCTAssertFalse(source.contains("residency ="))
    }

    func test_t3InstanceDiscoveryServiceSource_neverReferencesProviderInstances() throws {
        let source = try sourceContents(relativePath: "Pinemeter/Services/Broker/T3InstanceDiscoveryService.swift")
        XCTAssertFalse(
            source.contains("providerInstances"),
            "discovery must never swap its enumeration source for settings.json's providerInstances, which carries a server password"
        )
    }

    // MARK: - T3 dispatch trust boundary (Phase 10, D-03)

    func test_t3DispatchClientSource_namesNoCredentialBearingT3Path() throws {
        let sources = [
            try sourceContents(relativePath: "Pinemeter/Services/Broker/T3DispatchClient.swift"),
            try sourceContents(relativePath: "Pinemeter/App/T3DispatchController.swift"),
        ]
        let prohibited = prohibitedT3CredentialPathLiterals + ["providerInstances", "caches"]

        for source in sources {
            let lowercaseSource = source.lowercased()
            for literal in prohibited {
                XCTAssertFalse(
                    lowercaseSource.contains(literal.lowercased()),
                    "T3 dispatch must never reference credential-bearing T3 storage: \(literal)"
                )
            }
        }
    }

    func test_t3DispatchClientSource_loggerLinesCarryNoCredentialOrResponseMaterial() throws {
        let source = try sourceContents(relativePath: "Pinemeter/Services/Broker/T3DispatchClient.swift")
        let loggerLines = source
            .split(separator: "\n", omittingEmptySubsequences: false)
            .filter { $0.contains("logger.") }
        let prohibitedFragments = [
            "token", "authorization", "bearer", "pairing", "subject_token",
            "header", "string(data:", "responsebody", "body",
        ]

        XCTAssertFalse(loggerLines.isEmpty, "expected at least one logger call to audit")
        for line in loggerLines {
            let lowercaseLine = line.lowercased()
            for fragment in prohibitedFragments {
                XCTAssertFalse(
                    lowercaseLine.contains(fragment),
                    "T3 dispatch logs must not carry credential or response material: \(fragment) in '\(line)'"
                )
            }
        }
    }

    func test_t3DispatchClientSource_keepsLoopbackGateAndAvoidsSharedURLSession() throws {
        let source = try sourceContents(relativePath: "Pinemeter/Services/Broker/T3DispatchClient.swift")

        XCTAssertTrue(source.contains("T3LivenessChecker.isValidLoopbackOrigin"))
        XCTAssertFalse(source.contains("URLSession.shared"))
    }

    func test_t3BoundedResponseLoaderSource_locksCancellationAndCompletionState() throws {
        let source = try sourceContents(relativePath: "Pinemeter/Services/Broker/T3DispatchClient.swift")
        let loader = try XCTUnwrap(source.range(of: "private final class T3BoundedResponseLoader"))
        let loaderSource = String(source[loader.lowerBound...])

        for synchronizedFragment in [
            "private let lock = NSLock()",
            "lock.lock()\n                guard !isCancelled",
            "self.continuation = continuation\n                self.session = session\n                self.task = task\n                lock.unlock()",
            "lock.lock()\n        isCancelled = true",
            "lock.lock()\n        guard let continuation",
            "self.continuation = nil\n        task = nil\n        let session = self.session\n        self.session = nil\n        lock.unlock()",
        ] {
            XCTAssertTrue(
                loaderSource.contains(synchronizedFragment),
                "T3 loader state must remain lock-protected: \(synchronizedFragment)"
            )
        }
    }

    func test_t3DispatchClientSource_appTreeLaunchesNoSubprocess() throws {
        let testFile = URL(fileURLWithPath: #filePath)
        let appRoot = testFile
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Pinemeter", isDirectory: true)
        let enumerator = try XCTUnwrap(
            FileManager.default.enumerator(at: appRoot, includingPropertiesForKeys: nil)
        )

        // Reviewed subprocess launches, by path relative to the app root. The
        // SSH push transport (Phase 14) runs `ssh` by design, and the Claude
        // Code credential reader (Phase 19, D-02) runs
        // `/usr/bin/security find-generic-password` by design. The manual
        // Antigravity quota reader runs a fixed read-only CLI command.
        // Nothing on the T3 dispatch path may join this list.
        let allowed: Set<String> = [
            "Services/AntigravityQuotaService.swift",
            "Services/Broker/RemoteSSHTransport.swift",
            "Services/ClaudeCodeLoginReader.swift",
        ]
        var sawAllowed = Set<String>()

        // Resolve symlinks on both sides: CI checkouts live under /var, which the
        // enumerator reports as /private/var.
        let rootPath = appRoot.resolvingSymlinksInPath().path

        for case let sourceURL as URL in enumerator where sourceURL.pathExtension == "swift" {
            let sourcePath = sourceURL.resolvingSymlinksInPath().path
            XCTAssertTrue(sourcePath.hasPrefix(rootPath + "/"), "Unexpected path \(sourcePath)")
            let relative = String(sourcePath.dropFirst(rootPath.count + 1))
            if allowed.contains(relative) {
                sawAllowed.insert(relative)
                continue
            }
            let source = try String(contentsOf: sourceURL, encoding: .utf8)
            XCTAssertFalse(source.contains("Process("), "Subprocess launch found in \(sourceURL.path)")
            XCTAssertFalse(source.contains("NSTask"), "Subprocess launch found in \(sourceURL.path)")
        }
        XCTAssertEqual(sawAllowed, allowed, "An allowlisted file moved; review the allowlist")
        XCTAssertFalse(allowed.contains { $0.contains("T3Dispatch") || $0.contains("T3AppLauncher") })
    }

    func test_antigravityQuotaReaderSource_limitsTheReviewedSubprocess() throws {
        let source = try sourceContents(relativePath: "Pinemeter/Services/AntigravityQuotaService.swift")
        let launchContract = [
            ("let home = FileManager.default.homeDirectoryForCurrentUser", "let home ="),
            (#"let executable = home.appendingPathComponent(".local/bin/agy")"#, "let executable ="),
            ("let data = try await runUsage(executable: executable, home: home)", "await runUsage("),
            ("let process = Process()", "Process("),
            ("process.executableURL = executable", "process.executableURL"),
            (#"process.arguments = ["--log-file", "/dev/null", "usage", "--json"]"#, "process.arguments"),
            (#"process.currentDirectoryURL = URL(fileURLWithPath: "/", isDirectory: true)"#, "process.currentDirectoryURL"),
            (#"process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]"#, "process.environment"),
            ("process.standardInput = FileHandle.nullDevice", "process.standardInput"),
            ("process.standardOutput = pipe", "process.standardOutput"),
            ("process.standardError = FileHandle.nullDevice", "process.standardError"),
            ("try process.run()", ".run("),
            ("private let maxOutputBytes = 128 * 1_024", "let maxOutputBytes ="),
            ("guard fcntl(descriptor, F_SETFL, O_NONBLOCK) != -1 else { throw AntigravityQuotaError.unavailable }", "fcntl("),
            ("let deadline = clock.now.advanced(by: .seconds(10))", "let deadline ="),
            ("guard clock.now < deadline else { throw AntigravityQuotaError.unavailable }", "clock.now < deadline"),
            ("guard count <= maxOutputBytes - data.count else { throw AntigravityQuotaError.invalidResponse }", "count <= maxOutputBytes"),
            ("kill(process.processIdentifier, SIGKILL)", "kill("),
        ]
        let forbiddenLaunches = ["NSTask", "posix_spawn", "popen(", "execve(", "system("]
        func satisfiesContract(_ candidate: String) -> Bool {
            let lines = Set(candidate.split(separator: "\n").map {
                $0.trimmingCharacters(in: .whitespaces)
            })
            return launchContract.allSatisfy { line, marker in
                lines.contains(line) && candidate.components(separatedBy: marker).count == 2
            } && forbiddenLaunches.allSatisfy { !candidate.contains($0) }
        }

        XCTAssertTrue(satisfiesContract(source), "Review any change to the fixed quota CLI invocation and its bounds")
        let regressions = [
            (#".local/bin/agy"#, "/bin/sh"),
            (#"["--log-file", "/dev/null", "usage", "--json"]"#, "userArguments"),
            (#"["HOME": home.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]"#, "ProcessInfo.processInfo.environment"),
            ("try process.run()", "try process.run()\ntry secondProcess.run()"),
            ("try process.run()", "try process.run()\nposix_spawn(...)"),
            ("clock.now < deadline", "true"),
            ("count <= maxOutputBytes - data.count", "true"),
            ("kill(process.processIdentifier, SIGKILL)", "_ = process.processIdentifier"),
        ]
        for (original, replacement) in regressions {
            let mutated = source.replacingOccurrences(of: original, with: replacement)
            XCTAssertNotEqual(mutated, source)
            XCTAssertFalse(satisfiesContract(mutated), "The launch invariant must reject \(replacement)")
        }
    }

    func test_claudeCodeLoginReaderSource_runsOnlySecurityFindGenericPasswordAndListsAttributesOnly() throws {
        let fullSource = try sourceContents(relativePath: "Pinemeter/Services/ClaudeCodeLoginReader.swift")
        let source = fullSource
            .components(separatedBy: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")

        XCTAssertEqual(
            source.components(separatedBy: "\"/usr/bin/security\"").count - 1,
            1,
            "The only executable this reader launches must be /usr/bin/security, named exactly once"
        )
        XCTAssertTrue(source.contains("\"find-generic-password\""))

        // D-02/D-07: this reader may only ever read one item's secret through
        // the exact argv proven above -- never add, delete, dump, or read raw
        // Keychain data, and never shell out to the `claude` or `codex` CLI
        // itself. Every literal below is written only in this test.
        let forbiddenLiterals = [
            "\"add-generic-password\"",
            "\"delete-generic-password\"",
            "\"-U\"",
            "\"-g\"",
            "dump-keychain",
            "kSecReturnData",
            "SecItemAdd",
            "SecItemUpdate",
            "SecItemDelete",
        ]
        for literal in forbiddenLiterals {
            XCTAssertFalse(source.contains(literal), "Forbidden literal \(literal) found in ClaudeCodeLoginReader.swift")
        }
        XCTAssertNil(source.range(of: #""[^"]*/claude""#, options: .regularExpression))
        XCTAssertNil(source.range(of: #""[^"]*/codex""#, options: .regularExpression))
    }

    /// Every file that reads a CLI tool's own login (plan 19-07, D-06/D-07).
    /// Comment-stripped source scans over this exact list guard against a
    /// later change that refreshes another tool's token, decodes its refresh
    /// material, or mutates the Keychain item/file a CLI tool itself owns.
    private static let cliCredentialSourceFiles = [
        "Pinemeter/Services/CodexCLILoginReader.swift",
        "Pinemeter/Services/ClaudeCodeLoginReader.swift",
        "Pinemeter/Services/ClaudeOAuthUsageService.swift",
        "Pinemeter/Services/ClaudeCodeOrganizationResolver.swift",
        "Pinemeter/Services/CLILoginService.swift",
        "Pinemeter/Services/LocalCLIFiles.swift",
        "Pinemeter/Models/CLILogin.swift",
    ]

    func test_cliCredentialSources_neverRefreshWriteOrDecodeRefreshMaterial() throws {
        // Written only in this test (D-06, D-07): a refresh/token-issuing
        // endpoint, grant_type, either spelling of the refresh-token field,
        // the Claude Code Keychain item's MCP OAuth block, every Keychain
        // mutation call, and every plain-file write call.
        let forbiddenFragments = [
            "oauth/token",
            "grant_type",
            "\"refresh_token\"",
            "refreshToken",
            "mcpOAuth",
            "SecItemAdd",
            "SecItemUpdate",
            "SecItemDelete",
            ".write(to:",
            "createFile(",
            "setAttributes(",
        ]

        for relativePath in Self.cliCredentialSourceFiles {
            let fullSource = try sourceContents(relativePath: relativePath)
            let strippedSource = fullSource
                .components(separatedBy: "\n")
                .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
                .joined(separator: "\n")

            for fragment in forbiddenFragments {
                XCTAssertFalse(
                    strippedSource.contains(fragment),
                    "\(relativePath) must never refresh, write, or decode refresh material: found \(fragment)"
                )
            }
        }
    }

    func test_cliCredentialSources_loggerLinesCarryNoTokenMaterial() throws {
        let forbiddenFragments = ["accessToken", "authorizationHeaderValue", "Bearer"]

        for relativePath in Self.cliCredentialSourceFiles {
            let fullSource = try sourceContents(relativePath: relativePath)
            let loggerLines = fullSource
                .components(separatedBy: "\n")
                .filter { $0.contains("logger.") || $0.contains("Logger(") }

            for line in loggerLines {
                for fragment in forbiddenFragments {
                    XCTAssertFalse(
                        line.contains(fragment),
                        "\(relativePath) logger line must carry no token material (\(fragment)): \(line)"
                    )
                }
            }
        }
    }

    func test_appSettingsWithCLIOriginAccountsEncodeNoCredentialMaterial() throws {
        var settings = AppSettings.default
        let organizationId = UUID(uuidString: "00000000-0000-0000-0000-0000000000e9")!
        settings.claudeAccounts = [
            ClaudeAccount(
                id: organizationId.uuidString.lowercased(),
                label: "Claude",
                organizationId: organizationId,
                keychainAccount: organizationId.uuidString.lowercased(),
                origin: .cliLogin
            ),
        ]
        settings.chatGPTAccounts = [
            ChatGPTAccount(
                id: "user-synthetic-9001",
                label: "ChatGPT",
                keychainAccount: "user-synthetic-9001",
                origin: .cliLogin
            ),
        ]

        let encoded = try JSONEncoder().encode(settings)
        let payload = try XCTUnwrap(String(data: encoded, encoding: .utf8))

        assertNoCredentialPersistenceFragments(in: payload)
    }

    func test_t3DispatchClientSource_settingsEncodingCarriesNoCredentialKeys() throws {
        let settings = BrokerInstructionDispatchSettings(
            harness: .t3,
            t3ProjectID: "project-1",
            t3ProjectTitle: "Project One",
            isAutomaticDispatchEnabled: true,
            lastDispatchedAt: Date(timeIntervalSince1970: 1_800_000_000),
            lastDispatchThreadID: "thread-1",
            lastAutomaticDispatchAt: Date(timeIntervalSince1970: 1_800_000_100),
            lastDispatchFailure: "synthetic failure"
        )
        let payload = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: Any]
        )

        XCTAssertEqual(Set(payload.keys), Set([
            "harness",
            "t3_project_id",
            "t3_project_title",
            "automatic_dispatch_enabled",
            "full_access_for_all_runs",
            "last_dispatched_at",
            "last_dispatch_thread_id",
            "last_automatic_dispatch_at",
            "last_dispatch_failure",
        ]))
    }

    func test_discoveredT3Instance_authBlockWithEmail_neverSurvivesDecodeReencode() throws {
        let json = """
        {
          "displayName": "Codex",
          "enabled": true,
          "installed": true,
          "status": "ready",
          "checkedAt": "2026-08-15T01:42:30.729Z",
          "instanceId": "codex",
          "driver": "codex",
          "auth": {
            "status": "authenticated",
            "type": "synthetic",
            "label": "Synthetic Subscription",
            "email": "synthetic-fixture-user@example-nonexistent.test"
          },
          "models": [{"slug": "gpt-5.6-sol", "name": "GPT-5.6 Sol"}]
        }
        """
        let decoded = try JSONDecoder().decode(DiscoveredT3Instance.self, from: Data(json.utf8))
        let reencoded = try JSONEncoder().encode(decoded)
        let reencodedText = try XCTUnwrap(String(data: reencoded, encoding: .utf8))

        XCTAssertFalse(reencodedText.contains("auth"))
        XCTAssertFalse(reencodedText.contains("email"))
        XCTAssertFalse(reencodedText.contains("synthetic-fixture-user"))
    }

    func test_brokerOutcomeRollup_storesOnlyCountsAndValidatedLabels() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("RollupSecurity-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let audit = BrokerAuditStore(storeDirectory: dir)
        let outcomes = BrokerOutcomeStore(storeDirectory: dir, now: { BrokerFixture.now })
        let service = BrokerService(policy: BrokerFixture.policy(roles: ["planning": ["native/claude-fable-5"]]),
                                    auditStore: audit, outcomeStore: outcomes, now: { BrokerFixture.now },
                                    idGenerator: { "rollup-security" })
        await service.updateOracleSnapshot(BrokerFixture.oracle())
        let decision = try await service.pick(role: "planning", caller: "claude-code")
        for value in [BrokerOutcomeDetail(servedModel: "model-AIzaFIXTURE"),
                      BrokerOutcomeDetail(harnessVersion: "cli/X-API-Key1")] {
            do {
                _ = try await service.reportLifecycle(.init(decisionID: decision.decisionID!, status: .completed), outcome: value)
                XCTFail("Credential marker accepted")
            } catch { XCTAssertEqual(error as? BrokerAuditStoreError, .invalidLifecycleReport) }
        }
        let result = try await service.reportLifecycle(.init(decisionID: decision.decisionID!, status: .completed,
                            threadID: "prompt-content-sentinel", sessionID: "message-content-sentinel", actualOutputTokens: 9),
                            outcome: .init(harnessVersion: "cli/1", servedModel: "model-v1", totalTokens: 9))
        XCTAssertEqual(result, .recorded)
        let payload = try String(contentsOf: dir.appendingPathComponent(BrokerOutcomeStore.fileName), encoding: .utf8)
        assertNoCredentialDisclosure(in: [payload])
        for marker in BrokerOutcomeText.credentialMarkers { XCTAssertFalse(payload.contains(marker)) }
        for forbidden in ["FIXTURE", "prompt-content-sentinel", "message-content-sentinel", "decision_id", "thread_id", "session_id", "failure_reason", "candidates_tried"] {
            XCTAssertFalse(payload.contains(forbidden))
        }
        let buckets = await outcomes.snapshot().buckets
        XCTAssertEqual(buckets.first?.picks, 1); XCTAssertEqual(buckets.first?.completed, 1)
    }

    func test_brokerAuditOutcome_refusesCredentialShapedTextAndKeepsCapsUnchanged() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("OutcomeSecurity-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = BrokerAuditStore(storeDirectory: directory)
        try await store.append(decision: phase8AuditDecision(decisionID: "outcome-security"), timestamp: BrokerFixture.now)
        for outcome in [BrokerOutcomeDetail(servedModel: "model-AIzaFIXTURE"),
                        BrokerOutcomeDetail(harnessVersion: "cli/X-API-Key1")] {
            do {
                _ = try await store.reportLifecycle(.init(decisionID: "outcome-security", status: .completed), outcome: outcome)
                XCTFail("Credential marker was accepted")
            } catch { XCTAssertEqual(error as? BrokerAuditStoreError, .invalidLifecycleReport) }
        }
        let result = try await store.reportLifecycle(.init(decisionID: "outcome-security", status: .completed),
                                                    outcome: .init(backupIndex: 0, harnessVersion: "cli/1",
                                                                   servedModel: "model-v1", totalTokens: 9))
        XCTAssertEqual(result, .recorded)
        let url = await store.resolvedStoreURL
        let payload = try String(contentsOf: url, encoding: .utf8)
        assertNoCredentialDisclosure(in: [payload])
        for marker in BrokerOutcomeText.credentialMarkers { XCTAssertFalse(payload.contains(marker)) }
        XCTAssertFalse(payload.contains("FIXTURE"))
        XCTAssertEqual(BrokerAuditStore.capacity, 500)
        XCTAssertEqual(BrokerAuditStore.blockCapacity, 100)
        XCTAssertEqual(BrokerAuditStore.maxFileBytes, 8 * 1024 * 1024)
    }

    func testPhase8SerializedStoresRespectSourceAndCorrelationBoundary() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("Phase8Security-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let sentinels = [
            "prompt-secret-sentinel",
            "message-secret-sentinel",
            "credential-secret-sentinel",
            "access-token-secret-sentinel",
            "transcript-path-secret-sentinel",
            "file-content-secret-sentinel",
            "fingerprint-secret-sentinel",
            "t3-source-session-secret-sentinel",
            "private-cache-secret-sentinel",
            "raw-request-object-secret-sentinel",
            "raw-error-object-secret-sentinel",
        ]
        let telemetryStore = UsageTelemetryStore(storeDirectory: directory)
        let service = T3UsageService(store: telemetryStore, adapter: { _ in
            T3UsageSummaryV3(
                contractVersion: 3,
                readAt: "2026-08-15T12:00:00Z",
                timeZone: "UTC",
                sinceDay: "2026-08-15",
                untilDay: "2026-08-15",
                buckets: [
                    .init(
                        day: "2026-08-15",
                        provider: .claude,
                        model: "claude-fable-5",
                        totals: .init(
                            uncachedInputTokens: 1,
                            cachedInputTokens: 2,
                            cacheCreationTokens: 3,
                            outputTokens: 4,
                            reasoningTokens: 4
                        ),
                        costUsd: 0.01,
                        cacheSavingsUsd: 0.02,
                        costSource: .providerReported,
                        records: 1,
                        unpricedRecords: 0,
                        sessions: 1
                    ),
                ],
                sources: [
                    .init(
                        fingerprint: .init(
                            hostId: sentinels[7],
                            provider: .claude,
                            resolvedHomePath: "/private/\(sentinels[4])/\(sentinels[8])",
                            volumeId: sentinels[6]
                        ),
                        status: .partial,
                        scannedFiles: 1,
                        skippedFiles: 0,
                        malformedRecords: 0,
                        distinctSessions: 1,
                        message: [sentinels[0], sentinels[1], sentinels[2], sentinels[3],
                                  sentinels[5], sentinels[9], sentinels[10]].joined(separator: " ")
                    ),
                ],
                pricing: .init(status: .fresh, source: "provider", fetchedAt: nil, knownModels: 1),
                scanDurationMs: 1
            )
        })
        _ = await service.refresh(
            instanceAvailability: .reachable,
            request: .init(sinceDay: "2026-08-15", untilDay: "2026-08-15", timeZone: "UTC")
        )
        try await telemetryStore.flush()

        let auditStore = BrokerAuditStore(storeDirectory: directory)
        let decisionID = "decision-security"
        try await auditStore.append(
            decision: phase8AuditDecision(decisionID: decisionID),
            timestamp: Date(timeIntervalSince1970: 1_786_800_000)
        )
        let threadID = "caller-thread-123"
        let sessionID = "caller-session-456"
        let opaqueFailureSentinels = [
            "opaque-Q7vK4pL9xR2mT8cW5zN1",
            TestConstants.githubShapedSentinel,
            TestConstants.slackShapedSentinel,
        ]
        let uncappedReason = "\u{0000}\n  " + opaqueFailureSentinels.joined(separator: " ") + "\u{0007}  "
        let expectedReason = try XCTUnwrap(BrokerLifecycleText.sanitizedFailureReason(uncappedReason))
        let persistedThreadID = try XCTUnwrap(BrokerLifecycleText.persistedIdentifier(threadID))
        let persistedSessionID = try XCTUnwrap(BrokerLifecycleText.persistedIdentifier(sessionID))
        let result = try await auditStore.reportLifecycle(
            BrokerLifecycleReport(
                decisionID: decisionID,
                status: .failed,
                threadID: threadID,
                sessionID: sessionID,
                failureReason: uncappedReason
            )
        )
        XCTAssertEqual(result, .recorded)
        try await telemetryStore.flush()

        let encodedStores = try [UsageTelemetryStore.fileName, "broker-audit.json"]
            .map { try String(contentsOf: directory.appendingPathComponent($0), encoding: .utf8) }
            .joined(separator: "\n")
        for sentinel in sentinels {
            XCTAssertFalse(encodedStores.contains(sentinel), "serialized stores exposed \(sentinel)")
        }
        for sentinel in opaqueFailureSentinels {
            XCTAssertFalse(encodedStores.contains(sentinel), "audit store exposed \(sentinel)")
        }
        XCTAssertFalse(encodedStores.contains(threadID))
        XCTAssertFalse(encodedStores.contains(sessionID))
        XCTAssertTrue(encodedStores.contains(persistedThreadID))
        XCTAssertTrue(encodedStores.contains(persistedSessionID))
        XCTAssertEqual(expectedReason, BrokerLifecycleText.persistedFailureReason)
        XCTAssertTrue(encodedStores.contains(BrokerLifecycleText.persistedFailureReason))

        let restarted = BrokerAuditStore(storeDirectory: directory)
        let restartedRecords = await restarted.recordsSnapshot
        let persisted = try XCTUnwrap(restartedRecords.first?.terminal)
        XCTAssertEqual(persisted.threadID, persistedThreadID)
        XCTAssertEqual(persisted.sessionID, persistedSessionID)
        XCTAssertEqual(persisted.failureReason, expectedReason)

        for rawField in ["raw_request", "raw_error", "source_path", "diff", "branch_name"] {
            let rawObject = """
            {"decision_id":"d","status":"failed","\(rawField)":{"message":"secret"}}
            """
            XCTAssertThrowsError(
                try JSONDecoder().decode(BrokerLifecycleReport.self, from: Data(rawObject.utf8))
            )
        }

        let forbiddenEffectiveDiffValues = [
            #"{"decision_id":"d","status":"started","source_files":"synthetic-secret-value"}"#,
            #"{"decision_id":"d","status":"started","source_lines":"/synthetic/project/File.swift"}"#,
            #"{"decision_id":"d","status":"started","generated_lines":"synthetic-file-content"}"#,
            #"{"decision_id":"d","status":"started","docs_lines":"synthetic-prompt-material"}"#,
            #"{"decision_id":"d","status":"started","trigger":"/synthetic/project/File.swift"}"#,
            #"{"decision_id":"d","status":"started","trigger":"synthetic-secret-value"}"#,
        ]
        for rawObject in forbiddenEffectiveDiffValues {
            XCTAssertThrowsError(
                try JSONDecoder().decode(BrokerLifecycleReport.self, from: Data(rawObject.utf8))
            )
        }
    }

    func test_t3UsageSourceHasNoPrivateCacheOrTokenIssuancePath() throws {
        let source = try sourceContents(relativePath: "Pinemeter/Services/Broker/T3UsageService.swift")

        XCTAssertFalse(source.contains("usage-scan-cache.json"))
        XCTAssertFalse(source.contains("t3 auth session issue"))
    }

    private func sourceContents(relativePath: String) throws -> String {
        let testFile = URL(fileURLWithPath: #filePath)
        let repositoryRoot = testFile.deletingLastPathComponent().deletingLastPathComponent()
        let sourceURL = relativePath.split(separator: "/").reduce(repositoryRoot) { url, component in
            url.appendingPathComponent(String(component))
        }
        return try String(contentsOf: sourceURL, encoding: .utf8)
    }

    private func phase8AuditDecision(decisionID: String) -> BrokerDecision {
        BrokerDecision(
            role: "planning",
            caller: "claude-code",
            model: "native/claude-fable-5",
            route: .native,
            agentModel: "fable",
            invocation: .agent(model: "fable"),
            reason: "native quota available",
            source: .policy,
            oracle: .absent,
            degraded: false,
            candidatesTried: [
                .init(candidate: "native/claude-fable-5", available: true, why: "native quota available"),
            ],
            decisionID: decisionID
        )
    }

    private func functionBody(named functionName: String, in source: String, endingBefore endMarker: String) throws -> String {
        let startToken = "func \(functionName)("
        let startIndex = try XCTUnwrap(source.range(of: startToken)?.lowerBound)
        let searchRange = startIndex..<source.endIndex
        let endIndex = try XCTUnwrap(source.range(of: endMarker, range: searchRange)?.lowerBound)
        return String(source[startIndex..<endIndex])
    }

    private func assertNoCredentialDisclosure(in descriptions: [String], file: StaticString = #filePath, line: UInt = #line) {
        for description in descriptions {
            for forbiddenFragment in forbiddenCredentialFragments {
                XCTAssertFalse(
                    description.contains(forbiddenFragment),
                    "User-facing error descriptions must not include credential-shaped fragments: \(forbiddenFragment)",
                    file: file,
                    line: line
                )
            }
        }
    }

    private func assertNoChatGPTCredentialDisclosure(in descriptions: [String], file: StaticString = #filePath, line: UInt = #line) {
        let forbiddenChatGPTFragments = [
            "__Secure-next-auth.session-token=synthetic-cookie-redaction-sentinel",
            "cf_clearance=synthetic-cookie-redaction-sentinel",
            "synthetic-cookie-redaction-sentinel",
            "Bearer synthetic-access-token-redaction-sentinel",
            "synthetic-access-token-redaction-sentinel"
        ]

        for description in descriptions {
            for forbiddenFragment in forbiddenChatGPTFragments {
                XCTAssertFalse(
                    description.contains(forbiddenFragment),
                    "ChatGPT diagnostics and persisted settings must not include credential material: \(forbiddenFragment)",
                    file: file,
                    line: line
                )
            }
        }
    }

    private func assertNoCredentialPersistenceFragments(in payload: String, file: StaticString = #filePath, line: UInt = #line) {
        let forbiddenPersistenceFragments = [
            "sessionKey",
            "sessionCookie",
            "accessToken",
            "CredentialState",
            "ProviderCredentialStatus",
            "credential_state",
            "credential_status",
            "session_key",
            "session_cookie",
            "access_token",
            "__Secure-next-auth",
            "Cookie",
            "Bearer",
            "sk-ant-"
        ]

        for forbiddenFragment in forbiddenPersistenceFragments {
            XCTAssertFalse(
                payload.contains(forbiddenFragment),
                "Settings persistence must not encode credential-bearing fields or values: \(forbiddenFragment)",
                file: file,
                line: line
            )
        }
    }
}

private struct SyntheticCredentialError: LocalizedError {
    var errorDescription: String? {
        "Synthetic upstream failure with sk-ant-test-synthetic-session-key, Cookie: __Secure-next-auth.session-token=synthetic-cookie, Bearer synthetic-access-token, access-token-synthetic-secret"
    }
}
