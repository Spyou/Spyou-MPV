## 0.0.1

First release.

* Android (libmpv through mpv-android-lib) and iOS (MPVKit), one Dart API.
* Open files and streams with custom headers, HLS included.
* Audio, subtitle and video tracks, external subtitles and audio, chapters.
* Playback state and events: position, duration, buffering, cache, codecs.
* Android: audio focus. Video is drawn into a Flutter texture sized to the video, so rotating or resizing the page is a plain rescale (no half-second crop or black frame like an embedded native view).
* iOS: Picture in Picture, hardware decoding restore, GPU-loss recovery, bundled subtitle font.
* Example harness and a scripted self-test.
