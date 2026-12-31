import 'dart:typed_data';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerm_app/models/song.dart';
import 'package:peerm_app/services/android_playback_meter.dart';
import 'package:peerm_app/services/loudness_meter.dart';
import 'package:peerm_app/services/loudness_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const hz = 24000;
  const channels = 2;
  // Two seconds of silence, eight seconds of changing audio, three seconds
  // of silence. The final level and both edges must match the file meter.
  final pcm = Int16List(hz * channels * 13);
  for (var i = 2 * hz; i < 10 * hz; i++) {
    final gain = i < 6 * hz ? 3500 : 8000;
    final v = (gain * math.sin(2 * math.pi * 330 * i / hz)).round();
    pcm[2 * i] = v;
    pcm[2 * i + 1] = v;
  }
  final bytes = pcm.buffer.asUint8List();
  final reference = LoudnessMeter.analyzeSamples(
    pcm.map((x) => x / 32768.0).toList(),
    channels: channels,
    sampleRate: hz,
  )!;

  test(
    'playback PCM preserves loudness, music edges and onsets across chunks',
    () {
      final meter = PlaybackPcmMeter(hz, channels);
      double? running;
      for (int offset = 0; offset < bytes.length; offset += 4100) {
        final end = math.min(offset + 4100, bytes.length);
        running =
            meter.add(Uint8List.sublistView(bytes, offset, end)) ?? running;
      }
      expect(running, isNotNull);
      final actual = meter.finish()!;
      expect(actual.lufs, closeTo(reference.lufs, 1e-9));
      expect(actual.musicStart, reference.musicStart);
      expect(actual.musicEnd, reference.musicEnd);
      expect(actual.musicStart, closeTo(2, 0.1));
      expect(actual.musicEnd, closeTo(10, 0.2));
      expect(actual.onsetsMs, reference.onsetsMs);
      expect(actual.length, 13);
    },
  );

  test(
    'digital silence has no normalization gain or fabricated boundaries',
    () {
      final meter = PlaybackPcmMeter(hz, channels);
      expect(meter.add(Uint8List(hz * 4 * 10)), isNull);
      expect(meter.finish(), isNull);
      expect(() => meter.add(Uint8List(3)), throwsFormatException);
    },
  );

  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const control = MethodChannel('com.ryanheise.just_audio.methods');
  const codec = StandardMethodCodec();
  final song = Song(
    id: 'pcm',
    title: 'fixture',
    fileName: 'pcm.wav',
    size: bytes.length,
    checksum: 'test',
    sourceDeviceId: 'test',
    addedAt: DateTime(2026),
  );
  late AndroidPlaybackMeter bridge;
  String? id;
  setUp(() {
    LoudnessService.resetForTesting();
    bridge = AndroidPlaybackMeter();
    messenger.setMockMethodCallHandler(control, (call) async {
      expect(call.method, 'pearPrepareMeter');
      id = call.arguments as String?;
      return null;
    });
  });
  tearDown(() async {
    bridge.dispose();
    messenger.setMockMethodCallHandler(control, null);
    await LoudnessService.saveNowForTesting();
    LoudnessService.resetForTesting();
  });
  Future<void> send(String? key, String kind, [Uint8List? data]) async {
    await messenger.handlePlatformMessage(
      'peerm/playback_pcm',
      codec.encodeMethodCall(MethodCall(kind, [key, hz, channels, data])),
      (_) {},
    );
  }

  Future<void> until(bool Function() ready) async {
    for (var i = 0; i < 500 && !ready(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(ready(), isTrue);
  }

  test(
    'worker gives a running level, caches only a completed track and skips a replay',
    () async {
      final levels = <double>[];
      await bridge.prepare(song, levels.add, () => const Duration(seconds: 13));
      expect(id, isNotNull);
      for (var i = 0; i < 13; i++) {
        await send(
          id,
          'pcm',
          Uint8List.sublistView(bytes, i * hz * 4, (i + 1) * hz * 4),
        );
        await until(() => bridge.frames == (i + 1) * hz);
      }
      expect(levels.single, closeTo(reference.lufs, 0.25));
      expect(LoudnessService.isMeasured(song), isFalse);
      await send(id, 'end');
      await until(() => LoudnessService.isMeasured(song));
      final saved = LoudnessService.spanFor(song)!;
      expect(saved.musicEnd, reference.musicEnd);
      expect(saved.musicStart, reference.musicStart);
      expect(saved.lufs, closeTo(reference.lufs, 1e-9));
      expect(
        LoudnessService.gainFor(song),
        LoudnessService.gainForLufs(reference.lufs),
      );
      await bridge.prepare(song, levels.add, () => null);
      expect(id, isNull);
    },
  );

  test('seek and stale messages never commit a partial span', () async {
    await bridge.prepare(song, (_) => fail('partial level'), () => null);
    final stale = id;
    await send(stale, 'pcm', Uint8List.sublistView(bytes, 0, 4 * hz * 4));
    await until(() => bridge.frames == 4 * hz);
    await send(stale, 'abort');
    await bridge.prepare(song, (_) => fail('stale level'), () => null);
    await send(stale, 'pcm', bytes);
    await send(stale, 'end');
    expect(bridge.frames, 0);
    expect(LoudnessService.isMeasured(song), isFalse);
  });
}
