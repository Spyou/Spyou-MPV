/// mpv video player for Flutter. Android first.
///
/// ```dart
/// final player = await MpvPlayer.create(options: {'vo': 'gpu-next', 'hwdec': 'auto'});
/// await player.open('https://example.com/video.m3u8');
/// // in build(): MpvView(player: player)
/// ```
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

const _methods = MethodChannel('spyou_mpv');
const _eventChannel = EventChannel('spyou_mpv/events');

/// One event from the native side. [name] is the mpv property for `property` events.
class MpvEvent {
  const MpvEvent(this.event, this.name, this.value);
  final String event; // property | file-loaded | end-file
  final String? name;
  final Object? value;
}

/// One audio, video or subtitle track from mpv's `track-list`.
class MpvTrack {
  const MpvTrack({
    required this.id,
    required this.type,
    this.lang,
    this.title,
    this.codec,
    this.selected = false,
    this.external = false,
  });

  final int id; // pass to selectAudio / selectSubtitle
  final String type; // video | audio | sub
  final String? lang;
  final String? title;
  final String? codec;
  final bool selected;
  final bool external;

  factory MpvTrack.fromJson(Map<String, dynamic> j) => MpvTrack(
        id: (j['id'] as num).toInt(),
        type: j['type'] as String,
        lang: j['lang'] as String?,
        title: j['title'] as String?,
        codec: j['codec'] as String?,
        selected: j['selected'] == true,
        external: j['external'] == true,
      );
}

/// How the picture fills its box.
enum MpvResizeMode {
  fit, // whole picture, black bars
  fill, // crop to fill
  stretch, // ignore aspect ratio
}

class MpvChapter {
  const MpvChapter(this.title, this.time);
  final String title;
  final Duration time;
}

class MpvPlayer {
  MpvPlayer._(this.id);

  final int id;

  /// Latest values, updated from native events. Read these or listen to [events].
  Duration position = Duration.zero;
  Duration duration = Duration.zero;
  bool paused = true;
  bool buffering = false;
  String? hwdecCurrent;
  String? videoCodec;
  int videoWidth = 0;
  int videoHeight = 0;
  Duration bufferedTo = Duration.zero; // how far ahead is cached
  double speed = 1.0;
  int networkSpeedBytesPerSecond = 0; // download speed, from mpv's cache
  int bufferingPercent = 100; // cache fill while buffering
  String? audioCodec;
  String subtitleAss = ''; // current subtitle line with ASS tags, for styled app-drawn subtitles
  String subtitleText = ''; // current subtitle line, for app-drawn subtitles
  List<MpvTrack> tracks = const [];
  List<MpvChapter> chapters = const [];

  /// True while Picture in Picture is showing (iOS, with the `pip` option on).
  bool pipActive = false;

  /// Set when the file failed to load (and no fallback rescued it).
  String? error;
  bool fileLoaded = false;

  final _controller = StreamController<MpvEvent>.broadcast();
  Stream<MpvEvent> get events => _controller.stream;

  static StreamSubscription<dynamic>? _sub;
  static final _players = <int, MpvPlayer>{};

  /// [options] are mpv options applied before the core starts (`vo`, `hwdec`, ...).
  /// `profile` is applied with apply-profile instead.
  static Future<MpvPlayer> create({Map<String, String> options = const {}}) async {
    _sub ??= _eventChannel.receiveBroadcastStream().listen((raw) {
      final m = Map<String, Object?>.from(raw as Map);
      _players[m['id'] as int]?._onEvent(
        MpvEvent(m['event'] as String, m['name'] as String?, m['value']),
      );
    });
    final id = await _methods.invokeMethod<int>('create', {'options': options});
    final p = MpvPlayer._(id!);
    _players[id] = p;
    return p;
  }

  void _onEvent(MpvEvent e) {
    if (e.event == 'property') {
      final v = e.value;
      switch (e.name) {
        case 'time-pos':
          if (v is double) position = Duration(milliseconds: (v * 1000).round());
        case 'duration':
          if (v is double) duration = Duration(milliseconds: (v * 1000).round());
        case 'pause':
          if (v is bool) paused = v;
        case 'paused-for-cache':
          if (v is bool) buffering = v;
        case 'hwdec-current':
          hwdecCurrent = v as String?;
        case 'video-codec':
          videoCodec = v as String?;
        case 'video-params/w':
          if (v is int) videoWidth = v;
        case 'video-params/h':
          if (v is int) videoHeight = v;
        case 'sub-text':
          subtitleText = (v as String?) ?? '';
        case 'speed':
          if (v is double) speed = v;
        case 'cache-buffering-state':
          if (v is num) bufferingPercent = v.toInt();
        case 'audio-codec':
          audioCodec = v as String?;
        case 'sub-text/ass':
          subtitleAss = (v as String?) ?? '';
        case 'cache-speed':
          if (v is num) networkSpeedBytesPerSecond = v.toInt();
        case 'demuxer-cache-time':
          if (v is double) bufferedTo = Duration(milliseconds: (v * 1000).round());
        case 'track-list':
          if (v is String) {
            tracks = [
              for (final t in jsonDecode(v) as List)
                MpvTrack.fromJson(Map<String, dynamic>.from(t as Map)),
            ];
          }
        case 'chapter-list':
          if (v is String) {
            chapters = [
              for (final c in jsonDecode(v) as List)
                MpvChapter(
                  ((c as Map)['title'] as String?) ?? '',
                  Duration(milliseconds: (((c['time']) as num) * 1000).round()),
                ),
            ];
          }
      }
    } else if (e.event == 'pip') {
      // name: started | stopped | restore | error
      if (e.name == 'started') pipActive = true;
      if (e.name == 'stopped' || e.name == 'error') pipActive = false;
    } else if (e.event == 'file-loaded') {
      fileLoaded = true;
      error = null;
    } else if (e.event == 'end-file') {
      final m = e.value;
      if (m is Map && m['reason'] == 'error') error = (m['error'] as String?) ?? 'playback error';
    }
    _controller.add(e);
  }

  /// [headers] is a comma-free list like `['User-Agent: x', 'Referer: y']`.
  Future<void> open(String url, {Duration? start, bool play = true, List<String>? headers}) {
    fileLoaded = false;
    error = null;
    return _methods.invokeMethod('open', {
        'id': id,
        'url': url,
        'start': start == null ? null : start.inMilliseconds / 1000,
        'play': play,
        // mpv takes this as one comma-separated option.
        'headers': headers?.join(','),
      });
  }

  Future<void> play() => _methods.invokeMethod('pause', {'id': id, 'pause': false});
  Future<void> pause() => _methods.invokeMethod('pause', {'id': id, 'pause': true});
  Future<void> seek(Duration to) =>
      _methods.invokeMethod('seek', {'id': id, 'seconds': to.inMilliseconds / 1000});

  /// Escape hatch for anything mpv can do (`deband`, `glsl-shaders`, `sub-delay`, ...).
  Future<void> setProperty(String name, String value) =>
      _methods.invokeMethod('setProperty', {'id': id, 'name': name, 'value': value});
  Future<String?> getProperty(String name) =>
      _methods.invokeMethod<String>('getProperty', {'id': id, 'name': name});
  Future<void> command(List<String> args) =>
      _methods.invokeMethod('command', {'id': id, 'args': args});

  // ---- Picture in Picture (iOS) -----------------------------------------------
  // Create the player with options {'pip': 'true', 'hwdec': 'videotoolbox'}. Android
  // PiP is done by the app's own Activity, so these are no-ops there.

  Future<bool> isPipSupported() async =>
      (await _methods.invokeMethod<bool>('pipSupported', {'id': id})) ?? false;
  /// For tests only: makes the iOS player behave as if the GPU was lost, so the
  /// rebuild path can be checked. Does nothing on Android.
  Future<void> debugGpuLoss() => _methods.invokeMethod('debugGpuLoss', {'id': id});
  Future<void> startPip() => _methods.invokeMethod('pipStart', {'id': id});
  Future<void> stopPip() => _methods.invokeMethod('pipStop', {'id': id});

  /// Start PiP on its own when the app goes to the background.
  Future<void> setAutoPip(bool on) => _methods.invokeMethod('pipAuto', {'id': id, 'on': on});

  // ---- conveniences over setProperty / command ------------------------------

  /// Zoom the picture. 1.0 is normal, 2.0 doubles the size (mpv wants a log2 value).
  Future<void> setVideoZoom(double scale) =>
      setProperty('video-zoom', '${math.log(scale.clamp(0.1, 10)) / math.ln2}');

  Future<void> setResizeMode(MpvResizeMode mode) async {
    await setProperty('keepaspect', mode == MpvResizeMode.stretch ? 'no' : 'yes');
    await setProperty('panscan', mode == MpvResizeMode.fill ? '1.0' : '0.0');
  }

  /// Raw mpv audio filter chain (`af`). Empty string clears it.
  Future<void> setAudioFilter(String chain) => setProperty('af', chain);

  /// Evens out loud and quiet parts. Turn off with `false`.
  Future<void> setNightMode(bool on) => setAudioFilter(
        on ? 'lavfi=[acompressor=threshold=0.089:ratio=9:attack=200:release=1000:makeup=2]' : '',
      );

  /// Smooth motion by blending frames to the screen's refresh rate.
  Future<void> setInterpolation(bool on) async {
    await setProperty('interpolation', on ? 'yes' : 'no');
    await setProperty('video-sync', on ? 'display-resample' : 'audio');
  }

  /// Codec, size, bitrate and decoder for an info panel. Values are null when mpv has none yet.
  Future<Map<String, String?>> mediaInfo() async {
    const names = [
      'file-format', 'video-codec', 'audio-codec', 'hwdec-current', 'container-fps',
      'video-params/w', 'video-params/h', 'video-bitrate', 'audio-bitrate', 'audio-params/hr-channels',
    ];
    final values = await Future.wait(names.map(getProperty));
    return {for (var i = 0; i < names.length; i++) names[i]: values[i]};
  }

  /// Pick an audio track by [MpvTrack.id].
  Future<void> selectAudio(int id) => setProperty('aid', '$id');

  /// Pick a subtitle track by [MpvTrack.id]; null turns subtitles off.
  Future<void> selectSubtitle(int? id) => setProperty('sid', id == null ? 'no' : '$id');

  /// Load an external subtitle file or URL and select it.
  Future<void> addSubtitle(String urlOrPath, {String? title, String? lang}) =>
      command(['sub-add', urlOrPath, 'select', title ?? '', ?lang]);

  Future<void> addAudio(String urlOrPath) => command(['audio-add', urlOrPath, 'auto']);

  Future<void> setSpeed(double v) => setProperty('speed', '$v');

  /// 0-100 normally; the core allows up to [volume-max] (set it via options).
  Future<void> setVolume(double v) => setProperty('volume', '$v');
  Future<void> setMuted(bool m) => setProperty('mute', m ? 'yes' : 'no');

  /// Audio/subtitle sync. Positive delays the track.
  Future<void> setAudioDelay(Duration d) => setProperty('audio-delay', '${d.inMilliseconds / 1000}');
  Future<void> setSubtitleDelay(Duration d) => setProperty('sub-delay', '${d.inMilliseconds / 1000}');

  /// GLSL shaders (e.g. Anime4K) by file path. Empty list clears them.
  Future<void> setShaders(List<String> paths) =>
      command(['change-list', 'glsl-shaders', 'set', paths.join(':')]);

  /// Hide mpv's own subtitle drawing when the app renders [subtitleText] itself.
  Future<void> setSubtitleVisible(bool v) => setProperty('sub-visibility', v ? 'yes' : 'no');

  Future<void> dispose() async {
    _players.remove(id);
    await _controller.close();
    await _methods.invokeMethod('dispose', {'id': id});
  }
}

/// Shows the video of [player].
///
/// Android: a Flutter texture sized to the video. Flutter scales it to the widget, so
/// rotating or resizing the page is just a rescale. [fit] says how it fills the box.
/// iOS: a UIView hosting the player's Metal layer (mpv does the fitting there, see
/// [MpvPlayer.setResizeMode]).
class MpvView extends StatelessWidget {
  const MpvView({super.key, required this.player, this.fit = BoxFit.contain});
  final MpvPlayer player;
  final BoxFit fit;

  @override
  Widget build(BuildContext context) {
    if (defaultTargetPlatform == TargetPlatform.iOS) {
      return UiKitView(
        viewType: 'spyou_mpv/view',
        creationParams: {'id': player.id},
        creationParamsCodec: const StandardMessageCodec(),
      );
    }
    return _TextureVideo(player: player, fit: fit);
  }
}

class _TextureVideo extends StatefulWidget {
  const _TextureVideo({required this.player, required this.fit});
  final MpvPlayer player;
  final BoxFit fit;

  @override
  State<_TextureVideo> createState() => _TextureVideoState();
}

class _TextureVideoState extends State<_TextureVideo> {
  int? _textureId;
  int _w = 0;
  int _h = 0;
  StreamSubscription<MpvEvent>? _sub;
  bool _gone = false;

  @override
  void initState() {
    super.initState();
    _sub = widget.player.events.listen((e) {
      if (e.event == 'property' && (e.name == 'video-params/w' || e.name == 'video-params/h')) {
        _syncSize();
      }
    });
    _create();
  }

  Future<void> _create() async {
    final id = await _methods.invokeMethod<int>('createTexture', {'id': widget.player.id});
    if (_gone) {
      await _methods.invokeMethod('releaseTexture', {'id': widget.player.id, 'textureId': id});
      return;
    }
    _textureId = id;
    _syncSize();
    if (mounted) setState(() {});
  }

  /// The texture matches the video, so mpv fills it edge to edge.
  void _syncSize() {
    final w = widget.player.videoWidth;
    final h = widget.player.videoHeight;
    if (_textureId == null || w <= 0 || h <= 0 || (w == _w && h == _h)) return;
    _w = w;
    _h = h;
    _methods.invokeMethod('setTextureSize', {'id': widget.player.id, 'w': w, 'h': h});
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _gone = true;
    _sub?.cancel();
    final t = _textureId;
    if (t != null) {
      _methods.invokeMethod('releaseTexture', {'id': widget.player.id, 'textureId': t});
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_textureId == null || _w <= 0 || _h <= 0) return const SizedBox.expand();
    return ClipRect(
      child: FittedBox(
        fit: widget.fit,
        child: SizedBox(
          width: _w.toDouble(),
          height: _h.toDouble(),
          child: Texture(textureId: _textureId!),
        ),
      ),
    );
  }
}
