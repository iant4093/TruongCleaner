<div align="center">

<img src="docs/screenshots/icon.png" width="96" alt="TruongCleaner app icon">

# TruongCleaner

A light native Mac app that shows what is inside "System Data" and frees space safely.

[![Download](https://img.shields.io/badge/Download_for_macOS-0A84FF?style=for-the-badge&logo=apple&logoColor=white)](https://github.com/iant4093/TruongCleaner/releases/latest/download/TruongCleaner.dmg)

[![CI](https://github.com/iant4093/TruongCleaner/actions/workflows/ci.yml/badge.svg)](https://github.com/iant4093/TruongCleaner/actions/workflows/ci.yml)
![Platforms](https://img.shields.io/badge/macOS_26%2B_(Apple_Silicon)-555555)

</div>

TruongCleaner breaks down the "System Data" bar from System Settings: snapshots, the Spotlight index, caches, logs, Xcode and simulator data, iOS backups, Docker and more. It cleans only what is safe, moves items to the Trash so you can put them back, and shows Apple's own fix for what no app may touch.

## Screenshots

<table>
  <tr>
    <td width="50%"><img src="docs/screenshots/overview.webp" alt="Overview with storage bar"><p align="center"><sub><b>Overview</b></sub></p></td>
    <td width="50%"><img src="docs/screenshots/smartclean.webp" alt="Smart Clean results"><p align="center"><sub><b>Smart Clean</b></sub></p></td>
  </tr>
  <tr>
    <td width="50%"><img src="docs/screenshots/systemdata.webp" alt="System Data breakdown"><p align="center"><sub><b>System Data</b></sub></p></td>
    <td width="50%"><img src="docs/screenshots/developer.webp" alt="Developer data and simulators"><p align="center"><sub><b>Developer</b></sub></p></td>
  </tr>
  <tr>
    <td width="50%"><img src="docs/screenshots/spacelens.webp" alt="Space Lens sunburst"><p align="center"><sub><b>Space Lens</b></sub></p></td>
    <td width="50%"><img src="docs/screenshots/settings.webp" alt="Settings"><p align="center"><sub><b>Settings</b></sub></p></td>
  </tr>
</table>

## Features

- **See where space went:** storage overview, System Data broken down with the sanctioned fix for each part, Space Lens sunburst, large and old files.
- **Smart Clean:** app, browser, chat and editor caches, logs and unfinished downloads.
- **Developer:** Xcode build data, device support, simulators (`xcrun simctl`), package caches (npm, pnpm, Cargo, Go, Gradle, Homebrew, Docker and more) and build folders in your projects.
- **Uninstall apps:** removes an app with the files it left in your Library, matched by its bundle ID only.
- **Safe by design:** Trash by default with a history and put-back; skips anything in use, recently changed or protected; never touches iCloud Drive, Photos, Mail, Messages or Keychains.
- **Fast and light:** reads about 120,000 files a second with `getattrlistbulk`, under 20 MB of memory, no third-party code, no telemetry.
- **Updates:** signed builds (Ed25519 over `SHA256SUMS`) installed from Settings.

## Install

```bash
curl -fsSL https://github.com/iant4093/TruongCleaner/releases/latest/download/install.sh | sh
```

The script checks the download against `SHA256SUMS` and installs it in Applications, so it opens without the Gatekeeper prompt. With the DMG instead, open the app once, then choose **System Settings › Privacy & Security › Open Anyway** (builds are ad-hoc signed). Full Disk Access is optional; without it, TruongCleaner still cleans your own caches, logs and developer data.

## Tech

| Area | Stack |
|---|---|
| App | Swift 6, SwiftUI, Swift Charts, Observation |
| Scanning | `getattrlistbulk` worker pool, APFS clone-aware sizes, hard-link de-duplication |
| Cleaning | One safety gate before every delete, `FileManager.trashItem`, open-file checks through `libproc` |
| Quality | SwiftLint, strict concurrency, warnings as errors, Swift Testing, static analysis, deletion-site check |
| Delivery | GitHub Actions, ad-hoc signed DMG, ZIP and install script, `SHA256SUMS`, build attestations |

## Build and test

Needs a Mac with Xcode 27 and macOS 26+.

```bash
bash scripts/build.sh all             # Debug and Release
bash scripts/test.sh package          # CleanerKit tests
bash scripts/check-deletion-sites.sh  # no delete calls outside CleanerActions
```

Every push to `main` that passes CI publishes a release, which installed copies pick up from Settings.

Built by an orchestrator agent (Claude Opus 5.5) with builder agents (Claude Sonnet 5.5), each change reviewed before merge. TruongCleaner is licensed under the [MIT License](LICENSE).
