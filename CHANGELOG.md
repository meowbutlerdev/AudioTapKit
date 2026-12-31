# Changelog

All notable changes to `AudioTapKit` will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [1.2.2](https://github.com/meowbutlerdev/AudioTapKit/compare/1.2.1...1.2.2) (2026-12-31)


### Fixed

* **hal:** retain format notifications arriving before listener publication ([#28](https://github.com/meowbutlerdev/AudioTapKit/issues/28)) ([16f86df](https://github.com/meowbutlerdev/AudioTapKit/commit/16f86df2f74550d4b310a6b5ae21c5b12eb57d3f))
* sync dynamic aggregate sample-rate changes during active sessions ([#25](https://github.com/meowbutlerdev/AudioTapKit/issues/25)) ([d922f94](https://github.com/meowbutlerdev/AudioTapKit/commit/d922f94832cfb23f557b477c132e8f29dabd0ed9))

## [1.2.1](https://github.com/meowbutlerdev/AudioTapKit/compare/1.2.0...1.2.1) (2026-12-28)


### Fixed

* harden recovery lifecycle, RT buffer alignment, CLI file security, and CI pinning ([#20](https://github.com/meowbutlerdev/AudioTapKit/issues/20)) ([dc09256](https://github.com/meowbutlerdev/AudioTapKit/commit/dc09256146bdacc6c91f818701719e6b31a911a6))

## [1.2.0](https://github.com/meowbutlerdev/AudioTapKit/compare/1.1.0...1.2.0) (2026-12-26)


### Added

* add AudioChunkConverter and AVAudioPCMBuffer conversion helpers ([#14](https://github.com/meowbutlerdev/AudioTapKit/issues/14)) ([45e913f](https://github.com/meowbutlerdev/AudioTapKit/commit/45e913f6448a9b52b7cd74e9b1145d41a6d96d80))
* add AudioChunkConverter.finish() drain, enable downmix, and harden validation ([#15](https://github.com/meowbutlerdev/AudioTapKit/issues/15)) ([7ff0a1c](https://github.com/meowbutlerdev/AudioTapKit/commit/7ff0a1c76fb4d064cfd0d6963f4e6d75088ed830))
* add multi-app capture target and tap muteBehavior option ([#12](https://github.com/meowbutlerdev/AudioTapKit/issues/12)) ([c677462](https://github.com/meowbutlerdev/AudioTapKit/commit/c677462d1780e80847241aeb23e937ca87b2a984))

## [1.1.0](https://github.com/meowbutlerdev/AudioTapKit/compare/1.0.0...1.1.0) (2026-12-24)


### Added

* add opt-in auto-follow for default output device switches ([#9](https://github.com/meowbutlerdev/AudioTapKit/issues/9)) ([fd18296](https://github.com/meowbutlerdev/AudioTapKit/commit/fd18296c85f0c882c760d3ca407dcf00fb949f04))

## [1.0.0] - 2026-12-22

### Added
- `CAudioTapRT`: Pure C11 lock-free SPSC ring buffer (`spsc_ring_buffer.c`) and pure C `AudioDeviceIOProc` bridge (`rt_ioproc_bridge.c`) with zero allocations, zero locks, and zero Swift/ObjC runtime calls on the real-time audio thread.
- `AudioTapKit`: Swift 6 public API (`AudioTapSession`, `TapTarget`, `TapConfiguration`, `AudioChunk`, `TapEvent`, `AudioTapError`) wrapping macOS 14.4+ CoreAudio Process Tap (`AudioHardwareCreateProcessTap`).
- Structural defenses against all 5 production CoreAudio runtime traps:
  - Hard real-time deadline isolation (`CAudioTapRT`).
  - Silent permission-denied detection without private TCC symbols (`SilenceWatchdog`).
  - Physical microphone coexistence coordination (`coordinateMicrophoneStart`).
  - Master-clock Aggregate Device with tap drift compensation, multi-process browser helper resolution (`ProcessTreeResolver`), and automatic `coreaudiod` restart recovery (`DaemonRecoveryManager`).
  - Serial `HALQueueExecutor` isolation and Swift 6 `~Copyable` `OwnedHALHandles` strict reverse-order teardown with creation rollback.
- `audiotap-cli`: Bundled CLI utility (`doctor`, `list-apps`, `record` with streaming Float32 WAV writer and `--with-mic` verification).
- Deterministic `MockHALBackend` test suite covering ring buffer stress, teardown order, rollback, process tree resolution, and all 5 runtime traps.
