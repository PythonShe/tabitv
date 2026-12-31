# Research

2026-12-31. Players were read as source, not run or profiled.

## Existing players

| Player | UI | Playback |
|---|---|---|
| [IPTVnator](https://github.com/4gray/iptvnator) | Electron, Angular | hls.js, mpegts.js, video.js; embedded mpv is experimental |
| [Lume](https://github.com/bilipp/Lume) | SwiftUI, SwiftData | five engines with fallback |
| [Buffer](https://github.com/wattsjs/buffer) | SwiftUI | libmpv |
| [AerioTV](https://github.com/jonzey231/AerioTV) | iPad app on Mac | libmpv, AVPlayer |

Lume and AerioTV are AGPL-3.0. Buffer has no license that we found.

Likely causes of Lume's dropped frames, from its code and notes:

- Views hold live database queries, so one save re-fetched and re-rendered
  every visited tab.
- Slow queries on a 284k-row catalog: 1.9 s of SQL at cold launch, 0.7 s per
  tab switch, 1.2 s to add a favorite. Later releases worked on this.
- No `NSTableView` or `NSCollectionView`; the Mac channel list is a
  `LazyVStack`.

## Engine options

- AVPlayer alone: cannot play raw MPEG-TS over HTTP.
- mpv 0.42: its embedding API offers OpenGL, Direct3D 11 and software
  rendering, not Metal. The gpu-next renderer added to that API in November
  2026 does not change that.
- VLCKit 4: newest tags are alphas.
- LumeEngine, AetherEngine: rejected, not mainstream.

## Enhancement timings

Median ms per frame, each step alone, synthetic 8-bit frames, Apple M5 Pro,
macOS 27.3. A 50 fps channel allows 20 ms.

| Source | Noise reduction | Super resolution | 2x interpolation | MetalFX to 2160 lines |
|---|---|---|---|---|
| 720x576 | 1.49 | 0.95 (2x) | 1.51 | 0.41 |
| 960x540 | 1.71 | 1.52 (2x) | 2.86 | 0.54 |
| 1280x720 | 2.43 | 2.16 (1.5x) | 3.34 | 0.54 |
| 1920x1080 | 4.46 | unsupported | 9.07 | 0.54 |
| 3840x2160 | 14.86 | unsupported | unsupported | not run |

- `VTLowLatencySuperResolutionScaler` takes 96x96 to 1280x1280, but doubles
  only up to 960 a side. Above that it needs tiles, see below.
- `VTTemporalNoiseFilter` takes only compressed surfaces (`&8v0` and
  relatives, not `420v`) and reads one previous and two next frames.
- Starting an interpolation session took 0.5 to 0.9 s, super resolution up to
  0.5 s on first use. Start sessions off the main thread.
- The scaler fails without spare rows below the source picture
  (`ExtendedPixels` in its buffer attributes); decoder buffers have none.

## Enhancement quality

Two real 1080i broadcasts, deinterlaced and scaled to 720p as the original,
then coded again as MPEG-2 (noise) or halved and enlarged (super resolution).
Closeness is PSNR of the luma; detail is the edge energy that is left, 1 being
the original. `TABI_ENHANCE` in `QualityLab` repeats it.

| Clip | Noise filter at 0.6, 5 Mbit/s | 2.5 Mbit/s | Super resolution against linear | Detail |
|---|---|---|---|---|
| Outdoor report | 35.1 -> 35.5 dB | 31.9 -> 32.4 dB | 30.2 -> 30.6 dB | 0.45 -> 0.85 |
| Studio | 42.0 -> 41.5 dB | 38.4 -> 38.6 dB | 32.3 -> 33.0 dB | 0.41 -> 0.80 |

The scaler washes strong colours out (a saturated red or blue comes back
visibly paler) and overshoots at edges. Taking the colour from the source and
holding the luma within a tenth of the local range gives 32.62 -> 32.92 dB on
the outdoor clip above and 30.30 -> 30.77 dB on a third one, for 0.03 less
detail at most.

A quarter of plain cubic interpolation mixed in, and half the room at edges,
gives 32.05 -> 33.50 dB and 29.82 -> 31.63 dB on the outdoor and third clip,
detail 0.68 and 0.73. It also takes most of the rings and dots away that the
scaler puts around captions.

### In tiles

Enlarged to 3840x2160 from a still picture through the whole renderer. PSNR of
the green, which is most of the brightness.

| Picture | From | MetalFX | Super resolution |
|---|---|---|---|
| Line art | 1280x720 | 30.55 dB | 32.74 dB |
| Line art | 1440x1080 | 32.43 dB | 35.39 dB |
| Line art | 1920x1080 | 37.58 dB | 39.03 dB |
| Captions on a gradient | 1440x1080 | 33.15 dB | 32.91 dB |

- Median per picture: 3.3 ms at 1280x720 (2 tiles), 4.7 ms at 1440x1080 (4)
  and 6.3 ms at 1920x1080 (6). Two sessions do half as much again as one, more
  add nothing.
- The error at seams of 32 shared pixels is that of the rest of the picture.
- MetalFX after it costs a decibel on line art.
- Resizing by rows, then by columns, takes 1.7 ms to 3840x2160 instead of 5.
- 1080i and 1080p at 60 pictures a second, all steps on and drawn at
  3840x2160: no late picture in 20 seconds.

`TABI_STILL` in `QualityLab` repeats the table, `TABI_HEIGHT=2160 tabiprobe`
the last line.

Super resolution is what one sees. The noise filter is subtle: it helps poor
channels a little and costs clean ones less than anyone notices.

## Deinterlacing quality

Three 1080i broadcasts, 180 frames each, on the machine above. Wrong weaves
are frames of 60-field video shown woven. PSNR is luma against a
540-line progressive original made from the same clip.

| Clip | Wrong weaves | PSNR |
|---|---|---|
| A | 84 -> 2 | 42.40 -> 42.90 dB |
| B, outdoors in snow | 33 -> 0 | 37.71 -> 39.33 dB |
| C | 0 -> 0 | 40.84 -> 40.78 dB |

The change: a frame without a cadence is interpolated unless ten clean frames
prove it whole, and a difference below one 8-bit step counts as still.

### Following motion

Luma against the original, plain interpolation and then with motion followed.
The last three are photographs moved by a known amount per field.

| Clip | PSNR | SSIM |
|---|---|---|
| A | 42.90 -> 45.63 dB | .9860 -> .9920 |
| B, outdoors in snow | 39.33 -> 40.67 dB | .9920 -> .9933 |
| C | 40.78 -> 42.94 dB | .9915 -> .9938 |
| 2.75 pixels sideways | 38.81 -> 47.11 dB | .9864 -> .9983 |
| 1.25 lines up | 39.97 -> 40.66 dB | .9892 -> .9905 |
| 1.5 sideways, 0.5 up | 40.79 -> 41.75 dB | .9908 -> .9925 |

- `VTMotionEstimationSession` with blocks of 16 answers in steps of 2 to 4
  pixels, which makes pans worse than plain interpolation. Blocks of 4 are
  right to a quarter pixel but take 70 ms per frame at 1440x1080. Refining the
  coarse answer in a shader is better than both.
- 5.5 ms per picture at 1440x1080, of 16.7. With the noise filter beside it no
  picture came late.
- A vector must explain the lines right beside a pixel. With only the mean of
  its surroundings, snowflakes and clear logos turn into dashes, which PSNR
  does not show.

## Smooth motion

`VTFrameRateConversion` with `VTOpticalFlow`, both at normal quality and
1920x1080. Every second picture of the three broadcasts left out and made
again, over the pictures that change (held is what one sees without it):

| Clip | Held | Made | Worst made |
|---|---|---|---|
| A | 33.37 dB | 40.70 dB | 27.79 dB |
| B, outdoors in snow | 30.27 dB | 37.38 dB | 27.19 dB |
| C | 28.83 dB | 36.31 dB | 30.08 dB |

- The worst ones are captions that change. The conversion alone shows them
  half there; the mask takes them whole from one original.
- Per picture of 24 to 120 a second: vectors 16 ms, conversion and mask 24 ms,
  on two threads, of 41.7. At 30 it is 16 and 22 of 33.3. No picture late, with
  the noise filter on and drawn at 3840x2160. 1.3 GB of memory.
- 1440x1080 takes twice as long as 1920x1080, so everything is brought to that
  size first.
- The first start ever compiles the models, 6 to 10 s in the background. Later
  ones take half a second.
- `VTLowLatencyFrameInterpolation` softens even still pictures (31 dB at 720p)
  and only makes fixed phases. MetalFX interpolation wants depth and motion.
- A cut: the mean difference of 160x90 grey copies, allowing for two pixels of
  movement, above 10.5 of 255, or above 5.25 with a tenth of the histogram
  moved. No false alarm in 9,120 pairs, none of 132 missed.

`TABI_BETWEEN` in `QualityLab` repeats the table.

## Colour

- macOS 27.3.1 draws `CGColorSpace.itur_709` with a gamma of 2.4. The space
  AVFoundation gives the same video is about 1.96.
- Smoothing bands and fitting in bright whites costs 0.1 ms at 1440x1080.
