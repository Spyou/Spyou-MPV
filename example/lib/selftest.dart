import 'dart:async';

import 'package:flutter/material.dart';
import 'package:spyou_mpv/spyou_mpv.dart';

// Scripted check of what an app needs from the plugin: headers, HLS, tracks,
// audio switching and external subtitles. Results go to the log as [SELFTEST].
// Run: flutter run -t lib/selftest.dart --dart-define=BASE=http://127.0.0.1:8099
const _base = String.fromEnvironment('BASE', defaultValue: 'http://127.0.0.1:8099');
const _headers = ['X-Zang: ok'];

void main() => runApp(const MaterialApp(home: _Test()));

class _Test extends StatefulWidget {
  const _Test();
  @override
  State<_Test> createState() => _TestState();
}

class _TestState extends State<_Test> {
  MpvPlayer? _p;
  final _log = <String>[];

  void _say(String s) {
    debugPrint('[SELFTEST] $s');
    if (mounted) setState(() => _log.add(s));
  }

  @override
  void initState() {
    super.initState();
    unawaited(_run());
  }

  Future<void> _wait(bool Function() ok, {int secs = 15}) async {
    for (var i = 0; i < secs * 10 && !ok(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }

  Future<void> _run() async {
    final p = await MpvPlayer.create(options: {'vo': 'gpu-next', 'hwdec': 'auto'});
    setState(() => _p = p);
    await Future<void>.delayed(const Duration(seconds: 1));

    // 1. Header-locked server: without the header it must fail, with it must play.
    await p.open('$_base/two_audio.mp4');
    await Future<void>.delayed(const Duration(seconds: 4));
    _say('no-header open: duration=${p.duration.inSeconds}s width=${p.videoWidth} (expect 0 / 0)');

    await p.open('$_base/two_audio.mp4', headers: _headers);
    await _wait(() => p.duration > Duration.zero);
    _say('headers open: duration=${p.duration.inSeconds}s width=${p.videoWidth} (expect 30 / 1280)');

    // 2. Tracks + audio switching.
    await _wait(() => p.tracks.where((t) => t.type == 'audio').length >= 2);
    final audio = p.tracks.where((t) => t.type == 'audio').toList();
    _say('audio tracks: ${audio.map((t) => '${t.id}:${t.lang}:${t.title}:sel=${t.selected}').join(' | ')} (expect 2)');
    if (audio.length >= 2) {
      final other = audio.firstWhere((t) => !t.selected);
      await p.setProperty('aid', '${other.id}');
      await Future<void>.delayed(const Duration(seconds: 1));
      final now = p.tracks.where((t) => t.type == 'audio' && t.selected).map((t) => t.id).toList();
      _say('after switch to ${other.id}: selected=$now (expect [${other.id}])');
    }

    // 3. External subtitle (header-locked url).
    await p.addSubtitle('$_base/sub.vtt', title: 'Test', lang: 'en');
    await _wait(() => p.tracks.any((t) => t.type == 'sub'), secs: 8);
    final subs = p.tracks.where((t) => t.type == 'sub').toList();
    _say('sub tracks: ${subs.map((t) => '${t.id}:${t.title}:ext=${t.external}:sel=${t.selected}').join(' | ')} (expect 1 external)');
    await p.seek(const Duration(seconds: 3));
    await Future<void>.delayed(const Duration(seconds: 2));
    _say('sub text at 3s: "${p.subtitleText}" (expect HELLO SUBTITLE)');

    // 4. HLS with headers (playlist + segments both need the header).
    await p.open('$_base/hls/index.m3u8', headers: _headers);
    await _wait(() => p.duration > Duration.zero);
    _say('hls open: duration=${p.duration.inSeconds}s width=${p.videoWidth} (expect ~30 / 1280)');
    await Future<void>.delayed(const Duration(seconds: 3));
    _say('hls playing: pos=${p.position.inSeconds}s paused=${p.paused}');
    await p.seek(const Duration(seconds: 12));
    await Future<void>.delayed(const Duration(seconds: 3));
    _say('hls after seek: pos=${p.position.inSeconds}s (expect >=12)');
    _say('DONE');
  }

  @override
  void dispose() {
    _p?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = _p;
    return Scaffold(
      body: Column(children: [
        AspectRatio(aspectRatio: 16 / 9, child: ColoredBox(color: Colors.black, child: p == null ? null : MpvView(player: p))),
        Expanded(child: ListView(children: [for (final l in _log) Text(l, style: const TextStyle(fontSize: 11))])),
      ]),
    );
  }
}
