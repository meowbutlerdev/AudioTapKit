---
name: audiotapkit
description: >
  Integration and usage cheatsheet for AudioTapKit and audiotap-cli (v1.0+).
  Use when installing, configuring entitlements/Info.plist, calling AudioTapSession APIs, or running `audiotap-cli` commands for macOS 14.4+ CoreAudio Process Tap capture,
  or debugging silent audio, App Sandbox, or microphone-coexistence hang issues.
  Do not use for modifying AudioTapKit's own C11/HAL source code in this repository or unrelated AVAudioEngine-only recording setups.
---

# AudioTapKit Cheatsheet (v1.0+)

## Install & Prerequisites
- **Runtime:** macOS 14.4+ (`@available(macOS 14.4, *)`), Swift 6.0+ (strict concurrency).
- **Install:** Add `.package(url: "https://github.com/meowbutlerdev/AudioTapKit", from: "1.0.0")` to `Package.swift` and depend on `"AudioTapKit"` (CLI via `swift run audiotap-cli`).
- **Required Env / Config:** Add `NSAudioCaptureUsageDescription` to `Info.plist` and disable App Sandbox (`com.apple.security.app-sandbox = false` in `.entitlements`; not Mac App Store compatible).

## Quick Start (Golden Path)
Use this minimal canonical pattern as the default starting point:

```swift
import AudioTapKit

let session = AudioTapSession(
    target: .systemAudio,
    configuration: TapConfiguration(channels: 2, silenceWarningAfter: .seconds(2))
)
try await session.start()
for await chunk in session.audioChunks {
    // chunk.samples: [Float] (Float32), chunk.sampleRate, chunk.channels, chunk.hostTime, chunk.sequenceNumber
}
await session.stop()
```

## Core API / Command Reference
Focus on the 80% most-used entry points:

| Symbol / Command | Purpose | Key Options / Notes |
| :--- | :--- | :--- |
| `AudioTapSession(target:configuration:)` | Creates a single-use capture session | Targets: `.systemAudio`, `.application(bundleID:)`, `.applications(bundleIDs:)`, `.process(pid:)`, `.excluding(bundleIDs:)` |
| `TapConfiguration(...)` | Configures capture & recovery | `channels`, `silenceWarningAfter` (default `.seconds(2)`), `autoRecoverOnDaemonRestart`, `autoFollowDefaultOutputDevice`, `muteBehavior` (`.unmuted` / `.mutedWhenTapped`) |
| `session.audioChunks` / `session.events` | Async PCM & lifecycle streams | `Float32` PCM chunks; events include `.suspectedPermissionDeniedOrSilent`, `.ringBufferOverrun`, `.defaultOutputDeviceChanged`, `.defaultOutputDeviceSwitched`, `.daemonRestartRecovered` |
| `AudioChunkConverter(targetFormat:)` / `chunk.toAVAudioPCMBuffer()` | Resamples/downmixes chunks and bridges to `AVFoundation` | Built-in `.whisper16kMono` preset (16 kHz mono Float32); adapts to mid-stream format changes; call `finish()` at end-of-stream to drain trailing resampled frames |
| `session.coordinateMicrophoneStart { ... }` | Safely starts a physical mic alongside an active tap | Pauses tap IOProc on the HAL queue, runs closure, and resumes automatically even on throw |
| `audiotap-cli doctor --json` | Checks macOS support, sandbox state, output UID, active audio processes | Supports `--json` for scripts/CI |
| `audiotap-cli list-apps --json` | Lists active CoreAudio processes with parent bundle IDs | Useful for discovering `--target <bundleID>` |
| `audiotap-cli record --target system` | Records audio to IEEE Float32 WAV | `--target <system\|bundleID\|pid>`, `--duration <sec>`, `--output <path>`, `--with-mic`, `--follow-output`, `--json` |

## Common Recipes
- **Permission & Lifecycle Events:** Spawn a `Task` iterating `for await event in session.events` before `start()`, handle `.suspectedPermissionDeniedOrSilent(_, let remediation)` instead of polling private TCC APIs, and cancel the event task after `await session.stop()`.
- **Physical Microphone Coexistence:** Always wrap `AVAudioEngine.start()` or `AudioDeviceStart` inside `try await session.coordinateMicrophoneStart { try micAudioEngine.start() }` to prevent CoreAudio's infinite hang.
- **Browser / Electron Apps:** Pass `.application(bundleID: "com.google.Chrome")` — AudioTapKit automatically walks macOS `libproc` PPID trees to capture helper processes.
- **CLI Automation & Exit Codes:** All `audiotap-cli` subcommands are non-interactive and support `--json` for machine-readable output (errors emit `code`, `osStatus`, `cause`, and `remediation`). Exit codes: `0` success, `1` runtime/`AudioTapError`/`ATK_CLI_ERROR`, `2` unknown command.

## Pitfalls & Anti-Patterns (Read Before Writing Code)
- **Do NOT** enable App Sandbox (`com.apple.security.app-sandbox = true`) — **Use** an unsandboxed Developer ID app or CLI (`com.apple.security.app-sandbox = false`), because `AudioHardwareCreateProcessTap` fails inside the sandbox.
- **Do NOT** reuse a stopped `AudioTapSession` instance — **Use** a new `AudioTapSession` after `await session.stop()` (or when following a `TapEvent.defaultOutputDeviceChanged` event).
- **Do NOT** start a physical microphone directly while `AudioTapSession` is running — **Use** `session.coordinateMicrophoneStart { ... }` to avoid deadlocking CoreAudio.
- **Do NOT** write custom CoreAudio IOProc callbacks in Swift or call `AudioDeviceStop` / `Destroy*` manually after a `coreaudiod` restart — **Use** `session.audioChunks` and built-in `autoRecoverOnDaemonRestart`.
- **Gotcha:** Process Tap captures at the default output device's native sample rate without automatic resampling. By default (`autoFollowDefaultOutputDevice: false`), `defaultOutputDeviceChanged` does not auto-rebuild the active aggregate device; opt in via `TapConfiguration(autoFollowDefaultOutputDevice: true)` to follow output switches seamlessly.

## Verify Integration
Run this to confirm installation and configuration work:

```bash
swift run audiotap-cli doctor --json
```
