// SPDX-License-Identifier: MIT

import Foundation

/// A fully described child process: what to run, with which arguments, and which
/// environment overrides to layer on top of the parent environment at spawn.
///
/// Setting the environment here, at spawn, is how managed mode sidesteps the
/// `OLLAMA_HOST` launchd env trap by construction: the supervisor owns the child
/// and decides its environment, rather than inheriting whatever a launchd plist
/// did or did not export.
public struct ProcessSpec: Sendable, Equatable {
    public var executableURL: URL
    public var arguments: [String]
    /// Overrides merged on top of the parent process environment at spawn time.
    public var environmentOverrides: [String: String]

    public init(executableURL: URL,
                arguments: [String] = [],
                environmentOverrides: [String: String] = [:]) {
        self.executableURL = executableURL
        self.arguments = arguments
        self.environmentOverrides = environmentOverrides
    }
}

/// How a child process ended. Enough information for a pure exit classifier to
/// tell a clean stop from a crash from an out of memory kill.
public struct ProcessExit: Sendable, Equatable {
    /// The exit status. For a process killed by a signal this is conventionally
    /// reported as the negative or 128 plus signal value by some shells; here we
    /// keep the raw `terminationStatus` and record the signal separately.
    public var code: Int32
    /// True when the process was terminated by a signal rather than exiting.
    public var wasSignaled: Bool
    /// The signal number when `wasSignaled` is true.
    public var signal: Int32?

    public init(code: Int32, wasSignaled: Bool = false, signal: Int32? = nil) {
        self.code = code
        self.wasSignaled = wasSignaled
        self.signal = signal
    }

    /// Decode a raw `waitpid` status into this model, mirroring WIFEXITED /
    /// WEXITSTATUS / WIFSIGNALED / WTERMSIG without importing the C macros. Pure, so
    /// the bit handling is tested without spawning a process.
    public static func from(waitpidStatus status: Int32) -> ProcessExit {
        if status & 0x7f == 0 {
            return ProcessExit(code: (status >> 8) & 0xff, wasSignaled: false, signal: nil)
        }
        return ProcessExit(code: 0, wasSignaled: true, signal: status & 0x7f)
    }
}

/// A point in time snapshot of a child process: is it alive, how did it exit if
/// not, and the most recent captured stderr lines (used for exit classification
/// and for the Open Logs affordance, never for inference).
public struct ProcessStatus: Sendable, Equatable {
    public var isAlive: Bool
    public var exit: ProcessExit?
    public var recentStderr: [String]

    public init(isAlive: Bool, exit: ProcessExit? = nil, recentStderr: [String] = []) {
        self.isAlive = isAlive
        self.exit = exit
        self.recentStderr = recentStderr
    }
}

/// An opaque handle to a spawned child. Opaque and `Sendable` so it can cross the
/// actor boundary between the engine and the process controller without dragging
/// a live `Foundation.Process` reference along with it.
public struct ProcessHandleID: Hashable, Sendable {
    public let raw: UInt64
    public init(raw: UInt64) { self.raw = raw }
}

/// Process control behind a protocol. The real implementation drives
/// `Foundation.Process`; the test implementation is a scriptable fake.
public protocol ProcessControlling: Sendable {
    /// Spawn the described process. Throws if the binary cannot be launched.
    func spawn(_ spec: ProcessSpec) throws -> ProcessHandleID

    /// The current status of a previously spawned handle. An unknown handle
    /// reports not alive.
    func status(_ id: ProcessHandleID) -> ProcessStatus

    /// Ask the process to terminate. Best effort; liveness is confirmed later
    /// through `status`.
    func terminate(_ id: ProcessHandleID)

    /// A nonblocking witness captured while the handle is known. True only once
    /// the whole owned process group is absent; unknown implementations return nil.
    func terminationWitness(_ id: ProcessHandleID) -> (@Sendable () -> Bool)?

    /// A cheap fingerprint of the executable on disk (size, modification time,
    /// inode), so the engine can notice the binary was upgraded and adopt the new
    /// version. nil if it cannot be read. Follows symlinks: a Homebrew binary is a
    /// symlink into the Cellar, which retargets on upgrade.
    func executableFingerprint(at url: URL) -> String?

    /// Resident memory of the spawned process, for the opt-in memory-limit
    /// watchdog. nil when unknown (dead, unsupported, or not implemented).
    func residentBytes(_ id: ProcessHandleID) -> Int64?

    /// Whether the spawned process group holds the TCP listener on `port`.
    /// false only on positive evidence that a different process holds it; nil
    /// when that cannot be determined (no visible listener, inspection failed,
    /// or not implemented). Callers treat nil as no evidence either way, so a
    /// failed inspection never fails a healthy runner. May block briefly.
    func ownsListener(_ id: ProcessHandleID, port: Int) -> Bool?
}

public extension ProcessControlling {
    func terminationWitness(_ id: ProcessHandleID) -> (@Sendable () -> Bool)? { nil }
    func residentBytes(_ id: ProcessHandleID) -> Int64? { nil }
    func ownsListener(_ id: ProcessHandleID, port: Int) -> Bool? { nil }
}
