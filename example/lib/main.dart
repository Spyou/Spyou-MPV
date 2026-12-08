import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:spyou_mpv/spyou_mpv.dart';

void main() => runApp(const MaterialApp(home: Harness()));

/// Test harness for comparing the same clip across mpv settings on one device.
/// Pick vo + hwdec, tap Load, and watch the stats line (dropped frames, decoder).
class Harness extends StatefulWidget {
  const Harness({super.key});
  @override
  State<Harness> createState() => _HarnessState();
}

class _HarnessState extends State<Harness> {
  final _url = TextEditingController(text: 'https://test-streams.mux.dev/x36xhzz/x36xhzz.m3u8');
  String _vo = 'gpu-next';
  // iOS wants VideoToolbox; 'auto' there falls back to software decode.
  String _hwdec = defaultTargetPlatform == TargetPlatform.iOS ? 'videotoolbox' : 'auto';
  MpvPlayer? _p;
  String _stats = '';
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    // `flutter run --dart-define=AUTOLOAD=true` loads on start, for scripted runs.
    if (const bool.fromEnvironment('AUTOLOAD')) WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  Future<void> _load() async {
    _timer?.cancel();
    await _p?.dispose();
    setState(() => _p = null);
    final p = await MpvPlayer.create(options: {'vo': _vo, 'hwdec': _hwdec, 'pip': 'true'});
    setState(() => _p = p);
    await p.setAutoPip(true);
    await p.open(_url.text.trim());
    // `--dart-define=AUTOLOSS=true`: pretend the GPU is lost 10 s in, to check the rebuild.
    if (const bool.fromEnvironment('AUTOLOSS')) Timer(const Duration(seconds: 10), p.debugGpuLoss);
    _timer = Timer.periodic(const Duration(seconds: 1), (_) async {
      final drops = await p.getProperty('frame-drop-count');
      final delayed = await p.getProperty('vo-delayed-frame-count');
      final fps = await p.getProperty('estimated-vf-fps');
      if (!mounted) return;
      setState(() => _stats =
          'vo=$_vo hwdec=$_hwdec -> ${p.hwdecCurrent}  ${p.videoCodec}  ${p.videoWidth}x${p.videoHeight}\n'
          'pos=${p.position.inSeconds}s  dropped=$drops  vo-delayed=$delayed  fps=$fps');
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    _p?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = _p;
    return Scaffold(
      appBar: AppBar(title: const Text('spyou_mpv harness')),
      body: Column(children: [
        AspectRatio(
          aspectRatio: 16 / 9,
          child: ColoredBox(color: Colors.black, child: p == null ? null : MpvView(player: p)),
        ),
        Padding(
          padding: const EdgeInsets.all(8),
          child: Text(_stats, style: const TextStyle(fontFamily: 'monospace', fontSize: 12)),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8),
          child: TextField(controller: _url, decoration: const InputDecoration(labelText: 'URL or /sdcard path')),
        ),
        Wrap(alignment: WrapAlignment.spaceEvenly, crossAxisAlignment: WrapCrossAlignment.center, children: [
          DropdownButton<String>(
            value: _vo,
            items: const ['gpu-next', 'gpu'].map((e) => DropdownMenuItem(value: e, child: Text('vo $e'))).toList(),
            onChanged: (v) => setState(() => _vo = v!),
          ),
          DropdownButton<String>(
            value: _hwdec,
            items: (defaultTargetPlatform == TargetPlatform.iOS
                    ? const ['videotoolbox', 'videotoolbox-copy', 'auto', 'no']
                    : const ['auto', 'auto-safe', 'mediacodec', 'mediacodec-copy', 'no'])
                .map((e) => DropdownMenuItem(value: e, child: Text('hwdec $e')))
                .toList(),
            onChanged: (v) => setState(() => _hwdec = v!),
          ),
          FilledButton(onPressed: _load, child: const Text('Load')),
        ]),
        Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: [
          IconButton(onPressed: () => p?.play(), icon: const Icon(Icons.play_arrow)),
          IconButton(onPressed: () => p?.pause(), icon: const Icon(Icons.pause)),
          IconButton(onPressed: () => p?.startPip(), icon: const Icon(Icons.picture_in_picture_alt)),
          IconButton(onPressed: () => p?.debugGpuLoss(), icon: const Icon(Icons.memory)),
          IconButton(
            onPressed: () => p?.seek(p.position + const Duration(seconds: 10)),
            icon: const Icon(Icons.forward_10),
          ),
        ]),
      ]),
    );
  }
}
