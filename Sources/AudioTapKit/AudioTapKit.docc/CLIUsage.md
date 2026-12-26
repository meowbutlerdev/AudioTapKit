# Using audiotap-cli

Diagnose CoreAudio Process Tap readiness, inspect active audio processes, and record Float32 WAV files from the command line.

## Overview

`AudioTapKit` bundles the `audiotap-cli` executable product for local diagnostics, permission verification, and quick audio capture tests. Every subcommand supports `--json` for machine-readable output.

## Commands

### `doctor`

Inspects macOS version support, App Sandbox status, default output device UID, and active CoreAudio output processes:

```bash
swift run audiotap-cli doctor
swift run audiotap-cli doctor --json
```

### `list-apps`

Lists active CoreAudio processes alongside their resolved parent application bundle identifiers (useful for multi-process browsers):

```bash
swift run audiotap-cli list-apps
swift run audiotap-cli list-apps --json
```

### `record`

Captures system or per-app audio into a streaming 32-bit IEEE Float WAV file:

```bash
swift run audiotap-cli record \
  --target system \
  --duration 10 \
  --output capture.wav \
  --follow-output \
  --json
```

Supported flags:

- `--target system|<bundleID>|<pid>`: Audio source to capture (default: `system`).
- `--duration <seconds>`: Positive finite capture duration in seconds (default: `5`).
- `--output <path>`: Destination `.wav` file path (default: `out.wav`).
- `--with-mic`: Activates a physical microphone probe through ``AudioTapSession/coordinateMicrophoneStart(_:)`` to verify microphone coexistence.
- `--follow-output`: Enables ``TapConfiguration/autoFollowDefaultOutputDevice`` and resamples mid-stream format changes into the output WAV file's format.
- `--json`: Emits structured JSON reports and structured error payloads (`code`, `osStatus`, `cause`, `remediation`).
