// Sounds of the phone agent: the chime before a message, the Vietnamese voice (the phone's own text-to-speech,
// "vi-VN"), and the parents' voice clips. Everything plays as an alarm-like "assistant" sound at a raised
// volume and takes audio focus, so YouTube or a game pauses meanwhile (as on the computers).
import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:kt_device/kt_device.dart';
import 'package:path_provider/path_provider.dart';

const loudVolume = 0.85;

Uint8List wav(List<(int, int)> tones, {double amp = 0.55, int rate = 22050}) {
  final pcm = BytesBuilder();
  for (final (f, ms) in tones) {
    final n = rate * ms ~/ 1000;
    for (var i = 0; i < n; i++) {
      final env = [1.0, i / 300, (n - i) / 900].reduce(min);
      final v = f == 0 ? 0 : (amp * 32767 * env * sin(2 * pi * f * i / rate)).round();
      pcm.add([v & 0xff, (v >> 8) & 0xff]);
    }
  }
  final data = pcm.toBytes();
  final h = ByteData(44);
  void s(int o, String t) => t.codeUnits.asMap().forEach((i, c) => h.setUint8(o + i, c));
  s(0, 'RIFF');
  h.setUint32(4, 36 + data.length, Endian.little);
  s(8, 'WAVEfmt ');
  h.setUint32(16, 16, Endian.little);
  h.setUint16(20, 1, Endian.little);
  h.setUint16(22, 1, Endian.little);
  h.setUint32(24, rate, Endian.little);
  h.setUint32(28, rate * 2, Endian.little);
  h.setUint16(32, 2, Endian.little);
  h.setUint16(34, 16, Endian.little);
  s(36, 'data');
  h.setUint32(40, data.length, Endian.little);
  return Uint8List.fromList([...h.buffer.asUint8List(), ...data]);
}

class Sound {
  final _tts = FlutterTts();
  final _player = AudioPlayer();
  String? _chime;
  bool _ready = false;

  Future<void> _init() async {
    if (_ready) return;
    _ready = true;
    final dir = (await getApplicationSupportDirectory()).path;
    _chime = '$dir/chime.wav';
    if (!File(_chime!).existsSync()) await File(_chime!).writeAsBytes(wav([(880, 180), (0, 40), (1175, 260)]));
    await _tts.awaitSpeakCompletion(true);
    await _tts.setLanguage('vi-VN');
    await _tts.setSpeechRate(Platform.isIOS ? 0.45 : 0.5);
    if (Platform.isIOS) {
      await _tts.setIosAudioCategory(IosTextToSpeechAudioCategory.playback, [
        IosTextToSpeechAudioCategoryOptions.duckOthers,
        IosTextToSpeechAudioCategoryOptions.interruptSpokenAudioAndMixWithOthers,
      ]);
    }
    await _player.setAudioContext(
      AudioContext(
        android: const AudioContextAndroid(
          usageType: AndroidUsageType.assistant,
          contentType: AndroidContentType.speech,
          audioFocus: AndroidAudioFocus.none,
        ),
        iOS: AudioContextIOS(category: AVAudioSessionCategory.playback, options: const {AVAudioSessionOptions.duckOthers}),
      ),
    );
  }

  Future<void> _file(String path) async {
    final done = Completer<void>();
    final sub = _player.onPlayerComplete.listen((_) => done.isCompleted ? null : done.complete());
    try {
      await _player.play(DeviceFileSource(path));
      await done.future.timeout(const Duration(minutes: 3), onTimeout: () {});
    } finally {
      await sub.cancel();
    }
  }

  /// Chime, then a voice clip (WAV file) or the text read aloud; `times` rounds, 1.5 s apart.
  Future<void> announce({String? text, String? clip, int times = 1}) async {
    await _init();
    final vol = await KtDevice.volume();
    await KtDevice.focus(true);
    if (vol != null && vol < loudVolume) await KtDevice.setVolume(loudVolume);
    try {
      for (var i = 0; i < times; i++) {
        if (i > 0) await Future.delayed(const Duration(milliseconds: 1500));
        await _file(_chime!);
        if (clip != null) {
          await _file(clip);
        } else if (text != null && text.isNotEmpty) {
          await _tts.speak(text);
        }
      }
    } finally {
      if (vol != null && vol < loudVolume) await KtDevice.setVolume(vol);
      await KtDevice.focus(false);
    }
  }

  Future<void> stop() async {
    await _tts.stop();
    await _player.stop();
  }
}
