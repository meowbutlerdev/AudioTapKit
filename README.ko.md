<div align="center">

  <h1>AudioTapKit</h1>

  <p>가상 오디오 드라이버 없이 macOS 14.4+ CoreAudio Process Tap으로 오디오를 캡처하고 5대 HAL 런타임 트랩을 구조적으로 방어하는 Swift 6 패키지입니다.</p>

  <p>
    <a href="https://github.com/meowbutlerdev/AudioTapKit/releases"><img src="https://img.shields.io/github/v/release/meowbutlerdev/AudioTapKit?style=flat" alt="Release" /></a>
    <a href="https://github.com/meowbutlerdev/AudioTapKit/actions"><img src="https://img.shields.io/github/actions/workflow/status/meowbutlerdev/AudioTapKit/ci.yml?style=flat" alt="Build Status" /></a>
    <a href="https://swiftpackageindex.com/meowbutlerdev/AudioTapKit"><img src="https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Fmeowbutlerdev%2FAudioTapKit%2Fbadge%3Ftype%3Dswift-versions" alt="Swift Versions" /></a>
    <a href="https://swiftpackageindex.com/meowbutlerdev/AudioTapKit"><img src="https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Fmeowbutlerdev%2FAudioTapKit%2Fbadge%3Ftype%3Dplatforms" alt="Platforms" /></a>
    <a href="https://github.com/meowbutlerdev/AudioTapKit/blob/main/LICENSE"><img src="https://img.shields.io/github/license/meowbutlerdev/AudioTapKit?style=flat" alt="License" /></a>
  </p>

  <p>
    <a href="https://github.com/meowbutlerdev/AudioTapKit/blob/main/README.ko.md#quick-start">Quick Start</a> ·
    <a href="https://github.com/meowbutlerdev/AudioTapKit/blob/main/README.ko.md#usage">Usage</a> ·
    <a href="https://swiftpackageindex.com/meowbutlerdev/AudioTapKit/documentation">Documentation</a> ·
    <a href="https://github.com/meowbutlerdev/AudioTapKit/issues">Issues</a> ·
    <a href="https://github.com/meowbutlerdev/AudioTapKit/releases">Changelog</a>
  </p>

  <p>
    <a href="https://github.com/meowbutlerdev/AudioTapKit/blob/main/README.md">English</a> ·
    <strong>한국어</strong>
  </p>

</div>

---

## Features

- **가상 오디오 드라이버 불필요:** BlackHole 같은 가상 드라이버 없이 macOS 14.4+ CoreAudio Process Tap(`AudioHardwareCreateProcessTap`)으로 시스템 또는 특정 앱 오디오를 직접 캡처합니다.
- **하드 실시간(RT) 안전성 (`CAudioTapRT`):** 순수 C 함수 포인터 IOProc(`atk_rt_ioproc`)과 C11 `<stdatomic.h>` Lock-Free SPSC 링 버퍼를 사용해 실시간 오디오 스레드에서 Swift 런타임 호출, ARC, 힙 할당, 락이 전혀 발생하지 않습니다. 버퍼 오버런 시 블로킹 없이 드롭하고 `TapEvent.ringBufferOverrun`을 발행합니다.
- **권한 거부 시 무음 실패 감지 (`SilenceWatchdog`):** 비공개 Apple TCC API에 의존하지 않고 세션 시작 직후 연속 무음 또는 콜백 미수신 시간을 감시해 `TapEvent.suspectedPermissionDeniedOrSilent`(시스템 설정 복구 경로 포함)를 발행하며, 0이 아닌 신호가 감지되면 `.audioSignalDetected`로 전환합니다.
- **물리 마이크 공존 지원 (`MicCoexistenceCoordinator`):** 프라이빗 어그리게이트 탭 실행 중 물리 마이크 시작 시 발생하는 CoreAudio 무한 대기(Hang)를 방어합니다. `coordinateMicrophoneStart`가 전용 HAL 큐에서 탭 IOProc을 일시 정지한 뒤 마이크를 시작하고, 에러가 발생하더라도 자동으로 탭을 재개합니다.
- **클록 드리프트 · 브라우저 헬퍼 · `coreaudiod` 복구:** 기본 출력 장치를 마스터 클록으로 설정하고 탭에 `kAudioSubTapDriftCompensationKey: true`를 적용합니다. `ProcessTreeResolver`가 `libproc` PPID 트리를 추적해 Chrome·Arc·Electron 헬퍼 프로세스까지 디바운스 갱신하며, `DaemonRecoveryManager`가 `coreaudiod` 재시작 시 죽은 핸들을 `invalidateWithoutDestroy()`로 폐기한 뒤 지수 백오프로 재구축합니다.
- **교착 방지 Swift 6 소유권 모델:** 모든 동기 C HAL 호출을 전용 시리얼 `HALQueueExecutor`로 격리하고, Swift 6 `~Copyable` `OwnedHALHandles`로 컴파일 타임 단일 소유권, 생성 실패 롤백, 엄격한 역순 해제(`AudioDeviceStop` → `AudioDeviceDestroyIOProcID` → `AudioHardwareDestroyAggregateDevice` → `AudioHardwareDestroyProcessTap`)를 강제합니다.
- **로컬 AI 전사 파이프라인용 변환 헬퍼 (`AudioChunkConverter`):** 외부 의존성 없이 Apple 기본 `AVFoundation`만으로 네이티브 샘플레이트 `AudioChunk`를 16 kHz 모노 Float32(`.whisper16kMono`)로 리샘플링하거나 `AVAudioPCMBuffer`로 바로 변환하며, 출력 장치 전환 시 샘플레이트 변경에도 자동 적응합니다.
- **외부 의존성 0개:** `AudioTapKit` 라이브러리는 Apple 기본 프레임워크(`CoreAudio`, `AppKit`, `AVFoundation`)와 표준 C11(`<stdatomic.h>`)만 링크합니다. 내장 `audiotap-cli` 도구는 추가로 `Security`를 사용합니다.

## Requirements

- **Swift:** 6.0+ (Strict Concurrency가 포함된 Swift 6 language mode)
- **macOS:** 패키지 최소 타깃 `.macOS(.v14)` (실제 Process Tap API는 `@available(macOS 14.4, *)`)
- **App Sandbox 및 Mac App Store 미지원:** Apple 정책상 macOS App Sandbox 내부에서는 `AudioHardwareCreateProcessTap` 호출이 허용되지 않습니다. Developer ID 직접 배포 앱, CLI 도구, 로컬 AI 녹취·오디오 에이전트 전용입니다.

앱의 `Info.plist`에 `NSAudioCaptureUsageDescription`을 추가해야 합니다.

```xml
<key>NSAudioCaptureUsageDescription</key>
<string>녹음 및 전사를 위해 시스템 또는 앱 오디오를 캡처합니다.</string>
```

Entitlements 파일에서 App Sandbox를 비활성화해야 합니다.

```xml
<key>com.apple.security.app-sandbox</key>
<false/>
```

## Installation

### Swift Package Manager

`Package.swift`에 `AudioTapKit`을 추가합니다.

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

> **참고:** `AudioTapSession`은 1회성 세션입니다. `await session.stop()`이 완료되면 `audioChunks`와 `events` 스트림이 영구 종료되므로, 다시 캡처하려면 새 `AudioTapSession` 인스턴스를 생성해야 합니다. CoreAudio Process Tap은 기본 출력 장치의 네이티브 샘플레이트로 캡처합니다(자동 리샘플링 미수행). 시스템 기본 출력 장치가 바뀌면 `TapEvent.defaultOutputDeviceChanged` 이벤트가 발행되며, `TapConfiguration(autoFollowDefaultOutputDevice: true)`(또는 `audiotap-cli record --follow-output`)를 활성화하면 새 출력 장치로 어그리게이트 장치를 자동 재구축합니다. 전환에 성공한 경우에만 스트림이 유지되며, 재구축에 실패하면 `TapEvent.defaultOutputDeviceSwitchFailed`를 발행한 뒤 세션과 두 스트림이 종료되므로 복구하려면 새 `AudioTapSession`을 생성해야 합니다.

## Usage

### CLI

```bash
swift run audiotap-cli <command> [options]
```

| **커맨드 / 옵션** | **설명** | **기본값** |
| :--- | :--- | :--- |
| `doctor` | macOS 지원 여부, App Sandbox 상태, 기본 출력 UID, 활성 오디오 프로세스 진단 | — |
| `list-apps` | 활성 CoreAudio 프로세스와 상위 앱 번들 ID 목록 출력 | — |
| `record` | 시스템·앱·PID 오디오를 스트리밍 IEEE Float32 WAV 파일로 녹음 | — |
| `--target <val>` | `record` 캡처 대상: `system`, `<bundleID>`, `<pid>` | `system` |
| `--duration <sec>` | 녹음 시간(초 단위, 양의 유한 실수) | `5` |
| `--output <path>` | 출력 WAV 파일 경로 | `out.wav` |
| `--with-mic` | 녹음 중 물리 마이크 공존(`coordinateMicrophoneStart`) 검증 | `false` |
| `--follow-output` | 기본 출력 장치 변경 시 탭 체인을 자동으로 재구축 | `false` |
| `--json` | 구조화된 JSON 출력 (모든 커맨드 지원) | `false` |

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
    target: .application(bundleID: "com.google.Chrome"), // 또는 .applications(bundleIDs:), .systemAudio, .process(pid:), .excluding(bundleIDs:)
    configuration: TapConfiguration(
        channels: 2,
        silenceWarningAfter: .seconds(2),
        autoRecoverOnDaemonRestart: true,
        autoFollowDefaultOutputDevice: true,
        muteBehavior: .unmuted // 오디오 리디렉션 용도라면 .mutedWhenTapped
    )
)

let eventTask = Task {
    for await event in session.events {
        switch event {
        case .started(let target, let sampleRate, let channels):
            print("캡처 시작: \(target.displayDescription) (\(sampleRate) Hz, \(channels)ch)")
        case .suspectedPermissionDeniedOrSilent(_, let remediation):
            print("권한/무음 경고:", remediation)
        case .ringBufferOverrun(let dropped, _):
            print("버퍼 오버런 드롭 프레임:", dropped)
        case .defaultOutputDeviceChanged(let uid):
            print("기본 출력 장치 변경:", uid)
        case .defaultOutputDeviceSwitched(let uid, let sampleRate, let channels):
            print("출력 장치 자동 전환 완료: \(uid) (\(sampleRate) Hz, \(channels)ch)")
        case .defaultOutputDeviceSwitchFailed(let uid, let error):
            print("출력 장치 자동 전환 실패(\(uid)):", error)
        case .daemonRestartRecovered(let attempt):
            print("coreaudiod 복구 완료 (시도 \(attempt))")
        default:
            break
        }
    }
}

try await session.start()

// 시스템 탭 실행 중 물리 마이크를 안전하게 시작
try await session.coordinateMicrophoneStart {
    try myMicEngine.start()
}

let converter = try AudioChunkConverter(targetFormat: .whisper16kMono)
for await chunk in session.audioChunks {
    let chunk16k = try converter.convert(chunk)
    let pcmBuffer = try chunk16k.toAVAudioPCMBuffer()
    // 16 kHz 모노 Float32 샘플 또는 AVAudioPCMBuffer를 전사 파이프라인으로 전달
    _ = pcmBuffer
}
if let trailing = try converter.finish() {
    // 스트림 종료 시 리샘플러 내부에 남은 잔여 프레임 배출
    _ = trailing
}

await session.stop()
await eventTask.value
```

이 저장소에서 작업하는 코딩 에이전트를 위해 [`AGENTS.md`](https://github.com/meowbutlerdev/AudioTapKit/blob/main/AGENTS.md)와 [`skills/audiotapkit/SKILL.md`](https://github.com/meowbutlerdev/AudioTapKit/blob/main/skills/audiotapkit/SKILL.md)도 함께 제공합니다.

## License

[MIT License](https://github.com/meowbutlerdev/AudioTapKit/blob/main/LICENSE) 하에 배포됩니다.

기여 가이드, 커뮤니티 행동 강령, 보안 정책은 [`CONTRIBUTING.md`](https://github.com/meowbutlerdev/AudioTapKit/blob/main/CONTRIBUTING.md), [`CODE_OF_CONDUCT.md`](https://github.com/meowbutlerdev/AudioTapKit/blob/main/CODE_OF_CONDUCT.md), [`SECURITY.md`](https://github.com/meowbutlerdev/AudioTapKit/blob/main/SECURITY.md)를 참고하세요.
