//
//  T3LivenessChecker.swift
//  Pinemeter
//
//  Pointer-file discovery + reachability probe for the local T3 desktop app,
//  ported from the reference broker CLI's `checkT3Reachable`: ANY HTTP
//  response — including 401 — proves
//  a server is listening. "No credential" is not "app not running", so a probe
//  never carries the T3 auth token; the reachability question does not need it.
//
//  Fails closed (D-03): a missing, unparseable, or origin-less pointer file
//  means unreachable with no HTTP request attempted at all.
//

import Foundation

actor T3LivenessChecker: T3LivenessCheckerProtocol {
    /// The endpoint probed to answer the reachability question. Any status
    /// code counts; only a connection failure/timeout means unreachable.
    static let probePath = "/api/orchestration/snapshot"

    /// The local server answers in single-digit ms when up (RESEARCH), so this
    /// budget is generous while still keeping `refresh` snappy.
    static let requestTimeoutInterval: TimeInterval = 0.75

    /// One HTTP probe: GET `origin + probePath`, injectable so tests can spy
    /// call counts and simulate any-status / connection-error / timeout without
    /// a real socket.
    typealias ProbeFunction = @Sendable (_ origin: String) async -> (status: Int?, errorText: String?)

    /// Reads T3's status snapshot for the given instance ids (see
    /// ``T3InstanceDiscoveryService/providerStatuses(for:)``). An instance with
    /// no usable snapshot is absent from the result.
    typealias ProviderStatusFunction = @Sendable (_ instanceIds: [String]) async -> [String: T3Provider]

    private let pointerFileURL: URL
    private let probeFn: ProbeFunction
    private let inferProbeFn: ProbeFunction
    private let providerStatusFn: ProviderStatusFunction?

    /// - Parameters:
    ///   - fileManager: Injectable for tests.
    ///   - pointerFileURL: The T3 server pointer file. Defaults to
    ///     `~/.t3/userdata/server-runtime.json`. Injectable so tests use a temp file.
    ///   - probeFn: The HTTP probe. Defaults to a real `URLSession` GET with the
    ///     0.75s timeout; tests inject a stub to spy on call counts and simulate
    ///     any response/error without a real socket.
    init(
        fileManager: FileManager = .default,
        pointerFileURL: URL? = nil,
        probeFn: @escaping ProbeFunction = T3LivenessChecker.defaultProbe,
        inferProbeFn: @escaping ProbeFunction = T3LivenessChecker.defaultInferProbe,
        providerStatusFn: ProviderStatusFunction? = nil
    ) {
        self.pointerFileURL = pointerFileURL ?? Self.defaultPointerFileURL(fileManager: fileManager)
        self.probeFn = probeFn
        self.inferProbeFn = inferProbeFn
        self.providerStatusFn = providerStatusFn
    }

    func checkLiveness(instances: [T3InstanceConfig]) async -> [String: T3Liveness] {
        let pointerOrigin = readPointerOrigin()

        var instancesByOrigin: [String: [String]] = [:]
        var result: [String: T3Liveness] = [:]

        for instance in instances {
            let origin = instance.baseURLOverride ?? pointerOrigin
            guard let origin, !origin.isEmpty else {
                // Fail closed, no HTTP attempted: no pointer file and no override.
                result[instance.id] = T3Liveness(
                    reachable: false, why: "no server-runtime.json", rejectedOriginOverride: instance.baseURLOverride
                )
                continue
            }
            guard Self.isValidLoopbackOrigin(origin) else {
                // Fail closed, no HTTP attempted: a pointer origin or
                // baseURLOverride that is not http on a loopback host with a
                // valid port can never be trusted with a probe (D-03).
                result[instance.id] = T3Liveness(
                    reachable: false, why: "invalid t3 origin", rejectedOriginOverride: instance.baseURLOverride
                )
                continue
            }
            instancesByOrigin[origin, default: []].append(instance.id)
        }

        for (origin, instanceIds) in instancesByOrigin {
            let liveness = await probe(origin: origin)
            for id in instanceIds {
                result[id] = liveness
                if id == "pi", liveness.reachable {
                    let backend = instances.first { $0.id == id }?.healthProbeOrigin
                    result["t3:pi/default"] = await probeInferHealth(origin: backend)
                }
            }
        }

        // T3's own status snapshot for each instance rides on its liveness
        // entry. It is data the engine judges only for a reachable instance,
        // and an instance with no snapshot keeps the entry it had.
        if let providerStatusFn {
            let providers = await providerStatusFn(instances.map(\.id))
            for (id, provider) in providers {
                if let entry = result[id] {
                    result[id] = entry.attaching(provider)
                }
            }
        }

        return result
    }

    // MARK: - Origin validation (D-03)

    /// Loopback hosts a T3 server probe may ever be sent to. Anything else — a LAN
    /// address, a hostname, a non-loopback IP — is untrusted: `baseURLOverride`
    /// crosses a trust boundary (Settings UI → network destination) and the
    /// pointer file crosses another (T3 pointer file → Pinemeter).
    private static let allowedLoopbackHosts: Set<String> = ["127.0.0.1", "localhost", "::1"]

    /// Accepts an origin only when it parses as a URL with scheme `http`, a
    /// loopback host, a port in `1...65535`, and nothing else: no userinfo
    /// (`http://user:pass@…` would send embedded credentials with the probe)
    /// and no path, query, or fragment (the probe URL is `origin + probePath`
    /// string concatenation, so a path would silently reroute the probe)
    /// (review IN-08). Used for both the pointer-file origin and
    /// `baseURLOverride` before any probe is sent, and by the settings UI's
    /// base-URL caption so the two validators cannot drift apart (review
    /// IN-01). Internal (not private) for exactly that one UI caller.
    static func isValidLoopbackOrigin(_ origin: String) -> Bool {
        guard let url = URL(string: origin), url.scheme == "http" else { return false }
        guard let host = url.host, allowedLoopbackHosts.contains(host) else { return false }
        guard let port = url.port, (1...65535).contains(port) else { return false }
        guard url.user == nil, url.password == nil else { return false }
        guard url.path.isEmpty, url.query == nil, url.fragment == nil else { return false }
        return true
    }

    /// A user-configured model backend may be on the LAN. Keep the same
    /// origin-only URL shape as T3 probes; configuration itself authorizes
    /// the non-loopback destination.
    static func isValidConfiguredHealthOrigin(_ origin: String) -> Bool {
        guard let url = URL(string: origin), url.scheme == "http" else { return false }
        guard url.host != nil, let port = url.port, (1...65535).contains(port) else { return false }
        guard url.user == nil, url.password == nil else { return false }
        return url.path.isEmpty && url.query == nil && url.fragment == nil
    }

    // MARK: - Pointer file

    static func defaultPointerFileURL(fileManager: FileManager) -> URL {
        fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent(".t3", isDirectory: true)
            .appendingPathComponent("userdata", isDirectory: true)
            .appendingPathComponent("server-runtime.json")
    }

    static func pointerOrigin(at pointerFileURL: URL) -> String? {
        guard let data = try? Data(contentsOf: pointerFileURL) else { return nil }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        guard let origin = object["origin"] as? String, !origin.isEmpty else { return nil }
        return origin
    }

    private func readPointerOrigin() -> String? { Self.pointerOrigin(at: pointerFileURL) }

    // MARK: - Probe

    private func probe(origin: String) async -> T3Liveness {
        // A cancelled refresh caller must not cancel the shared reachability
        // check and mark every T3 instance unavailable.
        let probeFn = self.probeFn
        let (status, errorText) = await Task.detached {
            await probeFn(origin)
        }.value
        if let status {
            // Any HTTP response — including 401 — proves the server is
            // listening. Conflating "no credential" with "app not running"
            // would wrongly send callers to a fallback route.
            return T3Liveness(reachable: true, why: "http \(status)")
        }
        return T3Liveness(reachable: false, why: errorText ?? "connect failed")
    }

    private func probeInferHealth(origin: String?) async -> T3Liveness {
        guard let origin, Self.isValidConfiguredHealthOrigin(origin) else {
            return T3Liveness(reachable: false, why: "infer health origin not configured", inferHealthOriginRejected: true)
        }
        let inferProbeFn = self.inferProbeFn
        let (status, errorText) = await Task.detached {
            await inferProbeFn(origin)
        }.value
        guard status == 200 else {
            return T3Liveness(
                reachable: false,
                why: "infer unhealthy: \(status.map { "http \($0)" } ?? errorText ?? "connect failed")",
                unhealthyInferHTTPReply: errorText == nil && status.map { (100...599).contains($0) } == true
            )
        }
        return T3Liveness(reachable: true, why: "infer http 200")
    }

    /// Real HTTP probe: GET `origin + probePath` with the pinned 0.75s timeout.
    static let defaultProbe: ProbeFunction = { origin in
        guard let url = URL(string: origin + T3LivenessChecker.probePath) else {
            return (nil, "invalid origin")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 0.75
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            return (status, nil)
        } catch {
            return (nil, probeFailureReason(error))
        }
    }

    static func probeFailureReason(_ error: Error) -> String {
        (error as? URLError)?.code == .timedOut ? T3Liveness.probeTimeout : error.localizedDescription
    }

    static let defaultInferProbe: ProbeFunction = { origin in
        guard let url = URL(string: origin + "/health") else { return (nil, "invalid origin") }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 0.75
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            return ((response as? HTTPURLResponse)?.statusCode, nil)
        } catch {
            return (nil, error.localizedDescription)
        }
    }
}
