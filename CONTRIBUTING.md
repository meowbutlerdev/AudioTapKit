# Contributing to AudioTapKit

First off, thank you for considering contributing to **AudioTapKit**! Contributions of all kinds help make macOS CoreAudio process audio capture safer and more reliable for everyone.

Following these guidelines helps communicate that you respect the time of the maintainers managing this project. In return, we will reciprocate that respect when reviewing your issues, discussing ideas, and helping finalize your pull requests.

> **Before making a major change**, please open an issue or start a discussion first to align on the scope and approach. This saves you time and ensures your work fits the project's direction.

## Code of Conduct

This project and everyone participating in it are governed by our [Code of Conduct](https://github.com/meowbutlerdev/AudioTapKit/blob/main/CODE_OF_CONDUCT.md). By participating, you are expected to uphold this code. Please report unacceptable behavior to `meowbutlerdev@gmail.com`.

## Ways to Contribute

We welcome many forms of contribution—not just code:

- Reporting bugs and triaging existing issues
- Improving documentation, examples, or translations ([README.md](https://github.com/meowbutlerdev/AudioTapKit/blob/main/README.md), [README.ko.md](https://github.com/meowbutlerdev/AudioTapKit/blob/main/README.ko.md))
- Suggesting enhancements and sharing feedback
- Submitting code fixes, deterministic mock tests, and new features

### What Doesn't Belong in the Issue Tracker

Please do **not** use GitHub Issues for general support or usage questions. Instead, use [GitHub Discussions](https://github.com/meowbutlerdev/AudioTapKit/discussions).

## Security Vulnerabilities

**Please do not report security vulnerabilities through public GitHub Issues or Pull Requests.**

If you discover a security issue, follow the private reporting instructions in our [Security Policy](https://github.com/meowbutlerdev/AudioTapKit/blob/main/SECURITY.md).

## Reporting a Bug

Before creating a bug report, please search existing issues to avoid duplicates. When filing a new report, use our **Bug Report** issue form and include:

1. **Version:** Which version of `AudioTapKit` are you using?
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

When proposing a new feature or enhancement, open an issue using our **Feature Request** form describing:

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

### Branching Model

This repository uses a **single-branch (`main`) workflow**:

- `main` is both the latest integration branch and the release branch—it must remain releasable at all times.
- **`main` is protected:** direct pushes and force pushes are disabled. Every change—including maintainer changes—must be made on a separate short-lived branch cut from `main` and merged via a Pull Request.
- Use descriptive branch prefixes: `feat/`, `fix/`, `docs/`, `refactor/`, `test/`, or `chore/` (e.g., `feat/add-process-exclusion-filter`).

### Step-by-Step Workflow

1. **Fork & Clone** the repository, sync with the latest `main`, and create a dedicated branch off `main`:
   ```bash
   git checkout main
   git pull origin main
   git checkout -b feat/short-description
   ```
2. **Set up & Make your changes** following the project's coding style and real-time safety invariants. Add or update deterministic unit tests in `Tests/AudioTapKitTests/` (using `MockHALBackend` where applicable) so your change is verified in CI without requiring live audio permissions.
3. **Write & Run tests** locally and ensure zero warnings and zero data races:
   ```bash
   swift build -Xswiftc -warnings-as-errors
   swift test
   swift test --sanitize=thread
   ```
4. **Update documentation** ([README.md](https://github.com/meowbutlerdev/AudioTapKit/blob/main/README.md), [README.ko.md](https://github.com/meowbutlerdev/AudioTapKit/blob/main/README.ko.md), comments, examples, or [skills/audiotapkit/SKILL.md](https://github.com/meowbutlerdev/AudioTapKit/blob/main/skills/audiotapkit/SKILL.md)) if your change affects public APIs, CLI flags, entitlements, or behavior. Do **not** manually edit version numbers or `CHANGELOG.md`—they are managed automatically by Release Please.
5. **Submit a Pull Request** targeting `main` using the PR template, with a Conventional Commit title, a summary of what changed and why, verification results, and a link to any related issue (e.g., `Closes #123`).

### PR Checklist

Before requesting a review, please confirm that:

- [ ] Your branch was created from an up-to-date `main` and targets `main`.
- [ ] Your PR focuses on a single, well-scoped change.
- [ ] Your PR title / commits follow [Conventional Commits](https://www.conventionalcommits.org/).
- [ ] No unnecessary build artifacts, debug logs, or unused dependencies are left behind.
- [ ] All real-time safety, HAL queue isolation, teardown order, and SPM compatibility invariants are preserved.
- [ ] `swift build -Xswiftc -warnings-as-errors`, `swift test`, and `swift test --sanitize=thread` pass locally with zero warnings and zero data races.
- [ ] Relevant documentation ([README.md](https://github.com/meowbutlerdev/AudioTapKit/blob/main/README.md), [README.ko.md](https://github.com/meowbutlerdev/AudioTapKit/blob/main/README.ko.md), [skills/audiotapkit/SKILL.md](https://github.com/meowbutlerdev/AudioTapKit/blob/main/skills/audiotapkit/SKILL.md)) has been updated (leave `CHANGELOG.md` and version numbers to Release Please).

### Code Review & Merge Policy

- The maintainer typically reviews new Pull Requests within **5 business days**.
- Because `main` is protected, every PR must pass all required CI status checks (`verify`) and maintainer review before merging.
- PRs are merged into `main` via **Squash and merge**—ensure the PR title follows Conventional Commits so Release Please generates accurate release notes and SemVer bumps.
- If feedback is requested and there is no response for **14 days**, we may close the PR as stale (you are always welcome to reopen it when ready).
- Versioning follows [SemVer](https://semver.org/) and both version numbers and `CHANGELOG.md` are managed automatically by Release Please on `main`—do not edit them manually in your PR.

## Conventions

- **Code Style:** Follow Swift 6 strict concurrency guidelines, keep internal types `package`-scoped, and verify zero compiler warnings with `swift build -Xswiftc -warnings-as-errors` and `swift test --sanitize=thread` before committing.
- **Commit Messages:** We follow [Conventional Commits](https://www.conventionalcommits.org/) (`feat:`, `fix:`, `perf:`, `deprecated:`, `removed:`, `security:`, `docs:`, `refactor:`, `test:`, `chore:`, etc.—use `!` or `BREAKING CHANGE:` for breaking changes).
- **Legal:** By submitting a contribution, you agree that your work will be licensed under the project's [MIT License](https://github.com/meowbutlerdev/AudioTapKit/blob/main/LICENSE).

## Community

Have questions or want to discuss ideas with other contributors? Join us in [GitHub Discussions](https://github.com/meowbutlerdev/AudioTapKit/discussions).
