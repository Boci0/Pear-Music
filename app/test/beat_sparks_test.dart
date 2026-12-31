import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:peerm_app/models/song.dart';
import 'package:peerm_app/services/artwork_palette.dart';
import 'package:peerm_app/services/player_service.dart';
import 'package:peerm_app/services/visualizer_feed.dart';
import 'package:peerm_app/services/window_focus.dart';
import 'package:peerm_app/theme/glass.dart';
import 'package:peerm_app/widgets/beat_sparks.dart';

class _FakePlayer extends ChangeNotifier implements PlayerService {
  @override
  bool get switchingLocalTrack => false;

  _FakePlayer({bool playing = true, Song? song})
    : _isPlaying = playing,
      _currentSong = song;

  bool _isPlaying;
  Song? _currentSong;
  final _pos = StreamController<Duration>.broadcast();

  @override
  bool get playing => _isPlaying;

  set playing(bool value) {
    if (_isPlaying == value) return;
    _isPlaying = value;
    notifyListeners();
  }

  @override
  Song? get currentSong => _currentSong;

  void setCurrentSong(Song? value) {
    if (_currentSong == value) return;
    _currentSong = value;
    notifyListeners();
  }

  @override
  Duration? get position => Duration.zero;

  @override
  Stream<Duration> get positionStream => _pos.stream;

  @override
  void dispose() {
    _pos.close();
    super.dispose();
  }

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  void mockWindowsVisualizerChannels() {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final name in [
      'system_audio_visualizer/methods',
      'system_audio_visualizer/fft',
    ]) {
      messenger.setMockMethodCallHandler(
        MethodChannel(name),
        (_) async => null,
      );
    }
  }

  test('a kick jumps the level and it falls away', () {
    final e = BeatEnvelope();
    for (var i = 0; i < 60; i++) {
      e.step(0.2, 1);
    }
    expect(e.level, 0, reason: 'steady bass sets off nothing');
    final hit = e.step(0.6, 1);
    expect(hit, greaterThan(0.8));
    for (var i = 0; i < 45; i++) {
      e.step(0.2, 1);
    }
    expect(e.level, 0);
  });

  test('the first sample after a reset is not a hit', () {
    final e = BeatEnvelope();
    expect(e.step(0.8, 1), 0);
    expect(e.hit, isFalse);
    e.reset();
    expect(e.step(0.8, 1), 0);
  });

  testWidgets('halftone reacts to kicks and only while switched on', (
    tester,
  ) async {
    mockWindowsVisualizerChannels();
    final feed = VisualizerFeed.instance;
    final player = _FakePlayer();
    addTearDown(() {
      feed.debugSetNativeFft(false);
      feed.targetBins.fillRange(0, feed.targetBins.length, 0);
      player.dispose();
    });

    void bass(double v) => feed.targetBins.fillRange(0, 3, v);
    int sparks() =>
        (tester.state(find.byType(BeatSparks)) as dynamic).debugSparkCount
            as int;
    Future<void> pump(int n) async {
      for (var i = 0; i < n; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
    }

    Future<void> mount(bool on) =>
        tester.pumpWidget(BeatSparks(enabled: on, player: player));

    feed.debugSetNativeFft(true);

    await mount(false);
    bass(0.9);
    await pump(2);
    expect(sparks(), 0, reason: 'off: no beat boost');

    await mount(true);
    bass(0.1);
    await pump(40);
    expect(sparks(), 0, reason: 'steady bass: no beat onset boost');

    bass(0.9);
    await pump(2);
    expect(sparks(), inInclusiveRange(1, 3), reason: 'kick boosts halftone');

    bass(0.1);
    await pump(60);
    expect(sparks(), 0, reason: 'beat boost decays cleanly');

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a rise in high bands triggers treble channel boost', (
    tester,
  ) async {
    mockWindowsVisualizerChannels();
    final feed = VisualizerFeed.instance;
    final player = _FakePlayer();
    addTearDown(() {
      feed.debugSetNativeFft(false);
      feed.targetBins.fillRange(0, feed.targetBins.length, 0);
      player.dispose();
    });

    int sparks() =>
        (tester.state(find.byType(BeatSparks)) as dynamic).debugSparkCount
            as int;
    Future<void> pump(int n) async {
      for (var i = 0; i < n; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
    }

    feed.debugSetNativeFft(true);

    await tester.pumpWidget(BeatSparks(enabled: true, player: player));
    feed.targetBins.fillRange(0, feed.targetBins.length, 0.1);
    await pump(40);
    expect(sparks(), 0, reason: 'steady spectrum: no onset boost');

    feed.targetBins.fillRange(14, 20, 0.9);
    await pump(2);
    expect(sparks(), greaterThan(0), reason: 'high-band rise triggers boost');

    feed.targetBins.fillRange(14, 20, 0.1);
    await pump(60);
    expect(sparks(), 0, reason: 'boost decays cleanly');

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'resumes painting after startup pause and focus loss without widget rebuild',
    (tester) async {
      mockWindowsVisualizerChannels();
      final feed = VisualizerFeed.instance;
      final player = _FakePlayer(playing: false);
      addTearDown(() {
        WindowFocus.focused.value = true;
        feed.debugSetNativeFft(false);
        feed.targetBins.fillRange(0, feed.targetBins.length, 0);
        player.dispose();
      });

      dynamic state() => tester.state(find.byType(BeatSparks));
      Future<void> pump(int n) async {
        for (var i = 0; i < n; i++) {
          await tester.pump(const Duration(milliseconds: 16));
        }
      }

      // Mount while paused and before native FFT arrives (initial paint skips).
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: BeatSparks(enabled: true, player: player)),
        ),
      );
      expect(state().debugRunning, isFalse);
      expect(state().debugPaintCount, 0);

      // Start playback and deliver FFT WITHOUT rebuilding BeatSparks.
      feed.targetBins.fillRange(0, 12, 0.55);
      feed.debugSetNativeFft(true);
      player.playing = true;
      await pump(10);

      expect(state().debugRunning, isTrue);
      expect(
        state().debugActivity as double,
        greaterThan(0.2),
        reason: 'sustained music drives halftone even without sharp kicks',
      );
      final paintsAfterResume = state().debugPaintCount as int;
      expect(
        paintsAfterResume,
        greaterThan(0),
        reason: 'painter must read live active state without a widget rebuild',
      );

      // Lose window focus, force a rebuild while unfocused, then regain focus
      // without rebuilding BeatSparks.
      WindowFocus.focused.value = false;
      await pump(2);
      expect(state().debugRunning, isFalse);
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(useMaterial3: true),
          home: Scaffold(body: BeatSparks(enabled: true, player: player)),
        ),
      );
      final paintsWhileUnfocused = state().debugPaintCount as int;

      WindowFocus.focused.value = true;
      await pump(10);
      expect(state().debugRunning, isTrue);
      expect(
        state().debugPaintCount as int,
        greaterThan(paintsWhileUnfocused),
        reason: 'regaining focus resumes painting without waiting for rebuild',
      );

      // Silence settles cleanly back to 0 activity.
      feed.targetBins.fillRange(0, feed.targetBins.length, 0.0);
      await pump(240);
      expect(state().debugActivity as double, 0.0);
      final silence = List<double>.filled(64, 0);
      for (var i = 0; i < 30; i++) {
        feed.processFft(silence);
      }
      await pump(10);
      expect(state().debugPolling, isFalse);
      feed.processFft(List<double>.filled(64, 0.5));
      await pump(4);
      expect(state().debugActivity as double, greaterThan(0));

      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('compact phone viewport paints cleanly with zero exceptions', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(360, 740);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    mockWindowsVisualizerChannels();
    final feed = VisualizerFeed.instance;
    final player = _FakePlayer();
    addTearDown(() {
      feed.debugSetNativeFft(false);
      feed.targetBins.fillRange(0, feed.targetBins.length, 0);
      player.dispose();
    });

    feed.debugSetNativeFft(true);

    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(size: Size(360, 740)),
        child: MaterialApp(
          home: Scaffold(body: BeatSparks(enabled: true, player: player)),
        ),
      ),
    );
    for (var burst = 0; burst < 10; burst++) {
      feed.targetBins.fillRange(0, 3, 0.05);
      for (var i = 0; i < 15; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      feed.targetBins.fillRange(0, 3, 0.98);
      await tester.pump(const Duration(milliseconds: 16));
    }
    final state = tester.state(find.byType(BeatSparks)) as dynamic;
    expect(state.debugSparkCount as int, inInclusiveRange(1, 3));
    expect(state.debugPaintCount as int, greaterThan(0));
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('halftone sampler strips letterbox bars and outputs 48x48 RGB', () {
    // Build a 120x90 image with black top/bottom letterbox bars and bright cyan middle.
    final canvas = img.Image(width: 120, height: 90);
    for (var y = 0; y < 90; y++) {
      final isBar = y < 12 || y >= 78;
      for (var x = 0; x < 120; x++) {
        canvas.setPixelRgb(
          x,
          y,
          isBar ? 0 : 20,
          isBar ? 0 : 210,
          isBar ? 0 : 250,
        );
      }
    }
    final png = Uint8List.fromList(img.encodePng(canvas));
    final grid = ArtworkPalette.computeHalftoneGridFromBytes(png);
    expect(grid, isNotNull);
    expect(
      grid!.length,
      ArtworkPalette.halftoneGridSize * ArtworkPalette.halftoneGridSize * 3,
    );
    // Top row must reflect cyan content (not black letterbox bars).
    final topGreen = grid[1];
    final topBlue = grid[2];
    expect(topGreen, greaterThan(150));
    expect(topBlue, greaterThan(180));
  });

  test('palette and halftone share only the in-flight cover readback', () async {
    final art = img.Image(width: 16, height: 16);
    img.fill(art, color: img.ColorRgb8(180, 60, 20));
    final bytes = base64Encode(img.encodePng(art));
    Song song(String id) => Song(
      id: id,
      title: id,
      fileName: 'cover.mp3',
      size: 0,
      checksum: '0',
      addedAt: DateTime(2026),
      artwork: bytes,
    );
    final before = ArtworkPalette.debugPixelDecodes;
    final first = song('share-pixels-a');
    final color = ArtworkPalette.dominant(first);
    final grid = ArtworkPalette.halftoneGrid(first);
    expect(await color, isNot(ArtworkPalette.fallback));
    final result = await grid;
    expect(result, hasLength(48 * 48 * 3));
    expect(ArtworkPalette.debugPixelDecodes - before, 1);
    expect(await ArtworkPalette.halftoneGrid(song('share-pixels-b')), result);
    expect(ArtworkPalette.debugPixelDecodes - before, 2);
  });

  testWidgets('loads song album artwork and paints halftone cover cleanly', (
    tester,
  ) async {
    mockWindowsVisualizerChannels();
    final artImg = img.Image(width: 16, height: 16);
    for (var y = 0; y < 16; y++) {
      for (var x = 0; x < 16; x++) {
        artImg.setPixelRgb(x, y, x < 8 ? 240 : 20, 120, y < 8 ? 250 : 40);
      }
    }
    final artB64 = base64Encode(img.encodePng(artImg));
    final song = Song(
      id: 'halftone_test_song',
      title: 'Test Song',
      fileName: 'test.mp3',
      size: 0,
      checksum: '0',
      addedAt: DateTime(2026),
      artwork: artB64,
    );

    final feed = VisualizerFeed.instance;
    final player = _FakePlayer(playing: true, song: song);
    addTearDown(() {
      feed.debugSetNativeFft(false);
      feed.targetBins.fillRange(0, feed.targetBins.length, 0);
      player.dispose();
    });

    feed.debugSetNativeFft(true);
    feed.targetBins.fillRange(0, 6, 0.7);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: BeatSparks(enabled: true, player: player)),
      ),
    );
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 120)),
    );
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }

    final state = tester.state(find.byType(BeatSparks)) as dynamic;
    expect(state.debugHasArtwork, isTrue);
    expect(state.debugPaintCount as int, greaterThan(0));
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('song rows leave the background clear by default', (tester) async {
    await tester.pumpWidget(const PearRowRule(child: SizedBox(width: 320, height: 64)));
    expect(find.descendant(of: find.byType(PearRowRule), matching: find.byType(CustomPaint)), findsNothing);
  });

  testWidgets('PearRowRule indents at title start unless numbered', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: PearRowLook(
            divided: true,
            child: Column(
              children: [
                PearRowRule(
                  numbered: false,
                  child: SizedBox(width: 320, height: 64),
                ),
                PearRowRule(
                  numbered: true,
                  child: SizedBox(width: 320, height: 64),
                ),
              ],
            ),
          ),
        ),
      ),
    );

    final painters = tester
        .widgetList<CustomPaint>(
          find.descendant(
            of: find.byType(PearRowRule),
            matching: find.byType(CustomPaint),
          ),
        )
        .map((w) => w.foregroundPainter as dynamic)
        .toList();
    expect(painters, hasLength(2));
    // Phone cover starts at the 16px page gutter, with 12px before the title.
    const titleStart = 16.0 + 44 + 12;
    expect(painters[0].indent, titleStart);
    expect(painters[1].indent, titleStart + PearRowLook.numberWidth);
  });

  testWidgets('bright white album art keeps dot alpha bounded for text readability', (
    tester,
  ) async {
    mockWindowsVisualizerChannels();
    final whiteImg = img.Image(width: 16, height: 16);
    for (var y = 0; y < 16; y++) {
      for (var x = 0; x < 16; x++) {
        whiteImg.setPixelRgb(x, y, 255, 255, 255);
      }
    }
    final song = Song(
      id: 'bright_white_art_song',
      title: 'Bright Cover',
      fileName: 'bright.mp3',
      size: 0,
      checksum: '0',
      addedAt: DateTime(2026),
      artwork: base64Encode(img.encodePng(whiteImg)),
    );

    final feed = VisualizerFeed.instance;
    final player = _FakePlayer(playing: true, song: song);
    addTearDown(() {
      feed.debugSetNativeFft(false);
      feed.targetBins.fillRange(0, feed.targetBins.length, 0);
      player.dispose();
    });

    feed.debugSetNativeFft(true);
    feed.targetBins.fillRange(0, feed.targetBins.length, 1.0);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: BeatSparks(enabled: true, player: player)),
      ),
    );
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 120)),
    );
    for (var i = 0; i < 15; i++) {
      await tester.pump(const Duration(milliseconds: 35));
    }

    final state = tester.state(find.byType(BeatSparks)) as dynamic;
    expect(state.debugHasArtwork, isTrue);
    expect(state.debugPaintCount as int, greaterThan(0));
    final maxAlpha = state.debugMaxPaintedAlpha as int;
    expect(
      maxAlpha,
      inInclusiveRange(60, 145),
      reason: 'dots stay clearly visible without washing out foreground text',
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('dark moody album art auto-exposes to stay clearly visible', (
    tester,
  ) async {
    mockWindowsVisualizerChannels();
    final darkImg = img.Image(width: 16, height: 16);
    for (var y = 0; y < 16; y++) {
      for (var x = 0; x < 16; x++) {
        darkImg.setPixelRgb(x, y, x < 8 ? 20 : 6, x < 8 ? 42 : 8, x < 8 ? 96 : 16);
      }
    }
    final song = Song(
      id: 'dark_moody_art_song',
      title: 'Dark Cover',
      fileName: 'dark.mp3',
      size: 0,
      checksum: '0',
      addedAt: DateTime(2026),
      artwork: base64Encode(img.encodePng(darkImg)),
    );

    final feed = VisualizerFeed.instance;
    final player = _FakePlayer(playing: true, song: song);
    addTearDown(() {
      feed.debugSetNativeFft(false);
      feed.targetBins.fillRange(0, feed.targetBins.length, 0);
      player.dispose();
    });

    feed.debugSetNativeFft(true);
    feed.targetBins.fillRange(0, feed.targetBins.length, 0.7);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: BeatSparks(enabled: true, player: player)),
      ),
    );
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 120)),
    );
    for (var i = 0; i < 15; i++) {
      await tester.pump(const Duration(milliseconds: 35));
    }

    final state = tester.state(find.byType(BeatSparks)) as dynamic;
    expect(state.debugHasArtwork, isTrue);
    expect(
      state.debugMaxPaintedAlpha as int,
      greaterThanOrEqualTo(70),
      reason: 'dark covers must auto-expose rather than vanishing into the canvas',
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
