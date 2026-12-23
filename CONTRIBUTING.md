# Contributing to AudioTapKit

First off, thank you for considering contributing to **AudioTapKit**! Contributions of all kinds help make macOS CoreAudio process audio capture safer and more reliable for everyone.

Following these guidelines helps communicate that you respect the time of the maintainers managing this project. In return, we will reciprocate that respect when reviewing your issues, discussing ideas, and helping finalize your pull requests.

> **Before making a major change**, please open an issue or start a discussion first to align on the scope and approach. This saves you time and ensures your work fits the project's direction.

## Code of Conduct

This project and everyone participating in it are governed by our [Code of Conduct](./CODE_OF_CONDUCT.md). By participating, you are expected to uphold this code. Please report unacceptable behavior privately via GitHub Security Advisories (`Security` → `Advisories` → `Report a vulnerability`) or by contacting the project maintainer (`@meowbutlerdev`) privately.

## Ways to Contribute

We welcome many forms of contribution—not just code:

- Reporting bugs and triaging existing issues
- Improving documentation, examples, or translations (`README.md`, `README.ko.md`)
- Suggesting enhancements and sharing feedback
- Submitting code fixes, deterministic mock tests, and new features

### What Doesn't Belong in the Issue Tracker

Please do **not** use GitHub Issues for general support or usage questions. Instead, use **GitHub Discussions** in this repository.

## Security Vulnerabilities

**Please do not report security vulnerabilities through public GitHub Issues or Pull Requests.**

If you discover a security issue, follow the private reporting instructions in our [Security Policy](./SECURITY.md).

## Reporting a Bug

Before creating a bug report, please search existing issues to avoid duplicates. When filing a new report, include:

1. **Version:** Which version of AudioTapKit are you using?
2. **Environment:** macOS version, Swift toolchain version (`swift --version`), and output of `swift run audiotap-cli doctor --json` (redacting any private device or app names if needed).
3. **Steps to reproduce:** Minimal, clear steps to trigger the issue.
4. **Expected behavior:** What you expected to happen.
5. **Actual behavior:** What actually happened (include any `AudioTapError` code, `OSStatus`, error messages, or logs).

## Suggesting an Enhancement

> **Project Philosophy:** Keep the library zero-dependency, Swift 6 strict-concurrency compliant, and structurally safe against macOS CoreAudio HAL runtime traps. All contributions must preserve these non-negotiable invariants:
> 1. **Real-Time Safety (`Sources/CAudioTapRT/`):** Never introduce heap allocations (`malloc`/`free`), locks (`os_unfair_lock`, `pthread_mutex`, `NSLock`), logging, Objective-C messaging, or Swift runtime calls inside `atk_ring_write`, `atk_rt_write_audio_buffer_list`, or `atk_rt_ioproc`.
> 2. **HAL Queue Isolation:** Every `HALBackend` call must run exclusively on `HALQueueExecutor`—never directly on the Swift cooperative thread pool or `MainActor`.
> 3. **Strict Reverse-Order Teardown:** `OwnedHALHandles.teardown(using:)` must always execute in exact order: `stopIOProc` → `destroyIOProc` → `destroyAggregateDevice` → `destroyProcessTap`.
> 4. **Dead Daemon Handles:** After `kAudioHardwarePropertyServiceRestarted`, always discard dead handles via `invalidateWithoutDestroy()` without calling `stopIOProc` or `destroy*`.
> 5. **SPM Distribution Compatibility:** Never add `.unsafeFlags` to `Package.swift` targets, as SwiftPM rejects versioned external dependencies that contain unsafe flags.
> 6. **Public API Surface:** Keep internal HAL and core types `package`-scoped; expose only deliberate, `Sendable` public APIs under `Sources/AudioTapKit/Public/`.

When proposing a new feature or enhancement, open an issue describing:

- **The problem or use case:** Why is this change needed?
- **Proposed solution:** How should it work from a user's perspective?
- **Alternatives considered:** Any workarounds or other approaches you explored.

## Your First Contribution

Unsure where to start? Look for issues labeled:

- `good first issue` — Self-contained tasks suited for newcomers.
- `help wanted` — Issues that need extra attention and community help.

### Small & Obvious Fixes

For minor changes that do not alter functionality—such as fixing typos, grammar, broken links, formatting, or comments—you do not need to open an issue first. Feel free to submit a Pull Request directly.

## Pull Request Process

### Development Requirements

- macOS 14.4 or later (macOS 15+ recommended for CI parity)
- Swift 6.0+ / Xcode 16+

### Step-by-Step Workflow

1. **Fork & Clone** the repository and create a new branch from `main`:
   ```bash
   git checkout -b feat/short-description
   ```
2. **Set up & Make your changes** following the project's coding style and real-time safety invariants. Add or update deterministic unit tests in `Tests/AudioTapKitTests/` (using `MockHALBackend` where applicable) so your change is verified in CI without requiring live audio permissions.
3. **Write & Run tests** locally and ensure zero warnings and zero data races:
   ```bash
   swift build
   swift test
   swift test --sanitize=thread
   ```
4. **Update documentation** (`README.md` and `README.ko.md`) if your change affects public APIs, CLI flags, or behavior. Do **not** manually edit version numbers or `CHANGELOG.md`—they are managed automatically by Release Please.
5. **Submit a Pull Request** with a clear title, a summary of the motivation, design trade-offs, verification results, and a link to any related issue (e.g., `Closes #123`).

### PR Checklist

Before requesting a review, please confirm that:

- [ ] Your PR focuses on a single, well-scoped change.
- [ ] No unnecessary build artifacts, debug logs, or unused dependencies are left behind.
- [ ] All real-time safety, HAL queue isolation, teardown order, and SPM compatibility invariants are preserved.
- [ ] `swift build`, `swift test`, and `swift test --sanitize=thread` pass locally with zero warnings and zero data races.
- [ ] Relevant documentation (`README.md`, `README.ko.md`) has been updated (leave `CHANGELOG.md` and version numbers to Release Please).

### Code Review & Merge Policy

- Maintainers typically review new Pull Requests within **5 business days**.
- A PR requires approval from **at least 1 maintainer** and passing CI checks before it can be merged.
- If feedback is requested and there is no response for **14 days**, we may close the PR as stale (you are always welcome to reopen it when ready).
- Versioning follows [SemVer](https://semver.org/) and both version numbers and `CHANGELOG.md` are managed automatically by Release Please—do not edit them manually in your PR.

## Conventions

- **Code Style:** Follow Swift 6 strict concurrency guidelines, keep internal types `package`-scoped, and verify zero compiler warnings with `swift build` and `swift test --sanitize=thread` before committing.
- **Commit Messages:** We follow [Conventional Commits](https://www.conventionalcommits.org/) (`feat:`, `fix:`, `perf:`, `deprecated:`, `removed:`, `security:`, `docs:`, etc.—e.g., `feat: add process exclusion filter`, `fix: guard ring buffer wraparound`, `docs: clarify entitlements setup`).
- **Legal:** By submitting a contribution, you agree that your work will be licensed under the project's [MIT License](./LICENSE).

## Community

Have questions or want to discuss ideas with other contributors? Join us in **GitHub Discussions** in this repository.
