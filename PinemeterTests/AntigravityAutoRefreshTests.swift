import Foundation
import XCTest
@testable import Pinemeter

/// Refresh policy for the Google AI Pro quota: automatic reads, the minimum
/// interval, single-flight, absent-CLI silence, and the shared account scan.
/// A stub reader stands in for the local CLI; nothing here runs it.
@MainActor
final class AntigravityAutoRefreshTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    func test_launchReadsOnceAndShowsTheSectionWithoutAManualCheck() async {
        let (model, reader, _) = makeModel()
        XCTAssertFalse(model.showsAntigravityQuota, "nothing is shown before any read")

        await model.refreshAntigravityQuotaIfNeeded(for: .launch)

        XCTAssertEqual(reader.reads, 1)
        XCTAssertTrue(model.showsAntigravityQuota)
        XCTAssertNotNil(model.antigravityQuota)
        XCTAssertNil(model.antigravityQuotaError)
    }

    func test_scheduledReadsHonourTheMinimumInterval() async {
        let (model, reader, clock) = makeModel()
        await model.refreshAntigravityQuotaIfNeeded(for: .launch)

        clock.advance(AppModel.antigravityAutoRefreshMinimumInterval - 1)
        await model.refreshAntigravityQuotaIfNeeded(for: .scheduled)
        XCTAssertEqual(reader.reads, 1, "inside the minimum interval")

        clock.advance(1)
        await model.refreshAntigravityQuotaIfNeeded(for: .scheduled)
        XCTAssertEqual(reader.reads, 2, "at the minimum interval")
    }

    func test_popoverOpenKeepsAFreshReadingAndRefreshesAStaleOne() async {
        let (model, reader, clock) = makeModel()
        await model.refreshAntigravityQuotaIfNeeded(for: .launch)

        clock.advance(10 * 60)
        await model.refreshAntigravityQuotaIfNeeded(for: .popoverOpened)
        XCTAssertEqual(reader.reads, 1, "a ten-minute-old reading is still fresh")

        clock.advance(11 * 60) // 21 minutes since the sample, past the 20-minute stale mark
        XCTAssertEqual(model.antigravityQuota?.isStale(at: clock.now), true)
        await model.refreshAntigravityQuotaIfNeeded(for: .popoverOpened)
        XCTAssertEqual(reader.reads, 2)
    }

    func test_popoverOpenDoesNotRetryAFailureInsideTheRetryInterval() async {
        let (model, reader, clock) = makeModel()
        reader.result = .failure(AntigravityQuotaError.unavailable)
        await model.refreshAntigravityQuotaIfNeeded(for: .launch)
        XCTAssertEqual(reader.reads, 1)

        clock.advance(AppModel.antigravityPopoverRetryMinimumInterval - 1)
        await model.refreshAntigravityQuotaIfNeeded(for: .popoverOpened)
        XCTAssertEqual(reader.reads, 1)

        clock.advance(1)
        await model.refreshAntigravityQuotaIfNeeded(for: .popoverOpened)
        XCTAssertEqual(reader.reads, 2)
    }

    func test_neverRunsTwoReadsAtOnce() async {
        let (model, reader, clock) = makeModel()
        reader.blocksReads = true

        let first = Task { await model.refreshAntigravityQuotaIfNeeded(for: .launch) }
        await reader.waitUntilReadStarts()
        XCTAssertTrue(model.isRefreshingAntigravityQuota)

        clock.advance(AppModel.antigravityAutoRefreshMinimumInterval * 2)
        await model.refreshAntigravityQuotaIfNeeded(for: .scheduled)
        await model.refreshAntigravityQuotaIfNeeded(for: .popoverOpened)
        await model.refreshAntigravityQuota()
        XCTAssertEqual(reader.reads, 1, "automatic and manual requests wait out the running read")

        reader.releaseReads()
        await first.value
        XCTAssertEqual(reader.maxConcurrentReads, 1)
        XCTAssertFalse(model.isRefreshingAntigravityQuota)
    }

    func test_absentCLIStaysSilent() async {
        let (model, reader, _) = makeModel()
        reader.result = .failure(AntigravityQuotaError.executableMissing)

        await model.refreshAntigravityQuotaIfNeeded(for: .launch)

        XCTAssertEqual(reader.reads, 1)
        XCTAssertTrue(model.antigravityQuotaCLIMissing)
        XCTAssertFalse(model.showsAntigravityQuota, "no section and no error noise when agy is absent")
        XCTAssertNil(model.antigravityQuota)
    }

    func test_aCancelledReadKeepsTheCurrentBarsAndRetriesSoon() async {
        let (model, reader, clock) = makeModel()
        await model.refreshAntigravityQuotaIfNeeded(for: .launch)
        XCTAssertNotNil(model.antigravityQuota)

        reader.result = .failure(CancellationError())
        clock.advance(AppModel.antigravityAutoRefreshMinimumInterval)
        await model.refreshAntigravityQuotaIfNeeded(for: .scheduled)
        XCTAssertNotNil(model.antigravityQuota, "a loop restart must not wipe good bars")
        XCTAssertNil(model.antigravityQuotaError)

        reader.result = nil
        await model.refreshAntigravityQuotaIfNeeded(for: .scheduled)
        XCTAssertEqual(reader.reads, 3, "no need to wait out the interval after a cancelled read")
    }

    func test_aCancelledReadKeepsAnErrorCardInsteadOfLeavingItEmpty() async {
        let (model, reader, clock) = makeModel()
        reader.result = .failure(AntigravityQuotaError.unavailable)
        await model.refreshAntigravityQuotaIfNeeded(for: .launch)
        let error = model.antigravityQuotaError
        XCTAssertNotNil(error)

        reader.result = .failure(CancellationError())
        clock.advance(AppModel.antigravityAutoRefreshMinimumInterval)
        await model.refreshAntigravityQuotaIfNeeded(for: .scheduled)

        XCTAssertEqual(model.antigravityQuotaError, error, "the card must not go blank")
        XCTAssertTrue(model.showsAntigravityQuota)
    }

    func test_aCancelledFirstReadDoesNotShowAnEmptySection() async {
        let (model, reader, _) = makeModel()
        reader.result = .failure(CancellationError())
        await model.refreshAntigravityQuotaIfNeeded(for: .launch)
        XCTAssertFalse(model.showsAntigravityQuota)
    }

    func test_failureShowsTheExistingErrorState() async {
        let (model, reader, _) = makeModel()
        reader.result = .failure(AntigravityQuotaError.unavailable)

        await model.refreshAntigravityQuotaIfNeeded(for: .launch)

        XCTAssertTrue(model.showsAntigravityQuota)
        XCTAssertEqual(model.antigravityQuotaError, "Quota is unavailable. Check that agy usage works in Terminal.")
        XCTAssertNil(model.antigravityQuota)
    }

    func test_manualRefreshIgnoresTheMinimumInterval() async {
        let (model, reader, _) = makeModel()
        await model.refreshAntigravityQuotaIfNeeded(for: .launch)
        await model.refreshAntigravityQuota()
        XCTAssertEqual(reader.reads, 2)
    }

    func test_aReadableCLIRecoversAfterItWasMissing() async {
        let (model, reader, clock) = makeModel()
        reader.result = .failure(AntigravityQuotaError.executableMissing)
        await model.refreshAntigravityQuotaIfNeeded(for: .launch)
        XCTAssertFalse(model.showsAntigravityQuota)

        reader.result = .success(reader.snapshot(sampledAt: clock.now))
        clock.advance(AppModel.antigravityAutoRefreshMinimumInterval)
        await model.refreshAntigravityQuotaIfNeeded(for: .scheduled)
        XCTAssertTrue(model.showsAntigravityQuota)
        XCTAssertFalse(model.antigravityQuotaCLIMissing)
    }

    func test_aGoogleOnlyMacStartsTheRefreshLoopAfterAGoodRead() async {
        let (model, _, _) = makeModel()
        XCTAssertFalse(model.isRefreshLoopRunning)

        await model.refreshAntigravityQuotaIfNeeded(for: .launch)

        XCTAssertTrue(model.isRefreshLoopRunning, "no other provider, but the CLI needs the periodic refresh")
    }

    func test_setupIsLeftOnlyAfterASuccessfulReadAndOneFailureDoesNotBringItBack() async {
        let (model, reader, clock) = makeModel()
        reader.result = .failure(AntigravityQuotaError.unavailable)
        await model.refreshAntigravityQuotaIfNeeded(for: .launch)
        XCTAssertTrue(model.showsAntigravityQuota, "the error card still shows in the section")
        XCTAssertFalse(model.hasReadAntigravityQuota, "a failed read must not replace first-run setup")

        reader.result = nil
        clock.advance(AppModel.antigravityAutoRefreshMinimumInterval)
        await model.refreshAntigravityQuotaIfNeeded(for: .scheduled)
        XCTAssertTrue(model.hasReadAntigravityQuota)

        reader.result = .failure(AntigravityQuotaError.unavailable)
        clock.advance(AppModel.antigravityAutoRefreshMinimumInterval)
        await model.refreshAntigravityQuotaIfNeeded(for: .scheduled)
        XCTAssertTrue(model.hasReadAntigravityQuota, "sticky across a later failure")

        reader.result = .failure(AntigravityQuotaError.executableMissing)
        clock.advance(AppModel.antigravityAutoRefreshMinimumInterval)
        await model.refreshAntigravityQuotaIfNeeded(for: .scheduled)
        XCTAssertFalse(model.hasReadAntigravityQuota, "cleared once the CLI is gone")
    }

    func test_modelsBuiltWithoutAReaderNeverLaunchTheRealCLI() async {
        let model = AppModel(
            settingsRepository: SettingsRepositoryFake(),
            keychainRepository: KeychainRepositoryFake(),
            notificationService: NotificationServiceSpy(),
            runningBrowserSources: { [] }
        )
        await model.refreshAntigravityQuota()
        XCTAssertTrue(model.antigravityQuotaCLIMissing)
        XCTAssertFalse(model.showsAntigravityQuota)
    }

    // MARK: - Shared "Scan for accounts"

    func test_accountScanFindsTheCLIAndShowsTheBarsRightAway() async {
        let (model, reader, _) = makeModel()
        reader.present = true

        let review = await model.discoverAccounts()

        XCTAssertTrue(review.foundAntigravityCLI)
        XCTAssertEqual(reader.reads, 1, "the scan runs the first read")
        XCTAssertTrue(model.showsAntigravityQuota)
        XCTAssertNil(model.importProgress)
    }

    func test_accountScanWithoutTheCLIDoesNotReadOrShowAnything() async {
        let (model, reader, _) = makeModel()
        reader.present = false

        let review = await model.discoverAccounts()

        XCTAssertFalse(review.foundAntigravityCLI)
        XCTAssertEqual(reader.reads, 0)
        XCTAssertFalse(model.showsAntigravityQuota)
        XCTAssertTrue(review.sessions.isEmpty)
    }

    func test_accountScanHidesTheSectionOnceTheCLIHasGone() async {
        let (model, reader, _) = makeModel()
        await model.refreshAntigravityQuotaIfNeeded(for: .launch)
        XCTAssertTrue(model.showsAntigravityQuota)

        reader.present = false
        reader.result = .failure(AntigravityQuotaError.executableMissing)
        let review = await model.discoverAccounts()

        XCTAssertFalse(review.foundAntigravityCLI)
        XCTAssertFalse(model.showsAntigravityQuota)
    }

    func test_accountScanClearsAnErrorSectionOnceTheCLIHasGone() async {
        let (model, reader, _) = makeModel()
        reader.result = .failure(AntigravityQuotaError.unavailable)
        await model.refreshAntigravityQuotaIfNeeded(for: .launch)
        XCTAssertTrue(model.showsAntigravityQuota)

        reader.present = false
        reader.result = .failure(AntigravityQuotaError.executableMissing)
        _ = await model.discoverAccounts()

        XCTAssertFalse(model.showsAntigravityQuota)
    }

    func test_browserRecoveryScanStaysBrowserOnly() async {
        let (model, reader, _) = makeModel()
        reader.present = true

        let review = await model.discoverBrowserSessions()

        XCTAssertFalse(review.foundAntigravityCLI)
        XCTAssertEqual(reader.reads, 0)
    }

    // MARK: - Settings entry

    /// Beta.2 reached the Google quota view only through a toolbar item that
    /// the tabbed Settings window did not render. The entry must live in the
    /// Accounts tab content (also covered by the Accounts snapshot).
    func test_accountsTabExposesTheGoogleQuotaControlWithoutAToolbar() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("Pinemeter/Views/Settings/SettingsView.swift"),
            encoding: .utf8
        )
        XCTAssertFalse(source.contains(".toolbar {"), "the quota entry must not depend on toolbar rendering")
        XCTAssertFalse(source.contains("ToolbarItem"))

        let sectionStart = try XCTUnwrap(source.range(of: "private var accountsSection: some View {"))
        let section = String(source[sectionStart.upperBound...].prefix(1_200))
        XCTAssertTrue(section.contains("googleQuotaRow"), "the Accounts tab must include the Google AI Pro quota row")

        let rowStart = try XCTUnwrap(source.range(of: "private var googleQuotaRow: some View {"))
        let row = String(source[rowStart.upperBound...].prefix(1_500))
        XCTAssertTrue(row.contains("showsAntigravityQuota = true"), "the row's button must open the quota view")
    }

    // MARK: - Helpers

    private func makeModel() -> (AppModel, StubQuotaReader, TestClock) {
        let clock = TestClock(start)
        let reader = StubQuotaReader(clock: clock)
        let model = AppModel(
            settingsRepository: SettingsRepositoryFake(),
            keychainRepository: KeychainRepositoryFake(),
            notificationService: NotificationServiceSpy(),
            runningBrowserSources: { [] },
            antigravityQuotaReader: reader,
            antigravityQuotaNow: { clock.now }
        )
        return (model, reader, clock)
    }
}

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date) { current = start }

    var now: Date {
        lock.lock(); defer { lock.unlock() }
        return current
    }

    func advance(_ seconds: TimeInterval) {
        lock.lock(); defer { lock.unlock() }
        current = current.addingTimeInterval(seconds)
    }
}

/// Stands in for the local CLI. Counts reads and can hold one open.
private final class StubQuotaReader: AntigravityQuotaReading, @unchecked Sendable {
    private struct State {
        var readCount = 0
        var inFlight = 0
        var peak = 0
        var blocked = false
        var released = false
        var gate: CheckedContinuation<Void, Never>?
        var startWaiter: CheckedContinuation<Void, Never>?
        var result: Result<AntigravityQuotaSnapshot, Error>?
        var present = true
    }

    private let lock = NSLock()
    private var state = State()
    private let clock: TestClock

    init(clock: TestClock) { self.clock = clock }

    var reads: Int { lock.withLock { state.readCount } }
    var maxConcurrentReads: Int { lock.withLock { state.peak } }

    var present: Bool {
        get { lock.withLock { state.present } }
        set { lock.withLock { state.present = newValue } }
    }

    var result: Result<AntigravityQuotaSnapshot, Error>? {
        get { lock.withLock { state.result } }
        set { lock.withLock { state.result = newValue } }
    }

    var blocksReads: Bool {
        get { lock.withLock { state.blocked } }
        set { lock.withLock { state.blocked = newValue } }
    }

    func isExecutablePresent() -> Bool { present }

    func snapshot(sampledAt: Date) -> AntigravityQuotaSnapshot {
        AntigravityQuotaSnapshot(
            groups: [.init(name: "Gemini Models", windows: [
                .fiveHour: .init(remainingFraction: 0.5, resetAt: sampledAt.addingTimeInterval(3 * 3_600)),
                .weekly: .init(remainingFraction: 0.75, resetAt: sampledAt.addingTimeInterval(3 * 86_400)),
            ])],
            sampledAt: sampledAt
        )
    }

    func readQuota() async throws -> AntigravityQuotaSnapshot {
        let (shouldBlock, waiter): (Bool, CheckedContinuation<Void, Never>?) = lock.withLock {
            state.readCount += 1
            state.inFlight += 1
            state.peak = max(state.peak, state.inFlight)
            let waiter = state.startWaiter
            state.startWaiter = nil
            return (state.blocked, waiter)
        }
        waiter?.resume()
        defer { lock.withLock { state.inFlight -= 1 } }

        if shouldBlock {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let alreadyReleased = lock.withLock { () -> Bool in
                    if state.released { return true }
                    state.gate = continuation
                    return false
                }
                if alreadyReleased { continuation.resume() }
            }
        }
        if let result { return try result.get() }
        return snapshot(sampledAt: clock.now)
    }

    func waitUntilReadStarts() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let alreadyStarted = lock.withLock { () -> Bool in
                if state.readCount > 0 { return true }
                state.startWaiter = continuation
                return false
            }
            if alreadyStarted { continuation.resume() }
        }
    }

    func releaseReads() {
        let continuation = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            state.released = true
            let gate = state.gate
            state.gate = nil
            return gate
        }
        continuation?.resume()
    }
}
