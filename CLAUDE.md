# tabitv

Native IPTV player for macOS, with mobile to follow. Few features, strong
core. Public, Apache-2.0. Issues are welcome, pull requests are not accepted.
The README is for users: nothing about building or `docs/`.

## Stack

- Newest stable Xcode, Swift and SDKs. Swift 6 language mode.
- AppKit on macOS and UIKit on mobile, programmatic layout. No SwiftUI, no
  Catalyst.
- Min macOS 27, no availability checks below it.
- Prefer Apple frameworks. Third-party code is mainstream and maintained, or
  we write it ourselves.

## Layout

- `Packages/TabiCore`: `TabiPlayback` (engine), `TabiCatalog` (sources,
  guide, search, history), `tabiprobe` (plays a stream without a window).
- `apps/macos`: the app. `project.yml` makes the Xcode project, `Info.plist`
  and entitlements; none of those is committed.
- `assets`: the app icon. `AppIcon.icon` is the source, edited in Icon
  Composer, and the one the app builds from. The light and dark SVG and PNG
  are copies for use elsewhere; renew them when it changes.
- `scripts/build-vendor.sh`: FFmpeg (LGPL) and libaribcaption, needed once
  before anything builds.

## Commands

Needs `xcodegen` and `cmake` from Homebrew.

- `swift test --package-path Packages/TabiCore`
- `apps/macos/build.sh [Release]`
- `apps/macos/test.sh`; with `TABITV_SHOTS=<folder>` it also writes a picture
  of every screen.
- `apps/macos/install.sh`: signs with the Developer ID in the keychain and
  installs to `/Applications`. Other builds are signed ad hoc and have their
  own bundle id, `.dev`.
- `apps/macos/release.sh <notes.md>`: makes the zip, disk image and update feed
  of the version in `project.yml`, arm64 only, with the app notarized through
  the account in Xcode. Raise `CURRENT_PROJECT_VERSION` too: Sparkle compares
  that one. Uploading is a step of its own; every release needs its
  `appcast.xml`, because installed copies read it from the latest one.
- `tabiprobe <seconds>` reads the address from stdin, never from an argument.
- `TABITV_DATA=<folder>` lets the app run on other data.

## Rules

- The main thread never waits on network, disk, parsing, a database or a
  decoder.
- Lists and grids recycle their views. A data refresh never reloads what is
  not on screen.
- Domain and playback code imports no AppKit or UIKit and tests headless.
- One stream open per source unless the user asks for more: close the old one
  before opening the next. Providers limit connections.
- Stream URLs and playlists carry credentials. Never log them, commit them or
  put them in fixtures; tests use generated streams.
- AGPL, GPL and unlicensed players are reference only: never copy their code.
- A feature outside the scope in `docs/plan.md` needs the user's word first.

## Docs

This file holds the standards and the repo as it is. Plans, designs, research
and decisions go in `docs/`.

- `docs/plan.md`: scope, engine design, targets, build order.
- `docs/research.md`: existing players, engine options, enhancement timings.
