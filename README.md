# spyou_mpv

A Flutter plugin that plays video with native **libmpv** on **Android and iOS**.
You get one small Dart API, and mpv does the decoding and drawing in native code.
Your own Flutter widgets draw the controls on top.

| | Android | iOS |
|---|---|---|
| mpv + FFmpeg | `mpv-android-lib` (libmpv, FFmpeg) | MPVKit (libmpv, FFmpeg), via Swift Package Manager |
| Picture | a Flutter texture sized to the video (Flutter scales it, so rotation stays smooth) | `CAMetalLayer` in a platform view |
| Hardware decode | `mediacodec` (`hwdec=auto`) | VideoToolbox (`hwdec=videotoolbox`) |
| Picture in Picture | left to your app's Activity (`isPipSupported()` is `false`) | built in (`startPip`, `setAutoPip`) |
| Minimum version | Android 7.0 (API 24) | iOS 15 |
| ABIs | arm64-v8a, armeabi-v7a, x86, x86_64 | device and simulator |

## Features

- Local files and network streams, including HLS, with custom HTTP headers per `open`.
- Audio, subtitle and video tracks: list them, switch them, add external subtitle or audio files.
- Chapters, speed, volume (up to 400% on Android, 200% on iOS), audio and subtitle delay, shaders, night mode.
- Subtitle text (plain and with ASS tags) is exposed, so the app can draw its own subtitles. Or let mpv draw them with libass.
- Fit modes: on Android pass `fit:` to `MpvView` (Flutter does the fitting); on iOS use `setResizeMode`. Zoom and interpolation too.
- Any mpv property or command is reachable through `setProperty`, `getProperty` and `command`.

Sensible defaults are already set (cache sizes, protocol whitelist, subtitle margins, `apply-profile fast` on Android).
Override any of them through `options`, or change them later with `setProperty`.

### What the plugin does for you

- **Android:** takes and gives back audio focus. It pauses when another app takes it, and resumes after a short interruption.
  Pass `audioFocus: 'false'` to turn that off.
- **iOS:** brings hardware decoding back after an interruption, and rebuilds the player if the GPU is lost
  (it reloads the file at the same position and re-applies your tracks and properties).

## Install

```yaml
dependencies:
  spyou_mpv:
    git:
      url: https://github.com/Spyou/Spyou-MPV.git
      ref: main   # or a commit hash
```

Android needs nothing else.
iOS resolves MPVKit through Swift Package Manager, so enable it once: `flutter config --enable-swift-package-manager`.

## Use it

```dart
import 'package:spyou_mpv/spyou_mpv.dart';

final player = await MpvPlayer.create(options: {
  'vo': 'gpu-next',
  'hwdec': 'auto', // iOS: 'videotoolbox'
});

// In your widget tree:
AspectRatio(aspectRatio: 16 / 9, child: MpvView(player: player));

await player.open(
  'https://example.com/video.m3u8',
  headers: ['Referer: https://example.com/'],
);

player.events.listen((e) {
  // e.event is 'property', 'file-loaded' or 'end-file'.
  // The fields below are already up to date when this fires.
  print('${player.position} / ${player.duration}  paused=${player.paused}');
});

await player.seek(const Duration(minutes: 1));
await player.selectAudio(player.tracks.firstWhere((t) => t.type == 'audio').id);
await player.addSubtitle('https://example.com/en.vtt', title: 'English', lang: 'en');
await player.dispose();
```

### Live state on `MpvPlayer`

`position`, `duration`, `paused`, `buffering`, `bufferedTo`, `bufferingPercent`, `speed`,
`networkSpeedBytesPerSecond`, `videoWidth`, `videoHeight`, `videoCodec`, `audioCodec`, `hwdecCurrent`,
`tracks`, `chapters`, `subtitleText`, `subtitleAss`, `pipActive`, `fileLoaded`, `error`.

### Plugin options (passed to `create`)

| Option | Platform | Meaning |
|---|---|---|
| `profile` | Android | mpv profile to apply. Default `fast`. `none` skips it. |
| `audioFocus` | Android | `false` to manage audio focus yourself. |
| `pip` | iOS | `true` to enable Picture in Picture. |
| `voFallback` | both | a second `vo` to try, once, if the first file fails to load (for devices that can't run `gpu-next`). |

Every other key is passed to mpv as an option.

## Try it

```
cd example && flutter run --release
```

- `example/lib/main.dart` is a harness: pick `vo` and `hwdec`, load the same clip on two setups, read the stats line (dropped frames, decoder).
- `example/lib/selftest.dart` is a scripted check of headers, HLS, track switching, external subtitles and seeking.
  Serve a header-locked test stream and run
  `flutter run -t lib/selftest.dart --dart-define=BASE=http://127.0.0.1:8099`.
  The results are printed with a `[SELFTEST]` prefix.

## Licence

GPL-3.0, see `LICENSE`. The bundled mpv and FFmpeg are GPL builds, so an app that ships this plugin is GPL-3.0 too.
Third-party components are listed in `NOTICE.md`.
