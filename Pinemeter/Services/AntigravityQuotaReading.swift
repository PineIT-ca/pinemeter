import Foundation

/// Seam for the Google AI Pro quota read, so the refresh policy is testable
/// without running the local CLI.
protocol AntigravityQuotaReading: Sendable {
    func readQuota() async throws -> AntigravityQuotaSnapshot
    /// Whether the local CLI executable exists. Never runs it or reads its credentials.
    func isExecutablePresent() -> Bool
}

extension AntigravityQuotaService: AntigravityQuotaReading {
    nonisolated func isExecutablePresent() -> Bool {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return FileManager.default.isExecutableFile(atPath: home.appendingPathComponent(".local/bin/agy").path)
    }
}

/// Reader for processes that must not launch the CLI (unit tests): reports it absent.
struct InertAntigravityQuotaReader: AntigravityQuotaReading {
    func readQuota() async throws -> AntigravityQuotaSnapshot {
        throw AntigravityQuotaError.executableMissing
    }

    func isExecutablePresent() -> Bool { false }
}
