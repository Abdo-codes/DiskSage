# Privacy Policy

**Last updated:** December 6, 2026

DiskSage collects nothing. This document explains what DiskSage stores locally on
your Mac and exists because the Mac App Store requires a public privacy policy
URL — not because any user data is collected.

## What we collect

**Nothing.** The Mac App Store edition of DiskSage runs 100% offline inside the
macOS App Sandbox with no network entitlements. DiskSage does not collect,
transmit, log, sell, or share any user data. There are no analytics, no
telemetry, no crash reporting, no advertising identifiers, no user accounts, and
no external servers.

## What we store locally (Mac App Store edition)

All settings, folder authorizations, schedules, and logs created by the Mac App
Store edition of DiskSage remain strictly inside the app's local macOS App
Sandbox container at `~/Library/Containers/com.abdoeaita.DiskSage/Data/`:

- `Library/Application Support/DiskSage/authorized-folders.json` —
  security-scoped bookmarks and paths for folders you explicitly authorize
  DiskSage to inspect and clean.
- `Library/Application Support/DiskSage/schedules.json` — user-configured
  cleanup schedules and folder bookmarks.
- `Library/Application Support/DiskSage/rules.json` — optional custom project
  cache rules you configure.
- `Library/Logs/DiskSage/cleanup.jsonl` and `cleanup.previous.jsonl` — local
  cleanup activity and history logs.
- `Library/Preferences/com.abdoeaita.DiskSage.plist` — `UserDefaults`
  preferences, window state, and keep rules.

Cleaned build artifacts and caches in the Mac App Store edition are moved to the
macOS Trash rather than permanently deleted, and none of their contents are
uploaded anywhere.

## On-device advice

On macOS 26+ Macs with Apple Intelligence enabled, you can optionally ask
Apple's on-device Foundation Models to review scanned cleanup candidates. Only
item metadata (category, size, risk level, and reason) is processed strictly on
your Mac; no data leaves your device.

## Direct / Homebrew edition note

DiskSage also offers a separate open-source Direct / Homebrew edition distributed
outside the Mac App Store. That separate non-sandboxed build includes optional,
user-configured local developer integrations (CLI, MCP server, and local Ollama
or external CLI advisors), all of which are compiled out of the Mac App Store
edition.

## Third-party Swift packages

DiskSage statically links open-source Swift packages listed in
[`Package.resolved`](Package.resolved):

- Point-Free packages: `swift-composable-architecture`, `swift-dependencies`,
  `swift-sharing`, `swift-case-paths`, `swift-concurrency-extras`,
  `swift-perception`, `swift-custom-dump`, `swift-identified-collections`,
  `swift-issue-reporting`, `swift-navigation`, `swift-clocks`, and
  `combine-schedulers`
- Apple `swift-collections`
- `swiftlang/swift-syntax` (compile-time Swift macro support)

None of these packages perform analytics, telemetry, networking, or data
collection.

## Children

DiskSage is a developer utility and is not directed at children. It contains no
advertising and no data collection of any kind.

## Changes to this policy

If DiskSage's privacy practices ever change, this document will be updated and
its App Store privacy disclosures will be updated accordingly. The change
history is publicly visible in the
[git log](https://github.com/Abdo-codes/DiskSage/commits/main/PRIVACY.md) of
this repository.

## Contact

Questions or concerns: open an issue at
[github.com/Abdo-codes/DiskSage/issues](https://github.com/Abdo-codes/DiskSage/issues).
