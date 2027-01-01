import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:peerm_app/models/song.dart';
import 'package:peerm_app/services/library_service.dart';
import 'package:peerm_app/services/lyrics_display.dart';
import 'package:peerm_app/services/lyrics_service.dart';
import 'package:peerm_app/services/player_service.dart';
import 'package:peerm_app/widgets/player/lyrics_view.dart';
import 'package:peerm_app/widgets/player/lyric_sync_sheet.dart';
import 'package:peerm_app/widgets/player/player_preview.dart';

/// An engine parked at [position_] whose position stream a test drives.
class _FakePlayer extends AudioPlayer {
  _FakePlayer() : super(handleAudioSessionActivation: false);

  Duration position_ = Duration.zero;
  final StreamController<Duration> positions = StreamController.broadcast();

  @override
  Duration get position => position_;

  @override
  Duration? get duration => const Duration(minutes: 3);

  bool running = false;
  @override
  bool get playing => running;

  @override
  Stream<Duration> createPositionStream({
    int steps = 800,
    Duration minPeriod = const Duration(milliseconds: 200),
    Duration maxPeriod = const Duration(milliseconds: 200),
  }) => positions.stream;
}

void main() {
  final song = Song(
    id: 'lyrics_view_song',
    title: 'Line Song - Tester',
    fileName: 'line.m4a',
    size: 1,
    checksum: 'x',
    addedAt: DateTime(2026, 9, 29),
  );
  const lrc = '''
[00:00.00] Line one
[00:05.00] Line <00:05.00>two <00:06.00>has <00:07.00>words
[00:10.00] Line three
''';

  setUp(() => LyricsService.setLyricsForTesting(song.id, lrc));
  tearDown(LyricsService.clearMemoryCache);

  Future<_FakePlayer> pumpLyrics(
    WidgetTester tester, {
    Duration at = const Duration(seconds: 6, milliseconds: 500),
    double bottomInset = 0,
    bool scrolling = false,
    bool onBrightArt = false,
  }) async {
    final engine = _FakePlayer()..position_ = at;
    final player = PlayerService(LibraryService(), player: engine);
    await tester.pumpWidget(
      MaterialApp(
        home: Center(
          child: SizedBox(
            width: 320,
            height: 320,
            child: LyricsView(
              song: song,
              player: player,
              size: 320,
              bottomInset: bottomInset,
              scrolling: scrolling,
              onBrightArt: onBrightArt,
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    return engine;
  }

  for (final platform in [TargetPlatform.android, TargetPlatform.windows]) {
    testWidgets('Lyrics options help and sections on $platform', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = platform == TargetPlatform.android
          ? const Size(360, 740)
          : const Size(1280, 800);
      addTearDown(tester.view.reset);
      final player = PlayerService(LibraryService(), player: _FakePlayer());
      await tester.pumpWidget(
        PlayerPreview(
          lyrics: true,
          queue: false,
          lines: const ['Sample line'],
          child: MaterialApp(
            theme: ThemeData.dark().copyWith(platform: platform),
            home: Builder(
              builder: (context) => Scaffold(
                body: TextButton(
                  onPressed: () =>
                      showLyricSyncSheet(context, player: player, song: song),
                  child: const Text('Open'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text('Whole song'), findsNothing);
      expect(find.text('Colour'), findsNothing);
      expect(find.byKey(const ValueKey('help_Colour')), findsNothing);
      expect(find.text('Text size'), findsOneWidget);
      final help = find.byKey(const ValueKey('help_Word glow'));
      await tester.tap(help);
      await tester.pump();
      expect(find.textContaining('Words light up'), findsOneWidget);
      await tester.tap(help);
      await tester.pump();
      expect(find.textContaining('Words light up'), findsNothing);
      await tester.tap(find.text('Timing'));
      await tester.pumpAndSettle();
      expect(find.text('Whole song'), findsOneWidget);
      expect(find.text('Text size'), findsNothing);
      await tester.tap(find.text('Sources'));
      await tester.pumpAndSettle();
      expect(find.text('Report timing'), findsOneWidget);
      expect(find.byType(TextField), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('lyrics_options_close')));
      await tester.pumpAndSettle();
    });
  }

  testWidgets('manual browsing can return to the current line', (tester) async {
    await pumpLyrics(tester, scrolling: true);
    await tester.drag(find.byType(LyricsView), const Offset(0, -90));
    await tester.pump();
    await tester.tap(find.text('Current line'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('Current line'), findsNothing);
    expect(
      tester.getCenter(find.text('Line two has words')).dy,
      closeTo(tester.getCenter(find.byType(LyricsView)).dy, 3),
    );
  });

  testWidgets('scrolling lyrics list every line around the sung one', (
    tester,
  ) async {
    await pumpLyrics(tester, scrolling: true);
    expect(find.text('Line one'), findsOneWidget);
    expect(find.text('Line two has words'), findsOneWidget);
    expect(find.text('Line three'), findsOneWidget);
    // The sung line lights up word by word; the others are plain and dimmer,
    // lines already sung more than the ones to come.
    expect(
      tester.widget<Text>(find.text('Line two has words')).textSpan,
      isNotNull,
    );
    double alpha(String line) => tester
        .widget<AnimatedDefaultTextStyle>(
          find.ancestor(
            of: find.text(line),
            matching: find.byType(AnimatedDefaultTextStyle),
          ),
        )
        .style
        .color!
        .a;
    final before = alpha('Line one');
    final after = alpha('Line three');
    expect(before, lessThan(after));
    expect(after, lessThan(1));
  });

  testWidgets('a line keeps its layout when it becomes the sung one', (
    tester,
  ) async {
    // Changing the font size mid-change re-broke the words onto new lines
    // ("rearranging mid transition"); the line is only scaled and lit now.
    final engine = await pumpLyrics(tester, scrolling: true);
    final before = tester.getSize(find.text('Line three'));
    engine.position_ = const Duration(seconds: 11);
    engine.positions.add(const Duration(seconds: 11));
    await tester.pump();
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 100));
      expect(tester.getSize(find.text('Line three')), before);
    }
    expect(
      tester.widget<Text>(find.text('Line three')).textSpan,
      isNotNull,
      reason: 'it is the sung line now',
    );
  });

  testWidgets('the sung line has the same room above and below', (
    tester,
  ) async {
    // The other lines shrank from their top, so all the room they freed sat
    // under them: the line after the sung one ended up too close to it.
    await pumpLyrics(tester, scrolling: true);
    await tester.pump(const Duration(seconds: 1));
    final above = tester.getRect(find.text('Line one'));
    final sung = tester.getRect(find.text('Line two has words'));
    final below = tester.getRect(find.text('Line three'));
    final gapAbove = sung.top - above.bottom;
    final gapBelow = below.top - sung.bottom;
    expect(gapBelow, greaterThan(8));
    expect((gapAbove - gapBelow).abs(), lessThan(2));
  });

  testWidgets('the sung line sits in the middle of the panel', (tester) async {
    await pumpLyrics(tester, scrolling: true);
    await tester.pump(const Duration(seconds: 1));
    final panel = tester.getRect(find.byType(LyricsView));
    final sung = tester.getRect(find.text('Line two has words'));
    expect((sung.center.dy - panel.center.dy).abs(), lessThan(2));
  });

  testWidgets('word timing tags are read, not shown', (tester) async {
    await pumpLyrics(tester);
    expect(find.text('Line two has words'), findsOneWidget);
    expect(find.textContaining('<00:'), findsNothing);
  });

  testWidgets('"Off" draws no frames while nothing is animating', (
    tester,
  ) async {
    LyricsDisplay.wordGlow.value = WordGlowMode.off;
    addTearDown(() => LyricsDisplay.wordGlow.value = WordGlowMode.estimated);
    await pumpLyrics(tester, at: const Duration(seconds: 11));
    final text = tester.widget<Text>(find.text('Line three'));
    expect(text.textSpan, isNull, reason: 'plain text, no per-word pieces');
    await tester.pump(const Duration(milliseconds: 100));
    expect(
      tester.binding.hasScheduledFrame,
      isFalse,
      reason: 'nothing is animating, so no frames are drawn',
    );
  });

  testWidgets('a sweeping line keeps drawing frames', (tester) async {
    await pumpLyrics(tester);
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.binding.hasScheduledFrame, isTrue);
  });

  testWidgets('lyrics rest while their page slides away', (tester) async {
    final engine = _FakePlayer()..position_ = const Duration(seconds: 6);
    final player = PlayerService(LibraryService(), player: engine);
    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(navigatorKey: navigator, home: const SizedBox()),
    );
    navigator.currentState!.push(
      MaterialPageRoute<void>(
        builder: (_) => Scaffold(
          body: LyricsView(
            song: song,
            player: player,
            size: 320,
            scrolling: true,
          ),
        ),
      ),
    );
    // The sweep never lets the page settle, so wait out the slide in by time.
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(tester.widget<Text>(find.text('Line three')).textSpan, isNull);

    navigator.currentState!.pop();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    engine.position_ = const Duration(seconds: 11);
    engine.positions.add(const Duration(seconds: 11));
    await tester.pump(const Duration(milliseconds: 50));
    expect(
      tester.widget<Text>(find.text('Line three')).textSpan,
      isNull,
      reason: 'the sung line stays put while the page leaves',
    );
  });

  testWidgets('a line without word timing falls back to estimated word by '
      'word', (tester) async {
    await pumpLyrics(tester, at: const Duration(seconds: 11));
    final rich =
        tester.widget<Text>(find.text('Line three')).textSpan! as TextSpan;
    expect(rich.children, isNotEmpty);
  });

  testWidgets('"Off" lights even a word-timed line all at once', (
    tester,
  ) async {
    LyricsDisplay.wordGlow.value = WordGlowMode.off;
    addTearDown(() => LyricsDisplay.wordGlow.value = WordGlowMode.estimated);
    await pumpLyrics(tester);
    expect(
      tester.widget<Text>(find.text('Line two has words')).textSpan,
      isNull,
    );
  });

  testWidgets('with black text the sung words light up in colour', (
    tester,
  ) async {
    await pumpLyrics(tester, onBrightArt: true);
    final rich =
        tester.widget<Text>(find.text('Line two has words')).textSpan!
            as TextSpan;
    final sung = rich.children!.first.style!;
    final upcoming = rich.children!.last.style!;
    expect(sung.color, isNot(const Color(0xFF141416)));
    expect(sung.shadows, isNotEmpty);
    expect(upcoming.shadows, isNull);
  });

  testWidgets(
    'the audio clock crosses line and word boundaries between stream events',
    (tester) async {
      final engine = await pumpLyrics(
        tester,
        at: const Duration(milliseconds: 4990),
      );
      engine.running = true;
      engine.position_ = const Duration(milliseconds: 5010);
      await tester.pump(const Duration(milliseconds: 20));
      await tester.pump(const Duration(milliseconds: 160));
      String lit() =>
          ((tester.widget<Text>(find.text('Line two has words')).textSpan!
                          as TextSpan)
                      .children!
                      .first
                  as TextSpan)
              .text!;
      expect(lit(), 'Line two ');
      engine.position_ = const Duration(seconds: 6);
      await tester.pump(const Duration(milliseconds: 20));
      expect(lit(), 'Line two has ');
      await tester.pump(const Duration(seconds: 2));
      expect(lit(), 'Line two has ');
      engine.position_ = const Duration(milliseconds: 5500);
      await tester.pump(const Duration(milliseconds: 20));
      expect(lit(), 'Line two ');
    },
  );

  testWidgets('the words light up as they are sung', (tester) async {
    final engine = await pumpLyrics(
      tester,
      at: const Duration(milliseconds: 5999),
    );
    String lit() =>
        ((tester.widget<Text>(find.text('Line two has words')).textSpan!
                        as TextSpan)
                    .children!
                    .first
                as TextSpan)
            .text!;
    expect(lit(), 'Line two ');
    engine.position_ = const Duration(seconds: 6);
    engine.positions.add(engine.position_);
    await tester.pump();
    await tester.pump();
    expect(lit(), 'Line two has ');
    LyricsDisplay.glowDelayMs.value = 100;
    addTearDown(() => LyricsDisplay.glowDelayMs.value = 0);
    await tester.pump();
    expect(lit(), 'Line two ');
  });

  testWidgets(
    'the line sits at the card centre with or without the visualizer',
    (tester) async {
      await pumpLyrics(tester, at: const Duration(seconds: 11));
      final centre = tester.getCenter(find.byType(LyricsView)).dy;
      expect(tester.getCenter(find.text('Line three')).dy, closeTo(centre, 2));

      await pumpLyrics(
        tester,
        at: const Duration(seconds: 11),
        bottomInset: 108,
      );
      expect(tester.getCenter(find.text('Line three')).dy, closeTo(centre, 2));
    },
  );

  testWidgets('a long line shrinks to stay clear of the bars', (tester) async {
    LyricsService.setLyricsForTesting(
      song.id,
      '[00:00.00] ${List.filled(30, 'many words').join(' ')}',
    );
    await pumpLyrics(tester, at: const Duration(seconds: 1), bottomInset: 108);
    final card = tester.getRect(find.byType(LyricsView));
    final line = tester.getRect(find.byType(RichText).last);
    expect(line.bottom, lessThanOrEqualTo(card.bottom - 108 + 1));
    expect(line.top, greaterThanOrEqualTo(card.top + 108 - 1));
  });
}
