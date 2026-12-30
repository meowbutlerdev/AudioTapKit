<div align="center">

  <h1>AudioTapKit</h1>

  <p>Swift 6 package wrapping macOS 14.4+ CoreAudio Process Tap with structural defenses against all five production HAL runtime traps.</p>

  <p>
    <a href="https://github.com/meowbutlerdev/AudioTapKit/releases"><img src="https://img.shields.io/github/v/release/meowbutlerdev/AudioTapKit?style=flat" alt="Release" /></a>
    <a href="https://github.com/meowbutlerdev/AudioTapKit/actions"><img src="https://img.shields.io/github/actions/workflow/status/meowbutlerdev/AudioTapKit/ci.yml?style=flat" alt="Build Status" /></a>
    <a href="https://swiftpackageindex.com/meowbutlerdev/AudioTapKit"><img src="https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Fmeowbutlerdev%2FAudioTapKit%2Fbadge%3Ftype%3Dswift-versions" alt="Swift Versions" /></a>
    <a href="https://swiftpackageindex.com/meowbutlerdev/AudioTapKit"><img src="https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Fmeowbutlerdev%2FAudioTapKit%2Fbadge%3Ftype%3Dplatforms" alt="Platforms" /></a>
    <a href="https://github.com/meowbutlerdev/AudioTapKit/blob/main/LICENSE"><img src="https://img.shields.io/github/license/meowbutlerdev/AudioTapKit?style=flat" alt="License" /></a>
  </p>

  <p>
    <a href="https://github.com/meowbutlerdev/AudioTapKit#quick-start">Quick Start</a> ·
    <a href="https://github.com/meowbutlerdev/AudioTapKit#usage">Usage</a> ·
    <a href="https://swiftpackageindex.com/meowbutlerdev/AudioTapKit/documentation">Documentation</a> ·
    <a href="https://github.com/meowbutlerdev/AudioTapKit/issues">Issues</a> ·
    <a href="https://github.com/meowbutlerdev/AudioTapKit/releases">Changelog</a>
  </p>

  <p>
    <strong>English</strong> ·
    <a href="https://github.com/meowbutlerdev/AudioTapKit/blob/main/README.ko.md">한국어</a>
  </p>

</div>

---

## Features

- **No virtual audio driver required:** Captures system or per-application audio directly via macOS 14.4+ CoreAudio Process Tap (`AudioHardwareCreateProcessTap`)—no BlackHole or virtual loopback driver needed.
- **Hard real-time safe (`CAudioTapRT`):** Registers a pure C function pointer IOProc (`atk_rt_ioproc`) backed by a C11 `<stdatomic.h>` lock-free SPSC ring buffer—zero Swift runtime calls, zero ARC traffic, zero heap allocations, and zero locks on the real-time audio thread. Overruns drop non-blockingly and emit `TapEvent.ringBufferOverrun`.
- **Silent permission-failure detection (`SilenceWatchdog`):** Detects sustained exact-zero PCM frames or zero-callback starvation after start without private TCC APIs, emitting `TapEvent.suspectedPermissionDeniedOrSilent` with System Settings remediation steps and switching to `.audioSignalDetected` on the first non-zero sample.
- **Physical microphone coexistence (`MicCoexistenceCoordinator`):** Prevents CoreAudio's infinite hang when starting a physical microphone alongside an active private aggregate tap by pausing the tap IOProc on the HAL queue, running your mic startup closure, and resuming automatically even if it throws.
- **Drift sync, browser helpers & `coreaudiod` recovery:** Configures the default output device as master clock with `kAudioSubTapDriftCompensationKey: true`, walks macOS `libproc` PPID trees (`ProcessTreeResolver`) so Chrome/Arc/Electron audio helpers are captured and refreshed with debouncing, and recovers from `kAudioHardwarePropertyServiceRestarted` (`DaemonRecoveryManager`) via `invalidateWithoutDestroy()` and exponential backoff.
- **Deadlock-proof Swift 6 ownership:** Isolates all blocking C HAL calls onto a dedicated serial `HALQueueExecutor` and enforces compile-time single ownership, mid-creation rollback, and strict reverse teardown (`AudioDeviceStop` → `AudioDeviceDestroyIOProcID` → `AudioHardwareDestroyAggregateDevice` → `AudioHardwareDestroyProcessTap`) with `~Copyable` `OwnedHALHandles`.
- **Built-in transcription conversion helpers (`AudioChunkConverter`):** Optional zero-dependency `AVFoundation` helpers convert native-rate `AudioChunk` streams directly to 16 kHz mono Float32 (`.whisper16kMono`) or `AVAudioPCMBuffer`, adapting automatically across output device sample-rate switches.
- **Zero external dependencies:** `AudioTapKit` links only Apple system frameworks (`CoreAudio`, `AppKit`, `AVFoundation`) and standard C11 (`<stdatomic.h>`). The bundled `audiotap-cli` utility additionally uses `Security`.

## Requirements

- **Swift:** 6.0+ (Swift 6 language mode with strict concurrency)
- **macOS:** Package minimum `.macOS(.v14)`; live Process Tap APIs require `@available(macOS 14.4, *)`
- **No App Sandbox / No Mac App Store:** Apple does not permit `AudioHardwareCreateProcessTap` inside the macOS App Sandbox. `AudioTapKit` targets Developer ID apps, CLI tools, and local AI transcription/recording agents.

Add `NSAudioCaptureUsageDescription` to your app's `Info.plist`:

```xml
<key>NSAudioCaptureUsageDescription</key>
<string>AudioTapKit captures system or application audio for recording and transcription.</string>
```

Disable App Sandbox in your `.entitlements` file:

```xml
<key>com.apple.security.app-sandbox</key>
<false/>
```

## Installation

### Swift Package Manager

Add `AudioTapKit` to your `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/meowbutlerdev/AudioTapKit", from: "1.0.0")
],
targets: [
    .target(
        name: "MyApp",
        dependencies: ["AudioTapKit"]
    )
]
```

### From Source

```bash
git clone https://github.com/meowbutlerdev/AudioTapKit
cd AudioTapKit
swift build
swift test
swift test --sanitize=thread
```

## Quick Start

```swift
import AudioTapKit

let session = AudioTapSession(
    target: .systemAudio,
    configuration: .init(channels: 2, silenceWarningAfter: .seconds(2))
)

try await session.start()

for await chunk in session.audioChunks {
    // chunk.samples ([Float]), chunk.sampleRate, chunk.channels, chunk.hostTime, chunk.sequenceNumber
}

await session.stop()
```

> **Note:** Each `AudioTapSession` is single-use. Once `await session.stop()` completes, its `audioChunks` and `events` streams finish permanently; create a new `AudioTapSession` to capture again. CoreAudio Process Tap captures at the default output device's native sample rate without automatic resampling. When the system default output device changes, `TapEvent.defaultOutputDeviceChanged` is emitted; enable `TapConfiguration(autoFollowDefaultOutputDevice: true)` (or `--follow-output` in `audiotap-cli record`) to automatically rebuild the active aggregate device onto the new output device. Streams remain open when switching succeeds; if rebuilding fails, `TapEvent.defaultOutputDeviceSwitchFailed` is emitted, the session stops, both streams finish, and you must create a new `AudioTapSession` to recover.

## Usage

### CLI

```bash
swift run audiotap-cli <command> [options]
```

| **Command / Option** | **Description** | **Default** |
| :--- | :--- | :--- |
| `doctor` | Checks macOS support, App Sandbox state, default output UID, and active audio processes | — |
| `list-apps` | Lists active CoreAudio processes with resolved parent application bundle IDs | — |
| `record` | Records system, application, or PID audio to a streaming IEEE Float32 WAV file | — |
| `--target <val>` | Capture target for `record`: `system`, `<bundleID>`, or `<pid>` | `system` |
| `--duration <sec>` | Recording duration in seconds (positive finite number) | `5` |
| `--output <path>` | Output WAV file path | `out.wav` |
| `--with-mic` | Verifies physical microphone coexistence (`coordinateMicrophoneStart`) during recording | `false` |
| `--follow-output` | Automatically rebuilds the tap chain if the default output device changes | `false` |
| `--json` | Emits structured JSON output (supported by all commands) | `false` |

```bash
swift run audiotap-cli doctor --json
swift run audiotap-cli list-apps --json
swift run audiotap-cli record --target system --duration 5 --output out.wav --json
swift run audiotap-cli record --target com.google.Chrome --duration 5 --output chrome.wav --with-mic
```

### Library / API

```swift
import AudioTapKit

let session = AudioTapSession(
    target: .application(bundleID: "com.google.Chrome"), // or .applications(bundleIDs:), .systemAudio, .process(pid:), .excluding(bundleIDs:)
    configuration: TapConfiguration(
        channels: 2,
        silenceWarningAfter: .seconds(2),
        autoRecoverOnDaemonRestart: true,
        autoFollowDefaultOutputDevice: true,
        muteBehavior: .unmuted // or .mutedWhenTapped for audio redirection
    )
)

let eventTask = Task {
    for await event in session.events {
        switch event {
        case .started(let target, let sampleRate, let channels):
            print("Started \(target.displayDescription) at \(sampleRate) Hz, \(channels)ch")
        case .suspectedPermissionDeniedOrSilent(_, let remediation):
            print("Permission/silence warning:", remediation)
        case .ringBufferOverrun(let dropped, _):
            print("Overrun dropped frames:", dropped)
        case .defaultOutputDeviceChanged(let uid):
            print("Default output device changed to:", uid)
        case .defaultOutputDeviceSwitched(let uid, let sampleRate, let channels):
            print("Switched tap to \(uid) at \(sampleRate) Hz, \(channels)ch")
        case .defaultOutputDeviceSwitchFailed(let uid, let error):
            print("Failed switching tap to \(uid):", error)
        case .daemonRestartRecovered(let attempt):
            print("Recovered coreaudiod on attempt", attempt)
        default:
            break
        }
    }
}

try await session.start()

// Safely start a physical microphone while the system tap is running
try await session.coordinateMicrophoneStart {
    try myMicEngine.start()
}

let converter = try AudioChunkConverter(targetFormat: .whisper16kMono)
for await chunk in session.audioChunks {
    let chunk16k = try converter.convert(chunk)
    let pcmBuffer = try chunk16k.toAVAudioPCMBuffer()
    // Feed 16 kHz mono Float32 samples or AVAudioPCMBuffer to your transcription pipeline
    _ = pcmBuffer
}
if let trailing = try converter.finish() {
    // Drain any remaining resampled frames buffered at end-of-stream
    _ = trailing
}

await session.stop()
await eventTask.value
```

Coding agents working with this repository can also reference [`AGENTS.md`](https://github.com/meowbutlerdev/AudioTapKit/blob/main/AGENTS.md) and [`skills/audiotapkit/SKILL.md`](https://github.com/meowbutlerdev/AudioTapKit/blob/main/skills/audiotapkit/SKILL.md).

## License

Licensed under the [MIT License](https://github.com/meowbutlerdev/AudioTapKit/blob/main/LICENSE).

See [`CONTRIBUTING.md`](https://github.com/meowbutlerdev/AudioTapKit/blob/main/CONTRIBUTING.md), [`CODE_OF_CONDUCT.md`](https://github.com/meowbutlerdev/AudioTapKit/blob/main/CODE_OF_CONDUCT.md), and [`SECURITY.md`](https://github.com/meowbutlerdev/AudioTapKit/blob/main/SECURITY.md) for contribution guidelines, community standards, and security policies.
