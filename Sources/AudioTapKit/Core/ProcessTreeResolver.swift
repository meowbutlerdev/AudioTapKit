import AppKit
import Darwin
import Foundation

/// Result of resolving a `TapTarget` into CoreAudio process `AudioObjectID`s.
package struct ResolvedTapTarget: Sendable, Equatable {
    package let processObjectIDs: [HALObjectID]
    package let matchedPIDs: [pid_t]
    package let isExclusive: Bool

    package init(processObjectIDs: [HALObjectID], matchedPIDs: [pid_t], isExclusive: Bool) {
        self.processObjectIDs = processObjectIDs
        self.matchedPIDs = matchedPIDs
        self.isExclusive = isExclusive
    }
}

/// Resolves application bundle IDs and PIDs into full CoreAudio process object lists,
/// traversing macOS parent-child process trees (`proc_bsdinfo` / `libproc`) so multi-process
/// browsers and Electron apps (Chrome, Arc, Slack, Discord, VS Code, etc.) have all audio-playing
/// helper processes captured automatically.
package struct ProcessTreeResolver: Sendable {
    /// Snapshot of OS-level process metadata for ancestor traversal.
    package struct OSProcessNode: Sendable, Equatable {
        package let pid: pid_t
        package let parentPID: pid_t
        package let bundleID: String?

        package init(pid: pid_t, parentPID: pid_t, bundleID: String?) {
            self.pid = pid
            self.parentPID = parentPID
            self.bundleID = bundleID
        }
    }

    private let parentPIDLookup: @Sendable (pid_t) -> pid_t?
    private let bundleIDLookup: @Sendable (pid_t) -> String?

    /// Creates a resolver backed by live macOS `libproc` (`proc_pidinfo`) and `NSRunningApplication`.
    package init() {
        self.parentPIDLookup = { pid in
            Self.liveParentPID(of: pid)
        }
        self.bundleIDLookup = { pid in
            NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
        }
    }

    /// Creates a deterministic resolver backed by an explicit process table (for unit tests).
    package init(nodes: [OSProcessNode]) {
        let byPID = Dictionary(nodes.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        self.parentPIDLookup = { pid in byPID[pid]?.parentPID }
        self.bundleIDLookup = { pid in byPID[pid]?.bundleID }
    }

    /// Resolves `target` against the current list of CoreAudio process objects.
    package func resolve(
        target: TapTarget,
        audioProcesses: [HALProcessInfo]
    ) throws(AudioTapError) -> ResolvedTapTarget {
        switch target {
        case .systemAudio:
            return ResolvedTapTarget(processObjectIDs: [], matchedPIDs: [], isExclusive: true)

        case .application(let bundleID):
            let matched = matchingProcesses(forBundleIDs: [bundleID], in: audioProcesses)
            if matched.isEmpty {
                throw .targetProcessNotFound(target: target.displayDescription)
            }
            return ResolvedTapTarget(
                processObjectIDs: matched.map(\.objectID),
                matchedPIDs: matched.map(\.pid),
                isExclusive: false
            )

        case .applications(let bundleIDs):
            let nonEmpty = bundleIDs
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            guard !nonEmpty.isEmpty else {
                throw .invalidConfiguration(
                    "TapTarget.applications(bundleIDs:) requires at least one non-empty bundle identifier.",
                    causePrefix: "Invalid TapTarget",
                    remediation: "Provide at least one non-empty bundle identifier in TapTarget.applications(bundleIDs:)."
                )
            }
            let matched = matchingProcesses(forBundleIDs: nonEmpty, in: audioProcesses)
            if matched.isEmpty {
                throw .targetProcessNotFound(target: target.displayDescription)
            }
            return ResolvedTapTarget(
                processObjectIDs: matched.map(\.objectID),
                matchedPIDs: matched.map(\.pid),
                isExclusive: false
            )

        case .process(let rootPID):
            let byPID = Dictionary(audioProcesses.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
            let matched = audioProcesses.filter { proc in
                proc.pid == rootPID || isDescendant(pid: proc.pid, of: rootPID, byPID: byPID)
            }
            if matched.isEmpty {
                throw .targetProcessNotFound(target: target.displayDescription)
            }
            return ResolvedTapTarget(
                processObjectIDs: matched.map(\.objectID),
                matchedPIDs: matched.map(\.pid),
                isExclusive: false
            )

        case .excluding(let bundleIDs):
            let matched = matchingProcesses(forBundleIDs: bundleIDs, in: audioProcesses)
            return ResolvedTapTarget(
                processObjectIDs: matched.map(\.objectID),
                matchedPIDs: matched.map(\.pid),
                isExclusive: true
            )
        }
    }

    /// Resolves the best-effort root application bundle ID for any CoreAudio process
    /// (walking up the parent tree if the process itself is an unlabeled helper).
    package func effectiveBundleID(
        for process: HALProcessInfo,
        audioProcesses: [HALProcessInfo]
    ) -> String? {
        let byPID = Dictionary(audioProcesses.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        return effectiveBundleID(for: process, byPID: byPID)
    }

    /// Batch-resolves effective root application bundle IDs for all processes in O(N) time.
    package func effectiveBundleIDs(
        for audioProcesses: [HALProcessInfo]
    ) -> [HALObjectID: String] {
        let byPID = Dictionary(audioProcesses.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        var resolved: [HALObjectID: String] = [:]
        resolved.reserveCapacity(audioProcesses.count)
        for proc in audioProcesses {
            if let bundle = effectiveBundleID(for: proc, byPID: byPID) {
                resolved[proc.objectID] = bundle
            }
        }
        return resolved
    }

    private func effectiveBundleID(
        for process: HALProcessInfo,
        byPID: [pid_t: HALProcessInfo]
    ) -> String? {
        if let direct = process.bundleID, !direct.isEmpty {
            return direct
        }
        if let appBundle = bundleIDLookup(process.pid), !appBundle.isEmpty {
            return appBundle
        }
        var current = process.parentPID > 0 ? process.parentPID : (parentPIDLookup(process.pid) ?? 0)
        var visited: Set<pid_t> = [process.pid]
        var depth = 0
        while current > 1 && !visited.contains(current) && depth < 16 {
            visited.insert(current)
            if let procBundle = byPID[current]?.bundleID, !procBundle.isEmpty {
                return procBundle
            }
            if let osBundle = bundleIDLookup(current), !osBundle.isEmpty {
                return osBundle
            }
            let nextParent = byPID[current]?.parentPID ?? parentPIDLookup(current) ?? 0
            current = nextParent
            depth += 1
        }
        return nil
    }

    // MARK: - Private Tree Traversal

    private func matchingProcesses(
        forBundleIDs bundleIDs: [String],
        in audioProcesses: [HALProcessInfo]
    ) -> [HALProcessInfo] {
        let normalizedTargets = Set(bundleIDs.map { $0.lowercased() })
        let byPID = Dictionary(audioProcesses.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })

        return audioProcesses.filter { proc in
            // 1. Direct bundle ID match or helper prefix match (e.g. com.google.Chrome.helper)
            if let direct = proc.bundleID?.lowercased(), matchesBundle(direct, targets: normalizedTargets) {
                return true
            }
            if let osBundle = bundleIDLookup(proc.pid)?.lowercased(),
               matchesBundle(osBundle, targets: normalizedTargets) {
                return true
            }

            // 2. Ancestor chain traversal via PPID
            var current = proc.parentPID > 0 ? proc.parentPID : (parentPIDLookup(proc.pid) ?? 0)
            var visited: Set<pid_t> = [proc.pid]
            var depth = 0

            while current > 1 && !visited.contains(current) && depth < 16 {
                visited.insert(current)
                if let ancestorProcBundle = byPID[current]?.bundleID?.lowercased(),
                   matchesBundle(ancestorProcBundle, targets: normalizedTargets) {
                    return true
                }
                if let ancestorOSBundle = bundleIDLookup(current)?.lowercased(),
                   matchesBundle(ancestorOSBundle, targets: normalizedTargets) {
                    return true
                }
                let nextParent = byPID[current]?.parentPID ?? parentPIDLookup(current) ?? 0
                current = nextParent
                depth += 1
            }

            return false
        }
    }

    private func matchesBundle(_ candidate: String, targets: Set<String>) -> Bool {
        if targets.contains(candidate) {
            return true
        }
        for target in targets {
            let helperPrefix = target + ".helper"
            if candidate == helperPrefix || candidate.hasPrefix(helperPrefix + ".") {
                return true
            }
        }
        return false
    }

    private func isDescendant(
        pid: pid_t,
        of ancestorPID: pid_t,
        byPID: [pid_t: HALProcessInfo]
    ) -> Bool {
        var current = byPID[pid]?.parentPID ?? parentPIDLookup(pid) ?? 0
        var visited: Set<pid_t> = [pid]
        var depth = 0
        while current > 1 && !visited.contains(current) && depth < 16 {
            if current == ancestorPID {
                return true
            }
            visited.insert(current)
            current = byPID[current]?.parentPID ?? parentPIDLookup(current) ?? 0
            depth += 1
        }
        return false
    }

    /// Queries the POSIX parent PID (PPID) of `pid` using macOS `proc_pidinfo(PROC_PIDTBSDINFO)`.
    package static func liveParentPID(of pid: pid_t) -> pid_t? {
        HALProcessUtility.liveParentPID(of: pid)
    }
}
