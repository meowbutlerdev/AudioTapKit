import AudioTapKit
import Foundation

enum ListAppsCommand {
    static func run(asJSON: Bool) async throws {
        guard #available(macOS 14.4, *) else {
            let v = ProcessInfo.processInfo.operatingSystemVersionString
            throw AudioTapError.unsupportedOSVersion(current: v)
        }

        let executor = HALQueueExecutor()
        let backend = LiveCoreAudioBackend()
        let resolver = ProcessTreeResolver()

        let procs = try await executor.run {
            try backend.listAudioProcesses()
        }

        let entries = procs.map { proc in
            AppProcessEntry(
                objectID: proc.objectID,
                pid: proc.pid,
                parentPID: proc.parentPID,
                bundleID: proc.bundleID,
                resolvedAppBundleID: resolver.effectiveBundleID(for: proc, audioProcesses: procs),
                isRunningOutput: proc.isRunningOutput
            )
        }

        if asJSON {
            CLIOutput.printJSON(entries)
        } else if entries.isEmpty {
            print("No active CoreAudio processes found.")
        } else {
            print("PID\tPPID\tOBJ_ID\tOUT\tRESOLVED_BUNDLE_ID")
            for e in entries {
                let outFlag = e.isRunningOutput ? "yes" : "no"
                let bundle = e.resolvedAppBundleID ?? e.bundleID ?? "<unknown>"
                print("\(e.pid)\t\(e.parentPID)\t\(e.objectID)\t\(outFlag)\t\(bundle)")
            }
        }
    }
}
