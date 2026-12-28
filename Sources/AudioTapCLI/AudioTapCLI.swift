import AudioTapKit
import Foundation

@main
struct AudioTapCLI {
    static let version = "1.2.1" // x-release-please-version

    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let command = args.first else {
            printUsage()
            exit(0)
        }

        let subArgs = Array(args.dropFirst())
        let asJSON = subArgs.contains("--json")

        do {
            switch command {
            case "doctor":
                try await DoctorCommand.run(asJSON: asJSON)
            case "list-apps":
                try await ListAppsCommand.run(asJSON: asJSON)
            case "record":
                try await RecordCommand.run(args: subArgs, asJSON: asJSON)
            case "--version", "-v", "version":
                if asJSON {
                    CLIOutput.printJSON(["version": version])
                } else {
                    print("audiotap-cli \(version)")
                }
            case "--help", "-h", "help":
                printUsage()
            default:
                fputs("Unknown command: \(command)\n", stderr)
                printUsage()
                exit(2)
            }
        } catch let err as AudioTapError {
            if asJSON {
                let payload = CLIErrorOutput(
                    code: err.code.rawValue,
                    osStatus: err.osStatus,
                    cause: err.cause,
                    remediation: err.remediation
                )
                CLIOutput.printJSON(payload)
            } else {
                fputs("Error: \(err.description)\n", stderr)
            }
            exit(1)
        } catch {
            if asJSON {
                let payload = CLIErrorOutput(
                    code: "ATK_CLI_ERROR",
                    osStatus: nil,
                    cause: error.localizedDescription,
                    remediation: "Check command arguments and retry."
                )
                CLIOutput.printJSON(payload)
            } else {
                fputs("Error: \(error.localizedDescription)\n", stderr)
            }
            exit(1)
        }
    }

    private static func printUsage() {
        print("""
        audiotap-cli \(version) — CoreAudio Process Tap diagnostics & recording utility

        Usage:
          audiotap-cli doctor [--json]
          audiotap-cli list-apps [--json]
          audiotap-cli record --target system|<bundleID>|<pid> --duration <sec> --output <file.wav> [--with-mic] [--follow-output] [--json]
          audiotap-cli --version
        """)
    }
}

struct AppProcessEntry: Codable, Sendable, Equatable {
    let objectID: UInt32
    let pid: Int32
    let parentPID: Int32
    let bundleID: String?
    let resolvedAppBundleID: String?
    let isRunningOutput: Bool

    static func makeEntries(
        from processes: [HALProcessInfo],
        resolver: ProcessTreeResolver
    ) -> [AppProcessEntry] {
        let resolvedBundles = resolver.effectiveBundleIDs(for: processes)
        return processes.map { proc in
            AppProcessEntry(
                objectID: proc.objectID,
                pid: proc.pid,
                parentPID: proc.parentPID,
                bundleID: proc.bundleID,
                resolvedAppBundleID: resolvedBundles[proc.objectID],
                isRunningOutput: proc.isRunningOutput
            )
        }
    }
}

struct CLIErrorOutput: Codable, Sendable, Equatable {
    let code: String
    let osStatus: Int32?
    let cause: String
    let remediation: String
}

enum CLIOutput {
    static func flagValue(_ name: String, in args: [String]) -> String? {
        guard let idx = args.firstIndex(of: name), idx + 1 < args.count else {
            return nil
        }
        return args[idx + 1]
    }

    static func requiredFlagValue(
        _ name: String,
        in args: [String],
        knownFlags: Set<String>
    ) throws(AudioTapError) -> String? {
        let cliRemediation = "Run `audiotap-cli --help` to see valid command options and argument syntax."
        guard let idx = args.firstIndex(of: name) else {
            return nil
        }
        guard idx + 1 < args.count else {
            throw .invalidConfiguration(
                "Missing value for option '\(name)'.",
                causePrefix: "Invalid CLI argument",
                remediation: cliRemediation
            )
        }
        let value = args[idx + 1]
        if knownFlags.contains(value) {
            throw .invalidConfiguration(
                "Missing value for option '\(name)' (found flag '\(value)').",
                causePrefix: "Invalid CLI argument",
                remediation: cliRemediation
            )
        }
        return value
    }

    static func encodeJSON<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(value)
        return String(decoding: data, as: UTF8.self)
    }

    static func printJSON<T: Encodable>(_ value: T) {
        if let str = try? encodeJSON(value) {
            print(str)
        }
    }
}
