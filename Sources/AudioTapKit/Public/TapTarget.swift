import Foundation

/// Specifies which macOS audio source(s) an `AudioTapSession` captures.
public enum TapTarget: Sendable, Equatable, Hashable {
    /// Captures all system audio output across every process.
    case systemAudio

    /// Captures audio from an application identified by its bundle identifier
    /// (e.g., `"com.google.Chrome"`), automatically including helper/renderer child processes.
    case application(bundleID: String)

    /// Captures audio from multiple applications identified by their bundle identifiers
    /// (e.g., `["us.zoom.xos", "com.google.Chrome"]`), automatically including helper/renderer child processes.
    case applications(bundleIDs: [String])

    /// Captures audio from a specific POSIX process ID (and optionally its child helpers
    /// when resolved via `ProcessTreeResolver`).
    case process(pid: pid_t)

    /// Captures all system audio output *except* applications matching the given bundle identifiers.
    case excluding(bundleIDs: [String])

    /// Human-readable description used in diagnostics and error messages.
    public var displayDescription: String {
        switch self {
        case .systemAudio:
            return "systemAudio"
        case .application(let bundleID):
            return "application(\(bundleID))"
        case .applications(let bundleIDs):
            return "applications(\(bundleIDs.joined(separator: ", ")))"
        case .process(let pid):
            return "process(pid: \(pid))"
        case .excluding(let bundleIDs):
            return "excluding(\(bundleIDs.joined(separator: ", ")))"
        }
    }
}
