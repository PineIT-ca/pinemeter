import Darwin
import Foundation

enum AntigravityQuotaError: Error {
    case executableMissing
    case unavailable
    case invalidResponse
}

struct AntigravityQuotaSnapshot: Sendable {
    enum Window: String, CaseIterable, Sendable {
        case fiveHour = "5h"
        case weekly

        var title: String {
            switch self {
            case .fiveHour: "5-hour"
            case .weekly: "Weekly"
            }
        }
    }

    struct Bucket: Sendable {
        let remainingFraction: Double
        let resetAt: Date
    }

    struct Group: Identifiable, Sendable {
        let name: String
        let windows: [Window: Bucket]
        var id: String { name.lowercased() }
    }

    let groups: [Group]
    let sampledAt: Date

    var staleAt: Date { sampledAt.addingTimeInterval(20 * 60) }

    func isStale(at now: Date) -> Bool {
        now < sampledAt || now >= staleAt
    }

    var displayUpdateDates: [Date] {
        let resets = groups.flatMap { $0.windows.values.map(\.resetAt) }
        return Set(resets.filter { $0 > sampledAt && $0 < staleAt } + [sampledAt, staleAt]).sorted()
    }

    func currentBucket(_ window: Window, in group: Group, now: Date) -> Bucket? {
        guard !isStale(at: now), let bucket = group.windows[window], bucket.resetAt > now else { return nil }
        return bucket
    }

    static func decode(_ data: Data, sampledAt: Date) throws -> Self {
        try rejectDuplicateKeys(in: data)
        let envelope = try JSONDecoder().decode(Envelope.self, from: data)
        guard envelope.status == "SUCCESS" else { throw AntigravityQuotaError.invalidResponse }

        let dateFormatter = ISO8601DateFormatter()
        let fractionalFormatter = ISO8601DateFormatter()
        fractionalFormatter.formatOptions.insert(.withFractionalSeconds)
        let calendarFormatter = DateFormatter()
        calendarFormatter.locale = Locale(identifier: "en_US_POSIX")
        calendarFormatter.calendar = Calendar(identifier: .iso8601)
        calendarFormatter.timeZone = TimeZone(secondsFromGMT: 0)
        calendarFormatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        var seenGroups = Set<String>()
        var groups = [Group]()
        for group in envelope.command.data.groups {
            // Display only verified provider group labels. Free-form output can contain account text.
            let key = group.name.lowercased()
            guard key == "gemini models" || key == "claude and gpt models" else { continue }
            guard seenGroups.insert(key).inserted else { throw AntigravityQuotaError.invalidResponse }

            var seenWindows = Set<Window>()
            var windows = [Window: Bucket]()
            for row in group.buckets {
                guard let window = row.window else { continue }
                guard seenWindows.insert(window).inserted else {
                    windows.removeValue(forKey: window)
                    continue
                }
                guard row.disabled != true, let fraction = row.remainingFraction,
                      fraction.isFinite, (0...1).contains(fraction),
                      let reset = row.resetTime,
                      reset.range(of: #"\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]{1,9})?(Z|[+-](0[0-9]|1[0-9]|2[0-3]):[0-5][0-9])\z"#,
                                  options: .regularExpression) != nil,
                      let calendarDate = calendarFormatter.date(from: String(reset.prefix(19))),
                      calendarFormatter.string(from: calendarDate) == reset.prefix(19),
                      let resetAt = fractionalFormatter.date(from: reset) ?? dateFormatter.date(from: reset) else {
                    continue
                }
                windows[window] = Bucket(remainingFraction: fraction, resetAt: resetAt)
            }
            groups.append(Group(name: group.name, windows: windows))
        }
        guard !groups.isEmpty else { throw AntigravityQuotaError.invalidResponse }
        return Self(groups: groups, sampledAt: sampledAt)
    }

    /// JSONDecoder handles syntax and types but accepts ambiguous keys. Scan
    /// quoted property names first, decoding escapes before comparing names.
    private static func rejectDuplicateKeys(in data: Data) throws {
        let bytes = Array(data)
        guard !bytes.contains(0) else { throw AntigravityQuotaError.invalidResponse }
        let decoder = JSONDecoder()
        var objects = [Set<String>]()
        var index = 0
        while index < bytes.count {
            switch bytes[index] {
            case 0x7B: // {
                objects.append([])
                index += 1
            case 0x7D: // }
                guard objects.popLast() != nil else { throw AntigravityQuotaError.invalidResponse }
                index += 1
            case 0x22: // "
                let start = index
                index += 1
                while index < bytes.count && bytes[index] != 0x22 {
                    index += bytes[index] == 0x5C ? 2 : 1
                }
                guard index < bytes.count else { throw AntigravityQuotaError.invalidResponse }
                index += 1
                let end = index
                while index < bytes.count && [0x09, 0x0A, 0x0D, 0x20].contains(bytes[index]) {
                    index += 1
                }
                guard index < bytes.count && bytes[index] == 0x3A else { continue }
                let key = try decoder.decode(String.self, from: Data(bytes[start..<end]))
                guard let current = objects.indices.last, objects[current].insert(key).inserted else {
                    throw AntigravityQuotaError.invalidResponse
                }
            default:
                index += 1
            }
        }
        guard objects.isEmpty else { throw AntigravityQuotaError.invalidResponse }
    }

    private struct Envelope: Decodable {
        struct Command: Decodable {
            struct Payload: Decodable {
                struct QuotaGroup: Decodable {
                    let name: String
                    let buckets: [Row]
                }

                let groups: [QuotaGroup]
            }

            let data: Payload
        }

        let status: String
        let command: Command
    }

    private struct Row: Decodable {
        let window: Window?
        let remainingFraction: Double?
        let resetTime: String?
        let disabled: Bool?

        enum CodingKeys: String, CodingKey {
            case window, disabled
            case remainingFraction = "remaining_fraction"
            case resetTime = "reset_time"
        }

        init(from decoder: Decoder) throws {
            let row = try decoder.container(keyedBy: CodingKeys.self)
            window = (try? row.decode(String.self, forKey: .window)).flatMap(Window.init(rawValue:))
            remainingFraction = try? row.decode(Double.self, forKey: .remainingFraction)
            resetTime = try? row.decode(String.self, forKey: .resetTime)
            // An explicit but malformed flag must not produce a known quota.
            disabled = row.contains(.disabled) ? (try? row.decode(Bool.self, forKey: .disabled)) ?? true : nil
        }
    }
}

actor AntigravityQuotaService {
    private let maxOutputBytes = 128 * 1_024

    func readQuota() async throws -> AntigravityQuotaSnapshot {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let executable = home.appendingPathComponent(".local/bin/agy")
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw AntigravityQuotaError.executableMissing
        }

        let sampledAt = Date()
        let data = try await runUsage(executable: executable, home: home)
        do {
            return try AntigravityQuotaSnapshot.decode(data, sampledAt: sampledAt)
        } catch {
            throw AntigravityQuotaError.invalidResponse
        }
    }

    private func runUsage(executable: URL, home: URL) async throws -> Data {
        try Task.checkCancellation()
        let process = Process()
        let pipe = Pipe()
        let reader = pipe.fileHandleForReading
        let writer = pipe.fileHandleForWriting
        process.executableURL = executable
        process.arguments = ["--log-file", "/dev/null", "usage", "--json"]
        process.currentDirectoryURL = URL(fileURLWithPath: "/", isDirectory: true)
        process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        defer {
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
            try? reader.close()
            try? writer.close()
        }

        let descriptor = reader.fileDescriptor
        guard fcntl(descriptor, F_SETFL, O_NONBLOCK) != -1 else { throw AntigravityQuotaError.unavailable }
        try process.run()
        // Process may already have closed the parent write handle for the Pipe.
        try? writer.close()

        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(10))
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 8_192)
        while true {
            try Task.checkCancellation()
            guard clock.now < deadline else { throw AntigravityQuotaError.unavailable }
            let count = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
            if count > 0 {
                guard count <= maxOutputBytes - data.count else { throw AntigravityQuotaError.invalidResponse }
                data.append(contentsOf: buffer.prefix(count))
                continue
            }
            if count == 0, !process.isRunning { break }
            if count < 0, errno != EAGAIN, errno != EINTR { throw AntigravityQuotaError.unavailable }
            try await Task.sleep(for: .milliseconds(20))
        }

        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw AntigravityQuotaError.unavailable
        }
        return data
    }
}
