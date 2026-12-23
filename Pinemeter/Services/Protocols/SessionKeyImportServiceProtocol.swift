import AppKit
import Foundation

/// User-selectable browser source for importing provider sessions.
enum BrowserImportSource: String, CaseIterable, Equatable, Sendable {
    case defaultBrowser
    case chrome
    case safari
    case brave
    case edge
    case arc
    case firefox

    static let scanTargets: [BrowserImportSource] = [.chrome, .safari, .firefox]

    var displayName: String {
        switch self {
        case .defaultBrowser:
            return "Default Browser"
        case .chrome:
            return "Chrome"
        case .safari:
            return "Safari"
        case .brave:
            return "Brave"
        case .edge:
            return "Edge"
        case .arc:
            return "Arc"
        case .firefox:
            return "Firefox"
        }
    }

    var bundleIdentifier: String? {
        switch self {
        case .chrome: return "com.google.Chrome"
        case .safari: return "com.apple.Safari"
        case .firefox: return "org.mozilla.firefox"
        case .brave: return "com.brave.Browser"
        case .edge: return "com.microsoft.edgemac"
        case .arc: return "company.thebrowser.Browser"
        case .defaultBrowser: return nil
        }
    }

    var isRunning: Bool {
        guard let bundleId = bundleIdentifier else { return false }
        return !NSWorkspace.shared.runningApplications.filter({ $0.bundleIdentifier == bundleId }).isEmpty
    }

    static func runningBrowsers(from candidates: [BrowserImportSource] = scanTargets) -> [BrowserImportSource] {
        candidates.filter(\.isRunning)
    }
}

/// Result of scanning all open browsers for provider sessions.
struct BrowserScanOutcome: Equatable, Sendable {
    struct BrowserResult: Equatable, Sendable {
        let source: BrowserImportSource
        let claude: ProviderBrowserImportStatus
        let chatGPT: ProviderBrowserImportStatus

        var importedCount: Int {
            [claude, chatGPT].filter { if case .imported = $0 { return true }; return false }.count
        }
    }

    let scannedBrowsers: [BrowserImportSource]
    let results: [BrowserResult]
    var sessionFailures: [String] = []
    var discoveryFailures: [BrowserSessionImportFailure] = []

    var totalImported: Int {
        results.reduce(0) { $0 + $1.importedCount }
    }

    var claudeImported: Bool {
        results.contains { if case .imported = $0.claude { return true }; return false }
    }

    var chatGPTImported: Bool {
        results.contains { if case .imported = $0.chatGPT { return true }; return false }
    }

    var offersFullDiskAccessSettings: Bool {
        discoveryFailures.contains(where: \.offersFullDiskAccessSettings)
            || results.contains { $0.claude.offersFullDiskAccessSettings || $0.chatGPT.offersFullDiskAccessSettings }
    }
}

/// Outcome for a single provider during combined browser import.
enum ProviderBrowserImportStatus: Equatable, Sendable {
    case imported(sourceDescription: String)
    case failed(message: String, offersFullDiskAccessSettings: Bool)
    case notSelected

    var offersFullDiskAccessSettings: Bool {
        if case .failed(_, let offersFullDiskAccessSettings) = self {
            return offersFullDiskAccessSettings
        }
        return false
    }
}

/// One browser session shown for review before any credential is saved.
struct BrowserSessionImportSession: Identifiable, Sendable, CustomDebugStringConvertible {
    enum Credential: Sendable, CustomDebugStringConvertible {
        case claudeSessionKey(String)
        case chatGPTCookie(String)

        var debugDescription: String { "<redacted browser credential>" }
    }

    let id: UUID
    let provider: CredentialProvider
    let source: BrowserImportSource
    let profileLabel: String
    let credential: Credential

    init(
        id: UUID = UUID(),
        provider: CredentialProvider,
        source: BrowserImportSource,
        profileLabel: String,
        credential: Credential
    ) {
        self.id = id
        self.provider = provider
        self.source = source
        self.profileLabel = profileLabel
        self.credential = credential
    }

    var debugDescription: String {
        "BrowserSessionImportSession(id: \(id), provider: \(provider.rawValue), source: \(source.rawValue), profileLabel: \(profileLabel), credential: <redacted>)"
    }
}

struct BrowserSessionImportFailure: Identifiable, Equatable, Sendable {
    let provider: CredentialProvider
    let source: BrowserImportSource
    let message: String
    let offersFullDiskAccessSettings: Bool

    var id: String { "\(provider.rawValue):\(source.rawValue)" }
}

/// Read-only browser discovery result. Its debug output intentionally excludes
/// credential material so diagnostics can never reveal a session value.
struct BrowserSessionImportReview: Identifiable, Sendable, CustomDebugStringConvertible {
    let id: UUID
    let scannedBrowsers: [BrowserImportSource]
    let sessions: [BrowserSessionImportSession]
    let failures: [BrowserSessionImportFailure]
    /// The local Antigravity CLI executable exists. Detection only checks
    /// for the file; it never reads the CLI's credentials.
    var foundAntigravityCLI: Bool

    init(
        id: UUID = UUID(),
        scannedBrowsers: [BrowserImportSource],
        sessions: [BrowserSessionImportSession],
        failures: [BrowserSessionImportFailure],
        foundAntigravityCLI: Bool = false
    ) {
        self.id = id
        self.scannedBrowsers = scannedBrowsers
        self.sessions = sessions
        self.failures = failures
        self.foundAntigravityCLI = foundAntigravityCLI
    }

    var offersFullDiskAccessSettings: Bool {
        failures.contains { $0.offersFullDiskAccessSettings }
    }

    var debugDescription: String {
        let rows = sessions.map { "\($0.provider.rawValue):\($0.source.rawValue):\($0.profileLabel)" }
        return "BrowserSessionImportReview(sessions: \(rows), failures: \(failures.count), antigravityCLI: \(foundAntigravityCLI))"
    }
}

/// Combined browser import outcome for both supported providers.
struct ProviderBrowserImportOutcome: Equatable, Sendable {
    let source: BrowserImportSource
    let claude: ProviderBrowserImportStatus
    let chatGPT: ProviderBrowserImportStatus

    var importedCount: Int {
        [claude, chatGPT].filter { status in
            if case .imported = status { return true }
            return false
        }.count
    }

    var offersFullDiskAccessSettings: Bool {
        claude.offersFullDiskAccessSettings || chatGPT.offersFullDiskAccessSettings
    }
}

/// Browser import result for a Claude session key.
struct ImportedSessionKey: Equatable, Sendable {
    let value: String
    let sourceDescription: String
}

/// Browser import result for a ChatGPT session cookie.
struct ImportedChatGPTSessionCookie: Equatable, Sendable {
    let cookieHeader: String
    let sourceDescription: String
}

/// Errors that can occur while importing provider credentials from browser cookies.
enum SessionKeyImportError: LocalizedError {
    case noSessionKeyFound
    case noChatGPTSessionCookieFound
    case accessDenied
    case safariAccessDenied
    case browserKeychainAccessDenied(String)
    case invalidImportedSessionKey
    case invalidImportedChatGPTSessionCookie
    case allDiscoveredAccountsExcluded
    case primaryAccountNeedsReconnect(provider: String, label: String)

    var errorDescription: String? {
        switch self {
        case .noSessionKeyFound:
            return "No Claude browser session found. Sign in to claude.ai in your browser, then try again."
        case .noChatGPTSessionCookieFound:
            return "No ChatGPT browser session found. Sign in to chatgpt.com in your browser, then try again."
        case .accessDenied:
            return "Pinemeter could not access browser cookies. Allow the macOS prompt and try again."
        case .safariAccessDenied:
            return "Safari needs Full Disk Access to import cookies. Use Chrome/Arc/Brave, or grant Full Disk Access and try again."
        case .browserKeychainAccessDenied(let browserName):
            return "Allow \(browserName) Safe Storage in Keychain, then try again."
        case .invalidImportedSessionKey:
            return "The imported Claude browser session could not be validated."
        case .invalidImportedChatGPTSessionCookie:
            return "The ChatGPT session in this browser has expired. Sign in at chatgpt.com, then scan again."
        case .primaryAccountNeedsReconnect(let provider, let label):
            return "Sign in to \(label) in \(provider) again, then scan again. Pinemeter kept your existing accounts unchanged."
        case .allDiscoveredAccountsExcluded:
            return "All detected accounts are excluded from browser scans. Re-enable one in Settings to connect it."
        }
    }

    var offersFullDiskAccessSettings: Bool {
        if case .safariAccessDenied = self {
            return true
        }
        return false
    }
}

/// Protocol for importing and repairing provider browser sessions.
protocol SessionKeyImportServiceProtocol: Actor {
    func importSessionKey() async throws -> ImportedSessionKey
    func importSessionKey(from source: BrowserImportSource) async throws -> ImportedSessionKey
    /// Import every distinct Claude session key reachable from `source`, one per
    /// signed-in browser profile. Used to connect multiple Claude subscriptions
    /// at once. Throws the same access/denial errors as `importSessionKey` when
    /// no session key is found.
    func importAllSessionKeys(from source: BrowserImportSource) async throws -> [ImportedSessionKey]
    func importChatGPTSessionCookie() async throws -> ImportedChatGPTSessionCookie
    func importChatGPTSessionCookie(from source: BrowserImportSource) async throws -> ImportedChatGPTSessionCookie
    /// Import every distinct ChatGPT session cookie reachable from `source`,
    /// one per browser profile, so all signed-in accounts can be connected.
    func importAllChatGPTSessionCookies(
        from source: BrowserImportSource
    ) async throws -> [ImportedChatGPTSessionCookie]
    func repairSavedSessionKey(account: String) async -> CredentialState
}

extension SessionKeyImportServiceProtocol {
    /// Default single-profile behavior for conformers (e.g. test doubles) that
    /// do not implement multi-profile discovery.
    func importAllSessionKeys(from source: BrowserImportSource) async throws -> [ImportedSessionKey] {
        [try await importSessionKey(from: source)]
    }

    func importAllChatGPTSessionCookies(
        from source: BrowserImportSource
    ) async throws -> [ImportedChatGPTSessionCookie] {
        [try await importChatGPTSessionCookie(from: source)]
    }
}
