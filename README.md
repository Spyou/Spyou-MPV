# spyou_mpv

mpv video player for Flutter. Android first (iOS later).

- **Android:** libmpv + FFmpeg through `io.github.abdallahmehiz:mpv-android-lib` (MIT wrapper; its bundled FFmpeg is built GPL-3.0), drawn on a native `SurfaceView` (API 29+, own `SurfaceControl` layer) or `TextureView` (older).
- **Dart:** `MpvPlayer` (open/play/pause/seek/setProperty/command + events) and `MpvView`.

Licence: GPL-3.0 (see `LICENSE`). The bundled mpv and FFmpeg are GPL builds.

## Try it

```
cd example && flutter run --release
```

The example is a harness: pick `vo` and `hwdec`, load the same clip, read the stats line.
Run it on the same device as the app you compare against.
