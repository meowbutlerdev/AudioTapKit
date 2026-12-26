# ``AudioTapKit``

Zero-dependency macOS 14.4+ Swift 6 library for capturing system or per-application audio via CoreAudio Process Tap (`AudioHardwareCreateProcessTap`) with structural defenses against production CoreAudio HAL runtime traps.

## Overview

`AudioTapKit` wraps macOS 14.4+ CoreAudio Process Tap in a strict-concurrency Swift 6 API backed by a pure C11 real-time audio layer (`CAudioTapRT`). It eliminates the need for virtual audio drivers while defending against the five major runtime hazards of CoreAudio Process Tap: real-time thread deadline violations, silent permission-denied captures, physical microphone coexistence stalls, clock drift / multi-process browser helpers / `coreaudiod` daemon restarts, and HAL teardown deadlocks.

```swift
import AudioTapKit

let session = AudioTapSession(
    target: .systemAudio,
    configuration: TapConfiguration(
        channels: 2,
        autoFollowDefaultOutputDevice: true
    )
)

try await session.start()

for await chunk in session.audioChunks {
    // Process Float32 PCM chunks at the output device's native sample rate.
    _ = chunk.peakAmplitude
}
```

## Topics

### Essentials

- <doc:GettingStarted>
- <doc:RuntimeTrapDefenses>
- <doc:CLIUsage>

### Capture Session

- ``AudioTapSession``
- ``TapTarget``
- ``TapConfiguration``

### Audio Stream and Events

- ``AudioChunk``
- ``AudioChunkConverter``
- ``TapEvent``

### Error Handling

- ``AudioTapError``
