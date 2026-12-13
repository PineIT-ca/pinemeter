import Foundation
import XCTest
@testable import Pinemeter

final class BrokerOutcomeStoreTests: XCTestCase {
    static func record(id: String = "worker", daysAgo: Int = 0, role: String = "execution",
                       model: String = "native/model-v1", effort: BrokerEffort? = .high,
                       basis: BrokerPickBasis? = .quality, status: BrokerLifecycleStatus? = nil,
                       outcome: BrokerOutcomeDetail? = nil) -> BrokerAuditRecord {
        BrokerAuditRecord(decisionID: id, timestamp: BrokerFixture.now.addingTimeInterval(Double(-daysAgo * 86400)),
                          role: role, caller: "claude-code", candidate: model, route: .native,
                          agentModel: "fable", invocation: .agent(model: "fable"), effort: effort,
                          reason: "available", source: .policy, degraded: false, oracle: .absent,
                          candidatesTried: [], pickBasis: basis,
                          terminal: status.map { BrokerLifecycleReport(decisionID: id, status: $0) }, outcome: outcome)
    }
    func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("OutcomeTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    func test_pickAndCompletedSamplesPersistAndReload() async throws {
        let dir = try directory()
        let store = BrokerOutcomeStore(storeDirectory: dir, now: { BrokerFixture.now })
        var record = Self.record()
        try await store.notePick(record)
        record.terminal = BrokerLifecycleReport(decisionID: record.decisionID, status: .completed, durationMS: 12,
                                               actualInputTokens: 3, actualCachedInputTokens: 4,
                                               actualCacheCreationInputTokens: 5, actualOutputTokens: 6, actualReasoningTokens: 2)
        try await store.noteTerminal(record, reviewed: [])
        let snapshot = await store.snapshot()
        let b = try XCTUnwrap(snapshot.buckets.first)
        XCTAssertEqual(snapshot.version, 1)
        XCTAssertEqual(b.picks, 1); XCTAssertEqual(b.completed, 1)
        XCTAssertEqual(b.tokensTotal, 18); XCTAssertEqual(b.tokenSamples, 1)
        XCTAssertEqual(b.outputTokens, 6); XCTAssertEqual(b.outputSamples, 1)
        XCTAssertEqual(b.reasoningTokens, 2); XCTAssertEqual(b.reasoningSamples, 1)
        XCTAssertEqual(b.durationMSTotal, 12); XCTAssertEqual(b.durationSamples, 1)
        let reloaded = await BrokerOutcomeStore(storeDirectory: dir, now: { BrokerFixture.now }).snapshot()
        XCTAssertEqual(reloaded, snapshot)
    }
    func test_savedReceiptInvariantFixtures() async throws {
        let directory = GoldenFixture.storesDirectory.appendingPathComponent("t3-receipts")
        let fixtures = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
        XCTAssertGreaterThanOrEqual(fixtures.count, 5)
        for fixture in fixtures {
            let dir = try self.directory()
            try FileManager.default.copyItem(at: fixture, to: dir.appendingPathComponent("broker-audit.json"))
            let records = await BrokerAuditStore(storeDirectory: dir).recordsSnapshot
            XCTAssertEqual(records.count, fixture.lastPathComponent.hasPrefix("valid-") ? 1 : 0, fixture.lastPathComponent)
        }
    }

    func test_reconciledBackupKeepsPrimaryPickAndGetsTerminalUsage() throws {
        var record = BrokerAuditRecord(
            decisionID: "launch", timestamp: BrokerFixture.now, role: "execution", caller: "codex",
            candidate: "codex/gpt-6-astra", route: .codex, agentModel: nil, invocation: .agent(model: "gpt-6-astra"),
            effort: .high, reason: "available", source: .policy, degraded: false, oracle: .absent,
            candidatesTried: [], backups: [
                .init(candidate: "t3:codex/gpt-6.1-sol", route: .t3, model: "gpt-6.1-sol",
                      invocation: .t3Dispatch(model: "gpt-6.1-sol", instanceId: "codex"), why: "backup"),
            ], pickBasis: .quality
        )
        record.t3RunReceipt = .init(attemptID: "attempt-1", candidate: "t3:codex/gpt-6.1-sol", messageID: "message-1", runID: "run-1",
            target: .init(instanceID: "codex", model: "gpt-6.1-sol"),
            threadScope: .init(environmentID: "env-1", projectID: "project-1", threadID: "thread-1"))
        XCTAssertEqual(BrokerOutcomeStore.bucket(for: record)?.model, "gpt-6-astra")
        let actual = try XCTUnwrap(BrokerOutcomeStore.bucket(for: record, actual: true))
        XCTAssertEqual(actual.model, "gpt-6.1-sol")
        XCTAssertEqual(actual.effort, "default")
    }

    func test_savedReceiptOwnerIsRequiredForReadback() async throws {
        let fixture = GoldenFixture.storesDirectory.appendingPathComponent("t3-receipts/valid-omitted-effort.json")
        let dir = try directory()
        let auditFile = dir.appendingPathComponent("broker-audit.json")
        let owner = BrokerReceiptPrincipal(id: "owner-a", caller: "codex")
        let source = try String(contentsOf: fixture, encoding: .utf8)
            .replacingOccurrences(of: "gpt-6.1-sol", with: "K")
        var saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(source.utf8)) as? [String: Any])
        let records = try XCTUnwrap(saved["records"] as? [[String: Any]])
        var row = try XCTUnwrap(records.first)
        let receiptJSON = try XCTUnwrap(row.removeValue(forKey: "t3_run_receipt"))
        let evidence = try GoldenFixture.decoder().decode(
            BrokerT3RunReceipt.self, from: JSONSerialization.data(withJSONObject: receiptJSON)
        )
        row.removeValue(forKey: "terminal")
        row.removeValue(forKey: "outcome")
        saved["records"] = [row]
        try JSONSerialization.data(withJSONObject: saved).write(to: auditFile)
        let store = BrokerAuditStore(storeDirectory: dir)
        let privateReceipt = await store.readT3RunReceipt(decisionID: "decision-003", reader: owner)
        XCTAssertNil(privateReceipt)
        let recorded = try await store.reconcileT3Run(decisionID: "decision-003", receipt: evidence, owner: owner)
        XCTAssertEqual(recorded, .recorded)
        let reopened = BrokerAuditStore(storeDirectory: dir)
        let receipt = await reopened.readT3RunReceipt(decisionID: "decision-003", reader: owner)
        XCTAssertEqual(receipt?.attemptID, "attempt-1")
        let replay = try await reopened.reconcileT3Run(decisionID: "decision-003", receipt: evidence, owner: owner)
        XCTAssertEqual(replay, .duplicate)
        let changed = BrokerT3RunReceipt(
            attemptID: evidence.attemptID, candidate: "t3:codex/\u{212A}", messageID: evidence.messageID,
            runID: evidence.runID, target: evidence.target, threadScope: evidence.threadScope
        )
        XCTAssertTrue(changed.isValid)
        do {
            _ = try await reopened.reconcileT3Run(decisionID: "decision-003", receipt: changed, owner: owner)
            XCTFail("Accepted a canonically equivalent but distinct candidate")
        } catch BrokerAuditStoreError.invalidT3RunReceipt {}
        for denied in [BrokerReceiptPrincipal(id: "owner-b", caller: "codex"), .init(id: "owner-a", caller: "claude-code")] {
            let deniedReceipt = await reopened.readT3RunReceipt(decisionID: "decision-003", reader: denied)
            XCTAssertNil(deniedReceipt)
        }
    }

    func test_legacyOwnerlessReceiptKeepsCanonicalDecisionLookup() async throws {
        let fixture = GoldenFixture.storesDirectory.appendingPathComponent("t3-receipts/valid-omitted-effort.json")
        let source = try String(contentsOf: fixture, encoding: .utf8)
        let dir = try directory()
        let saved = source.replacingOccurrences(of: "decision-003", with: "decision-e\u{301}")
        try Data(saved.utf8).write(to: dir.appendingPathComponent("broker-audit.json"))
        let store = BrokerAuditStore(storeDirectory: dir)
        let records = await store.recordsSnapshot
        let receipt = try XCTUnwrap(records.first?.t3RunReceipt)
        let duplicate = try await store.reconcileT3Run(decisionID: "decision-é", receipt: receipt)
        XCTAssertEqual(duplicate, .duplicate)
    }

    func test_totalTokensWinsAndMissingSamplesStayAbsent() async throws {
        let store = BrokerOutcomeStore(storeDirectory: try directory(), now: { BrokerFixture.now })
        var r = Self.record(status: .completed, outcome: .init(totalTokens: 0))
        r.terminal = BrokerLifecycleReport(decisionID: r.decisionID, status: .completed, actualInputTokens: 15)
        try await store.noteTerminal(r, reviewed: [])
        try await store.noteTerminal(Self.record(status: .completed), reviewed: [])
        try await store.noteTerminal(Self.record(status: .failed), reviewed: [])
        try await store.noteTerminal(Self.record(status: .exhausted), reviewed: [])
        let snapshot = await store.snapshot()
        let b = try XCTUnwrap(snapshot.buckets.first)
        XCTAssertEqual(b.completed, 2); XCTAssertEqual(b.failed, 1); XCTAssertEqual(b.exhausted, 1)
        XCTAssertEqual(b.tokenSamples, 1); XCTAssertEqual(b.tokensTotal, 0)
        XCTAssertEqual(b.durationSamples, 0)
    }
    func test_keysMergeButEffortAndBasisSeparateAndLegacySkips() async throws {
        let store = BrokerOutcomeStore(storeDirectory: try directory(), now: { BrokerFixture.now })
        for r in [Self.record(), Self.record(), Self.record(effort: nil), Self.record(basis: .quota),
                  Self.record(basis: nil), Self.record(role: ""), Self.record(role: "bad\nrole"),
                  Self.record(role: String(repeating: "é", count: 129))] { try await store.notePick(r) }
        let snapshot = await store.snapshot()
        XCTAssertEqual(snapshot.buckets.count, 3)
        XCTAssertEqual(snapshot.buckets.reduce(0) { $0 + $1.picks }, 4)
        XCTAssertEqual(snapshot.buckets.map(\.effort), ["default", "high", "high"])
    }
    func test_verdictCreditBackupRunsAndBoundedMaps() async throws {
        let store = BrokerOutcomeStore(storeDirectory: try directory(), now: { BrokerFixture.now })
        let a = Self.record(daysAgo: 2)
        let b = Self.record(id: "worker-b", daysAgo: 1)
        let legacy = Self.record(id: "legacy", daysAgo: 1, basis: nil)
        for r in [a, b, legacy] { try await store.notePick(r) }
        var review = Self.record(id: "reviewer", role: "review", status: .completed,
                                 outcome: .init(reviewVerdict: .pass, reviewedDecisionIDs: [a.decisionID, b.decisionID, legacy.decisionID]))
        try await store.noteTerminal(review, reviewed: [a, b, legacy])
        var buckets = await store.snapshot().buckets
        XCTAssertEqual(buckets.count, 3)
        XCTAssertEqual(buckets[0].verdictsReceived["pass"], 1)
        XCTAssertEqual(buckets[1].verdictsReceived["pass"], 1)
        XCTAssertEqual(buckets[2].verdictsIssued["pass"], 1)
        review.outcome?.reviewedDecisionIDs = nil
        try await store.noteTerminal(review, reviewed: [])
        buckets = await store.snapshot().buckets
        XCTAssertEqual(buckets[2].verdictsIssued["pass"], 2)
        for (i, status) in [BrokerLifecycleStatus.completed, .failed, .exhausted, .failed, .exhausted, .completed].enumerated() {
            let value = i % 5 + 1
            let r = Self.record(status: status, outcome: .init(backupIndex: i == 1 ? 1 : 0,
                                harnessVersion: "cli/\(value)", servedModel: "model-\(value)"))
            try await store.noteTerminal(r, reviewed: [])
        }
        buckets = await store.snapshot().buckets
        let run = try XCTUnwrap(buckets.first { $0.day == BrokerOutcomeStore.day(BrokerFixture.now) && $0.role == "execution" })
        XCTAssertEqual(run.backupRuns, 1)
        XCTAssertEqual(run.servedModels.count, 4); XCTAssertEqual(run.servedModels["model-1"], 2)
        XCTAssertEqual(run.servedModelsOther, 1)
        XCTAssertEqual(run.harnessVersions.count, 4); XCTAssertEqual(run.harnessVersions["cli/1"], 2)
        XCTAssertEqual(run.harnessVersionsOther, 1)
    }

    func test_retentionAndWholeDayBucketCapsAreTransactional() async throws {
        let clock = OutcomeTestClock(BrokerFixture.now.addingTimeInterval(-180 * 86400))
        let store = BrokerOutcomeStore(storeDirectory: try directory(), now: { clock.now })
        for age in [180, 179] { try await store.notePick(Self.record(daysAgo: age)) }
        clock.now = BrokerFixture.now
        try await store.notePick(Self.record())
        let retained = await store.snapshot().buckets
        XCTAssertEqual(retained.count, 2)
        XCTAssertEqual(retained.first?.day, BrokerOutcomeStore.day(BrokerFixture.now.addingTimeInterval(-179 * 86400)))
        var limits = BrokerOutcomeStore.Limits.production
        limits.maxBuckets = 2
        let dir = try directory()
        let capped = BrokerOutcomeStore(storeDirectory: dir, now: { BrokerFixture.now }, limits: limits)
        for (age, model) in [(2, "a"), (2, "b"), (1, "c"), (0, "d"), (0, "e")] {
            try await capped.notePick(Self.record(daysAgo: age, model: "native/\(model)"))
        }
        let before = await capped.snapshot()
        XCTAssertEqual(before.buckets.map(\.model), ["d", "e"])
        let url = dir.appendingPathComponent(BrokerOutcomeStore.fileName)
        let disk = try Data(contentsOf: url)
        for r in [Self.record(model: "native/f"), Self.record(daysAgo: 3)] {
            do { try await capped.notePick(r); XCTFail("Full store accepted increment") } catch {}
            let after = await capped.snapshot()
            XCTAssertEqual(after, before)
            XCTAssertEqual(try Data(contentsOf: url), disk)
        }
    }
    func test_byteCapAndWriterFailuresKeepPreviousState() async throws {
        let seed = BrokerOutcomeStore(storeDirectory: try directory(), now: { BrokerFixture.now })
        try await seed.notePick(Self.record())
        let snapshot = await seed.snapshot()
        var limits = BrokerOutcomeStore.Limits.production
        limits.maxFileBytes = try BrokerOutcomeStore.encoder().encode(snapshot).count + 20
        let store = BrokerOutcomeStore(storeDirectory: try directory(), now: { BrokerFixture.now }, limits: limits)
        try await store.notePick(Self.record(daysAgo: 1))
        try await store.notePick(Self.record())
        let before = await store.snapshot()
        XCTAssertEqual(before.buckets.count, 1)
        XCTAssertEqual(before.buckets.first?.day, BrokerOutcomeStore.day(BrokerFixture.now))
        do { try await store.notePick(Self.record(model: "native/another")); XCTFail("Oversized day accepted") } catch {}
        let after = await store.snapshot()
        XCTAssertEqual(after, before)
        let failing = BrokerOutcomeStore(storeDirectory: try directory(), writer: { _, _ in throw BrokerOutcomeStoreError.invalidRollup }, now: { BrokerFixture.now })
        for terminal in [false, true] {
            do {
                if terminal { try await failing.noteTerminal(Self.record(status: .completed), reviewed: []) }
                else { try await failing.notePick(Self.record()) }
                XCTFail("Write failure ignored by store")
            } catch {}
            let failed = await failing.snapshot()
            XCTAssertEqual(failed.buckets, [])
        }
    }
    func test_everyCounterSaturatesAtExactIntegerCeiling() async throws {
        let max = BrokerOutcomeStore.Limits.production.maxCounter
        let b = try XCTUnwrap(BrokerOutcomeStore.bucket(for: Self.record()))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: BrokerOutcomeStore.encoder().encode(b)) as? [String: Any])
        for (key, value) in object where value is NSNumber { object[key] = max }
        for key in ["verdicts_issued", "verdicts_received"] {
            object[key] = Dictionary(uniqueKeysWithValues: BrokerReviewVerdict.allCases.map { ($0.rawValue, max) })
        }
        object["served_models"] = ["model-1": max, "model-2": max, "model-3": max, "model-4": max]
        object["harness_versions"] = ["cli/1": max, "cli/2": max, "cli/3": max, "cli/4": max]
        let dir = try directory()
        let data = try JSONSerialization.data(withJSONObject: ["version": 1, "buckets": [object]])
        try data.write(to: dir.appendingPathComponent(BrokerOutcomeStore.fileName))
        let store = BrokerOutcomeStore(storeDirectory: dir, now: { BrokerFixture.now })
        let before = await store.snapshot()
        var r = Self.record(status: .completed, outcome: .init(backupIndex: 1, harnessVersion: "cli/1", servedModel: "model-1", reviewVerdict: .pass))
        r.terminal = .init(decisionID: r.decisionID, status: .completed, durationMS: 25, actualOutputTokens: 20, actualReasoningTokens: 10)
        try await store.notePick(r)
        try await store.noteTerminal(r, reviewed: [Self.record()])
        for status in [BrokerLifecycleStatus.failed, .exhausted] {
            try await store.noteTerminal(Self.record(status: status, outcome: .init(harnessVersion: "cli/5", servedModel: "model-5")), reviewed: [])
        }
        let after = await store.snapshot()
        XCTAssertEqual(after, before)
    }
    func test_rejectedFilesStartEmptyAndBackupNeverOverwrites() async throws {
        let b = try XCTUnwrap(BrokerOutcomeStore.bucket(for: Self.record()))
        let encoded = try BrokerOutcomeStore.encoder().encode(BrokerOutcomeRollup(buckets: [b]))
        let base = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        var cases: [String: Data] = ["invalid": Data("{".utf8), "oversized": Data(repeating: 32, count: 4 * 1024 * 1024 + 1)]
        for name in ["version", "negative", "over-counter", "day", "role", "model", "effort", "basis", "verdict-missing", "verdict-extra", "map-full", "map-model", "map-version", "missing-counter", "null-counter", "duplicate", "null-buckets", "bucket-cap", "fractional"] {
            var root = base
            var bucket = try XCTUnwrap((root["buckets"] as? [[String: Any]])?.first)
            switch name {
            case "version": root["version"] = 2
            case "negative": bucket["picks"] = -1
            case "over-counter": bucket["picks"] = BrokerOutcomeStore.Limits.production.maxCounter + 1
            case "day": bucket["day"] = "2023-02-30"
            case "role": bucket["role"] = "bad\nrole"
            case "model": bucket["model"] = ""
            case "effort": bucket["effort"] = String(repeating: "é", count: 129)
            case "basis": bucket["pick_basis"] = ""
            case "verdict-missing": bucket["verdicts_issued"] = ["fail": 0, "inconclusive": 0, "pass-with-nits": 0]
            case "verdict-extra": bucket["verdicts_received"] = ["fail": 0, "inconclusive": 0, "pass": 0, "pass-with-nits": 0, "unknown": 0]
            case "map-full": bucket["served_models"] = ["a": 1, "b": 1, "c": 1, "d": 1, "e": 1]
            case "map-model": bucket["served_models"] = ["model-AIzaFIXTURE": 1]
            case "map-version": bucket["harness_versions"] = ["invalid": 1]
            case "missing-counter": bucket.removeValue(forKey: "picks")
            case "null-counter": bucket["picks"] = NSNull()
            case "fractional": bucket["picks"] = 1.5
            default: break
            }
            root["buckets"] = [bucket]
            if name == "duplicate" { root["buckets"] = [bucket, bucket] }
            if name == "null-buckets" { root["buckets"] = NSNull() }
            if name == "bucket-cap" { root["buckets"] = (0..<8193).map { index in var row = bucket; row["model"] = String(index); return row } }
            cases[name] = try JSONSerialization.data(withJSONObject: root)
        }
        for (name, data) in cases {
            let dir = try directory()
            let url = dir.appendingPathComponent(BrokerOutcomeStore.fileName)
            let backup = url.appendingPathExtension("bak")
            try data.write(to: url)
            let store = BrokerOutcomeStore(storeDirectory: dir, now: { BrokerFixture.now })
            let failed = await store.loadFailed
            let snapshot = await store.snapshot()
            XCTAssertTrue(failed, name); XCTAssertEqual(snapshot.buckets, [], name)
            XCTAssertEqual(try Data(contentsOf: backup), data, name)
            try Data("different invalid file".utf8).write(to: url)
            let second = BrokerOutcomeStore(storeDirectory: dir)
            _ = await second.snapshot()
            XCTAssertEqual(try Data(contentsOf: backup), data, name)
        }
        let dir = try directory()
        let url = dir.appendingPathComponent(BrokerOutcomeStore.fileName)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let unreadable = await BrokerOutcomeStore(storeDirectory: dir).loadFailed
        XCTAssertTrue(unreadable)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.appendingPathExtension("bak").path))
    }
    func test_byteKeysKeepCanonicalUnicodeSpellingsSeparateAndRejectControls() async throws {
        let store = BrokerOutcomeStore(storeDirectory: try directory(), now: { BrokerFixture.now })
        for role in ["é", "e\u{0301}", "z", "a\u{2028}b", "bad\u{200b}role", "bad\u{007f}role"] {
            try await store.notePick(Self.record(role: role))
        }
        let buckets = await store.snapshot().buckets
        XCTAssertEqual(buckets.count, 4)
        XCTAssertEqual(buckets.map { Array($0.role.utf8) }, ["a\u{2028}b", "e\u{0301}", "z", "é"].map { Array($0.utf8) })
    }


    // MARK: Rejected reports (#428)

    /// The canonical bytes `pinemeterd` writes for the same refusals
    /// (`rejectedRollupBytes` in the Go store tests).
    private static let rejectedRollupBytes = #"{"buckets":[],"rejected_reports":["# +
        #"{"count":2,"day":"2023-11-14","reason":"bad_value"},"# +
        #"{"count":1,"day":"2023-11-14","reason":"unknown_field"},"# +
        #"{"count":1,"day":"2023-11-15","reason":"bad_value"}],"version":1}"#

    func test_rejectedReportsCountByDayAndReasonAndMatchGoBytes() async throws {
        let dir = try directory()
        let clock = OutcomeTestClock(BrokerFixture.now)
        let store = BrokerOutcomeStore(storeDirectory: dir, now: { clock.now })
        try await store.noteRejectedReport(.badValue)
        try await store.noteRejectedReport(.unknownField)
        try await store.noteRejectedReport(.badValue)
        clock.now = BrokerFixture.now.addingTimeInterval(86400)
        try await store.noteRejectedReport(.badValue)
        let url = dir.appendingPathComponent(BrokerOutcomeStore.fileName)
        XCTAssertEqual(String(decoding: try Data(contentsOf: url), as: UTF8.self), Self.rejectedRollupBytes)

        let reloaded = BrokerOutcomeStore(storeDirectory: dir, now: { clock.now })
        let loadFailed = await reloaded.loadFailed
        let snapshot = await reloaded.snapshot()
        XCTAssertFalse(loadFailed)
        XCTAssertEqual(snapshot.rejectedReports.map(\.count), [2, 1, 1])
        XCTAssertEqual(snapshot.rejectedReports.map(\.reason), ["bad_value", "unknown_field", "bad_value"])
    }

    func test_rollupWithoutRefusalsKeepsTheSavedShapeAndOldFilesStillLoad() async throws {
        let dir = try directory()
        let store = BrokerOutcomeStore(storeDirectory: dir, now: { BrokerFixture.now })
        try await store.notePick(Self.record())
        let url = dir.appendingPathComponent(BrokerOutcomeStore.fileName)
        let written = String(decoding: try Data(contentsOf: url), as: UTF8.self)
        XCTAssertFalse(written.contains("rejected_reports"))

        let oldDir = try directory()
        try Data(#"{"buckets":[],"version":1}"#.utf8).write(to: oldDir.appendingPathComponent(BrokerOutcomeStore.fileName))
        let old = BrokerOutcomeStore(storeDirectory: oldDir, now: { BrokerFixture.now })
        let oldFailed = await old.loadFailed
        let oldSnapshot = await old.snapshot()
        XCTAssertFalse(oldFailed)
        XCTAssertEqual(oldSnapshot.rejectedReports, [])
    }

    func test_rejectedReportsAgeOutWithRetentionAndMalformedEntriesAreRefused() async throws {
        let dir = try directory()
        let clock = OutcomeTestClock(BrokerFixture.now)
        let store = BrokerOutcomeStore(storeDirectory: dir, now: { clock.now })
        try await store.noteRejectedReport(.badStatus)
        clock.now = BrokerFixture.now.addingTimeInterval(180 * 86400)
        try await store.noteRejectedReport(.other)
        let snapshot = await store.snapshot()
        XCTAssertEqual(snapshot.rejectedReports.map(\.reason), ["other"])

        for entry in [
            #"{"day":"2023-11-14","reason":"bad_value"}"#,
            #"{"count":0,"day":"2023-11-14","reason":"bad_value"}"#,
            #"{"count":1,"day":"2023-11-14","reason":"free text"}"#,
            #"{"count":1,"day":"2023-13-14","reason":"bad_value"}"#,
        ] {
            let bad = try directory()
            let document = #"{"buckets":[],"rejected_reports":["# + entry + #"],"version":1}"#
            try Data(document.utf8).write(to: bad.appendingPathComponent(BrokerOutcomeStore.fileName))
            let rejected = BrokerOutcomeStore(storeDirectory: bad, now: { BrokerFixture.now })
            let failed = await rejected.loadFailed
            XCTAssertTrue(failed, entry)
        }
    }

    // MARK: 24-hour sweep of decisions without a terminal report (#428)

    /// The canonical bytes `pinemeterd` writes for the same scenario
    /// (`unreportedRollupBytes` in the Go store tests).
    private static let unreportedRollupBytes = #"{"buckets":[],"unreported_decisions":["# +
        #"{"caller":"claude-code","count":3,"day":"2023-11-13","role":"execution","route":"native"},"# +
        #"{"caller":"codex","count":1,"day":"2023-11-13","role":"review","route":"codex"}],"# +
        #""unreported_swept_through":"2023-11-13T22:13:20Z","version":1}"#

    private static func openDecision(_ id: String, caller: String, role: String, route: BrokerPolicy.Route,
                                     hoursAgo: Double, status: BrokerLifecycleStatus? = nil) -> BrokerAuditRecord {
        var record = BrokerAuditRecord(
            decisionID: id, timestamp: BrokerFixture.now.addingTimeInterval(-hoursAgo * 3600),
            role: role, caller: caller, candidate: "\(route.rawValue)/model-v1", route: route,
            agentModel: nil, invocation: .agent(model: "model-v1"), effort: .high,
            reason: "available", source: .policy, degraded: false, oracle: .absent,
            candidatesTried: [], pickBasis: .quality)
        switch status {
        case nil: break
        case .started?: record.started = BrokerLifecycleReport(decisionID: id, status: .started)
        case let status?: record.terminal = BrokerLifecycleReport(decisionID: id, status: status)
        }
        return record
    }

    /// Three open claude-code decisions (one only started), one open codex review, one
    /// completed decision and one still inside its 24 hours.
    private static func unreportedScenario() -> [BrokerAuditRecord] {
        [
            openDecision("a", caller: "claude-code", role: "execution", route: .native, hoursAgo: 30),
            openDecision("b", caller: "claude-code", role: "execution", route: .native, hoursAgo: 30),
            openDecision("c", caller: "claude-code", role: "execution", route: .native, hoursAgo: 30, status: .completed),
            openDecision("d", caller: "codex", role: "review", route: .codex, hoursAgo: 25),
            openDecision("e", caller: "claude-code", role: "execution", route: .native, hoursAgo: 23),
            openDecision("f", caller: "claude-code", role: "execution", route: .native, hoursAgo: 26, status: .started),
        ]
    }

    func test_sweepCountsDecisionsWithoutATerminalReportAndMatchesGoBytes() async throws {
        let dir = try directory()
        let clock = OutcomeTestClock(BrokerFixture.now)
        let store = BrokerOutcomeStore(storeDirectory: dir, now: { clock.now })
        var records = Self.unreportedScenario()
        let due = await store.unreportedSweepDue()
        XCTAssertTrue(due, "the first sweep must be due")
        try await store.sweepUnreported(records)
        let url = dir.appendingPathComponent(BrokerOutcomeStore.fileName)
        let written = try Data(contentsOf: url)
        XCTAssertEqual(String(decoding: written, as: UTF8.self), Self.unreportedRollupBytes)

        // Inside the hour nothing is due and nothing is written.
        clock.now = clock.now.addingTimeInterval(30 * 60)
        let dueSoon = await store.unreportedSweepDue()
        XCTAssertFalse(dueSoon)
        try await store.sweepUnreported(records)
        XCTAssertEqual(try Data(contentsOf: url), written, "an undue sweep rewrote the rollup")

        // Two hours on, decision e has aged past 24h and is counted once; a late terminal
        // report on a (already counted) does not take the count back.
        clock.now = clock.now.addingTimeInterval(90 * 60)
        records[0].terminal = BrokerLifecycleReport(decisionID: "a", status: .completed)
        try await store.sweepUnreported(records)
        let snapshot = await store.snapshot()
        XCTAssertEqual(snapshot.unreportedDecisions.filter { $0.caller == "claude-code" }.map(\.count).reduce(0, +), 4)
        XCTAssertEqual(snapshot.unreportedSweptThrough, "2023-11-14T00:13:20Z")
    }

    func test_sweepWatermarkSurvivesAReloadSoDecisionsAreNotCountedTwice() async throws {
        let dir = try directory()
        let records = Self.unreportedScenario()
        try await BrokerOutcomeStore(storeDirectory: dir, now: { BrokerFixture.now }).sweepUnreported(records)
        let reopened = BrokerOutcomeStore(storeDirectory: dir, now: { BrokerFixture.now })
        let failed = await reopened.loadFailed
        let due = await reopened.unreportedSweepDue()
        XCTAssertFalse(failed)
        XCTAssertFalse(due)
        try await reopened.sweepUnreported(records)
        let url = dir.appendingPathComponent(BrokerOutcomeStore.fileName)
        XCTAssertEqual(String(decoding: try Data(contentsOf: url), as: UTF8.self), Self.unreportedRollupBytes)
    }

    func test_sweepWithNothingOpenStillMovesTheWatermark() async throws {
        let dir = try directory()
        let store = BrokerOutcomeStore(storeDirectory: dir, now: { BrokerFixture.now })
        try await store.sweepUnreported([])
        let url = dir.appendingPathComponent(BrokerOutcomeStore.fileName)
        XCTAssertEqual(String(decoding: try Data(contentsOf: url), as: UTF8.self),
                       #"{"buckets":[],"unreported_swept_through":"2023-11-13T22:13:20Z","version":1}"#)
    }

    func test_sweepFilesAnUnusableLabelAsOtherAndAgesOutWithRetention() async throws {
        let clock = OutcomeTestClock(BrokerFixture.now)
        let store = BrokerOutcomeStore(storeDirectory: try directory(), now: { clock.now })
        try await store.sweepUnreported([
            Self.openDecision("x", caller: "caller\nwith newline", role: "execution", route: .native, hoursAgo: 30),
        ])
        let first = await store.snapshot().unreportedDecisions
        XCTAssertEqual(first.map(\.caller), ["other"])
        XCTAssertEqual(first.map(\.count), [1])

        clock.now = BrokerFixture.now.addingTimeInterval(181 * 86400)
        try await store.sweepUnreported([
            Self.openDecision("y", caller: "codex", role: "review", route: .codex, hoursAgo: -181 * 24 + 30),
        ])
        let second = await store.snapshot().unreportedDecisions
        XCTAssertEqual(second.map(\.caller), ["codex"], "entries older than the retention window are pruned")
    }

    func test_sweepTrimsOldestDaysPastTheEntryCap() async throws {
        var limits = BrokerOutcomeStore.Limits()
        limits.maxBuckets = 3
        let store = BrokerOutcomeStore(storeDirectory: try directory(), now: { BrokerFixture.now }, limits: limits)
        var records: [BrokerAuditRecord] = []
        for hours in [30.0, 54.0, 78.0] {
            records.append(Self.openDecision("a", caller: "claude-code", role: "execution", route: .native, hoursAgo: hours))
            records.append(Self.openDecision("b", caller: "codex", role: "review", route: .codex, hoursAgo: hours))
        }
        try await store.sweepUnreported(records)
        let snapshot = await store.snapshot()
        XCTAssertEqual(snapshot.unreportedDecisions.map(\.day), ["2023-11-13", "2023-11-13"])
        XCTAssertNotNil(snapshot.unreportedSweptThrough)
    }

    func test_sweepEntriesAgeOutWithTheirDayUnderTheByteCap() async throws {
        let picks = [Self.record(id: "p-old", daysAgo: 2), Self.record(id: "p-new", daysAgo: 0)]
        let measureDirectory = try directory()
        let measure = BrokerOutcomeStore(storeDirectory: measureDirectory, now: { BrokerFixture.now })
        for pick in picks { try await measure.notePick(pick) }
        let size = try Data(contentsOf: measureDirectory.appendingPathComponent(BrokerOutcomeStore.fileName)).count
        var limits = BrokerOutcomeStore.Limits()
        limits.maxFileBytes = size + 10 // room for the buckets, not for a sweep entry too
        let store = BrokerOutcomeStore(storeDirectory: try directory(), now: { BrokerFixture.now }, limits: limits)
        for pick in picks { try await store.notePick(pick) }
        let old = Self.openDecision("old", caller: "claude-code", role: "execution", route: .native, hoursAgo: 50)
        XCTAssertEqual(BrokerOutcomeStore.day(old.timestamp), "2023-11-12")
        try await store.sweepUnreported([old])
        let snapshot = await store.snapshot()
        XCTAssertEqual(snapshot.buckets.map(\.day), ["2023-11-14"])
        XCTAssertEqual(snapshot.unreportedDecisions, [], "the sweep entry of the dropped day must go with it")
        XCTAssertNotNil(snapshot.unreportedSweptThrough)
    }

    func test_sweepBoundaries() async throws {
        let clock = OutcomeTestClock(BrokerFixture.now)
        let store = BrokerOutcomeStore(storeDirectory: try directory(), now: { clock.now })
        let exact = Self.openDecision("exact", caller: "claude-code", role: "execution", route: .native, hoursAgo: 24)
        let younger = Self.openDecision("younger", caller: "codex", role: "review", route: .codex, hoursAgo: 24 - 1.0 / 3600)
        try await store.sweepUnreported([exact, younger])
        let first = await store.snapshot().unreportedDecisions
        XCTAssertEqual(first.map(\.caller), ["claude-code"], "only the decision exactly 24h old counts")
        clock.now = BrokerFixture.now.addingTimeInterval(3600 - 1)
        let early = await store.unreportedSweepDue()
        XCTAssertFalse(early)
        clock.now = BrokerFixture.now.addingTimeInterval(3600)
        let onTime = await store.unreportedSweepDue()
        XCTAssertTrue(onTime)
        try await store.sweepUnreported([exact, younger])
        let second = await store.snapshot().unreportedDecisions
        XCTAssertEqual(second.map(\.caller), ["claude-code", "codex"])
    }

    func test_sweepRulesOnLoadMatchGo() async throws {
        let entry = #"{"caller":"codex","count":1,"day":"2023-11-13","role":"review","route":"codex"}"#
        let missingKey = #"{"caller":"codex","count":1,"day":"2023-11-13","role":"review"}"#
        let zeroCount = #"{"caller":"codex","count":0,"day":"2023-11-13","role":"review","route":"codex"}"#
        func document(_ entries: String?, _ stamp: String?) -> String {
            var parts = [#""buckets":[]"#]
            if let entries { parts.append(#""unreported_decisions":[\#(entries)]"#) }
            if let stamp { parts.append(#""unreported_swept_through":"\#(stamp)""#) }
            parts.append(#""version":1"#)
            return "{" + parts.joined(separator: ",") + "}"
        }
        let cases: [(String, String, Bool)] = [
            ("old file without the sweep", document(nil, nil), true),
            ("watermark alone", document(nil, "2023-11-13T22:13:20Z"), true),
            ("entries without a watermark", document(entry, nil), false),
            ("entry missing a key", document(missingKey, "2023-11-13T22:13:20Z"), false),
            ("zero count", document(zeroCount, "2023-11-13T22:13:20Z"), false),
            ("duplicate key", document(entry + "," + entry, "2023-11-13T22:13:20Z"), false),
            ("bad watermark", document(nil, "yesterday"), false),
            ("empty watermark", document(nil, ""), false),
            ("watermark with an offset", document(nil, "2023-11-13T22:13:20+00:00"), false),
        ]
        for (name, text, loads) in cases {
            let dir = try directory()
            try Data(text.utf8).write(to: dir.appendingPathComponent(BrokerOutcomeStore.fileName))
            let store = BrokerOutcomeStore(storeDirectory: dir, now: { BrokerFixture.now })
            let failed = await store.loadFailed
            XCTAssertEqual(!failed, loads, name)
        }
    }
}

private final class OutcomeTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date
    init(_ date: Date) { value = date }
    var now: Date {
        get { lock.lock(); defer { lock.unlock() }; return value }
        set { lock.lock(); defer { lock.unlock() }; value = newValue }
    }
}
