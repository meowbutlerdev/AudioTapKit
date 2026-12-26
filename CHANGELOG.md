# Changelog

All notable changes to `AudioTapKit` will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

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
