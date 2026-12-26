import AudioTapKit
import Foundation
import Security

enum DoctorCommand {
    struct DoctorReport: Codable, Sendable, Equatable {
        let macOSVersion: String
        let processTapSupported: Bool
        let isSandboxed: Bool
        let defaultOutputDeviceUID: String?
        let activeAudioProcessCount: Int
        let activeOutputProcesses: [AppProcessEntry]
        let notes: [String]
    }

    static func run(asJSON: Bool) async throws {
        let osVer = ProcessInfo.processInfo.operatingSystemVersion
        let osVersionString = "\(osVer.majorVersion).\(osVer.minorVersion).\(osVer.patchVersion)"
        let supported: Bool
        if #available(macOS 14.4, *) {
            supported = true
        } else {
            supported = false
        }

        let sandboxed = detectAppSandbox()
        var notes: [String] = []
        if !supported {
            notes.append("macOS 14.4+ is required for AudioHardwareCreateProcessTap.")
        }
        if sandboxed {
            notes.append("App Sandbox is enabled. Process Tap is unsupported inside App Sandbox / Mac App Store.")
        }

        var defaultUID: String?
        var entries: [AppProcessEntry] = []

        if #available(macOS 14.4, *) {
            let executor = HALQueueExecutor()
            let backend = LiveCoreAudioBackend()
            let resolver = ProcessTreeResolver()

            let (uid, procs) = await executor.run { () -> (String?, [HALProcessInfo]) in
                let uid = try? backend.defaultOutputDeviceUID()
                let procs = (try? backend.listAudioProcesses()) ?? []
                return (uid, procs)
            }
            defaultUID = uid
            if uid == nil {
                notes.append("Could not resolve default output audio device UID.")
            }

            entries = procs.map { proc in
                AppProcessEntry(
                    objectID: proc.objectID,
                    pid: proc.pid,
                    parentPID: proc.parentPID,
                    bundleID: proc.bundleID,
                    resolvedAppBundleID: resolver.effectiveBundleID(for: proc, audioProcesses: procs),
                    isRunningOutput: proc.isRunningOutput
                )
            }
        }

        let report = DoctorReport(
            macOSVersion: osVersionString,
            processTapSupported: supported,
            isSandboxed: sandboxed,
            defaultOutputDeviceUID: defaultUID,
            activeAudioProcessCount: entries.count,
            activeOutputProcesses: entries.filter(\.isRunningOutput),
            notes: notes
        )

        if asJSON {
            CLIOutput.printJSON(report)
        } else {
            print("AudioTapKit Doctor")
            print("  macOS Version:         \(report.macOSVersion) (Process Tap: \(report.processTapSupported ? "supported" : "unsupported"))")
            print("  App Sandbox:           \(report.isSandboxed ? "ENABLED (unsupported)" : "disabled (OK)")")
            print("  Default Output UID:    \(report.defaultOutputDeviceUID ?? "<unavailable>")")
            print("  CoreAudio Processes:   \(report.activeAudioProcessCount) total, \(report.activeOutputProcesses.count) outputting")
            for note in report.notes {
                print("  Note: \(note)")
            }
        }
    }

    private static func detectAppSandbox() -> Bool {
        if ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil {
            return true
        }
        guard let task = SecTaskCreateFromSelf(nil) else {
            return false
        }
        let value = SecTaskCopyValueForEntitlement(task, "com.apple.security.app-sandbox" as CFString, nil)
        if let boolVal = value as? Bool {
            return boolVal
        }
        return false
    }
}
