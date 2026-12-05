# Changelog

Notable changes to Doorman. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and versions follow [Semantic Versioning](https://semver.org/).

## [Unreleased]

## [0.4.0] - 2026-12-05

- Doorman is now built for Apple silicon only. Doorman 0.3.3 is the last version for Intel Macs: they keep running it and are no longer offered updates, and the install command installs 0.3.3 on them.
- The menu bar window no longer keeps blank space above and below its content after a banner disappears.
- Diagnostics: the help icons and the diagnostic log line up in columns, and the ①②③ step numbers are gone from the labels.
- Settings: a permission that was denied now shows only the Open System Settings button, without a separate "Denied" label.
- Buttons no longer look squeezed: button text and button height now match. The settings sidebar icons line up with their labels, and headings are lighter.

## [0.3.3] - 2026-12-01

- Updates now download in the background: Doorman checks for the newest compatible version, downloads and verifies the full update ahead of time, and only installs and restarts after you confirm. Bluetooth monitoring and auto-lock keep running the whole time.
- Before installing, Doorman checks the update feed once more: if a newer version has appeared it prepares that one and asks again, and if you are offline it keeps the downloaded update and asks you to try later. A corrupted download is discarded and fetched again.
- A new **Pre-download updates in background** setting (on by default) works together with automatic update checks. Turning either off stops background downloads.
- Fixed: the `curl … | bash` installer now waits for a running Doorman to quit before replacing it, and `--uninstall --purge` also removes cached updates.

## [0.3.2] - 2026-12-01

- Upgraded the GitHub repository entry in Settings → About and the app menu to **Star on GitHub**, with one-click starring via local `gh` CLI (silently falling back to the default browser when unavailable) and a dedicated browser-open button.
- Fixed: notify once when monitoring resumes or returns to an active session if Bluetooth became unavailable while paused, sleeping, or switched out, without retroactive locking or duplicate alerts.
- Fixed: freeze presence resampling while Bluetooth is resetting so long resets do not false-report the device as missing, and restart sampling cleanly once Bluetooth powers back on.
- Simplified window occlusion tracking, `AppModel` dependency injection, and the monitoring regression test suite.

## [0.3.1] - 2026-11-30

- Fixed: monitoring now freezes cleanly during system sleep and restores on wake, and stops advancing the lock gate while the session is already confirmed locked.
- Fixed: Bluetooth policy actions are suppressed while paused or switched to another user, only trigger when Bluetooth actually powers off (not during transient resets), and avoid duplicate fault notifications when monitoring restarts.
- Fixed: stalled Bluetooth RSSI reads now time out and reconnect cleanly instead of getting stuck, with single in-flight read tracking per active connection.
- Fixed: prevented settings normalization reentrancy, managed window occlusion observers across window reuse and rebuild, and removed a duplicate GitHub repository link from the menu bar popover.

## [0.3.0] - 2026-11-30

- New **About** pane in Settings with a link to Doorman's GitHub repository and a **More from hodgekou** list of sibling projects. The menu bar popover gains **About Doorman**, **GitHub Repository** and a **More from hodgekou** submenu. Links open in your default browser; Doorman makes no network requests for them.

## [0.2.2] - 2026-11-30

- Fixed: Doorman no longer uses several percent of a CPU core while its windows are closed. It was redrawing the menu bar popover and the Settings window in the background every second.

- Doorman is now licensed under the GNU General Public License v3.0 instead of the MIT license. Versions up to 0.2.1 remain available under the MIT license.

## [0.2.1] - 2026-11-29

- New app icon: a brighter blue-to-indigo gradient with a simpler door and signal mark.

## [0.2.0] - 2026-11-29

- Fixed: a single unreadable setting (for example after going back to an older version) no longer resets every setting and forgets the device you chose. If the lock method or the auto-lock switch can't be read (including an empty value), Doorman falls back to not locking until you choose again.
- Fixed: closing the first-run guide while Settings is open (or the other way round) no longer empties the device list in the window that is still open. The list also comes back after switching back from another user.
- Fixed: **Lock Now** records a failed lock call in the diagnostics log instead of reporting it as a normal manual lock.
- Fixed: Doorman no longer treats "no signal" as "you left" while another user is switched in, or in the first second after the Mac wakes.
- Fixed: reopening a minimized Settings window no longer leaves the Dock icon showing after the window is closed.
- The installer now refuses to run as root (`sudo bash`); it asks for an administrator password by itself when it needs one.
- Each release now carries a build provenance attestation, so you can check that `Doorman.dmg` was built from this repository: `gh attestation verify Doorman.dmg --repo hodgekou/doorman`.

## [0.1.2] - 2026-11-28

- Doorman now checks daily for signed updates. Choose **Check for Updates…** in the menu for a manual check, or turn off daily checks in General settings.
- If you use 0.1.1 or earlier, run the installer again or install the DMG once to receive future updates in the app.
- The command-line installer verifies the replacement before moving the old app and restores the old copy if replacement fails.
- Opening Doorman now clears expired entries from the lock history file. The project is available under the MIT license.

## [0.1.1] - 2026-11-27

- Fixed: Doorman 0.1.0 crashed right after launch on some Macs while requesting notification permission. Please update.
- Releases are now launch-tested before they're published.

## [0.1.0] - 2026-11-27

First public release.

- Locks your Mac when the Apple Watch or iPhone you carry moves away.
- Never locks while you're using the keyboard, mouse or trackpad; a 5-second countdown you can cancel comes first.
- Unlocking is left to macOS (Apple Watch Unlock, Touch ID or password). Doorman never stores or types your password.
- Live signal chart, sensitivity presets (Sensitive / Balanced / Relaxed), pause, and lock now from the menu bar.
- First-run guide, local lock history, and diagnostics.
- English, Simplified Chinese and Japanese, switchable in the app.
- One-command installer and a drag-to-Applications DMG for Apple silicon and Intel Macs.
