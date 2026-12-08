/// mpv video player for Flutter. Android first.
///
/// ```dart
/// final player = await MpvPlayer.create(options: {'vo': 'gpu-next', 'hwdec': 'auto'});
/// await player.open('https://example.com/video.m3u8');
/// // in build(): MpvView(player: player)
/// ```
library;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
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
      }
    }
    _controller.add(e);
  }

  /// [headers] is a comma-free list like `['User-Agent: x', 'Referer: y']`.
  Future<void> open(String url, {Duration? start, bool play = true, List<String>? headers}) =>
      _methods.invokeMethod('open', {
        'id': id,
        'url': url,
        'start': start == null ? null : start.inMilliseconds / 1000,
        'play': play,
        // mpv takes this as one comma-separated option.
        'headers': headers?.join(','),
      });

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

  Future<void> dispose() async {
    _players.remove(id);
    await _controller.close();
    await _methods.invokeMethod('dispose', {'id': id});
  }
}

/// Shows the video of [player]. Uses hybrid composition so the native SurfaceView
/// is composited by Android, not copied through a Flutter texture.
class MpvView extends StatelessWidget {
  const MpvView({super.key, required this.player});
  final MpvPlayer player;

  @override
  Widget build(BuildContext context) {
    return PlatformViewLink(
      viewType: 'spyou_mpv/view',
      surfaceFactory: (context, controller) => AndroidViewSurface(
        controller: controller as AndroidViewController,
        gestureRecognizers: const <Factory<OneSequenceGestureRecognizer>>{},
        hitTestBehavior: PlatformViewHitTestBehavior.transparent,
      ),
      onCreatePlatformView: (params) {
        return PlatformViewsService.initExpensiveAndroidView(
          id: params.id,
          viewType: 'spyou_mpv/view',
          layoutDirection: TextDirection.ltr,
          creationParams: {'id': player.id},
          creationParamsCodec: const StandardMessageCodec(),
          onFocus: () => params.onFocusChanged(true),
        )
          ..addOnPlatformViewCreatedListener(params.onPlatformViewCreated)
          ..create();
      },
    );
  }
}
