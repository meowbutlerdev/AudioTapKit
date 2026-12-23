<!--
  PR title should follow Conventional Commits (e.g., `feat: add process exclusion filter`, `fix: guard ring buffer wraparound`).
  Target branch must be `main`.
-->

## Summary

<!-- Briefly explain what this PR changes and why. -->

## Related Issues

<!-- Link related issues, e.g., `Closes #123` or `Refs #456`. Remove if not applicable. -->

- Closes #

## Type of Change

- [ ] Bug fix (`fix:`)
- [ ] New feature (`feat:`)
- [ ] Performance improvement (`perf:`)
- [ ] Refactoring / Maintenance (`refactor:` / `chore:`)
- [ ] Documentation (`docs:`)
- [ ] Breaking change (add `!` to PR title or include `BREAKING CHANGE:` footer)

## Breaking Changes & Migration Notes

<!-- If this introduces a breaking change, describe the impact and how users should migrate. Otherwise leave blank or remove. -->

## How Has This Been Tested?

<!-- Describe the tests you ran and how reviewers can verify your changes. -->

- [ ] Strict warnings build (`swift build -Xswiftc -warnings-as-errors`)
- [ ] Unit / Integration tests (`swift test`)
- [ ] Thread Sanitizer (`swift test --sanitize=thread`)
- [ ] Manual verification (describe steps below)

## Checklist

- [ ] Branch is cut from up-to-date `main` and targets `main`.
- [ ] PR is focused on a single, well-scoped change.
- [ ] All real-time safety, HAL queue isolation, teardown order, and SPM compatibility invariants are preserved.
- [ ] All tests, strict warning checks, and Thread Sanitizer checks pass locally.
- [ ] Public docs ([README.md](https://github.com/meowbutlerdev/AudioTapKit/blob/main/README.md), [README.ko.md](https://github.com/meowbutlerdev/AudioTapKit/blob/main/README.ko.md), examples, or [skills/audiotapkit/SKILL.md](https://github.com/meowbutlerdev/AudioTapKit/blob/main/skills/audiotapkit/SKILL.md)) are updated if public behavior changed.
- [ ] I did **not** manually edit version numbers or `CHANGELOG.md` (handled by Release Please).
