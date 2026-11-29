# Security Policy

Doorman decides when to lock a Mac, so security reports are taken seriously.

## Supported versions

Only the [latest release](https://github.com/hodgekou/doorman/releases/latest) receives fixes.
Doorman updates itself through signed in-app updates, so please update before reporting.

## Reporting a vulnerability

Please **do not open a public issue** for security problems.

Report privately through GitHub: open the repository's
[Security tab](https://github.com/hodgekou/doorman/security/advisories/new) and choose
**Report a vulnerability**. Include:

- the Doorman version and macOS version,
- what an attacker needs (physical access, Bluetooth range, a local account, network position),
- steps to reproduce, and what happens.

You can expect an acknowledgement within 7 days. Once a fix is released, the advisory is
published and you are credited unless you ask not to be.

## What counts

In scope:

- The Mac not locking when it should, in a way an attacker nearby can cause on purpose.
- Anything that makes Doorman unlock a Mac, or read, store or send a password or keystrokes
  (it is designed to do none of these).
- Tampering with updates or the installer: `install.sh`, the release workflow, the Sparkle feed.
- Local data exposure from the settings or the lock history file.

Known limits, by design (not vulnerabilities):

- **Doorman is a convenience, not an access control.** It only ever locks. It never locks while
  the keyboard, mouse or trackpad is in use, so someone who keeps using your unlocked Mac after
  you walk away will keep it unlocked. Lock manually when that matters.
- **Bluetooth signal strength can be imitated or relayed.** That is why Doorman never unlocks.
  Someone who relays your device's signal can delay a lock; they cannot open a locked Mac.
- **Releases are ad-hoc signed and not notarized by Apple.** Update integrity comes from the
  Ed25519 signature that Sparkle verifies against the public key built into the app.
- The default lock method calls a private macOS function and may stop working after a system update.
  Doorman then falls back to reminding you instead of locking, and says so in its status.

## Verifying a download

Each release ships `Doorman.dmg.sha256`, and the release workflow publishes a build provenance
attestation that ties `Doorman.dmg` to this repository and the workflow run that built it:

```sh
shasum -a 256 -c Doorman.dmg.sha256
gh attestation verify Doorman.dmg --repo hodgekou/doorman
```
