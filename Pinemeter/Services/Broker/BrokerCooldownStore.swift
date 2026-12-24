//
//  BrokerCooldownStore.swift
//  Pinemeter
//
//  Persisted cooldown map for the `down`/`up` tools, read-merged with the
//  reference broker CLI's own exhaustion cooldowns
//  (`~/.model-broker/cooldowns.json`) so a lane that CLI marked down over a
//  hidden quota wall is not recommended by Pinemeter either (RESEARCH Open
//  Questions 1 and 3). The file is optional: absent on any machine that never
//  ran that CLI, which is the normal case.
//
//  Local holds, CLI suppressions and their audit commit in one atomic write.
//

import Foundation
import Darwin

enum BrokerCooldownError: Error, Equatable {
    case invalidTarget
    case capacityExceeded
    case stateUnavailable
}

enum BrokerCooldownResetSource: Sendable {
    case activity
    case degradedAlert
}

enum BrokerCooldownRelease: Equatable, Sendable {
    case released
    case releasedWithCLICooldown
    case noLocalHold
}

struct BrokerCooldownAuditEvent: Codable, Equatable, Sendable {
    enum Source: String, Codable, Sendable {
        case mcpUp = "mcp.up"
        case activityReset = "activity.reset"
        case degradedAlertReset = "degraded-alert.clear"
        case expiry
    }

    enum Reason: String, Codable, Sendable {
        case explicitUp = "explicit-up"
        case cliSuppressed = "cli-suppressed"
        case expired
    }

    let source: Source
    let caller: String
    let reason: Reason
    let priorExpiryMilliseconds: Int64
    let timestamp: Date
    let target: String
}

actor BrokerCooldownStore {
    typealias Writer = @Sendable (_ data: Data, _ url: URL) throws -> Void

    /// Guidance constant surfaced in the `down` tool's description text: the
    /// reference broker CLI's own T3 credit-wall exhaustion cooldown length.
    static let defaultT3ExhaustionSeconds: TimeInterval = 21600

    static let defaultDownMinutes = 60
    static let minDownMinutes = 1
    static let maxDownMinutes = 10080
    static let maxTargetScalars = 256
    static let maxEntries = 64
    static let maxFileSizeBytes = 1_024 * 1_024

    private static let cliResetMarker = "__pinemeter_cli_reset__"
    private static let auditKey = "__pinemeter_cooldown_audit__"
    private static let legacyExpiryKey = "__pinemeter_legacy_cli_expiry__"
    private static let auditCapacity = 256

    private let storeURL: URL
    private let cliCooldownsURL: URL
    private let now: @Sendable () -> Date
    private let writer: Writer
    private var lastReadableFile: InAppFile?

    /// Keep local hold dates flat and put audit data in the reserved reset
    /// marker. Milliseconds distinguish CLI extensions within the same second.
    private struct InAppFile: Codable {
        var cooldowns: [String: Date] = [:]
        var suppressedCLIExpiryMilliseconds: [String: Int64] = [:]
        var legacyCLISuppressUntil: Date?

        var audit: [BrokerCooldownAuditEvent] = []
        var isComplete = true

        init() {}

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: FileKey.self)
            let holdKeys = container.allKeys.filter { $0.stringValue != BrokerCooldownStore.cliResetMarker }
            guard holdKeys.count <= BrokerCooldownStore.maxEntries else {
                throw BrokerCooldownError.stateUnavailable
            }

            for key in holdKeys {
                guard BrokerCooldownStore.validTarget(key.stringValue),
                      let date = try? container.decode(Date.self, forKey: key) else {
                    isComplete = false
                    continue
                }
                cooldowns[key.stringValue] = date
            }

            let resetKey = FileKey(BrokerCooldownStore.cliResetMarker)
            if container.contains(resetKey) {
                if let legacyUntil = try? container.decode(Date.self, forKey: resetKey) {
                    legacyCLISuppressUntil = legacyUntil
                } else if let map = try? container.decode(SuppressionMap.self, forKey: resetKey) {
                    suppressedCLIExpiryMilliseconds = map.values
                    legacyCLISuppressUntil = map.legacyUntil
                    audit = map.audit
                } else {
                    isComplete = false
                }
            }
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: FileKey.self)
            for (key, date) in cooldowns {
                try container.encode(date, forKey: FileKey(key))
            }
            let resetKey = FileKey(BrokerCooldownStore.cliResetMarker)
            if !suppressedCLIExpiryMilliseconds.isEmpty || !audit.isEmpty {
                try container.encode(
                    SuppressionMap(
                        values: suppressedCLIExpiryMilliseconds, legacyUntil: legacyCLISuppressUntil, audit: audit
                    ),
                    forKey: resetKey
                )
            } else if let legacyCLISuppressUntil {
                try container.encode(legacyCLISuppressUntil, forKey: resetKey)
            }
        }
    }

    private struct SuppressionMap: Codable {
        var values: [String: Int64] = [:]
        var legacyUntil: Date?
        var audit: [BrokerCooldownAuditEvent]

        init(values: [String: Int64], legacyUntil: Date?, audit: [BrokerCooldownAuditEvent]) {
            self.values = values
            self.legacyUntil = legacyUntil
            self.audit = audit
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: FileKey.self)
            let auditKey = FileKey(BrokerCooldownStore.auditKey)
            let legacyKey = FileKey(BrokerCooldownStore.legacyExpiryKey)
            let keys = container.allKeys.filter {
                $0.stringValue != auditKey.stringValue && $0.stringValue != legacyKey.stringValue
            }
            audit = container.contains(auditKey)
                ? try container.decode([BrokerCooldownAuditEvent].self, forKey: auditKey) : []
            legacyUntil = container.contains(legacyKey) ? try container.decode(Date.self, forKey: legacyKey) : nil
            guard keys.count <= BrokerCooldownStore.maxEntries,
                  audit.count <= BrokerCooldownStore.auditCapacity,
                  audit.allSatisfy({ BrokerCooldownStore.validTarget($0.target)
                      && ["operator", "unknown"].contains($0.caller) }),
                  keys.allSatisfy({ BrokerCooldownStore.validTarget($0.stringValue) }) else {
                throw BrokerCooldownError.stateUnavailable
            }
            for key in keys {
                values[key.stringValue] = try container.decode(Int64.self, forKey: key)
            }
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: FileKey.self)
            for (key, expiry) in values {
                try container.encode(expiry, forKey: FileKey(key))
            }
            if !audit.isEmpty {
                try container.encode(audit, forKey: FileKey(BrokerCooldownStore.auditKey))
            }
            try container.encodeIfPresent(legacyUntil, forKey: FileKey(BrokerCooldownStore.legacyExpiryKey))
        }
    }

    private struct FileKey: CodingKey {
        let stringValue: String
        let intValue: Int? = nil

        init(_ stringValue: String) {
            self.stringValue = stringValue
        }

        init?(stringValue: String) {
            self.init(stringValue)
        }

        init?(intValue: Int) {
            return nil
        }
    }

    /// - Parameters:
    ///   - fileManager: Injectable for tests.
    ///   - storeDirectory: Directory the in-app cooldown file lives in. Defaults
    ///     to `Application Support/Pinemeter`. Injectable so tests use a temp dir.
    ///   - cliCooldownsURL: The reference broker CLI's cooldown file. Defaults to
    ///     `~/.model-broker/cooldowns.json`. Injectable so tests use a temp file.
    ///   - now: Injected clock; the only time source this store reads.
    init(
        fileManager: FileManager = .default,
        storeDirectory: URL? = nil,
        cliCooldownsURL: URL? = nil,
        now: @escaping @Sendable () -> Date = { Date() },
        writer: @escaping Writer = { data, url in
            try data.write(to: url, options: .atomic)
        }
    ) {
        let baseDirectory = BrokerStorePaths.applicationSupportDirectory(
            fileManager: fileManager,
            requestedDirectory: storeDirectory
        )
        try? fileManager.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        self.storeURL = baseDirectory.appendingPathComponent("broker-cooldowns.json")
        let defaultCLICooldownsURL = fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent(".model-broker", isDirectory: true)
            .appendingPathComponent("cooldowns.json")
        let requestedCLICooldownsURL = cliCooldownsURL ?? defaultCLICooldownsURL
        if BrokerStorePaths.isRunningTests,
           requestedCLICooldownsURL.standardizedFileURL == defaultCLICooldownsURL.standardizedFileURL {
            self.cliCooldownsURL = baseDirectory.appendingPathComponent("cli-cooldowns.json")
        } else {
            self.cliCooldownsURL = requestedCLICooldownsURL
        }
        self.now = now
        self.writer = writer
    }

    var resolvedStoreURL: URL { storeURL }
    var resolvedCLICooldownsURL: URL { cliCooldownsURL }

    /// Marks `target` unavailable until `now + minutes`. `minutes` clamps to
    /// 1...10080 (one week) and defaults to 60. Persists to the in-app file only.
    @discardableResult
    func down(target: String, minutes: Int? = nil) throws -> Date {
        let clampedMinutes = min(
            max(minutes ?? Self.defaultDownMinutes, Self.minDownMinutes),
            Self.maxDownMinutes
        )
        return try down(target: target) { currentNow in
            currentNow.addingTimeInterval(TimeInterval(clampedMinutes) * 60)
        }
    }

    func down(target: String, until: Date) throws -> Date {
        try down(target: target) { currentNow in
            min(max(until, currentNow.addingTimeInterval(TimeInterval(Self.minDownMinutes) * 60)),
                currentNow.addingTimeInterval(TimeInterval(Self.maxDownMinutes) * 60))
        }
    }

    private func down(target: String, deadline: (Date) -> Date) throws -> Date {
        guard Self.validTarget(target) else { throw BrokerCooldownError.invalidTarget }
        let currentNow = now()
        let requested = deadline(currentNow)
        var inApp = try readWritableFile(at: currentNow)
        removeExpiredEntries(from: &inApp, at: currentNow)
        guard inApp.cooldowns[target] != nil || inApp.cooldowns.count < Self.maxEntries else {
            throw BrokerCooldownError.capacityExceeded
        }
        let availableAt = max(inApp.cooldowns[target] ?? requested, requested)
        inApp.cooldowns[target] = availableAt
        try writeInAppFile(inApp)
        return availableAt
    }

    /// Release one exact local hold. The CLI exhaustion signal is independent.
    @discardableResult
    func up(target: String, isConfigured: Bool = true) throws -> BrokerCooldownRelease {
        guard Self.validTarget(target) else { throw BrokerCooldownError.invalidTarget }
        let currentNow = now()
        var inApp = try readWritableFile(at: currentNow)
        let cliStillActive = readCLIForSnapshot()[target].map {
            $0 > currentNow && !isSuppressed(target, expiry: $0, in: inApp, at: currentNow)
        } ?? false
        let localExpiry = inApp.cooldowns[target].flatMap { $0 > currentNow ? $0 : nil }
        guard isConfigured || localExpiry != nil || cliStillActive else {
            throw BrokerCooldownError.invalidTarget
        }
        guard let localExpiry else { return .noLocalHold }

        inApp.cooldowns.removeValue(forKey: target)
        appendAudit([event(target, localExpiry, source: .mcpUp, reason: .explicitUp, at: currentNow)], to: &inApp)
        try writeInAppFile(inApp)
        return cliStillActive ? .releasedWithCLICooldown : .released
    }

    /// Suppress current automatic CLI cooldowns while retaining local holds.
    @discardableResult
    func reset(source: BrokerCooldownResetSource) throws -> Bool {
        let currentNow = now()
        var inApp = try readWritableFile(at: currentNow)
        let cli = try readCLIFile()
        guard cli.isComplete else { throw BrokerCooldownError.stateUnavailable }
        let activeCLI = cli.entries.filter { $0.value > currentNow }
        let auditSource: BrokerCooldownAuditEvent.Source = source == .activity ? .activityReset : .degradedAlertReset
        let events = activeCLI.keys.sorted().compactMap { key -> BrokerCooldownAuditEvent? in
            guard let expiry = activeCLI[key],
                  !isSuppressed(key, expiry: expiry, in: inApp, at: currentNow) else { return nil }
            return event(key, expiry, source: auditSource, reason: .cliSuppressed, at: currentNow)
        }
        guard !events.isEmpty else { return false }

        inApp.suppressedCLIExpiryMilliseconds = activeCLI.mapValues(Self.expiryMilliseconds)
        inApp.legacyCLISuppressUntil = nil
        appendAudit(events, to: &inApp)
        try writeInAppFile(inApp)
        return true
    }

    func hasResettableCooldowns() -> Bool {
        let currentNow = now()
        guard let inApp = try? readWritableFile(at: currentNow),
              let cli = try? readCLIFile(), cli.isComplete else { return false }
        return cli.entries.contains { key, expiry in
            expiry > currentNow && !isSuppressed(key, expiry: expiry, in: inApp, at: currentNow)
        }
    }

    /// Merge local and CLI entries, retaining the later expiry for each key.
    /// An unhealthy local file can contribute readable holds, but is read-only.
    func mergedSnapshot() -> [String: Date] {
        let currentNow = now()
        let decoded = try? readInAppFile(at: currentNow)
        var inApp = lastReadableFile ?? InAppFile()
        if let decoded, decoded.isComplete {
            if removeExpiredEntries(from: &inApp, at: currentNow) {
                // Expiry still gates routing if persistence fails. A later read
                // retries pruning and commits the audit with it.
                try? writeInAppFile(inApp)
            }
        } else if decoded == nil, lastReadableFile != nil {
            inApp.cooldowns = inApp.cooldowns.filter { $0.value > currentNow }
            lastReadableFile = inApp
        }

        var merged = inApp.cooldowns
        for (key, expiry) in readCLIForSnapshot() {
            if isSuppressed(key, expiry: expiry, in: inApp, at: currentNow) { continue }
            merged[key] = max(merged[key] ?? expiry, expiry)
        }
        return merged.filter { $0.value > currentNow }
    }

    private func isSuppressed(_ target: String, expiry: Date, in file: InAppFile, at date: Date) -> Bool {
        if file.suppressedCLIExpiryMilliseconds[target] == Self.expiryMilliseconds(for: expiry) {
            return true
        }
        return file.legacyCLISuppressUntil.map { $0 > date && expiry <= $0 } ?? false
    }

    // MARK: - In-app file (read/write)

    private static func validTarget(_ key: String) -> Bool {
        !key.isEmpty && key.unicodeScalars.count <= maxTargetScalars
            && key != cliResetMarker && key != auditKey && key != legacyExpiryKey
    }

    private func readInAppFile(at date: Date) throws -> InAppFile {
        guard let data = try Self.readBoundedRegularFile(at: storeURL) else {
            // Refuse to recreate a file that disappeared after we read it.
            guard lastReadableFile == nil else { throw BrokerCooldownError.stateUnavailable }
            return InAppFile()
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let file = try decoder.decode(InAppFile.self, from: data)
        if file.isComplete {
            // A complete read or committed write supersedes the fallback,
            // including when an exact up removed a previously known entry.
            lastReadableFile = file
        } else {
            // Decode enough to keep every readable active hold in effect
            // across a later read failure. Only a complete file can be edited.
            var fallback = lastReadableFile ?? file
            fallback.cooldowns.merge(file.cooldowns, uniquingKeysWith: max)
            fallback.cooldowns = fallback.cooldowns.filter { $0.value > date }
            lastReadableFile = fallback
        }
        return file
    }

    private func readWritableFile(at date: Date) throws -> InAppFile {
        let file = try readInAppFile(at: date)
        guard file.isComplete else { throw BrokerCooldownError.stateUnavailable }
        return file
    }

    @discardableResult
    private func removeExpiredEntries(from file: inout InAppFile, at date: Date) -> Bool {
        let expired = file.cooldowns.filter { $0.value <= date }
        for key in expired.keys { file.cooldowns.removeValue(forKey: key) }
        appendAudit(expired.sorted { $0.key < $1.key }.map { key, expiry in
            event(key, expiry, source: .expiry, reason: .expired, at: date)
        }, to: &file)

        let suppressionCount = file.suppressedCLIExpiryMilliseconds.count
        file.suppressedCLIExpiryMilliseconds = file.suppressedCLIExpiryMilliseconds.filter {
            Self.date(forExpiryMilliseconds: $0.value) > date
        }
        let legacyExpired = file.legacyCLISuppressUntil.map { $0 <= date } ?? false
        if legacyExpired { file.legacyCLISuppressUntil = nil }
        return !expired.isEmpty || legacyExpired || suppressionCount != file.suppressedCLIExpiryMilliseconds.count
    }

    private func event(
        _ target: String, _ expiry: Date, source: BrokerCooldownAuditEvent.Source,
        reason: BrokerCooldownAuditEvent.Reason, at date: Date
    ) -> BrokerCooldownAuditEvent {
        let caller = source == .activityReset || source == .degradedAlertReset ? "operator" : "unknown"
        return BrokerCooldownAuditEvent(
            source: source, caller: caller, reason: reason,
            priorExpiryMilliseconds: Self.expiryMilliseconds(for: expiry), timestamp: date, target: target
        )
    }

    private func appendAudit(_ events: [BrokerCooldownAuditEvent], to file: inout InAppFile) {
        guard !events.isEmpty else { return }
        file.audit = Array((file.audit + events).suffix(Self.auditCapacity))
    }

    private func writeInAppFile(_ inApp: InAppFile) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(inApp)
        guard data.count <= Self.maxFileSizeBytes else { throw BrokerCooldownError.capacityExceeded }
        try writer(data, storeURL)
        lastReadableFile = inApp
    }

    private static func expiryMilliseconds(for date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1_000).rounded())
    }

    private static func date(forExpiryMilliseconds milliseconds: Int64) -> Date {
        Date(timeIntervalSince1970: Double(milliseconds) / 1_000)
    }

    // MARK: - CLI file (read-only)

    private func readCLIForSnapshot() -> [String: Date] {
        (try? readCLIFile())?.entries ?? [:]
    }

    /// Routing can read individual valid CLI entries. Reset requires the
    /// complete snapshot before replacing suppression bookkeeping.
    private func readCLIFile() throws -> (entries: [String: Date], isComplete: Bool) {
        guard let data = try Self.readBoundedRegularFile(at: cliCooldownsURL) else { return ([:], true) }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              object.count <= Self.maxEntries else {
            throw BrokerCooldownError.stateUnavailable
        }
        // The reference broker CLI writes this file with JS `Date.toISOString()`,
        // which always emits fractional seconds; the in-app file never does.
        // Try fractional first, then fall back to whole seconds, so both
        // shapes decode.
        let fractionalFormatter = ISO8601DateFormatter()
        fractionalFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let formatter = ISO8601DateFormatter()
        var result: [String: Date] = [:]
        for (key, value) in object {
            guard Self.validTarget(key) else { continue }
            guard let iso = value as? String else { continue }
            guard let date = fractionalFormatter.date(from: iso) ?? formatter.date(from: iso) else { continue }
            result[key] = date
        }
        return (result, result.count == object.count)
    }

    private static func readBoundedRegularFile(at url: URL) throws -> Data? {
        let (directoryDescriptor, directoryError) = url.deletingLastPathComponent().withUnsafeFileSystemRepresentation { path in
            guard let path else { return (Int32(-1), EINVAL) }
            let fd = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            return (fd, errno)
        }
        guard directoryDescriptor >= 0 else {
            if directoryError == ENOENT { return nil }
            throw BrokerCooldownError.stateUnavailable
        }
        defer { Darwin.close(directoryDescriptor) }

        let (descriptor, openError) = url.lastPathComponent.withCString { name in
            let fd = Darwin.openat(directoryDescriptor, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
            return (fd, errno)
        }
        guard descriptor >= 0 else {
            if openError == ENOENT { return nil }
            throw BrokerCooldownError.stateUnavailable
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }

        var fileStatus = stat()
        guard fstat(descriptor, &fileStatus) == 0,
              (fileStatus.st_mode & S_IFMT) == S_IFREG,
              fileStatus.st_nlink == 1,
              fileStatus.st_size > 0,
              fileStatus.st_size <= Int64(maxFileSizeBytes),
              let data = try handle.read(upToCount: maxFileSizeBytes + 1),
              data.count == fileStatus.st_size else {
            throw BrokerCooldownError.stateUnavailable
        }
        return data
    }
}
