# Plan

Decided 2026-12-31. Nothing here is built yet.

## Scope

1. Sources: add, edit and auto-refresh M3U and Xtream Codes.
2. Channels: groups, favorites, recents, instant search.
3. Program guide, with catch-up where the provider supports it.
4. Movies and series, with resume.
5. Player: fast channel changes, in-window, fullscreen, picture-in-picture,
   audio and subtitle tracks, keyboard control, one Enhance switch.

Out: recording, multiview, Stalker, sync, artwork services, profiles, sports,
trackers, media servers, a user-facing engine picker.

## Engine

Our own, on mainstream parts.

```
raw TS, movies -> FFmpeg -> VideoToolbox --\
                                            +-> Metal renderer -> screen
HLS            -> AVPlayer (frame output) --/
```

- One Metal renderer for both paths: deinterlace, enhance, upscale, HDR.
- AVPlayer handles HLS and AirPlay. When it cannot play a stream, FFmpeg
  takes over.
- Most of the work is audio/video sync, broken timestamps, reconnects and
  deinterlacing.

Enhancement by source height:

| Source | Noise reduction | Upscale |
|---|---|---|
| up to 720p | on | VideoToolbox super resolution, then MetalFX |
| 1080p | on | MetalFX |
| 4K | off | none |

No frame interpolation. Each step drops out when the Mac cannot keep up with
the frame rate.

## Data

SQLite through GRDB. Parsing, imports and queries run off the main thread.

## Targets

- No dropped frames scrolling 50,000 channels during an import.
- Playback recovers by itself from dropped connections and timestamp jumps.

## Build order

1. Engine and a bare player window, tested on generated broken streams.
2. Sources and the channel list.
3. Guide and catch-up, then movies and series.
4. Mobile: the same engine and data layer under a UIKit interface.
