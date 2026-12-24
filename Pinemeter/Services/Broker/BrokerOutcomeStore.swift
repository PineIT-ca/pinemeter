import Foundation
import Darwin

struct BrokerOutcomeBucket: Codable, Equatable, Sendable {
    var day: String
    var role: String
    var model: String
    var effort: String
    var pickBasis: String
    var backupRuns: Int = 0
    var completed: Int = 0
    var durationMSTotal: Int = 0
    var durationSamples: Int = 0
    var exhausted: Int = 0
    var failed: Int = 0
    var harnessVersionsOther: Int = 0
    var outputSamples: Int = 0
    var outputTokens: Int = 0
    var picks: Int = 0
    var reasoningSamples: Int = 0
    var reasoningTokens: Int = 0
    var servedModelsOther: Int = 0
    var tokenSamples: Int = 0
    var tokensTotal: Int = 0
    var verdictsIssued: [String: Int] = Dictionary(uniqueKeysWithValues: BrokerReviewVerdict.allCases.map { ($0.rawValue, 0) })
    var verdictsReceived: [String: Int] = Dictionary(uniqueKeysWithValues: BrokerReviewVerdict.allCases.map { ($0.rawValue, 0) })
    var servedModels: [String: Int] = [:]
    var harnessVersions: [String: Int] = [:]
    private enum CodingKeys: String, CodingKey {
        case day = "day"
        case role = "role"
        case model = "model"
        case effort = "effort"
        case pickBasis = "pick_basis"
        case backupRuns = "backup_runs"
        case completed = "completed"
        case durationMSTotal = "duration_ms_total"
        case durationSamples = "duration_samples"
        case exhausted = "exhausted"
        case failed = "failed"
        case harnessVersionsOther = "harness_versions_other"
        case outputSamples = "output_samples"
        case outputTokens = "output_tokens"
        case picks = "picks"
        case reasoningSamples = "reasoning_samples"
        case reasoningTokens = "reasoning_tokens"
        case servedModelsOther = "served_models_other"
        case tokenSamples = "token_samples"
        case tokensTotal = "tokens_total"
        case verdictsIssued = "verdicts_issued"
        case verdictsReceived = "verdicts_received"
        case servedModels = "served_models"
        case harnessVersions = "harness_versions"
    }
    var key: [String] { [day, role, model, effort, pickBasis] }
    var counters: [Int] { [backupRuns, completed, durationMSTotal, durationSamples, exhausted, failed, harnessVersionsOther, outputSamples, outputTokens, picks, reasoningSamples, reasoningTokens, servedModelsOther, tokenSamples, tokensTotal] }
}

/// Refused `report` calls for one UTC day and one bounded reason (#428). No
/// decision, caller or field text is ever stored here.
struct BrokerRejectedReportBucket: Codable, Equatable, Sendable {
    var day: String
    var reason: String
    var count: Int
    var key: [String] { [day, reason] }
}

/// Decisions picked on `day` that still had no terminal report 24 hours later
/// (#428). Only the caller, role and route the audit record already holds are
/// kept: no decision id, thread or free text.
struct BrokerUnreportedDecisionsBucket: Codable, Equatable, Sendable {
    var day: String
    var caller: String
    var role: String
    var route: String
    var count: Int
    var key: [String] { [day, caller, role, route] }
}

struct BrokerOutcomeRollup: Codable, Equatable, Sendable {
    var version: Int = 1
    var buckets: [BrokerOutcomeBucket] = []
    /// Written only when non-empty, so a rollup that has never seen a refused
    /// report stays byte-identical to the shape saved before #428, and an old
    /// file without the key still decodes.
    var rejectedReports: [BrokerRejectedReportBucket] = []
    /// The 24-hour sweep (#428): both are written only once a sweep has run.
    /// `unreportedSweptThrough` is the watermark (UTC, whole seconds) at or before
    /// which every pick has been looked at, so no decision is counted twice.
    var unreportedDecisions: [BrokerUnreportedDecisionsBucket] = []
    var unreportedSweptThrough: String? = nil
    private enum CodingKeys: String, CodingKey {
        case version, buckets
        case rejectedReports = "rejected_reports"
        case unreportedDecisions = "unreported_decisions"
        case unreportedSweptThrough = "unreported_swept_through"
    }
}

extension BrokerOutcomeRollup {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(Int.self, forKey: .version)
        buckets = try container.decode([BrokerOutcomeBucket].self, forKey: .buckets)
        rejectedReports = try container.decodeIfPresent([BrokerRejectedReportBucket].self, forKey: .rejectedReports) ?? []
        unreportedDecisions = try container.decodeIfPresent([BrokerUnreportedDecisionsBucket].self, forKey: .unreportedDecisions) ?? []
        unreportedSweptThrough = try container.decodeIfPresent(String.self, forKey: .unreportedSweptThrough)
    }
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(version, forKey: .version)
        try container.encode(buckets, forKey: .buckets)
        if !rejectedReports.isEmpty { try container.encode(rejectedReports, forKey: .rejectedReports) }
        if !unreportedDecisions.isEmpty { try container.encode(unreportedDecisions, forKey: .unreportedDecisions) }
        if let unreportedSweptThrough, !unreportedSweptThrough.isEmpty {
            try container.encode(unreportedSweptThrough, forKey: .unreportedSweptThrough)
        }
    }
}

enum BrokerOutcomeStoreError: Error, Equatable { case fullStore, invalidRollup }

actor BrokerOutcomeStore {
    static let fileName = "broker-outcomes.json"
    struct Limits: Sendable {
        var retentionDays = 180
        var maxBuckets = 8192
        var maxFileBytes = 4 * 1024 * 1024
        var maxCounter = 9_007_199_254_740_991
        var maxMapEntries = 4
        static let production = Limits()
    }
    private let storeURL: URL
    private let writer: BrokerAuditStore.Writer
    private let now: @Sendable () -> Date
    private let limits: Limits
    private var rollup = BrokerOutcomeRollup()
    private(set) var loadFailed = false

    init(fileManager: FileManager = .default, storeDirectory: URL? = nil,
         writer: @escaping BrokerAuditStore.Writer = { try $0.write(to: $1, options: .atomic) },
         now: @escaping @Sendable () -> Date = { Date() }, limits: Limits = .production) {
        let directory = BrokerStorePaths.applicationSupportDirectory(fileManager: fileManager, requestedDirectory: storeDirectory)
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        storeURL = directory.appendingPathComponent(Self.fileName)
        self.writer = writer
        self.now = now
        self.limits = limits
        let loaded = Self.readState(from: storeURL, limits: limits, fileManager: fileManager)
        rollup = loaded.rollup
        loadFailed = loaded.failed
    }

    func snapshot() -> BrokerOutcomeRollup { rollup }

    static func bucket(for record: BrokerAuditRecord, actual: Bool = false) -> BrokerOutcomeBucket? {
        guard let basis = record.pickBasis, validLabel(record.role),
              record.timestamp.timeIntervalSinceReferenceDate.isFinite else { return nil }
        let backup = actual ? record.reconciledBackup : nil
        let candidate = backup?.candidate ?? record.candidate
        let effort = backup.map { $0.invocation.effort } ?? record.effort
        let model = candidate.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).last.map(String.init) ?? candidate
        return BrokerOutcomeBucket(day: day(record.timestamp), role: record.role, model: model,
                                   effort: effort?.rawValue ?? "default", pickBasis: basis.rawValue)
    }

    static func day(_ date: Date) -> String {
        dayFormatter().string(from: date)
    }
    private static func dayFormatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.isLenient = false
        return formatter
    }
    private static func sameKey(_ a: [String], _ b: [String]) -> Bool {
        zip(a, b).allSatisfy { $0.utf8.elementsEqual($1.utf8) }
    }
    static func validLabel(_ value: String) -> Bool {
        !value.isEmpty && value.unicodeScalars.count <= 128 && !value.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }
    static func ordered(_ a: BrokerOutcomeBucket, _ b: BrokerOutcomeBucket) -> Bool {
        for (left, right) in zip(a.key, b.key) where left.utf8.elementsEqual(right.utf8) == false {
            return left.utf8.lexicographicallyPrecedes(right.utf8)
        }
        return false
    }
    static func orderedRejected(_ a: BrokerRejectedReportBucket, _ b: BrokerRejectedReportBucket) -> Bool {
        for (left, right) in zip(a.key, b.key) where left.utf8.elementsEqual(right.utf8) == false {
            return left.utf8.lexicographicallyPrecedes(right.utf8)
        }
        return false
    }
    static func orderedUnreported(_ a: BrokerUnreportedDecisionsBucket, _ b: BrokerUnreportedDecisionsBucket) -> Bool {
        for (left, right) in zip(a.key, b.key) where left.utf8.elementsEqual(right.utf8) == false {
            return left.utf8.lexicographicallyPrecedes(right.utf8)
        }
        return false
    }
    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
    private func update(_ buckets: inout [BrokerOutcomeBucket], bucket: BrokerOutcomeBucket,
                        change: (inout BrokerOutcomeBucket) -> Void) {
        let index: Int
        if let found = buckets.firstIndex(where: { Self.sameKey($0.key, bucket.key) }) { index = found }
        else { buckets.append(bucket); index = buckets.count - 1 }
        change(&buckets[index])
    }
    func notePick(_ record: BrokerAuditRecord) throws {
        guard let bucket = Self.bucket(for: record) else { return }
        var buckets = rollup.buckets
        update(&buckets, bucket: bucket) { $0.picks = adding($0.picks) }
        try persist(buckets, rejected: rollup.rejectedReports, target: bucket)
    }
    /// Counts one refused `report` call under `reason` for today's UTC day.
    func noteRejectedReport(_ reason: BrokerReportRejectReason) throws {
        var rejected = rollup.rejectedReports
        let day = Self.day(now())
        if let index = rejected.firstIndex(where: { Self.sameKey($0.key, [day, reason.rawValue]) }) {
            rejected[index].count = adding(rejected[index].count)
        } else {
            rejected.append(BrokerRejectedReportBucket(day: day, reason: reason.rawValue, count: 1))
        }
        try persist(rollup.buckets, rejected: rejected, target: nil)
    }
    /// A decision is counted once, when its pick is more than this old and it has no terminal report.
    static let unreportedAfter: TimeInterval = 24 * 3600
    static let unreportedSweepInterval: Int = 3600
    private static let unreportedOtherLabel = "other"

    private func unreportedCutoff() -> Int { Int(floor(now().timeIntervalSince1970 - Self.unreportedAfter)) }
    private static func stamp(_ seconds: Int) -> String {
        stampFormatter().string(from: Date(timeIntervalSince1970: TimeInterval(seconds)))
    }
    private static func stampSeconds(_ text: String) -> Int? {
        guard text.range(of: #"\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\z"#, options: .regularExpression) != nil,
              !text.hasPrefix("0000"),
              let date = stampFormatter().date(from: text), stampFormatter().string(from: date) == text else { return nil }
        return Int(date.timeIntervalSince1970)
    }
    private static func stampFormatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'"
        formatter.isLenient = false
        return formatter
    }

    /// The cheap check callers make before reading the audit records: the first
    /// sweep is always due, later ones at most hourly.
    func unreportedSweepDue() -> Bool {
        if loadFailed { return false }
        guard let text = rollup.unreportedSweptThrough, !text.isEmpty else { return true }
        guard let through = Self.stampSeconds(text) else { return false }
        return unreportedCutoff() >= through + Self.unreportedSweepInterval
    }

    /// Counts every record picked after the last sweep and no later than 24
    /// hours ago that has no terminal report, then moves the watermark. A failed
    /// write leaves the watermark where it was.
    func sweepUnreported(_ records: [BrokerAuditRecord]) throws {
        guard unreportedSweepDue() else { return }
        let cutoff = unreportedCutoff()
        let through = rollup.unreportedSweptThrough.flatMap(Self.stampSeconds)
        func label(_ value: String) -> String { Self.validLabel(value) ? value : Self.unreportedOtherLabel }
        var entries = rollup.unreportedDecisions
        for record in records {
            if let terminal = record.terminal, terminal.status.isTerminal { continue }
            let at = Int(floor(record.timestamp.timeIntervalSince1970))
            if at > cutoff { continue }
            if let through, at <= through { continue }
            let entry = BrokerUnreportedDecisionsBucket(
                day: Self.day(record.timestamp), caller: label(record.caller), role: label(record.role),
                route: label(record.route.rawValue), count: 1)
            if let index = entries.firstIndex(where: { Self.sameKey($0.key, entry.key) }) {
                entries[index].count = adding(entries[index].count)
            } else {
                entries.append(entry)
            }
        }
        try persist(rollup.buckets, rejected: rollup.rejectedReports, target: nil,
                    unreported: entries, sweptThrough: Self.stamp(cutoff))
    }
    func noteTerminal(_ record: BrokerAuditRecord, reviewed: [BrokerAuditRecord]) throws {
        guard let terminal = record.terminal, terminal.status.isTerminal,
              let actual = Self.bucket(for: record, actual: true) else { return }
        var buckets = rollup.buckets
        update(&buckets, bucket: actual) { bucket in
            if let outcome = record.outcome {
                if (outcome.backupIndex ?? 0) > 0 { bucket.backupRuns = adding(bucket.backupRuns, 1) }
                countLabel(outcome.servedModel, map: &bucket.servedModels, other: &bucket.servedModelsOther)
                countLabel(outcome.harnessVersion, map: &bucket.harnessVersions, other: &bucket.harnessVersionsOther)
            }
            switch terminal.status {
            case .completed:
                bucket.completed = adding(bucket.completed, 1)
                let tokens = [terminal.actualInputTokens, terminal.actualCachedInputTokens, terminal.actualCacheCreationInputTokens, terminal.actualOutputTokens].compactMap { $0 }
                if let total = record.outcome?.totalTokens ?? (tokens.isEmpty ? nil : tokens.reduce(0, +)) {
                    bucket.tokenSamples = adding(bucket.tokenSamples, 1); bucket.tokensTotal = adding(bucket.tokensTotal, total)
                }
                if let output = terminal.actualOutputTokens { bucket.outputSamples = adding(bucket.outputSamples, 1); bucket.outputTokens = adding(bucket.outputTokens, output) }
                if let reasoning = terminal.actualReasoningTokens { bucket.reasoningSamples = adding(bucket.reasoningSamples, 1); bucket.reasoningTokens = adding(bucket.reasoningTokens, reasoning) }
                if let duration = terminal.durationMS { bucket.durationSamples = adding(bucket.durationSamples, 1); bucket.durationMSTotal = adding(bucket.durationMSTotal, duration) }
            case .failed: bucket.failed = adding(bucket.failed, 1)
            case .exhausted: bucket.exhausted = adding(bucket.exhausted, 1)
            case .started: break
            }
        }
        if terminal.status == .completed, let verdict = record.outcome?.reviewVerdict {
            update(&buckets, bucket: actual) { $0.verdictsIssued[verdict.rawValue] = adding($0.verdictsIssued[verdict.rawValue, default: 0]) }
            for worker in reviewed {
                if let workerBucket = Self.bucket(for: worker, actual: true) {
                    update(&buckets, bucket: workerBucket) { $0.verdictsReceived[verdict.rawValue] = adding($0.verdictsReceived[verdict.rawValue, default: 0]) }
                }
            }
        }
        try persist(buckets, rejected: rollup.rejectedReports, target: actual)
    }
    private func countLabel(_ value: String?, map: inout [String: Int], other: inout Int) {
        guard let value else { return }
        if map[value] != nil || map.count < limits.maxMapEntries { map[value] = adding(map[value, default: 0]) }
        else { other = adding(other) }
    }
    private func adding(_ value: Int, _ increment: Int = 1) -> Int {
        if increment > limits.maxCounter - value { return limits.maxCounter }
        return value + increment
    }
    /// A nil `target` is a rejected-report update, which has no bucket of its own to keep.
    /// `unreported` and `sweptThrough` default to what is stored, so only a sweep passes them.
    private func persist(_ buckets: [BrokerOutcomeBucket], rejected: [BrokerRejectedReportBucket],
                         target: BrokerOutcomeBucket?,
                         unreported: [BrokerUnreportedDecisionsBucket]? = nil, sweptThrough: String? = nil) throws {
        let cutoff = Self.day(now().addingTimeInterval(Double(-(limits.retentionDays - 1)) * 86400))
        var prospective = BrokerOutcomeRollup(
            buckets: buckets.filter { $0.day >= cutoff }.sorted(by: Self.ordered),
            rejectedReports: rejected.filter { $0.day >= cutoff }.sorted(by: Self.orderedRejected),
            unreportedDecisions: (unreported ?? rollup.unreportedDecisions).filter { $0.day >= cutoff }.sorted(by: Self.orderedUnreported),
            unreportedSweptThrough: sweptThrough ?? rollup.unreportedSweptThrough)
        func dropOldestDay() -> Bool {
            guard let first = prospective.buckets.first, let last = prospective.buckets.last, first.day != last.day else { return false }
            prospective.buckets.removeAll { $0.day == first.day }
            // The sweep's own entries share the byte budget, so they age out with the buckets.
            prospective.unreportedDecisions.removeAll { $0.day <= first.day }
            return true
        }
        func retained() -> Bool {
            guard let target else { return true }
            return prospective.buckets.contains { Self.sameKey($0.key, target.key) }
        }
        while prospective.buckets.count > limits.maxBuckets, dropOldestDay() {}
        // The sweep's entries share the bucket cap. They are sorted by day, so the
        // oldest day goes first, as it does for buckets.
        while prospective.unreportedDecisions.count > limits.maxBuckets,
              let first = prospective.unreportedDecisions.first, let last = prospective.unreportedDecisions.last,
              first.day != last.day {
            prospective.unreportedDecisions.removeAll { $0.day == first.day }
        }
        guard prospective.buckets.count <= limits.maxBuckets, prospective.unreportedDecisions.count <= limits.maxBuckets,
              retained() else { throw BrokerOutcomeStoreError.fullStore }
        guard Self.valid(prospective, limits: limits) else { throw BrokerOutcomeStoreError.invalidRollup }
        var data = try Self.encoder().encode(prospective)
        while data.count > limits.maxFileBytes, dropOldestDay() { data = try Self.encoder().encode(prospective) }
        guard data.count <= limits.maxFileBytes, retained() else { throw BrokerOutcomeStoreError.fullStore }
        try writer(data, storeURL)
        rollup = prospective
    }
    private static func valid(_ rollup: BrokerOutcomeRollup, limits: Limits) -> Bool {
        guard rollup.version == 1, rollup.buckets.count <= limits.maxBuckets else { return false }
        let formatter = dayFormatter()
        let verdictKeys = Set(BrokerReviewVerdict.allCases.map(\.rawValue))
        var seen: Set<[Data]> = []
        var seenRejected: Set<[Data]> = []
        guard rollup.rejectedReports.count <= limits.retentionDays * BrokerReportRejectReason.allCases.count else { return false }
        for entry in rollup.rejectedReports {
            guard entry.day.range(of: #"\A[0-9]{4}-[0-9]{2}-[0-9]{2}\z"#, options: .regularExpression) != nil,
                  !entry.day.hasPrefix("0000"),
                  let date = formatter.date(from: entry.day), formatter.string(from: date) == entry.day,
                  BrokerReportRejectReason(rawValue: entry.reason) != nil,
                  entry.count >= 1, entry.count <= limits.maxCounter,
                  seenRejected.insert(entry.key.map { Data($0.utf8) }).inserted else { return false }
        }
        func counterOK(_ value: Int) -> Bool { value >= 0 && value <= limits.maxCounter }
        guard rollup.unreportedDecisions.count <= limits.maxBuckets else { return false }
        if let through = rollup.unreportedSweptThrough {
            guard stampSeconds(through) != nil else { return false }
        } else if !rollup.unreportedDecisions.isEmpty {
            return false
        }
        var seenUnreported: Set<[Data]> = []
        for entry in rollup.unreportedDecisions {
            guard entry.day.range(of: #"\A[0-9]{4}-[0-9]{2}-[0-9]{2}\z"#, options: .regularExpression) != nil,
                  !entry.day.hasPrefix("0000"),
                  let date = formatter.date(from: entry.day), formatter.string(from: date) == entry.day,
                  [entry.caller, entry.role, entry.route].allSatisfy(validLabel),
                  entry.count >= 1, counterOK(entry.count),
                  seenUnreported.insert(entry.key.map { Data($0.utf8) }).inserted else { return false }
        }
        func verdictsOK(_ values: [String: Int]) -> Bool {
            Set(values.keys) == verdictKeys && values.values.allSatisfy(counterOK)
        }
        func labelsOK(_ values: [String: Int], normalize: (String) -> String?) -> Bool {
            values.count <= limits.maxMapEntries && values.allSatisfy { normalize($0.key) == $0.key && counterOK($0.value) }
        }
        for bucket in rollup.buckets {
            guard bucket.day.range(of: #"\A[0-9]{4}-[0-9]{2}-[0-9]{2}\z"#, options: .regularExpression) != nil,
                  !bucket.day.hasPrefix("0000"),
                  let date = formatter.date(from: bucket.day), formatter.string(from: date) == bucket.day,
                  [bucket.role, bucket.model, bucket.effort, bucket.pickBasis].allSatisfy(validLabel),
                  seen.insert(bucket.key.map { Data($0.utf8) }).inserted,
                  bucket.counters.allSatisfy(counterOK),
                  verdictsOK(bucket.verdictsIssued), verdictsOK(bucket.verdictsReceived),
                  labelsOK(bucket.servedModels, normalize: BrokerOutcomeText.normalizedServedModel),
                  labelsOK(bucket.harnessVersions, normalize: BrokerOutcomeText.normalizedHarnessVersion) else { return false }
        }
        return true
    }
    private static func readState(from url: URL, limits: Limits, fileManager: FileManager) -> (rollup: BrokerOutcomeRollup, failed: Bool) {
        let descriptor = url.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC) } ?? -1
        }
        if descriptor < 0, errno == ENOENT { return (BrokerOutcomeRollup(), false) }
        func rejected() -> (BrokerOutcomeRollup, Bool) {
            let backup = url.appendingPathExtension("bak")
            if !fileManager.fileExists(atPath: backup.path),
               let attributes = try? fileManager.attributesOfItem(atPath: url.path),
               attributes[.type] as? FileAttributeType == .typeRegular {
                try? fileManager.copyItem(at: url, to: backup)
            }
            return (BrokerOutcomeRollup(), true)
        }
        guard descriptor >= 0 else { return rejected() }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var status = stat()
        guard fstat(descriptor, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG,
              status.st_nlink <= 1, status.st_size > 0, status.st_size <= Int64(limits.maxFileBytes),
              let data = try? handle.read(upToCount: limits.maxFileBytes + 1), data.count <= limits.maxFileBytes,
              let loaded = try? JSONDecoder().decode(BrokerOutcomeRollup.self, from: data),
              valid(loaded, limits: limits) else { return rejected() }
        return (loaded, false)
    }
}
