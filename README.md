<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/AppIcon-dark.png">
  <img src="assets/AppIcon-light.png" alt="tabitv app icon" width="128" height="128">
</picture>

# tabitv

A native IPTV player for the Mac. Few features, strong core.

[Download](https://github.com/PythonShe/tabitv/releases/latest) |
[Design](docs/design.md) |
[Plan](docs/plan.md)

<img src="assets/screenshot-guide.png" alt="The guide of tabitv: channels side by side, time running down, a red line at now and the picture in the corner" width="800">

</div>

## What it does

- **Sources**: M3U playlists and Xtream Codes accounts, by address, pasted
  login message or dropped file. They refresh by themselves.
- **Channels**: groups, favorites, recents, channel numbers, and one search
  through channels, programmes, movies and series.
- **Guide**: two weeks with the channels side by side and time running down, as
  in a Japanese newspaper. Past programmes play where the provider keeps them.
- **Movies and series**: pick up where you stopped; the next episode follows.
- **Player**: fast channel changes, picture in picture, audio and subtitle
  tracks, media keys, and everything from the keyboard.
- **Picture**: deinterlacing that follows motion, noise reduction and super
  resolution behind one switch, and smooth motion behind another.
- **Japanese television**: ARIB captions, dual mono sound, broadcast marks,
  search by reading, and a guide day that starts at 04:00.
- **Languages**: English, Japanese and Simplified Chinese.

tabitv comes without channels. It plays what you have access to.

## Install

Needs a Mac with Apple silicon and macOS 27.

Open the disk image from the [latest release](https://github.com/PythonShe/tabitv/releases/latest)
and drag tabitv to Applications. The zip holds the same app, signed and
notarized. Later versions install from within the app.

## Keys

| Key | Action |
|---|---|
| Space | play, pause |
| Up, Down | channel |
| Delete | last channel |
| Left, Right | 10 s back, forward |
| 0 to 9 | channel number |
| M, F, P | mute, full screen, picture in picture |
| Cmd-F | search |
| Cmd-1, Cmd-2, Cmd-3 | watch, guide, library |

## Build

Needs the newest Xcode, and `xcodegen` and `cmake` from Homebrew.

```sh
scripts/build-vendor.sh     # FFmpeg and libaribcaption, once
apps/macos/build.sh         # the app
apps/macos/test.sh          # its tests
swift test --package-path Packages/TabiCore
```

[CLAUDE.md](CLAUDE.md) has the layout of the repository and its rules.

## Third-party code

| | License |
|---|---|
| [FFmpeg](https://ffmpeg.org) 9.1 | LGPL 2.1 or later, built without GPL parts as a library of its own |
| [libaribcaption](https://github.com/xqq/libaribcaption) 1.1.2 | MIT |
| [GRDB.swift](https://github.com/groue/GRDB.swift) 7.12.1 | MIT |
| [Sparkle](https://sparkle-project.org) 2.11.2 | MIT |

`scripts/build-vendor.sh` downloads the exact sources and has every build
option. The license texts are in the app and in
[Licenses](apps/macos/Tabitv/Resources/Licenses).

## License

[Apache 2.0](LICENSE). The libraries above keep their own.
