//
//  ChatGPTCreditsBarTests.swift
//  PinemeterTests
//

import XCTest
@testable import Pinemeter

/// The Credits bar on the popover quota chart: one bar per ChatGPT account
/// with a known, limited prepaid balance, placed after that account's rows.
@MainActor
final class ChatGPTCreditsBarTests: XCTestCase {
    private static let userA = "user-aaaaaaaaaaaaaaaaaaaaaaaa"
    private static let userB = "user-bbbbbbbbbbbbbbbbbbbbbbbb"
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: - Fixtures

    private func row(_ label: String, _ percent: Double, role: ChatGPTUsageData.MenuBarQuotaRole) -> ChatGPTUsageData.LimitRow {
        .init(label: label, usedPercent: percent, resetAt: now.addingTimeInterval(172_800),
              sourceLabel: "rate_limit_\(role.rawValue)", menuBarRole: role)
    }

    private func usage(
        rows: [ChatGPTUsageData.LimitRow]? = nil,
        credits: ChatGPTCredits?,
        peak: Double? = nil,
        at lastUpdated: Date? = nil
    ) -> ChatGPTUsageData {
        ChatGPTUsageData(
            rows: rows ?? [row("Codex weekly", 100, role: .chatGPTWeekly)],
            lastUpdated: lastUpdated ?? now,
            credits: credits,
            creditPeakBalance: peak
        )
    }

    private func limited(_ balance: Double?, hasCredits: Bool = true) -> ChatGPTCredits {
        ChatGPTCredits(hasCredits: hasCredits, unlimited: false, balance: balance)
    }

    private func bar(
        _ credits: ChatGPTCredits?,
        peak: Double? = nil,
        burnPerHour: Double? = nil,
        exhaustsAt: Date? = nil,
        isRenameable: Bool = true
    ) -> MenuBarQuotaBar? {
        AppModel.creditsBar(
            usage: usage(credits: credits, peak: peak),
            burnPerHour: burnPerHour,
            exhaustsAt: exhaustsAt,
            sectionTitle: "Workspace A",
            isRenameable: isRenameable,
            owner: isRenameable ? "Workspace A" : "ChatGPT",
            renameTarget: isRenameable ? .chatGPTAccount(id: Self.userA) : .provider(.chatGPT),
            colorScheme: .spectrum
        )
    }

    private func makeAppModel() -> AppModel {
        let appModel = AppModel(
            settingsRepository: SettingsRepositoryFake(),
            keychainRepository: KeychainRepositoryFake(),
            usageService: UsageServiceStub(fetchUsageResult: .failure(TestError(message: "claude unused"))),
            notificationService: NotificationServiceSpy()
        )
        appModel.hasChatGPTSessionCookie = true
        appModel.settings.isChatGPTUsageShown = true
        return appModel
    }

    private func twoAccounts(_ appModel: AppModel) {
        appModel.settings.chatGPTAccounts = [
            ChatGPTAccount(id: Self.userA, label: "Workspace A", keychainAccount: ChatGPTAccount.primaryKeychainAccount),
            ChatGPTAccount(id: Self.userB, label: "Workspace B", keychainAccount: Self.userB),
        ]
    }

    // MARK: - Percentage

    func test_creditsBar_percentageStaysWithinZeroToHundred() throws {
        let cases: [(balance: Double, peak: Double?, expected: Double)] = [
            (40, 100, 60),
            (150, 100, 0),          // balance above a stale peak
            (0, 100, 100),
            (0, 0, 100),            // peak 0: nothing left of nothing
            (40, nil, 0),
            (40, .nan, 0),          // unusable peak falls back to the balance
            (40, .infinity, 0),
            (40, -100, 0),
            (40, 1e300, 0),
            (1e15, 1e15, 0),
        ]
        for testCase in cases {
            let name = "balance \(testCase.balance), peak \(String(describing: testCase.peak))"
            let bar = try XCTUnwrap(bar(limited(testCase.balance), peak: testCase.peak), name)
            XCTAssertTrue(bar.percentage.isFinite, name)
            XCTAssertTrue((0...100).contains(bar.percentage), name)
            XCTAssertEqual(bar.percentage, testCase.expected, accuracy: 0.0001, name)
        }
        // A balance that is not a usable amount gives no bar, never a bad percentage.
        for balance in [Double.nan, .infinity, -.infinity, -5, 1e300] {
            XCTAssertNil(bar(limited(balance), peak: 100), "balance \(balance)")
        }
    }

    func test_creditsBar_unknownPeak_usesBalanceAsPeak() throws {
        let bar = try XCTUnwrap(bar(limited(28_600), peak: nil))
        XCTAssertEqual(bar.percentage, 0)
        XCTAssertEqual(bar.status, .safe)
    }

    func test_creditsBar_statusFollowsTheChatGPTRowMapping() throws {
        for (balance, used) in [(90.0, 10.0), (20.0, 80.0), (2.0, 98.0)] {
            let bar = try XCTUnwrap(bar(limited(balance), peak: 100))
            XCTAssertEqual(bar.status, row("Codex weekly", used, role: .chatGPTWeekly).status, "used \(used)")
        }
    }

    // MARK: - Hidden

    func test_creditsBar_absentForUnlimitedOrMissingBalance() {
        XCTAssertNil(bar(nil, peak: 100))
        XCTAssertNil(bar(ChatGPTCredits(hasCredits: true, unlimited: true, balance: 40), peak: 100))
        XCTAssertNil(bar(ChatGPTCredits(hasCredits: true, unlimited: true, balance: nil)))
        XCTAssertNil(bar(limited(nil), peak: 100))
    }

    func test_creditsBar_absentWhenAccountNeverHadCredits() throws {
        XCTAssertNil(bar(limited(0, hasCredits: false), peak: nil))
        XCTAssertNil(bar(limited(0, hasCredits: false), peak: 0))
        XCTAssertNil(bar(limited(0, hasCredits: false), peak: .nan))
        // An account that spent everything it once had still shows the empty bar.
        let spent = try XCTUnwrap(bar(limited(0, hasCredits: false), peak: 100))
        XCTAssertEqual(spent.percentage, 100)
    }

    // MARK: - Placement

    func test_creditsBar_exactlyOnePerAccount_afterThatAccountsRows() {
        let appModel = makeAppModel()
        twoAccounts(appModel)
        // Account A has several rows; the bar must still appear once.
        appModel.chatGPTUsageData = usage(
            rows: [row("Codex 5h", 20, role: .chatGPT5h), row("Codex weekly", 100, role: .chatGPTWeekly)],
            credits: limited(40), peak: 100
        )
        appModel.chatGPTAccountUsage[Self.userB] = usage(credits: limited(75), peak: 100)

        let bars = appModel.usageQuotaBars
        XCTAssertEqual(bars.map(\.heading), ["5h", "Codex", "Credits", "Codex", "Credits"])
        XCTAssertEqual(bars.map(\.label), [
            "Workspace A Codex 5h", "Workspace A Codex weekly", "Workspace A Credits",
            "Workspace B Codex weekly", "Workspace B Credits",
        ])
        XCTAssertEqual(bars.map(\.owner), [
            "Workspace A", "Workspace A", "Workspace A", "Workspace B", "Workspace B",
        ])
        XCTAssertEqual(bars.map(\.renameTarget), [
            .chatGPTAccount(id: Self.userA), .chatGPTAccount(id: Self.userA), .chatGPTAccount(id: Self.userA),
            .chatGPTAccount(id: Self.userB), .chatGPTAccount(id: Self.userB),
        ])
        XCTAssertEqual(bars.map(\.percentage), [20, 100, 60, 100, 25])
        XCTAssertEqual(bars.filter { $0.heading == "Credits" }.count, 2)
        // The bar stays in its account's owner group.
        XCTAssertEqual(MenuBarQuotaBar.groupedByOwner(bars).map { $0.map(\.heading) }, [
            ["5h", "Codex", "Credits"], ["Codex", "Credits"],
        ])
        let credits = bars.filter { $0.heading == "Credits" }
        XCTAssertTrue(credits.allSatisfy { $0.provider == .chatGPT && $0.lastUpdated == now && $0.kind == .special })
    }

    func test_creditsBar_accountWithoutCredits_keepsTodaysBars() {
        let appModel = makeAppModel()
        twoAccounts(appModel)
        appModel.chatGPTUsageData = usage(credits: limited(40), peak: 100)
        appModel.chatGPTAccountUsage[Self.userB] = usage(credits: nil)

        let bars = appModel.usageQuotaBars
        XCTAssertEqual(bars.map(\.label), [
            "Workspace A Codex weekly", "Workspace A Credits", "Workspace B Codex weekly",
        ])

        // With no credits anywhere the list is exactly the row bars.
        appModel.chatGPTUsageData = usage(credits: nil)
        let plain = appModel.usageQuotaBars
        XCTAssertEqual(plain.map(\.label), ["Workspace A Codex weekly", "Workspace B Codex weekly"])
        XCTAssertTrue(plain.allSatisfy { $0.detailIsReset && $0.tooltipDetail == nil })
    }

    func test_creditsBar_singleAccount_usesTheProviderPresentation() {
        let appModel = makeAppModel()
        appModel.settings.chatGPTAccounts = [
            ChatGPTAccount(id: Self.userA, label: "Workspace A", keychainAccount: ChatGPTAccount.primaryKeychainAccount),
        ]
        appModel.chatGPTUsageData = usage(credits: limited(40), peak: 100)

        let bars = appModel.usageQuotaBars
        XCTAssertEqual(bars.map(\.label), ["Codex weekly", "Credits"])
        XCTAssertEqual(bars.map(\.owner), ["ChatGPT", "ChatGPT"])
        XCTAssertEqual(bars.map(\.renameTarget), [.provider(.chatGPT), .provider(.chatGPT)])
        XCTAssertEqual(MenuBarQuotaBar.groupedByOwner(bars).map(\.count), [2])
    }

    func test_creditsBar_staysWhenEveryRowOfTheAccountIsHidden() {
        let appModel = makeAppModel()
        twoAccounts(appModel)
        appModel.settings.isChatGPTSparkUsageShown = false
        let spark = ChatGPTUsageData.LimitRow(
            label: "Codex Spark", usedPercent: 30, resetAt: now.addingTimeInterval(3_600),
            sourceLabel: "codex_spark_weekly")
        appModel.chatGPTUsageData = usage(rows: [spark], credits: limited(40), peak: 100)

        let bars = appModel.usageQuotaBars
        XCTAssertEqual(bars.map(\.heading), ["Credits"])
        let groups = MenuBarQuotaBar.groupedByOwner(bars)
        XCTAssertEqual(groups.map(\.count), [1])
        XCTAssertEqual(groups.first?.first?.owner, "Workspace A")
        XCTAssertTrue(appModel.menuBarIconQuotaBars.isEmpty)
    }

    // MARK: - Burn through AppModel

    /// Two exports an hour apart: account A falls from 1,000 to 900, B stays at 500.
    private func exportFallingBalance(_ appModel: AppModel, secondary: Bool) async {
        for (offset, balance) in [(0.0, 1_000.0), (3_600.0, 900.0)] {
            let at = now.addingTimeInterval(offset)
            appModel.chatGPTUsageData = usage(credits: limited(balance), peak: 1_000, at: at)
            if secondary {
                appModel.chatGPTAccountUsage[Self.userB] = usage(credits: limited(500), peak: 500, at: at)
            }
            await appModel.exportAggregateUsageSnapshot(generatedAt: at)
        }
    }

    func test_creditsBar_burnComesFromThatAccountsTracker() async {
        let appModel = makeAppModel()
        twoAccounts(appModel)
        await exportFallingBalance(appModel, secondary: true)

        let credits = appModel.usageQuotaBars.filter { $0.heading == "Credits" }
        XCTAssertEqual(credits.map(\.label), ["Workspace A Credits", "Workspace B Credits"])
        XCTAssertEqual(credits.first?.detail, "900 left\n100/h")
        XCTAssertEqual(credits.last?.detail, "500 left")
        XCTAssertEqual(credits.last?.tooltipDetail, "500 left")
    }

    func test_creditsBar_burnForTheLegacySingleAccountShape() async {
        let appModel = makeAppModel()
        appModel.settings.chatGPTAccounts = []
        // A custom label makes the tracker key ("Work") differ from the section
        // title ("ChatGPT"), so a read through the wrong key finds no burn.
        appModel.settings.chatGPTCustomLabel = "Work"
        await exportFallingBalance(appModel, secondary: false)

        let credits = appModel.usageQuotaBars.filter { $0.heading == "Credits" }
        XCTAssertEqual(credits.map(\.label), ["Credits"])
        XCTAssertEqual(credits.first?.detail, "900 left\n100/h")
    }

    func test_creditsBar_aReusedLabelDoesNotInheritARemovedAccountsBurn() async {
        let appModel = makeAppModel()
        // Both accounts carry the custom label "Work": the broker key is the same.
        appModel.settings.chatGPTAccounts = [
            ChatGPTAccount(id: Self.userA, label: "Workspace A", keychainAccount: ChatGPTAccount.primaryKeychainAccount,
                           customLabel: "Work"),
        ]
        await exportFallingBalance(appModel, secondary: false)
        XCTAssertEqual(appModel.usageQuotaBars.first { $0.heading == "Credits" }?.detail, "900 left\n100/h")

        // Account A is removed; a different account takes the label "Work" with a
        // lower balance two hours after the first observation.
        appModel.settings.chatGPTAccounts = [
            ChatGPTAccount(id: Self.userB, label: "Workspace B", keychainAccount: Self.userB, customLabel: "Work"),
        ]
        let later = now.addingTimeInterval(7_200)
        appModel.chatGPTAccountUsage[Self.userB] = usage(credits: limited(100), peak: 100, at: later)
        await appModel.exportAggregateUsageSnapshot(generatedAt: later)

        let credits = appModel.usageQuotaBars.filter { $0.heading == "Credits" }
        XCTAssertEqual(credits.count, 1)
        XCTAssertEqual(credits.first?.detail, "100 left", "a new account starts a new series: no burn")
    }

    func test_creditsBar_burnArrivesWithTheExportThatComputedIt() async {
        let appModel = makeAppModel()
        twoAccounts(appModel)
        appModel.chatGPTUsageData = usage(credits: limited(1_000), peak: 1_000)
        await appModel.exportAggregateUsageSnapshot(generatedAt: now)
        let later = now.addingTimeInterval(3_600)
        appModel.chatGPTUsageData = usage(credits: limited(900), peak: 1_000, at: later)

        // An open popover has read the bars after the poll set the balance.
        // The export alone must invalidate that read.
        let invalidated = expectation(description: "export invalidates the chart bars")
        withObservationTracking {
            _ = appModel.usageQuotaBars
        } onChange: {
            invalidated.fulfill()
        }
        await appModel.exportAggregateUsageSnapshot(generatedAt: later)
        await fulfillment(of: [invalidated], timeout: 1)

        let credits = appModel.usageQuotaBars.first { $0.heading == "Credits" }
        XCTAssertEqual(credits?.detail, "900 left\n100/h")

        // An export that changes no credit status does not invalidate the bars again.
        let quiet = expectation(description: "unchanged status leaves the bars alone")
        quiet.isInverted = true
        withObservationTracking {
            _ = appModel.usageQuotaBars
        } onChange: {
            quiet.fulfill()
        }
        await appModel.exportAggregateUsageSnapshot(generatedAt: later)
        await fulfillment(of: [quiet], timeout: 0.2)
    }

    // MARK: - Detail

    func test_creditsBar_detailShowsBalanceBurnAndEmptyTime() throws {
        let empty = now.addingTimeInterval(86 * 3600)
        let full = try XCTUnwrap(bar(limited(28_600), peak: 40_000, burnPerHour: 330, exhaustsAt: empty))
        XCTAssertFalse(full.detailIsReset)
        XCTAssertEqual(full.detail, "28.6k left\n330/h")
        let tooltip = try XCTUnwrap(full.tooltipDetail)
        XCTAssertTrue(tooltip.hasPrefix("28,600 left • 330/h • empty "), tooltip)
        XCTAssertEqual(full.percentage, 28.5, accuracy: 0.0001)

        // Burn and the projected empty time are unknown until the tracker has a series.
        let balanceOnly = try XCTUnwrap(bar(limited(950), peak: 1_000))
        XCTAssertEqual(balanceOnly.detail, "950 left")
        XCTAssertEqual(balanceOnly.tooltipDetail, "950 left")

        // A zero or unusable burn is not shown.
        let idle = try XCTUnwrap(bar(limited(12.5), peak: 100, burnPerHour: 0, exhaustsAt: nil))
        XCTAssertEqual(idle.detail, "12.5 left")
        let odd = try XCTUnwrap(bar(limited(12.5), peak: 100, burnPerHour: .nan, exhaustsAt: nil))
        XCTAssertEqual(odd.detail, "12.5 left")
        // A burn that would round to "0/h" is not shown either.
        let trickle = try XCTUnwrap(bar(limited(12.5), peak: 100, burnPerHour: 0.04, exhaustsAt: now))
        XCTAssertEqual(trickle.detail, "12.5 left")
        XCTAssertEqual(trickle.tooltipDetail, "12.5 left")
        let slow = try XCTUnwrap(bar(limited(12.5), peak: 100, burnPerHour: 0.06, exhaustsAt: nil))
        XCTAssertEqual(slow.detail, "12.5 left\n0.1/h")

        XCTAssertEqual(try XCTUnwrap(bar(limited(1_250_000), peak: 2_000_000)).detail, "1.2M left")
        XCTAssertEqual(try XCTUnwrap(bar(limited(999.96), peak: 2_000)).detail, "1k left")
    }

    // MARK: - Menu bar icon

    func test_menuBarIconBars_excludeTheCreditsBar() {
        let appModel = makeAppModel()
        twoAccounts(appModel)
        appModel.chatGPTUsageData = usage(
            rows: [row("Codex 5h", 20, role: .chatGPT5h), row("Codex weekly", 100, role: .chatGPTWeekly)],
            credits: limited(40), peak: 100
        )
        appModel.chatGPTAccountUsage[Self.userB] = usage(credits: limited(75), peak: 100)

        // The icon keeps one mini bar per quota window: no bar and no width change for credits.
        XCTAssertEqual(appModel.menuBarIconQuotaBars.map(\.heading), ["5h", "Codex", "Codex"])
        XCTAssertEqual(appModel.menuBarIconQuotaBars, appModel.usageQuotaBars.filter { $0.heading != "Credits" })

        // Without credits the icon and the chart show the same bars, as before.
        appModel.chatGPTUsageData = usage(credits: nil)
        appModel.chatGPTAccountUsage[Self.userB] = usage(credits: nil)
        XCTAssertEqual(appModel.menuBarIconQuotaBars, appModel.usageQuotaBars)
    }
}
