@testable import AudioTapCLI
import AudioTapKit
import Foundation
import Testing

@Suite("AudioTapCLI WAVStreamWriter, Argument Parsing & JSON Output Tests")
struct AudioTapCLITests {

    // MARK: - Helpers

    private func makeTempWAVURL(name: String = UUID().uuidString) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("audiotapkit-cli-test-\(name).wav")
    }

    private func readUInt16LE(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    private func readFloat32LE(_ data: Data, at offset: Int) -> Float {
        Float(bitPattern: readUInt32LE(data, at: offset))
    }

    // MARK: - WAVStreamWriter Tests

    @Test("WAVStreamWriter writes valid IEEE Float32 header and streams samples accurately")
    func wavStreamWriterHeaderAndPayload() throws {
        let url = makeTempWAVURL()
        defer { try? FileManager.default.removeItem(at: url) }

        let writer = try WAVStreamWriter(url: url, sampleRate: 48_000, channels: 2)
        let chunk1: [Float] = [0.25, -0.25, 0.5, -0.5]
        let chunk2: [Float] = [1.0, -1.0]
        try writer.append(samples: chunk1)
        try writer.append(samples: chunk2)
        try writer.finalize()

        let data = try Data(contentsOf: url)
        let expectedSamples = chunk1 + chunk2
        let expectedDataBytes = UInt32(expectedSamples.count * MemoryLayout<Float>.size)

        #expect(data.count == 44 + Int(expectedDataBytes))
        #expect(String(data: data[0..<4], encoding: .ascii) == "RIFF")
        #expect(readUInt32LE(data, at: 4) == 36 + expectedDataBytes)
        #expect(String(data: data[8..<12], encoding: .ascii) == "WAVE")
        #expect(String(data: data[12..<16], encoding: .ascii) == "fmt ")
        #expect(readUInt32LE(data, at: 16) == 16)            // PCM/IEEE fmt chunk size
        #expect(readUInt16LE(data, at: 20) == 3)             // IEEE Float32 format tag
        #expect(readUInt16LE(data, at: 22) == 2)             // channels
        #expect(readUInt32LE(data, at: 24) == 48_000)        // sampleRate
        #expect(readUInt32LE(data, at: 28) == 48_000 * 8)    // byteRate = rate * ch * 4
        #expect(readUInt16LE(data, at: 32) == 8)             // blockAlign = ch * 4
        #expect(readUInt16LE(data, at: 34) == 32)            // bitsPerSample
        #expect(String(data: data[36..<40], encoding: .ascii) == "data")
        #expect(readUInt32LE(data, at: 40) == expectedDataBytes)

        for (index, expected) in expectedSamples.enumerated() {
            let actual = readFloat32LE(data, at: 44 + index * 4)
            #expect(actual == expected)
        }
    }

    @Test("WAVStreamWriter.updateFormat succeeds only before samples are written")
    func wavStreamWriterUpdateFormatSemantics() throws {
        let url = makeTempWAVURL()
        defer { try? FileManager.default.removeItem(at: url) }

        let writer = try WAVStreamWriter(url: url, sampleRate: 48_000, channels: 2)
        #expect(writer.updateFormat(sampleRate: 44_100, channels: 1) == true)

        try writer.append(samples: [0.1, -0.1])
        #expect(writer.updateFormat(sampleRate: 96_000, channels: 2) == false)

        try writer.finalize()
        // Calling finalize() again must be an idempotent no-op
        try writer.finalize()

        let data = try Data(contentsOf: url)
        #expect(readUInt16LE(data, at: 22) == 1)
        #expect(readUInt32LE(data, at: 24) == 44_100)
        #expect(readUInt32LE(data, at: 28) == 44_100 * 4)
        #expect(readUInt16LE(data, at: 32) == 4)
        #expect(readUInt32LE(data, at: 40) == 8)
    }

    @Test("WAVStreamWriter produces a valid 44-byte header when zero samples are written")
    func wavStreamWriterEmptyFile() throws {
        let url = makeTempWAVURL()
        defer { try? FileManager.default.removeItem(at: url) }

        let writer = try WAVStreamWriter(url: url, sampleRate: 48_000, channels: 2)
        try writer.append(samples: [])
        try writer.finalize()

        let data = try Data(contentsOf: url)
        #expect(data.count == 44)
        #expect(readUInt32LE(data, at: 4) == 36)
        #expect(readUInt32LE(data, at: 40) == 0)
    }

    @Test("WAVStreamWriter sets 0600 permissions and refuses to follow symlinks")
    func wavStreamWriterPermissionsAndSymlinkDefense() throws {
        let normalURL = makeTempWAVURL(name: "perms-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: normalURL) }

        let writer = try WAVStreamWriter(url: normalURL, sampleRate: 48_000, channels: 2)
        try writer.finalize()

        let attrs = try FileManager.default.attributesOfItem(atPath: normalURL.path)
        let posixPerms = try #require(attrs[.posixPermissions] as? NSNumber).intValue
        #expect((posixPerms & 0o777) == 0o600)

        // Overwriting an existing world-readable 0644 file must tighten its permissions to 0600
        let existingURL = makeTempWAVURL(name: "existing-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: existingURL) }
        try Data("old".utf8).write(to: existingURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: existingURL.path)

        let overwriteWriter = try WAVStreamWriter(url: existingURL, sampleRate: 48_000, channels: 2)
        try overwriteWriter.finalize()
        let overwriteAttrs = try FileManager.default.attributesOfItem(atPath: existingURL.path)
        let overwritePerms = try #require(overwriteAttrs[.posixPermissions] as? NSNumber).intValue
        #expect((overwritePerms & 0o777) == 0o600)

        // Symlink target must not be overwritten when output path is a symlink
        let targetURL = makeTempWAVURL(name: "target-\(UUID().uuidString)")
        let symlinkURL = makeTempWAVURL(name: "symlink-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: symlinkURL)
            try? FileManager.default.removeItem(at: targetURL)
        }

        let sentinel = Data("do-not-overwrite".utf8)
        try sentinel.write(to: targetURL)
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: targetURL)

        do {
            _ = try WAVStreamWriter(url: symlinkURL, sampleRate: 48_000, channels: 2)
            Issue.record("Expected WAVStreamWriter to reject symlink destination")
        } catch let error as POSIXError {
            #expect(error.code == .ELOOP)
        }
        #expect(try Data(contentsOf: targetURL) == sentinel)
    }

    // MARK: - CLI Argument Parsing Tests

    @Test("CLIOutput.flagValue extracts values and safely returns nil when missing or trailing")
    func flagValueExtraction() {
        let args = ["--target", "com.apple.Music", "--duration", "12.5", "--json"]
        #expect(CLIOutput.flagValue("--target", in: args) == "com.apple.Music")
        #expect(CLIOutput.flagValue("--duration", in: args) == "12.5")
        #expect(CLIOutput.flagValue("--output", in: args) == nil)
        #expect(CLIOutput.flagValue("--json", in: args) == nil)
    }

    @Test("RecordArguments.parse applies defaults and parses system, PID, bundleID, and boolean flags")
    func recordArgumentsParsing() throws {
        let defaults = try RecordCommand.RecordArguments.parse([])
        #expect(defaults.target == .systemAudio)
        #expect(defaults.durationSeconds == 5)
        #expect(defaults.outputPath == "out.wav")
        #expect(defaults.withMic == false)
        #expect(defaults.followOutput == false)

        let systemUpper = try RecordCommand.RecordArguments.parse(["--target", "SYSTEM"])
        #expect(systemUpper.target == .systemAudio)

        let pidArgs = try RecordCommand.RecordArguments.parse([
            "--target", "4242",
            "--duration", "3.5",
            "--output", "/tmp/sample.wav",
            "--with-mic",
            "--follow-output"
        ])
        #expect(pidArgs.target == .process(pid: 4242))
        #expect(pidArgs.durationSeconds == 3.5)
        #expect(pidArgs.outputPath == "/tmp/sample.wav")
        #expect(pidArgs.withMic == true)
        #expect(pidArgs.followOutput == true)

        let bundleArgs = try RecordCommand.RecordArguments.parse([
            "--target", "com.google.Chrome"
        ])
        #expect(bundleArgs.target == .application(bundleID: "com.google.Chrome"))
    }

    @Test("RecordArguments.parse rejects non-positive, non-finite, or non-numeric durations and empty output path")
    func recordArgumentsValidationErrors() {
        let invalidDurations = ["0", "-2", "nan", "inf", "abc"]
        for raw in invalidDurations {
            do {
                _ = try RecordCommand.RecordArguments.parse(["--duration", raw])
                Issue.record("Expected invalidConfiguration for --duration \(raw)")
            } catch {
                #expect(error.code == .invalidConfiguration)
            }
        }

        do {
            _ = try RecordCommand.RecordArguments.parse(["--output", ""])
            Issue.record("Expected invalidConfiguration for empty --output")
        } catch {
            #expect(error.code == .invalidConfiguration)
        }

        let missingValueCases: [[String]] = [
            ["--duration"],
            ["--target"],
            ["--output"],
            ["--output", "--json"],
            ["--target", "--duration", "10"]
        ]
        for badArgs in missingValueCases {
            do {
                _ = try RecordCommand.RecordArguments.parse(badArgs)
                Issue.record("Expected invalidConfiguration for missing flag value in \(badArgs)")
            } catch {
                #expect(error.code == .invalidConfiguration)
            }
        }

        let unknownArgCases: [[String]] = [
            ["--dur", "10"],
            ["--unknown-flag"],
            ["unexpected-positional"]
        ]
        for badArgs in unknownArgCases {
            do {
                _ = try RecordCommand.RecordArguments.parse(badArgs)
                Issue.record("Expected invalidConfiguration for unknown arg in \(badArgs)")
            } catch {
                #expect(error.code == .invalidConfiguration)
                #expect(error.remediation.contains("audiotap-cli --help"))
            }
        }
    }

    // MARK: - JSON Output Format Tests

    @Test("CLIOutput.encodeJSON serializes CLIErrorOutput with sorted keys and round-trips cleanly")
    func jsonErrorOutputFormat() throws {
        let payload = CLIErrorOutput(
            code: AudioTapError.Code.tapCreationFailed.rawValue,
            osStatus: -50,
            cause: "AudioHardwareCreateProcessTap failed",
            remediation: "Check System Audio Recording permission"
        )

        let json = try CLIOutput.encodeJSON(payload)
        let decoded = try JSONDecoder().decode(CLIErrorOutput.self, from: Data(json.utf8))
        #expect(decoded == payload)

        // Verify sortedKeys ordering: cause < code < osStatus < remediation
        let causeIdx = try #require(json.range(of: "\"cause\"")?.lowerBound)
        let codeIdx = try #require(json.range(of: "\"code\"")?.lowerBound)
        let statusIdx = try #require(json.range(of: "\"osStatus\"")?.lowerBound)
        let remIdx = try #require(json.range(of: "\"remediation\"")?.lowerBound)
        #expect(causeIdx < codeIdx)
        #expect(codeIdx < statusIdx)
        #expect(statusIdx < remIdx)
    }

    @Test("CLIOutput.encodeJSON serializes DoctorReport, AppProcessEntry, and RecordReport schemas")
    func jsonCommandReportsFormat() throws {
        let entry = AppProcessEntry(
            objectID: 101,
            pid: 555,
            parentPID: 100,
            bundleID: nil,
            resolvedAppBundleID: "com.google.Chrome",
            isRunningOutput: true
        )
        let doctor = DoctorCommand.DoctorReport(
            macOSVersion: "15.4.0",
            processTapSupported: true,
            isSandboxed: false,
            defaultOutputDeviceUID: "BuiltInSpeakerDevice",
            activeAudioProcessCount: 1,
            activeOutputProcesses: [entry],
            notes: []
        )
        let doctorJSON = try CLIOutput.encodeJSON(doctor)
        let decodedDoctor = try JSONDecoder().decode(DoctorCommand.DoctorReport.self, from: Data(doctorJSON.utf8))
        #expect(decodedDoctor == doctor)

        let record = RecordCommand.RecordReport(
            target: "systemAudio",
            outputPath: "out.wav",
            durationSeconds: 5.0,
            sampleRate: 48_000,
            channels: 2,
            totalFrames: 240_000,
            peakAmplitude: 0.75,
            droppedFrames: 0,
            silenceWarningTriggered: false,
            signalDetected: true,
            microphoneCoexistence: RecordCommand.MicCoexistenceReport(
                started: true,
                framesCaptured: 48_000,
                peakAmplitude: 0.4,
                transitionPhases: ["pausingTap", "startingMicrophone", "resumingTap", "completed"]
            )
        )
        let recordJSON = try CLIOutput.encodeJSON(record)
        let decodedRecord = try JSONDecoder().decode(RecordCommand.RecordReport.self, from: Data(recordJSON.utf8))
        #expect(decodedRecord == record)
    }
}
