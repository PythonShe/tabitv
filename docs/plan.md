# Plan

Decided 2026-12-31. Steps 1 to 3 of the build order are done; mobile is open.

## Scope

1. Sources: add, edit and auto-refresh M3U and Xtream Codes.
2. Channels: groups, favorites, recents, instant search.
3. Program guide, with catch-up where the provider supports it.
4. Movies and series, with resume.
5. Player: fast channel changes, in-window, fullscreen, picture-in-picture,
   audio and subtitle tracks, keyboard control, one Enhance switch and one for
   smooth motion.

Out: recording, multiview, Stalker, sync, artwork services, profiles, sports,
trackers, media servers, a user-facing engine picker.

## Engine

Our own, on mainstream parts.

```
raw TS, movies -> FFmpeg -> VideoToolbox or software --\
                                                        +-> Metal renderer
HLS            -> AVPlayer (frame output) --------------/
```

- MPEG-2 and interlaced H.264, most of Japanese broadcast video, decode in
  software: Apple silicon has no decoder for either. Everything else goes
  through VideoToolbox.
- Order of the picture stages: deinterlace, follow motion, noise, super
  resolution or smooth motion, colour with banding and bright whites, scale.
- Fields are woven only when film cadence is found, or while a picture is
  proven whole by ten clean frames; anything else is interpolated.
- With enhancement on, the lines a field lacks come from the fields before
  and after, moved along with the picture. It runs on a thread of its own, up
  to five pictures behind.
- SDR goes to the screen in the colour space the system gives such video, not
  the one named after BT.709, which is darker. HDR10 keeps the light levels
  the stream states.
- VideoToolbox gets a time of our own counting. It never answers when two
  pictures carry the same one, so no wait on it is without a limit either.
- Super resolution doubles a picture in overlapping tiles, on a thread of its
  own. It only supplies the luma, with a quarter of plain interpolation;
  colour comes from the source. Nothing sharpens the picture after it.
- The length of a refresh is the middle one of the last nine, so a callback
  the system leaves out moves no picture.
- One Metal renderer for both paths: deinterlace, enhance, upscale, HDR.
- AVPlayer handles HLS. When it cannot play a stream, FFmpeg
  takes over. It hands out pictures half a second early, which is the time the
  stages have.
- A master playlist that offers the MPEG-2 broadcast plays it through our
  engine, for the ARIB captions and the second sound channel. When it fails
  to start, or after three stalls, AVPlayer takes over with the other
  versions for half an hour, or until the network changes.
- After failed requests AVPlayer can stay on a channel's sound-only version for
  a minute and a half, or call the middle of a film its end. The player then
  opens the source again at the same place with the same tracks, three times at
  most with growing pauses. On a line that is only slow, sound without a
  picture is right and is left alone.
- A live playlist that goes away or stops moving is opened again for a
  minute, longer with long segments, before the channel counts as over.
- After waking, a connection that stays silent for a second is replaced.
- Captions the system makes from the sound are listed when they can show
  something for the chosen sound, and never turn on by themselves.
- WebVTT captions are read from their samples. As attributed strings they
  make AVFoundation grow by 15 MB a minute.
- Most of the work is audio/video sync, broken timestamps, reconnects and
  deinterlacing.

Enhancement by source height:

| Source | Noise reduction | Upscale |
|---|---|---|
| up to 1080p | on | VideoToolbox super resolution; MetalFX for 10-bit |
| 4K | off | none |

With enhancement on, SDR pictures also lose the steps in soft gradients. A
channel that goes beyond white has its brightest tenth fitted in, enhancement
or not.

When the Mac cannot keep up with the frame rate, the
steps drop out one after the other: smooth motion, super resolution of full HD, noise,
following motion, super resolution of smaller pictures, the rest. A queue that
fills up now and then proves that it keeps up.

Smooth motion is off by default. It makes pictures in between for SDR video of
24, 25 or 30 whole pictures a second, up to full HD, also when film cadence had
to be recovered first:

- One picture for every refresh, or every second one above 125 Hz.
- It begins after a second of such video, once the models are loaded, and
  replaces super resolution meanwhile; both together take too long. MetalFX
  enlarges.
- It leaves drawn animation alone, which holds each drawing for two or three
  pictures: a figure would glide, stop and glide again. The same goes for film
  sent with repeated pictures.
- Nothing is made across a cut. Blocks that neither original explains come
  from the nearer one, a caption as a whole.
- It stops in low power mode, when the Mac is hot, and when it cannot keep up;
  then it tries again after five minutes, and each time after twice as long.

For Japanese television: ARIB captions, dual mono audio with a choice of
language, film cadence detection for 1080i, broadcast marks in titles, search
by reading, and a guide day that starts at 04:00.

Not covered: DASH, and ARIB superimposed text.

## Updates

Sparkle reads `appcast.xml` from the latest GitHub release, twice a day and at
launch when that is due. Feed and download are signed. An update found while
something plays waits for a pause, the end or the next launch.

## Data

SQLite through GRDB. Parsing, imports and queries run off the main thread.

## Targets

- No dropped frames scrolling 50,000 channels during an import.
- Playback recovers by itself from dropped connections and timestamp jumps.

Measured on 2026-12-31 with a release build: 50,000 channels scroll in 1.8 ms
a frame (8 ms with every row new), the main thread never waits for an import;
a Japanese broadcast over HLS starts in 1.1 to 1.9 s.

## Build order

1. Engine and a bare player window, tested on generated broken streams.
2. Sources and the channel list.
3. Guide and catch-up, then movies and series.
4. Mobile: the same engine and data layer under a UIKit interface.
