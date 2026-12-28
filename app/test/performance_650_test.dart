import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerm_app/services/ambient_ticker.dart';
import 'package:peerm_app/services/playback_timing.dart';
import 'package:peerm_app/services/ram_audio_source.dart';

void main() {
  testWidgets('hidden clock parks and resumes once, including late listeners', (
    tester,
  ) async {
    final clock = AmbientTicker.instance;
    final binding = tester.binding;
    var ticks = 0;
    void tick(Duration _) => ticks++;
    void lateTick(Duration _) => ticks++;
    addTearDown(() {
      clock.removeListener(tick);
      clock.removeListener(lateTick);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    });
    clock.addListener(tick);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    clock.addListener(lateTick);
    await tester.pump(const Duration(seconds: 10));
    expect(ticks, 0);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump(AmbientTicker.step * 10);
    expect(ticks, 20);
    clock.removeListener(tick);
    clock.removeListener(lateTick);
  });

  testWidgets('listeners may remove each other and register during a beat', (
    tester,
  ) async {
    final clock = AmbientTicker.instance;
    final calls = <int>[];
    void next(Duration _) => calls.add(3);
    void removed(Duration _) => calls.add(2);
    void first(Duration _) {
      calls.add(1);
      clock.removeListener(first);
      clock.removeListener(removed);
      clock.addListener(next);
    }

    clock.addListener(first);
    clock.addListener(removed);
    await tester.pump(AmbientTicker.step * 2);
    clock.removeListener(next);
    expect(calls, [1, 3]);
  });

  test('closing one stalled reader leaves the other reader active', () async {
    final buffer = RamAudioBuffer(videoId: 'shared', ext: 'm4a');
    final a = RamAudioSource(buffer: buffer);
    final b = RamAudioSource(buffer: buffer);
    final cancelled = (await a.request()).stream.toList();
    final kept = (await b.request()).stream.single;
    await Future<void>.delayed(Duration.zero);
    a.close();
    expect(await cancelled.timeout(const Duration(seconds: 1)), isEmpty);
    buffer.append([7, 8, 9]);
    buffer.markComplete();
    expect(await kept, [7, 8, 9]);
    b.close();
  });

  test(
    'irregular packets preserve partial pages in memory and on disk',
    () async {
      final dir = await Directory.systemTemp.createTemp('pear_pages_');
      addTearDown(() => dir.delete(recursive: true));
      final file = File('${dir.path}/sample');
      final bytes = Uint8List.fromList(List.generate(350001, (i) => i % 251));
      final buffer = RamAudioBuffer(videoId: 'irregular', ext: 'm4a');
      buffer.append(bytes.sublist(0, 23));
      expect(buffer.toBytes(), bytes.take(23));
      buffer.append(bytes.sublist(23, 250007));
      buffer.append(bytes.sublist(250007));
      buffer.markComplete();
      expect(buffer.readSlice(131070, 9), bytes.sublist(131070, 131079));
      expect(buffer.toBytes(), bytes);
      await buffer.writeTo(file);
      expect(await file.readAsBytes(), bytes);
    },
  );

  test('startup excludes stale requests, initial offsets and seeks', () {
    final timing = PlaybackTiming(Stopwatch()..start(), 7);
    const offset = Duration(seconds: 1);
    timing.opened();
    timing.requestPlay(offset);
    expect(timing.progress(6, offset * 2), isFalse);
    expect(timing.progress(7, offset), isFalse);
    expect(timing.progress(7, offset * 2), isTrue);
    expect(timing.progress(7, offset * 3), isFalse);
    expect(timing.metrics.keys, ['openedMs', 'playMs', 'progressMs']);
    final skipped = PlaybackTiming(Stopwatch(), 8)
      ..requestPlay(Duration.zero)
      ..cancelProgress();
    expect(skipped.progress(8, offset), isFalse);
  });

  test(
    '100 track transitions preserve byte ranges and isolate mutable input',
    () async {
      for (var i = 0; i < 100; i++) {
        final buffer = RamAudioBuffer(videoId: 'track$i', ext: 'm4a');
        final bytes = List<int>.generate(65536, (j) => (i + j) & 255);
        buffer.append(bytes);
        bytes[0] = 255;
        buffer.append([42, 43, 44]);
        buffer.markComplete();
        final source = RamAudioSource(buffer: buffer);
        final first = await (await source.request(0, 65536)).stream.single;
        expect(first.first, i);
        expect(() => first[0] = 0, throwsUnsupportedError);
        expect(await (await source.request(65535, 65538)).stream.single, [
          (i - 1) & 255,
          42,
          43,
        ]);
        buffer.readSlice(0, 1)[0] = 255;
        expect(buffer.readSlice(0, 1).first, i);
        source.close();
      }
    },
  );
}
