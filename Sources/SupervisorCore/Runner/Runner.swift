// SPDX-License-Identifier: MIT

import Foundation
import Darwin

/// The host a probe should dial for a runner bound to `host`. A wildcard bind
/// address (`0.0.0.0`, `::`) tells the runner to listen on every interface, but
/// it is not itself a connectable destination, so probes from this machine
/// target loopback instead. Only probing uses this mapping; a managed runner is
/// still launched with the raw configured host as its bind address.
public func probeHost(for host: String) -> String {
    let host = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
    switch host {
    case "0.0.0.0": return "127.0.0.1"
    case "::", "::0": return "::1"
    default: return host
    }
}

/// Config fields hold a hostname or IP literal, never a URL or authority.
/// URL construction alone accepts userinfo, paths, and fragments as host input.
public func isValidEndpointHost(_ host: String) -> Bool {
    guard !host.isEmpty, host.utf8.count <= 253, host.utf8.allSatisfy({ (33...126).contains($0) }) else { return false }
    let literal = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
    if literal.contains(":") {
        var address = in6_addr()
        return literal.withCString { inet_pton(AF_INET6, $0, &address) } == 1
    }
    if host.utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 }) {
        var address = in_addr()
        return host.withCString { inet_pton(AF_INET, $0, &address) } == 1
    }
    let name = host.hasSuffix(".") ? String(host.dropLast()) : host
    return name.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
        !label.isEmpty && label.utf8.count <= 63 && label.first != "-" && label.last != "-"
            && label.utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45
            }
    }
}

/// The host as it appears in a URL authority: an IPv6 literal needs brackets,
/// anything else passes through unchanged. Shared by endpoint construction,
/// config validation, and the runner collision probe so they agree on what a
/// dialable host looks like.
public func urlAuthorityHost(for host: String) -> String {
    host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
}

/// Build a runner HTTP endpoint from a configured host and port, mapping a
/// wildcard bind host to loopback so the URL is actually connectable. Never
/// traps: a malformed host or port yields an unconnectable URL, so a probe fails
/// gracefully (the supervisor treats it as not serving and restarts) instead of
/// crashing the whole supervisor on a config typo.
func runnerEndpoint(host: String, port: Int, path: String) -> URL {
    let dialed = probeHost(for: host)
    return URL(string: "http://\(urlAuthorityHost(for: dialed)):\(port)\(path)")
        ?? URL(string: "http://127.0.0.1:0\(path)")
        ?? URL(string: "http://127.0.0.1:0/")!
}

/// A model the runner currently holds resident in memory, as reported by its own
/// API. Catalog entries from adapters without residency evidence must not be
/// presented as resident models by the supervisor.
public struct ResidentModel: Sendable, Equatable {
    public var name: String
    public var sizeBytes: Int64?
    public var expiresAt: Date?

    public init(name: String, sizeBytes: Int64? = nil, expiresAt: Date? = nil) {
        self.name = name
        self.sizeBytes = sizeBytes
        self.expiresAt = expiresAt
    }
}

/// Equality for the part of residency that is meaningful to a person. Ollama's
/// `expires_at` moves forward whenever a model is used; treating that timer as
/// an inventory change floods Hearth's bounded event history on every poll.
public func sameResidentModelInventory(
    _ left: [ResidentModel],
    _ right: [ResidentModel]
) -> Bool {
    let stable: (ResidentModel) -> String = { model in
        "\(model.name)\u{0}\(model.sizeBytes.map(String.init) ?? "")"
    }
    return left.map(stable).sorted() == right.map(stable).sorted()
}

/// A model the runner can use for a deep-probe test. Unlike `ResidentModel`, this
/// is a catalog entry and does not imply the model is currently loaded in memory.
public struct AvailableModel: Sendable, Equatable, Identifiable {
    public var name: String
    public var sizeBytes: Int64?
    public var id: String { name }

    public init(name: String, sizeBytes: Int64? = nil) {
        self.name = name
        self.sizeBytes = sizeBytes
    }
}

/// Why the child process ended, classified from its exit status plus captured
/// stderr. The interesting distinction is a plain crash versus an out of memory
/// kill, because on a unified memory Mac an oversized model blows the box rather
/// than failing one request, and the right response differs.
public enum ExitReason: Sendable, Equatable {
    /// Still running; not an exit at all.
    case running
    /// Exited with status zero.
    case cleanExit
    /// Exited non zero with no out of memory signature.
    case crash(code: Int32)
    /// Out of memory, detected from the exit plus stderr signature.
    case outOfMemory
    /// Killed by a signal with no out of memory signature.
    case signal(Int32)
    /// Exited non zero because another process already holds the listen port.
    /// Restarting cannot help until that process goes away.
    case portInUse
    /// Dead, but the cause could not be classified.
    case unknown

    /// A short human label for notifications and the menubar. Written for a
    /// reader who does not know signal numbers: say what happened in plain words
    /// first and keep the raw code in parentheses.
    public var label: String {
        switch self {
        case .running: return "running"
        case .cleanExit: return "clean exit"
        case .crash(let code): return "crashed (exit code \(code))"
        case .outOfMemory: return "ran out of memory"
        case .signal(let sig): return Self.signalLabel(sig)
        case .portInUse: return "could not start: another process is using its port"
        case .unknown: return "unknown exit"
        }
    }

    /// A bare SIGKILL with no out-of-memory stderr signature is most often the
    /// system reclaiming memory; SIGTERM is another process asking it to stop.
    /// Anything else is presented as a crash with the number kept for search.
    private static func signalLabel(_ sig: Int32) -> String {
        switch sig {
        case SIGKILL: return "force-killed (signal 9, often the system reclaiming memory)"
        case SIGTERM: return "asked to stop by another process (signal 15)"
        default: return "crashed (signal \(sig))"
        }
    }
}

/// Heuristics shared across runners. The out of memory signatures are matched
/// case insensitively against captured stderr around an abnormal exit; a unified
/// memory blowout tends to look the same whichever runner sat on top of it.
///
/// Verification status: confirmed ABSENT from a real Ollama 0.30.11's normal
/// output (so they will not false-positive a healthy runner), but NOT yet
/// confirmed to fire on a real out of memory kill, which could not be induced on
/// 128 GiB unified-memory hardware. The Metal specific entries in particular
/// remain heuristics until a real Metal OOM signature is captured. The bare token
/// "oom" was deliberately removed: it is a substring of common words (room, zoom,
/// boom) and is already covered by "out of memory" / "outofmemory".
public enum RunnerHeuristics {
    public static let oomSignatures: [String] = [
        "out of memory",
        "outofmemory",
        "cannot allocate",
        "failed to allocate",
        "unable to allocate",
        "insufficient memory",
        "not enough memory",
        "vk_error_out_of_device_memory",
        "ggml_metal_graph_compute",
        "mtlbuffer",
        "metal buffer",
        "ggml_backend_metal_buffer"
    ]

    /// A failed listen on an occupied port, as Go (Ollama), Python (mlx_lm), and
    /// libc report it. Matched case insensitively, and only on an abnormal exit.
    public static let portInUseSignatures: [String] = [
        "address already in use",
    ]

    /// Classify an exit given its status and stderr, using the supplied out of
    /// memory signatures. Shared so every runner classifies the same way unless
    /// it has a reason not to.
    public static func classify(_ exit: ProcessExit?,
                                stderr: [String],
                                oomSignatures: [String] = RunnerHeuristics.oomSignatures) -> ExitReason {
        guard let exit else { return .running }
        // Only an abnormal end consults the signatures: a runner that logged a
        // transient allocation complaint at some point and then exited cleanly
        // must not be reported as an out-of-memory kill.
        if exit.wasSignaled || exit.code != 0 {
            let haystack = stderr.joined(separator: "\n").lowercased()
            if !haystack.isEmpty, oomSignatures.contains(where: { haystack.contains($0.lowercased()) }) {
                return .outOfMemory
            }
            if !exit.wasSignaled, portInUseSignatures.contains(where: { haystack.contains($0) }) {
                return .portInUse
            }
        }
        if exit.wasSignaled {
            // A signaled exit with no recorded signal number is a reap whose
            // detail was lost (waitpid raced another reaper); the cause is
            // unknown, not a phantom signal 0.
            guard let sig = exit.signal, sig > 0 else { return .unknown }
            return .signal(sig)
        }
        if exit.code == 0 {
            return .cleanExit
        }
        return .crash(code: exit.code)
    }
}

/// A request that exercises real inference, for the optional deep readiness probe.
/// The shallow endpoint proves HTTP reachability. A validated completion provides
/// dated inference evidence; merely receiving HTTP 200 does not.
public struct DeepProbeRequest: Sendable, Equatable {
    public var url: URL
    public var body: Data
    public init(url: URL, body: Data) {
        self.url = url
        self.body = body
    }
}

/// A one-token OpenAI-style chat completion, the deep probe for runners that expose
/// the OpenAI API (mlx_lm, LM Studio). nil for an empty model.
func openAIDeepReadinessRequest(host: String, port: Int, model: String) -> DeepProbeRequest? {
    let trimmed = model.trimmingCharacters(in: .whitespaces)
    guard !trimmed.isEmpty else { return nil }
    let payload: [String: Any] = [
        "model": trimmed,
        "messages": [["role": "user", "content": "ping"]],
        "max_tokens": 1,
        "stream": false,
    ]
    guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return nil }
    return DeepProbeRequest(url: runnerEndpoint(host: host, port: port, path: "/v1/chat/completions"), body: body)
}

/// The seam that keeps each runner's specifics in one place. Ollama is the first
/// implementation; LM Studio and mlx_lm can be added later without the engine or
/// the decision logic learning anything Ollama specific. Every Ollama string,
/// path, endpoint, and log signature lives behind this protocol.
public protocol Runner: Sendable {
    /// A short display name, for example "Ollama".
    var name: String { get }

    /// How to launch the runner as a managed child, including the environment
    /// overrides that pin its listen address.
    func processSpec() -> ProcessSpec

    /// The endpoint a successful GET on which means "ready to serve".
    var readinessEndpoint: URL { get }

    /// Whether model-list membership proves residency, rather than catalog availability.
    var reportsLoadedModels: Bool { get }

    /// Whether the spawned process itself (or its process group) holds the
    /// listening socket. True for foreground servers; false for launchers that
    /// may hand the server to a background service. Only when true can Hearth
    /// tell its own runner's answer from another process on the same port.
    var childOwnsListener: Bool { get }

    /// Validate a bounded, non-streaming completed inference response.
    func validatesInferenceCompletion(_ data: Data) -> Bool

    /// The endpoint reporting models (a catalog on adapters without residency evidence).
    var modelsEndpoint: URL { get }

    /// Parse the model list. Membership only proves residency when
    /// reportsLoadedModels is true. Throws on malformed input.
    func parseResidentModels(_ data: Data) throws -> [ResidentModel]

    /// The endpoint listing models a user can select for the optional deep probe.
    /// This may differ from `modelsEndpoint`, which is intentionally residency
    /// focused for the menubar status.
    var availableModelsEndpoint: URL { get }

    /// Parse the model catalog used by guided deep-probe setup.
    func parseAvailableModels(_ data: Data) throws -> [AvailableModel]

    /// Classify how the child exited, given its exit status and recent stderr.
    /// Pure: same inputs always yield the same verdict, so it is testable from
    /// fixture log lines with no real process.
    func classifyExit(_ exit: ProcessExit?, stderr: [String]) -> ExitReason

    /// A request that runs a tiny inference against the named model, for the
    /// optional deep readiness probe. nil when the runner cannot build one (an empty
    /// model, or a runner without an inference endpoint Hearth knows). Default: nil.
    func deepReadinessRequest(model: String, unloadAfter: Bool) -> DeepProbeRequest?
}

public extension Runner {
    var reportsLoadedModels: Bool { false }
    var childOwnsListener: Bool { false }
    func validatesInferenceCompletion(_ data: Data) -> Bool { false }
    /// Compatibility convenience for deliberate warm-up and callers that want
    /// the runner's normal residency policy.
    func deepReadinessRequest(model: String) -> DeepProbeRequest? {
        deepReadinessRequest(model: model, unloadAfter: false)
    }
    func deepReadinessRequest(model: String, unloadAfter: Bool) -> DeepProbeRequest? { nil }
    var availableModelsEndpoint: URL { modelsEndpoint }
    func parseAvailableModels(_ data: Data) throws -> [AvailableModel] {
        try parseResidentModels(data).map {
            AvailableModel(name: $0.name, sizeBytes: $0.sizeBytes)
        }
    }
}
