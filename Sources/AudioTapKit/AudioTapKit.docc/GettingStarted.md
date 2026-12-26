# Getting Started with AudioTapKit

Configure permissions, add `AudioTapKit` to your Swift package, and capture system or per-application audio safely on macOS 14.4+.

## Requirements

- **macOS 14.4 or later** (`AudioHardwareCreateProcessTap` availability)
- **Swift 6.0+** (strict concurrency enabled)
- **Non-sandboxed distribution** (Developer ID, CLI, or local agent). Apple does not permit CoreAudio Process Tap inside the Mac App Sandbox.
- **`NSAudioCaptureUsageDescription`** in your app's `Info.plist` so macOS can prompt for System Audio Recording permission.

## Add the Package Dependency

Add the `AudioTapKit` package dependency in your `Package.swift` (version `1.1.0` or later), then link the `AudioTapKit` library product to your target:

```swift
.target(
    name: "YourTarget",
    dependencies: [
        .product(name: "AudioTapKit", package: "AudioTapKit")
    ]
)
```

## Basic Capture Loop

Create an ``AudioTapSession`` with a ``TapTarget`` and ``TapConfiguration``, then consume ``AudioTapSession/audioChunks`` and ``AudioTapSession/events`` concurrently:

```swift
import AudioTapKit

func recordSystemAudio() async throws {
    let session = AudioTapSession(
        target: .application(bundleID: "com.google.Chrome"),
        configuration: TapConfiguration(
            channels: 2,
            autoFollowDefaultOutputDevice: true
        )
    )

    let eventTask = Task {
        for await event in session.events {
            switch event {
            case .suspectedPermissionDeniedOrSilent(_, let remediation):
                print("Silent capture warning: \(remediation)")
            case .defaultOutputDeviceSwitched(let uid, let rate, let ch):
                print("Switched to \(uid) (\(Int(rate)) Hz, \(ch)ch)")
            case .defaultOutputDeviceSwitchFailed(_, let error):
                print("Output switch failed: \(error.description)")
            default:
                break
            }
        }
    }

    try await session.start()

    for await chunk in session.audioChunks {
        // Consume Float32 PCM samples (`chunk.samples`).
        if chunk.sequenceNumber >= 100 {
            break
        }
    }

    await session.stop()
    await eventTask.value
}
```

## Following Default Output Device Switches

By default, ``TapConfiguration/autoFollowDefaultOutputDevice`` is `false`: when the user plugs in or disconnects headphones (for example, AirPods), the session emits ``TapEvent/defaultOutputDeviceChanged(deviceUID:)`` while remaining bound to the original output device.

Set ``TapConfiguration/autoFollowDefaultOutputDevice`` to `true` to automatically debounce output changes (via ``TapConfiguration/defaultOutputSwitchDebounce``), tear down and rebuild the HAL chain onto the new default output device, and preserve monotonic ``AudioChunk/sequenceNumber`` continuity. If rebuilding fails, the session stops cleanly and emits ``TapEvent/defaultOutputDeviceSwitchFailed(deviceUID:error:)``.

## Coordinating Physical Microphone Activation

Never start an `AVAudioEngine` input tap or `AudioUnit` microphone capture directly while a CoreAudio Process Tap is running. Always wrap microphone startup inside ``AudioTapSession/coordinateMicrophoneStart(_:)`` so `AudioTapKit` temporarily pauses the system tap IOProc, starts your microphone, and resumes the tap without stalling either stream:

```swift
try await session.coordinateMicrophoneStart {
    try audioEngine.start()
}
```

## Resampling for Local AI Transcription

CoreAudio Process Tap delivers Float32 PCM at the output device's native sample rate (typically 48 kHz). Use ``AudioChunkConverter`` to resample and downmix chunks to 16 kHz mono for Whisper / MLX / CoreML pipelines, or call ``AudioChunk/toAVAudioPCMBuffer()`` to bridge directly into `AVFoundation`:

```swift
let converter = try AudioChunkConverter(targetFormat: .whisper16kMono)
for await chunk in session.audioChunks {
    let chunk16k = try converter.convert(chunk)
    let pcmBuffer = try chunk16k.toAVAudioPCMBuffer()
    _ = pcmBuffer
}
if let trailing = try converter.finish() {
    _ = trailing
}
```
