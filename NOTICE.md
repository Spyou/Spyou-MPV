# Third-party notices

This plugin bundles or depends on the following. Their licences apply to their code.

| Component | Used for | Licence |
|-----------|----------|---------|
| [mpv](https://mpv.io) | video engine (libmpv) | GPL-2.0-or-later (GPL build) |
| [FFmpeg](https://ffmpeg.org) | demuxing and decoding, built `--enable-gpl --enable-version3` | GPL-3.0-or-later |
| [mpv-android-lib](https://github.com/abdallahmehiz/mpv-android) | Android JNI wrapper around libmpv | MIT |
| dav1d, mbedTLS, libxml2 | linked into the FFmpeg/mpv build above | BSD-2-Clause, Apache-2.0, MIT |

Because the bundled mpv and FFmpeg are GPL builds, this plugin and any app that
ships it are distributed under GPL-3.0 (see `LICENSE`).
