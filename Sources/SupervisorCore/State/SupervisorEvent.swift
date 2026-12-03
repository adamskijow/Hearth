// SPDX-License-Identifier: MIT

import Foundation

/// Why the runner is considered not serving.
public enum DownReason: Sendable, Equatable {
    /// Alive but not answering its readiness endpoint in time. The zombie a PID
    /// check misses.
    case wedged
    /// The process exited, with the classified reason.
    case crashed(ExitReason)

    public var label: String {
        switch self {
        case .wedged: return "stuck (still running, but not answering)"
        case .crashed(let reason): return reason.label
        }
    }

    /// A real process exit (as opposed to an alive-but-wedged hang), so a
    /// warm-up-load that killed the runner can be told from a wedge.
    public var isCrash: Bool {
        if case .crashed = self { return true }
        return false
    }

    /// A bounded, low-cardinality category for metrics labels. Never model
    /// names, paths, or stderr content; only these fixed values.
    public var category: String {
        switch self {
        case .wedged: return "wedged"
        case .crashed(let reason):
            switch reason {
            case .outOfMemory: return "oom"
            case .portInUse: return "port-in-use"
            case .signal: return "signal"
            case .crash: return "crash"
            case .cleanExit: return "clean-exit"
            case .running, .unknown: return "unknown"
            }
        }
    }
}

/// Discrete things that happen, as opposed to the continuous `SupervisorState`.
/// The UI logs these; the engine turns the notable ones into notifications.
public enum SupervisorEvent: Sendable, Equatable {
    /// A fresh supervision session began.
    case started
    /// Became healthy for the first time this session.
    case becameHealthy
    /// Detected not serving. Carries the cause.
    case down(DownReason)
    /// A scheduled normal backoff restart is pending.
    case restartScheduled(attempt: Int, backoff: TimeInterval)
    /// A respawn was just issued.
    case restarted(attempt: Int)
    /// A scheduled maintenance restart was issued to clear the memory creep that
    /// degrades a long-running runner. Routine, so it is logged but not pushed.
    case maintenanceRestart
    /// Came back to healthy after having been unhealthy.
    case recovered
    /// Crash loop tripped; entered the failing phase.
    case enteredFailing(restartsInWindow: Int, window: TimeInterval)
    /// Resident models changed.
    case modelsUpdated([ResidentModel])
    /// The post-restart model warm-up finished. `missing` lists models that were
    /// resident before the restart but could not be loaded again.
    case warmupFinished(missing: [String])
    /// Warm-up was deliberately skipped because the runner had just crashed
    /// loading these models (an out-of-memory kill, or a crash right after a
    /// warm-up): reloading them would most likely crash the GPU again.
    case warmupSkippedAfterCrash(models: [String])
    /// The opt-in memory watchdog restarted the runner: its resident size
    /// crossed the configured ceiling.
    case memoryLimitExceeded(residentBytes: Int64, limitBytes: Int64)
    /// A model repeatedly ran the Mac out of memory (or crashed the runner as it
    /// loaded), so it likely does not fit on this machine. Advisory, so the user
    /// switches to a smaller model instead of living in a crash loop.
    case modelLikelyTooLarge(model: String)
    /// Inference failed repeatedly, but Hearth deliberately withheld a restart
    /// because it had not observed clients through the metrics proxy and could
    /// not distinguish a wedge from a legitimately long queued generation.
    case inferenceRecoveryWithheld
    /// Supervision stopped by request.
    case stopped

    /// Whether this transition is worth a push notification. Notifications fire on
    /// down, recovered, failing, and a warm-up that could not restore a model.
    public var isNotable: Bool {
        switch self {
        case .down, .recovered, .enteredFailing:
            return true
        case .warmupFinished(let missing):
            return !missing.isEmpty
        case .warmupSkippedAfterCrash:
            return true
        case .memoryLimitExceeded:
            return true
        case .modelLikelyTooLarge:
            return true
        case .inferenceRecoveryWithheld:
            return true
        default:
            return false
        }
    }
}
