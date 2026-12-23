---
name: update-public-api-and-cli
description: >
  Updates public Swift APIs under `Sources/AudioTapKit/Public/` or `audiotap-cli` commands and flags under `Sources/AudioTapCLI/`, keeping docs and external skill cheatsheets synchronized.
  Use when adding or modifying public types, `AudioTapSession` methods, `TapConfiguration`/`TapEvent`/`AudioTapError` cases, or CLI options/JSON outputs.
  Do not use for internal C11/HAL refactors that do not change public behavior or for end-user installation help.
---

# Update Public API & `audiotap-cli`

## Goal
Ship well-tested, Swift 6 `Sendable` public API or CLI changes with synchronized English/Korean documentation and external consumer cheatsheet, without breaking Release Please version automation.

## Prerequisites
- Read `Sources/AudioTapKit/Public/AudioTapSession.swift` and `Sources/AudioTapCLI/AudioTapCLI.swift`.
- Check `README.md`, `README.ko.md`, and `skills/audiotapkit/SKILL.md` for documented signatures and CLI flags.

## Workflow
1. **Update public API or CLI:** Keep all public types under `Sources/AudioTapKit/Public/` minimal and `Sendable`. For `audiotap-cli`, support `--json` structured output and preserve exit codes (`0` success, `1` runtime/`AudioTapError`, `2` unknown command).
2. **Preserve Release Please markers:** Never manually edit `AudioTapCLI.version`, `.release-please-manifest.json`, or `CHANGELOG.md`, and keep the `// x-release-please-version` comment intact on `AudioTapCLI.version`.
3. **Add unit tests:** Update `Tests/AudioTapKitTests/SessionAndValidationTests.swift` for new configuration validation, lifecycle transitions, or error cases.
4. **Sync documentation:** Update `README.md`, `README.ko.md`, and `skills/audiotapkit/SKILL.md` in the same PR whenever public APIs, CLI flags, entitlements, or behavior change, using absolute GitHub URLs for all doc links.

## Constraints
- Ask before making breaking changes to public `Sendable` signatures or adding external SwiftPM dependencies.
- Never manually edit version numbers or `CHANGELOG.md` (automated by Release Please on `main`).
- Keep `audiotap-cli` non-interactive so scripts and CI agents never hang waiting for stdin.

## Verification Checklist
- [ ] `swift build -Xswiftc -warnings-as-errors` passes with zero warnings.
- [ ] `swift test` and `swift test --sanitize=thread` pass.
- [ ] `swift run audiotap-cli doctor --json` outputs valid JSON.
- [ ] `README.md`, `README.ko.md`, and `skills/audiotapkit/SKILL.md` match the updated API/CLI.
