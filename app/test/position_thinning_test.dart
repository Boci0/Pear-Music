import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:peerm_app/services/position_thinning.dart';

/// Guards the thinned position stream behind the status bar time, the Now
/// Playing pane's progress line and the mini player's fill. The engine reports
/// position about 15 times a second while playing; passing all of that on
/// redrew the window that often and kept the GPU busy (about 11 % on a
/// maximized window).
void main() {
  Future<List<Duration>> run(List<Duration> input) async {
    final source = StreamController<Duration>.broadcast();
    final seen = <Duration>[];
    final sub = positionSeconds(source.stream).listen(seen.add);
    for (final d in input) {
      source.add(d);
    }
    await Future<void>.delayed(Duration.zero);
    await sub.cancel();
    await source.close();
    return seen;
  }

  Duration ms(int v) => Duration(milliseconds: v);

  testWidgets('background checks slow only between transport events',
      (tester) async {
    final events = StreamController<int>.broadcast();
    var playing = true;
    var safe = true;
    var reads = 0;
    final clock = PlaybackPositionClock(
      events: events.stream,
      position: () => ms(++reads),
      playing: () => playing,
      canCoast: (_) => safe,
    );
    final seen = <Duration>[];
    final sub = clock.stream.listen(seen.add);
    events.add(0);
    await tester.pump();
    await tester.pump(ms(250));
    expect(reads, 2);

    clock.background = true;
    await tester.pump(ms(1999));
    expect(reads, 3);
    await tester.pump(ms(1));
    expect(reads, 4);

    // Seeking into the transition window cancels the pending two-second tick.
    safe = false;
    events.add(1);
    await tester.pump();
    expect(seen.last, ms(5));
    await tester.pump(ms(250));
    expect(reads, 6);

    playing = false;
    events.add(2);
    await tester.pump();
    await tester.pump(ms(4000));
    expect(reads, 7);

    safe = true;
    playing = true;
    events.add(3);
    await tester.pump();
    clock.background = false;
    await tester.pump();
    expect(seen.last, ms(9));
    await tester.pump(ms(250));
    expect(reads, 10);
    clock.dispose();
    await tester.pump(ms(3000));
    expect(reads, 10);
    unawaited(sub.cancel());
    unawaited(events.close());
    await tester.pump();
  });

  test('playback at 15 updates a second comes out once a second', () async {
    // Ten seconds of playback reported every ~66 ms.
    final input = [for (var t = 0; t <= 10000; t += 66) ms(t)];
    final out = await run(input);
    expect(input.length, greaterThan(150));
    // One per second, each the first report in its second.
    expect(out.map((d) => d.inSeconds), [for (var s = 0; s <= 9; s++) s]);
    for (final d in out) {
      expect(d.inMilliseconds % 1000, lessThan(66));
    }
  });

  test('seeks and new songs come through at once', () async {
    final out = await run([ms(10000), ms(10066), ms(42000), ms(41900), ms(0)]);
    expect(out, [ms(10000), ms(42000), ms(41900), ms(0)]);
  });

  test('a paused player repeating its position is silent', () async {
    final out = await run([for (var i = 0; i < 20; i++) ms(5000)]);
    expect(out, [ms(5000)]);
  });

  test('a new listener after all left starts fresh', () async {
    final source = StreamController<Duration>.broadcast();
    final thinned = positionSeconds(source.stream);
    final first = <Duration>[];
    final a = thinned.listen(first.add);
    source.add(ms(1000));
    await Future<void>.delayed(Duration.zero);
    await a.cancel();

    final second = <Duration>[];
    final b = thinned.listen(second.add);
    source.add(ms(1100));
    await Future<void>.delayed(Duration.zero);
    await b.cancel();
    await source.close();

    expect(first, [ms(1000)]);
    expect(second, [ms(1100)]);
  });
}
