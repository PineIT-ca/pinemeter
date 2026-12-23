//
//  ChatGPTUsageService.swift
//  Pinemeter
//

import Foundation
import os

enum ChatGPTUsageError: LocalizedError, Equatable {
    case missingSessionCookie
    case invalidSessionCookie
    case invalidResponse
    case httpError(statusCode: Int)
    case networkUnavailable
    /// The Keychain itself could not be read (`ChatGPTSessionRepositoryError
    /// .secureStorageUnavailable`) -- distinct from `networkUnavailable`
    /// because nothing here reached the network, and "check your connection"
    /// is actively misleading advice for a Keychain access failure.
    case secureStorageUnavailable

    var errorDescription: String? {
        switch self {
        case .missingSessionCookie:
            return "No ChatGPT session saved. Sign in at chatgpt.com in your browser, then choose Scan for accounts."
        case .invalidSessionCookie:
            return "ChatGPT session expired. Sign in at chatgpt.com in your browser, then choose Scan for accounts."
        case .invalidResponse:
            return "Unable to parse ChatGPT usage data."
        case .httpError(let statusCode):
            return "ChatGPT quota request failed with HTTP \(statusCode)."
        case .networkUnavailable:
            return "ChatGPT quota data is unavailable. Check your connection and try again."
        case .secureStorageUnavailable:
            return "Pinemeter can't read the ChatGPT session from the Keychain. "
                + "Re-add it in Settings, and choose Always Allow if macOS asks."
        }
    }
}

actor ChatGPTUsageService: ChatGPTUsageServiceProtocol {
    static let defaultSessionAccount = "chatgpt.com"

    private let httpClient: ChatGPTHTTPClientProtocol
    private let sessionRepository: any ChatGPTSessionRepositoryProtocol
    private let now: @Sendable () -> Date
    private let networkRetryDelay: Duration
    private let baseURL = "https://chatgpt.com"

    init(
        httpClient: ChatGPTHTTPClientProtocol = ChatGPTHTTPClient(),
        sessionRepository: any ChatGPTSessionRepositoryProtocol = ChatGPTSessionRepository(),
        now: @escaping @Sendable () -> Date = { Date() },
        networkRetryDelay: Duration = .seconds(30)
    ) {
        self.httpClient = httpClient
        self.sessionRepository = sessionRepository
        self.now = now
        self.networkRetryDelay = networkRetryDelay
    }

    func fetchUsage() async throws -> ChatGPTUsageData {
        try await fetchUsage(account: Self.defaultSessionAccount)
    }

    func fetchUsage(account: String) async throws -> ChatGPTUsageData {
        try await fetchUsageAndIdentity(account: account).usage
    }

    /// Polls one connected account and returns both its quota rows and the
    /// identity the provider reports for it, so a stored account's label and
    /// plan stay current without a second round trip.
    func fetchUsageAndIdentity(
        account: String
    ) async throws -> (usage: ChatGPTUsageData, identity: ChatGPTAccountIdentity) {
        try await fetchUsageAndIdentity(account: account, chatgptAccountId: nil)
    }

    /// `chatgptAccountId`, when non-nil, is sent as the `chatgpt-account-id`
    /// header on the `wham/usage` request, so the returned rows reflect that
    /// ChatGPT workspace instead of whichever one the server treats as
    /// ambient/default for the cookie. See pinemeter-private#126/#127:
    /// Codex CLI and Pinemeter share a ChatGPT login but can land on
    /// different workspaces, each metering Codex independently, when
    /// Pinemeter sends no header. The caller (`AppModel`) resolves which id
    /// to pass, from `CodexCLIWorkspaceResolver` or a manual override.
    func fetchUsageAndIdentity(
        account: String,
        chatgptAccountId: String?
    ) async throws -> (usage: ChatGPTUsageData, identity: ChatGPTAccountIdentity) {
        let session: ChatGPTSession
        do {
            session = try await sessionRepository.load(account: account)
        } catch ChatGPTSessionRepositoryError.notFound {
            throw ChatGPTUsageError.missingSessionCookie
        } catch ChatGPTSessionRepositoryError.invalidSessionCookie {
            throw ChatGPTUsageError.invalidSessionCookie
        } catch ChatGPTSessionRepositoryError.secureStorageUnavailable {
            throw ChatGPTUsageError.secureStorageUnavailable
        }

        do {
            return try await fetchUsageAndIdentity(sessionCookie: session.sessionCookie, chatgptAccountId: chatgptAccountId)
        } catch ChatGPTUsageError.networkUnavailable {
            try await Task.sleep(for: networkRetryDelay)
            return try await fetchUsageAndIdentity(sessionCookie: session.sessionCookie, chatgptAccountId: chatgptAccountId)
        } catch ChatGPTUsageError.invalidSessionCookie {
            // Retry once with a fresh /api/auth/session exchange (target
            // invariant C): a 401 here is frequently transient (session
            // refresh timing, a momentary upstream hiccup) and does not mean
            // the stored cookie is actually dead. The keychain session is
            // never cleared by a poll (target invariant B) -- only explicit
            // user disconnect (`clearChatGPTSessionCookie`) deletes it, so a
            // still-bad cookie after this retry simply throws back out and
            // AppModel's consecutive-failure counter decides whether to
            // surface reconnect UI.
            return try await fetchUsageAndIdentity(sessionCookie: session.sessionCookie, chatgptAccountId: chatgptAccountId)
        }
    }

    func fetchUsage(sessionCookie: String) async throws -> ChatGPTUsageData {
        try await fetchUsageAndIdentity(sessionCookie: sessionCookie).usage
    }

    /// Polls an unsaved cookie. Used when connecting accounts, where the
    /// identity is what decides whether this is a new account or a refreshed
    /// cookie for one already connected.
    func fetchUsageAndIdentity(
        sessionCookie: String
    ) async throws -> (usage: ChatGPTUsageData, identity: ChatGPTAccountIdentity) {
        try await fetchUsageAndIdentity(sessionCookie: sessionCookie, chatgptAccountId: nil)
    }

    func fetchUsageAndIdentity(
        sessionCookie: String,
        chatgptAccountId: String?
    ) async throws -> (usage: ChatGPTUsageData, identity: ChatGPTAccountIdentity) {
        let (usage, identity, _) = try await fetchUsageAndAccessToken(
            sessionCookie: sessionCookie,
            chatgptAccountId: chatgptAccountId
        )
        return (usage, identity)
    }

    /// `chatgptAccountId`, when non-nil, is sent as the `chatgpt-account-id`
    /// header on the `wham/usage` request (never on `/api/auth/session`,
    /// which has no workspace concept). A single ChatGPT login can see
    /// several workspaces -- a personal plan plus one or more business
    /// orgs -- each metering Codex independently; omitting the header
    /// queries whichever workspace the server treats as ambient/default for
    /// the cookie, which is not necessarily the workspace a locally
    /// installed Codex CLI is bound to. See pinemeter-private#126/#127.
    private func fetchUsageAndAccessToken(
        sessionCookie: String,
        chatgptAccountId: String? = nil
    ) async throws -> (ChatGPTUsageData, ChatGPTAccountIdentity, String) {
        let cookieHeader = Self.cookieHeader(from: sessionCookie)
        guard !cookieHeader.isEmpty else {
            throw ChatGPTUsageError.missingSessionCookie
        }

        let authSession: ChatGPTAuthSessionResponse = try await httpClient.request(
            "\(baseURL)/api/auth/session",
            cookieHeader: cookieHeader,
            authorization: nil,
            referer: "\(baseURL)/codex/settings/usage",
            chatgptAccountId: nil
        )

        guard let accessToken = authSession.accessToken?.trimmingCharacters(in: .whitespacesAndNewlines),
              !accessToken.isEmpty else {
            throw ChatGPTUsageError.invalidSessionCookie
        }

        let usage: ChatGPTWHAMUsageResponse = try await httpClient.request(
            "\(baseURL)/backend-api/wham/usage",
            cookieHeader: cookieHeader,
            authorization: "Bearer \(accessToken)",
            referer: "\(baseURL)/codex/settings/usage",
            chatgptAccountId: chatgptAccountId
        )

        return (try usage.toDomain(lastUpdated: now()), usage.identity, accessToken)
    }

    /// Polls `wham/usage` with a Codex CLI access token, per RESEARCH
    /// Pattern 3: one request, no `/api/auth/session` hop, no Cookie header,
    /// no internal retry or sleep (the caller decides whether to fall back
    /// to the stored cookie -- D-03). Maps every failure to a sanitized
    /// `CLIUsageFetchError` so the caller never sees a raw transport error.
    func fetchUsageAndIdentity(codexCLILogin: CodexCLILogin) async throws
        -> (usage: ChatGPTUsageData, identity: ChatGPTAccountIdentity) {
        let usage: ChatGPTWHAMUsageResponse
        do {
            usage = try await httpClient.request(
                "\(baseURL)/backend-api/wham/usage",
                cookieHeader: nil,
                authorization: codexCLILogin.accessToken.authorizationHeaderValue,
                referer: "\(baseURL)/codex/settings/usage",
                chatgptAccountId: codexCLILogin.accountId
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch ChatGPTUsageError.httpError(let statusCode) where statusCode == 401 {
            throw CLIUsageFetchError.unauthorized
        } catch ChatGPTUsageError.invalidSessionCookie {
            throw CLIUsageFetchError.rejected
        } catch ChatGPTUsageError.httpError(let statusCode) where statusCode == 429 {
            throw CLIUsageFetchError.rejected
        } catch ChatGPTUsageError.httpError(let statusCode) {
            throw CLIUsageFetchError.httpError(statusCode: statusCode)
        } catch ChatGPTUsageError.networkUnavailable {
            throw CLIUsageFetchError.networkUnavailable
        } catch {
            throw CLIUsageFetchError.invalidResponse
        }

        guard let domain = try? usage.toDomain(lastUpdated: now()) else {
            throw CLIUsageFetchError.invalidResponse
        }

        let identity = usage.identity
        if let userId = identity.userId, !userId.isEmpty, userId != codexCLILogin.chatgptUserId {
            // The response names a different account than the token claims
            // to belong to -- never surface a wrong-account's usage (T-19-05).
            throw CLIUsageFetchError.invalidResponse
        }

        return (domain, identity)
    }

    func validateSessionCookie(_ sessionCookie: String) async throws -> Bool {
        do {
            _ = try await fetchUsage(sessionCookie: sessionCookie)
            return true
        } catch ChatGPTUsageError.missingSessionCookie {
            return false
        } catch ChatGPTUsageError.invalidSessionCookie {
            return false
        } catch ChatGPTUsageError.httpError(let statusCode) where statusCode == 401 || statusCode == 403 {
            return false
        }
    }

    /// Accept a raw session token, a full Cookie header, or split NextAuth/Auth.js cookie chunks.
    static func cookieHeader(from rawValue: String) -> String {
        let trimmedValue = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedValue.isEmpty else { return "" }

        if !trimmedValue.contains("=") {
            return "__Secure-next-auth.session-token=\(trimmedValue)"
        }

        let cookiePairs = cookiePairs(from: trimmedValue)
        guard !cookiePairs.isEmpty else { return trimmedValue }

        for cookieName in sessionCookieNames {
            if let unsplitToken = cookiePairs.first(where: { $0.name == cookieName })?.value,
               !unsplitToken.isEmpty {
                return cookiePairs.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
            }
        }

        for cookieName in sessionCookieNames {
            let splitPrefix = "\(cookieName)."
            let splitToken = cookiePairs
                .compactMap { pair -> (Int, String)? in
                    guard pair.name.hasPrefix(splitPrefix),
                          let index = Int(pair.name.dropFirst(splitPrefix.count)) else {
                        return nil
                    }
                    return (index, pair.value)
                }
                .sorted { $0.0 < $1.0 }
                .map(\.1)
                .joined()

            if !splitToken.isEmpty {
                let otherPairs = cookiePairs.filter { !$0.name.hasPrefix(splitPrefix) }
                return (["\(cookieName)=\(splitToken)"] + otherPairs.map { "\($0.name)=\($0.value)" })
                    .joined(separator: "; ")
            }
        }

        return cookiePairs.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
    }

    private static let sessionCookieNames = [
        "__Secure-next-auth.session-token",
        "__Secure-authjs.session-token",
    ]

    private static func cookiePairs(from rawValue: String) -> [(name: String, value: String)] {
        rawValue
            .replacingOccurrences(of: "Cookie:", with: "", options: [.caseInsensitive, .anchored])
            .split(whereSeparator: { $0 == ";" || $0 == "\n" || $0 == "\r" })
            .compactMap { part -> (name: String, value: String)? in
                let trimmedPart = part.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let separatorIndex = trimmedPart.firstIndex(of: "=") else { return nil }

                let name = trimmedPart[..<separatorIndex].trimmingCharacters(in: .whitespacesAndNewlines)
                let value = trimmedPart[trimmedPart.index(after: separatorIndex)...].trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { return nil }
                return (String(name), String(value))
            }
    }
}

actor ChatGPTHTTPClient: ChatGPTHTTPClientProtocol {
    /// Failures here are the only place the real cause of a ChatGPT poll
    /// failure exists: every transport error collapses into the single
    /// `networkUnavailable` case below, whose user-facing text ("check your
    /// connection") is the same for a DNS failure, a timeout, and a TLS
    /// error. A cancelled task is the exception: it throws
    /// `CancellationError`. Logging the underlying `NSError` domain/code
    /// keeps the rest distinguishable after the fact.
    private static let logger = Logger(subsystem: "com.pinemeter", category: "ChatGPT")

    private let session: URLSession

    init(configuration: URLSessionConfiguration = .ephemeral) {
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 30
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: configuration)
    }

    func request<T: Decodable>(
        _ endpoint: String,
        cookieHeader: String?,
        authorization: String?,
        referer: String,
        chatgptAccountId: String?
    ) async throws -> T {
        guard endpoint.hasPrefix("https://"), let url = URL(string: endpoint) else {
            throw ChatGPTUsageError.invalidResponse
        }

        // Which credential this request carries, by kind only, for the log.
        // A bearer token without a cookie is the Codex CLI token.
        let usesCLIToken = cookieHeader == nil && authorization != nil
        let credential = usesCLIToken ? "cli_token" : "cookie"

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = HTTPMethod.get.rawValue
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let cookieHeader, !cookieHeader.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        }
        request.setValue(referer, forHTTPHeaderField: "Referer")
        request.setValue("https://chatgpt.com", forHTTPHeaderField: "Origin")
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
        if let authorization {
            request.setValue(authorization, forHTTPHeaderField: "Authorization")
        }
        if let chatgptAccountId {
            request.setValue(chatgptAccountId, forHTTPHeaderField: "chatgpt-account-id")
        }

        do {
            let (data, response) = try await session.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                throw ChatGPTUsageError.invalidResponse
            }

            #if DEBUG
            // Dev-only raw response dump for diagnosing API shape changes:
            // PINEMETER_DUMP_USAGE_DIR=<dir> writes each response body to a file.
            // Never dump /api/auth/session: its body carries the access token.
            if let dumpDir = ProcessInfo.processInfo.environment["PINEMETER_DUMP_USAGE_DIR"],
               !endpoint.contains("auth/session") {
                let name = endpoint
                    .replacingOccurrences(of: "https://", with: "")
                    .replacingOccurrences(of: "/", with: "_")
                let fileURL = URL(fileURLWithPath: dumpDir, isDirectory: true)
                    .appendingPathComponent("\(Date().timeIntervalSince1970)-\(httpResponse.statusCode)-\(name).json")
                try? FileManager.default.createDirectory(
                    at: fileURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try? data.write(to: fileURL)
            }
            #endif

            guard (200...299).contains(httpResponse.statusCode) else {
                Self.logger.warning(
                    """
                    ChatGPT request failed: path=\(url.path, privacy: .public) \
                    http=\(httpResponse.statusCode, privacy: .public) credential=\(credential, privacy: .public)
                    """
                )
                // A CLI token's `401` keeps its status: it says the login is
                // no longer accepted, which a `403` does not.
                if usesCLIToken, httpResponse.statusCode == 401 {
                    throw ChatGPTUsageError.httpError(statusCode: 401)
                }
                if httpResponse.statusCode == 401 || httpResponse.statusCode == 403 {
                    throw ChatGPTUsageError.invalidSessionCookie
                }
                throw ChatGPTUsageError.httpError(statusCode: httpResponse.statusCode)
            }

            do {
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .secondsSince1970
                return try decoder.decode(T.self, from: data)
            } catch {
                Self.logger.warning(
                    "ChatGPT response could not be decoded: path=\(url.path, privacy: .public) credential=\(credential, privacy: .public)"
                )
                throw ChatGPTUsageError.invalidResponse
            }
        } catch let error as ChatGPTUsageError {
            throw error
        } catch {
            // A cancelled task surfaces from URLSession as URLError.cancelled.
            // Mapping it to networkUnavailable would record a cancelled retry
            // as a transport failure.
            if Task.isCancelled || (error as? URLError)?.code == .cancelled {
                throw CancellationError()
            }
            let nsError = error as NSError
            Self.logger.warning(
                """
                ChatGPT request failed: path=\(url.path, privacy: .public) \
                domain=\(nsError.domain, privacy: .public) code=\(nsError.code, privacy: .public) \
                credential=\(credential, privacy: .public)
                """
            )
            throw ChatGPTUsageError.networkUnavailable
        }
    }
}
