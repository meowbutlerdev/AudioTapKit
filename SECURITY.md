# Security Policy

## Supported Versions

Security updates are currently provided for the following versions:

| Version |  Supported   |
| :------ | :----------: |
| `1.x.x` | ✅ Supported |

## Reporting a Vulnerability

If you discover a security vulnerability, **please do not report it through public GitHub Issues, Pull Requests, or public forums.** Instead, report it privately through one of the channels below:

- **Preferred:** Submit a private report via [GitHub Security Advisories](https://github.com/meowbutlerdev/AudioTapKit/security/advisories/new)
- **Email:** `meowbutlerdev@gmail.com`

### What to Include

To help us investigate and resolve the issue quickly, please include as much of the following information as possible:

- Type of vulnerability (e.g., memory corruption, buffer overflow, use-after-free, process-exclusion bypass, unsafe file handling)
- Affected component (`CAudioTapRT`, `AudioTapKit`, or `AudioTapCLI`), version(s), macOS version, and Swift toolchain version
- Exact file path(s), branch, or commit hash where the issue occurs
- Clear step-by-step instructions to reproduce the issue
- Proof-of-concept (PoC) code or relevant logs (if available)
- Potential impact and any suggested remediation (if applicable)

## Response & Disclosure Process

Once a vulnerability report is received, we follow this timeline:

1. **Acknowledgment:** We will acknowledge receipt of your report within **48 hours (2 business days)**.
2. **Triage & Assessment:** Within **7 days**, we will confirm whether the issue can be reproduced, assess its severity, and share next steps.
3. **Fix & Release:** Once confirmed, we will develop a patch and release a security update.
4. **Coordinated Disclosure:** We follow a coordinated disclosure timeline (typically **90 days**) to give users sufficient time to upgrade before publishing details publicly.
5. **Credit (Optional):** With your permission, we will credit you in the security advisory and release notes.

## Scope

### In Scope
- Source code in [meowbutlerdev/AudioTapKit](https://github.com/meowbutlerdev/AudioTapKit) and official tagged Swift Package releases
- Memory safety bugs (buffer overflow, out-of-bounds read/write, use-after-free, data races) in `Sources/CAudioTapRT/` or `RTBufferBox`
- Unintended audio capture of excluded processes (`.excluding(bundleIDs:)`) or incorrect process tree resolution (`ProcessTreeResolver`)
- Privilege escalation or unsafe file handling in `Sources/AudioTapCLI/` (`audiotap-cli`)

### Out of Scope
- Vulnerabilities in macOS CoreAudio, Apple TCC, or system frameworks (please report them directly to Apple Product Security)
- App Sandbox restrictions: Apple does not permit `AudioHardwareCreateProcessTap` inside the macOS App Sandbox, so host apps must disable `com.apple.security.app-sandbox` and declare `NSAudioCaptureUsageDescription`; `AudioTapKit` relies strictly on user-granted System Audio Recording permission and never uses private TCC APIs
- Automated scanner reports without a demonstrated, reproducible exploit or security impact
- Denial-of-Service (DoS/DDoS) attacks, spam, or social engineering (e.g., phishing)
- Issues affecting end-of-life (EOL) or unsupported versions

## Safe Harbor

We support safe and good-faith security research. We will not pursue legal action against researchers who follow this policy, avoid accessing or modifying other users' data, and test only in local environments they own or have permission to use.
