---
name: audiotapkit
description: Integrate AudioTapKit in macOS 14.4+ Swift 6 apps to capture system or per-app audio via CoreAudio Process Tap without virtual drivers or HAL runtime traps.
---

# AudioTapKit Usage Cheatsheet

## 1. Add Package Dependency

```swift
// Package.swift
dependencies: [
    .package(url: "https://github.com/meowbutlerdev/AudioTapKit", from: "1.0.0")
],
targets: [
    .executableTarget(
        name: "MyApp",
        dependencies: ["AudioTapKit"]
    )
]
```

**Requirements**: macOS 14.4+ runtime (`@available(macOS 14.4, *)`), Swift 6, `NSAudioCaptureUsageDescription` in `Info.plist`, **App Sandbox disabled** (`com.apple.security.app-sandbox = false`; not Mac App Store compatible).

## 2. Capture System or App Audio (Including Browser Helpers)

```swift
import AudioTapKit

let session = AudioTapSession(
    target: .application(bundleID: "com.google.Chrome"), // or .systemAudio, .process(pid:), .excluding(bundleIDs:)
    configuration: TapConfiguration(
        channels: 2,
        silenceWarningAfter: .seconds(2)
    )
)

let eventTask = Task {
    for await event in session.events {
        switch event {
        case .suspectedPermissionDeniedOrSilent(_, let remediation):
            print("Permission/silence warning:", remediation)
        case .ringBufferOverrun(let dropped, _):
            print("Overrun dropped frames:", dropped)
        case .daemonRestartRecovered(let attempt):
            print("Recovered coreaudiod on attempt", attempt)
        default: break
        }
    }
}

try await session.start()
for await chunk in session.audioChunks {
    // chunk.samples: [Float] (Float32), chunk.sampleRate, chunk.hostTime, chunk.sequenceNumber
}
await session.stop()
eventTask.cancel()
```

Note: Each `AudioTapSession` is single-use. After `stop()`, create a new `AudioTapSession` to start capturing again. On `TapEvent.defaultOutputDeviceChanged`, stop and create a new session if you want to follow the new output device.

## 3. Coexisting with a Physical Microphone

Always wrap physical mic startup (`AVAudioEngine.start()` / `AudioDeviceStart`) inside `coordinateMicrophoneStart`:

```swift
try await session.coordinateMicrophoneStart {
    try micAudioEngine.start()
}
```

This pauses the tap IOProc on the HAL queue, starts the mic, and resumes the tap to prevent CoreAudio's infinite hang.

## 4. Anti-Patterns (Never Do These)

- **Never** enable App Sandbox (`AudioHardwareCreateProcessTap` will fail).
- **Never** reuse a stopped `AudioTapSession` instance—create a new one after `stop()`.
- **Never** start a physical microphone directly while `AudioTapSession` is running without `coordinateMicrophoneStart`.
- **Never** write custom CoreAudio IOProc callbacks in Swift or call actors/locks/allocations from an IOProc—consume `session.audioChunks` instead.
- **Never** poll private TCC APIs for permission; listen to `TapEvent.suspectedPermissionDeniedOrSilent` and `audioSignalDetected`.
- **Never** call `AudioDeviceStop` or `Destroy*` manually after a `coreaudiod` restart—let `AudioTapSession` auto-recover.
