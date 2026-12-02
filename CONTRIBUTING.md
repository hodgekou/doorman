# Contributing to Doorman

Thanks for taking the time to help. Bug reports, ideas, translations and code are all welcome.
Issues and pull requests can be written in English, 简体中文 or 日本語.

## Reporting a problem

- **Bugs and ideas**: open an [issue](https://github.com/hodgekou/doorman/issues/new/choose).
  For a bug, include your macOS version, the Doorman version, the device you carry, and the
  relevant rows from *Settings › Diagnostics* if you can.
- **Security problems**: please don't open a public issue. See [SECURITY.md](SECURITY.md).

## Building

You only need the Xcode Command Line Tools (Swift 6). Xcode itself is optional.

```sh
swift build              # compile
scripts/test.sh          # unit tests
scripts/lint.sh          # formatting, shell scripts, workflows, plists, translations
scripts/format.sh        # reformat Swift sources in place
scripts/build-app.sh     # package dist/Doorman.app (ad-hoc signed)
scripts/smoke-test.sh    # launch the packaged app and check it doesn't crash
```

[DEVELOPMENT.md](DEVELOPMENT.md) (in Chinese) explains the architecture, the release process and
the reasoning behind the lock pipeline in detail.

### Pre-commit and pre-push hooks

`.pre-commit-config.yaml` runs most of CI's checks locally — `scripts/lint.sh` before every
commit, and `scripts/test.sh` before a push that changes the code, `install.sh` or `scripts/`
(the tests read `install.sh` and run `scripts/make-appcast.sh`):

```sh
brew install pre-commit shellcheck actionlint
pre-commit install   # installs both hooks; run it again if you installed the older pre-commit-only hook
```

How they differ from CI:

- Swift formatting is enforced locally, while CI only warns about it for now.
- `scripts/lint.sh` skips ShellCheck and actionlint when they are not installed; CI fails instead.
- The release build, the launch smoke test and the DMG run only in CI.
- Housekeeping that CI does not check also runs before a commit: trailing whitespace and
  missing final newlines (fixed in place; `git add` the fix and commit again), YAML syntax,
  merge conflict markers, large files and private keys.
- A commit that only deletes files does not trigger the tests.

`pre-commit run --all-files` runs the commit checks by hand, and adding `--hook-stage pre-push`
runs the push checks. `--no-verify` skips them for one commit or push; CI still runs everything.

## Pull requests

1. Fork the repository and create a branch from `main`.
2. Keep each pull request to one change. Small pull requests get reviewed faster.
3. Add or update tests for changes to `Sources/DoormanCore` — that's where the logic that
   decides *whether to lock* lives, and it must stay unit-testable without AppKit or CoreBluetooth.
4. Run `scripts/test.sh` and `scripts/lint.sh`. Both must pass.
5. Add a line to the `Unreleased` section of [CHANGELOG.md](CHANGELOG.md) if users would notice the change.

### Things to keep in mind

- **Doorman only locks.** It must never unlock the Mac, or store or type a password.
- **Missing a lock is better than a wrong lock.** When a reading is missing or ambiguous
  (idle time unreadable, session state unknown, stale sample), the code gives up on that round.
  Changes to `PresenceMachine`, `LockGate` or `ExecutionCheck` need a test that shows the
  "user is at the keyboard" case still produces zero lock calls.
- **User-facing text** is written as `L("中文原文")` and needs an entry in both
  `Sources/Doorman/Localization/Strings.en.swift` and `Strings.ja.swift`.
  `scripts/check-l10n.sh` (part of `scripts/lint.sh`) reports anything missing.
- **No new dependencies** without discussing it in an issue first. Doorman has one (Sparkle), pinned to an exact version.

## License

By contributing, you agree that your contributions are licensed under the [GNU General Public License v3.0](LICENSE).
