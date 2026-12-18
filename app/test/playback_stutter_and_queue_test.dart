import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:just_audio_media_kit/just_audio_media_kit.dart';
import 'package:path/path.dart' as p;
import 'package:peerm_app/controllers/app_controller.dart';
import 'package:peerm_app/models/song.dart';
import 'package:peerm_app/screens/player_screen.dart';
import 'package:peerm_app/services/external_source_service.dart';
import 'package:peerm_app/services/history_service.dart';
import 'package:peerm_app/services/identity_service.dart';
import 'package:peerm_app/services/library_service.dart';
import 'package:peerm_app/services/loudness_service.dart';
import 'package:peerm_app/services/player_service.dart';
import 'package:peerm_app/services/player_theme.dart';
import 'package:peerm_app/services/ram_audio_source.dart';
import 'package:peerm_app/services/recommendation_service.dart';
import 'package:peerm_app/services/youtube_service.dart';
import 'package:peerm_app/widgets/player/queue_bottom_sheet.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _RealHttpOverrides extends HttpOverrides {}

class _NoopPlayer extends AudioPlayer {
  _NoopPlayer({this.isPlaying = false})
    : super(handleAudioSessionActivation: false);

  final bool isPlaying;
  final List<double> speeds = [];

  @override
  bool get playing => isPlaying;

  @override
  Future<void> setVolume(double volume) async {}

  @override
  Future<void> setSpeed(double speed) async {
    speeds.add(speed);
  }

  @override
  Future<void> setLoopMode(LoopMode mode) async {}

  @override
  Future<void> pause() async {}

  @override
  Future<void> stop() async {}

  @override
  Future<void> dispose() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final sandbox = Directory.systemTemp.createTempSync('peerm_stutter_queue_');
  setUpAll(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => sandbox.path,
        );
  });

  tearDownAll(() {
    try {
      if (sandbox.existsSync()) sandbox.deleteSync(recursive: true);
    } catch (_) {}
  });

  tearDown(() {
    ExternalSourceService.resetForTesting();
    LoudnessService.resetForTesting();
    PlayerService.recommendationBatchSize =
        PlayerService.maxRecommendationsPerAppend;
  });

  test('JustAudioMediaKit defaults keep demuxer cache in RAM with 0.5s audio buffer', () {
    expect(JustAudioMediaKit.cacheOnDisk, isFalse);
    expect(JustAudioMediaKit.audioBufferSeconds, closeTo(0.5, 0.001));
    expect(JustAudioMediaKit.backBufferSize, isNull);
  });

  test('LoudnessService.resetForTesting clears debugSettleDelayOverride', () {
    LoudnessService.debugSettleDelayOverride = Duration.zero;
    LoudnessService.resetForTesting();
    expect(LoudnessService.debugSettleDelayOverride, isNull);
  });

  test('RamAudioBuffer.writeTo writes exact bytes across multiple 128 KB blocks', () async {
    final buf = RamAudioBuffer(videoId: 'chunked_test', ext: 'm4a');
    final expected = <int>[];
    // Append odd-sized chunks totaling > 300 KB so block boundaries are exercised.
    for (var i = 0; i < 45; i++) {
      final chunk = List<int>.generate(7001, (j) => (i * 31 + j) & 0xff);
      buf.append(chunk);
      expected.addAll(chunk);
    }
    buf.markComplete();

    final out = File(p.join(sandbox.path, 'chunked_out.m4a'));
    await buf.writeTo(out);
    expect(await out.readAsBytes(), equals(expected));
  });

  for (final cap in [5, 8, 10]) {
    test('saved $cap limit applies to radio, autoplay, reroll and Quick Mix', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final identity = IdentityService(prefs);
      await identity.setRecommendationBatchSize(cap);
      PlayerService.recommendationBatchSize = 1;
      final restored = IdentityService(prefs);
      expect(restored.recommendationBatchSize, cap);

      RecommendationService.clearSessionHistory();
      const seedId = 'seed0000001';
      final seed = Song(
        id: 'stream_$seedId', title: 'Seed', fileName: 'seed.m4a',
        sourceDeviceId: 'stream', size: 0, checksum: seedId,
        addedAt: DateTime(2026),
      );
      final choices = List.generate(35, (i) => RecommendationItem(
        videoId: 'candidate${i.toString().padLeft(2, '0')}',
        title: 'Choice $i',
        artist: 'Artist $i',
      ));
      RecommendationService.setRadioBatchForTesting(
        seedId, RecommendationBatch(items: choices),
      );
      final player = PlayerService(
        LibraryService(), player: _NoopPlayer(isPlaying: true), identity: restored,
      );
      addTearDown(player.dispose);
      player.currentSong = seed;
      await player.startRadio(seed);
      // Join the same pending fetch instead of sleeping or hitting a provider.
      if (player.isLoadingRecommendations) {
        await player.fetchAndAppendRecommendations();
      }
      expect(player.queue.length, 1 + cap);
      final first = player.queue;
      expect(first.first, seed);
      expect(await player.fetchAndAppendRecommendations(), isTrue);
      expect(player.queue.length, 1 + 2 * cap);
      expect(first.length, 1 + cap);
      expect(player.queue.map((s) => s.id).toSet().length, player.queue.length);
      expect(await player.rerollUpcomingQueue(maxCount: 30), isTrue);
      expect(player.queue.length, 1 + cap);

      final mix = PlayerService.quickMixBatch(choices.map((e) => e.toSong()));
      expect(mix.length, cap);
      expect(PlayerService.quickMixBatch(mix.take(3)), hasLength(3));
      await restored.setRecommendationBatchSize(cap == 5 ? 8 : 5);
      expect(player.queue, hasLength(1 + cap));
      expect(await player.fetchAndAppendRecommendations(), isTrue);
      expect(player.queue, hasLength(1 + cap + (cap == 5 ? 8 : 5)));
    });
  }

  test('startRadio appends strictly one bounded recommendation batch instead of doubling', () async {
    final library = LibraryService();
    const seedVideoId = 'seedvid0001';
    final seedSong = Song(
      id: 'stream_$seedVideoId',
      title: 'Seed Track',
      artist: 'Seed Artist',
      fileName: 'stream_$seedVideoId.m4a',
      size: 0,
      checksum: 'stream_$seedVideoId',
      sourceDeviceId: 'stream',
      addedAt: DateTime(2026, 12, 13),
    );
    final batchItems = List<RecommendationItem>.generate(
      30,
      (i) => RecommendationItem(
        videoId: 'recvid${i.toString().padLeft(5, '0')}',
        title: 'Recommended $i',
        artist: 'Artist $i',
      ),
    );
    RecommendationService.setRadioBatchForTesting(
      seedVideoId,
      RecommendationBatch(items: batchItems),
    );
    PlayerService.recommendationBatchSize = 5;

    final fake = _NoopPlayer(isPlaying: true);
    final player = PlayerService(library, player: fake);
    addTearDown(player.dispose);
    player.currentSong = seedSong;

    await player.startRadio(seedSong);
    await Future<void>.delayed(const Duration(milliseconds: 120));

    // Seed + 1 batch of 5 = 6 tracks (never double-fetched to 11 or 21).
    expect(player.queue.length, equals(6));
    expect(player.queue.first.id, equals(seedSong.id));
  });

  test('startHlsVodRamStream appends earlier segments without waiting on a slow tail segment', () async {
    await HttpOverrides.runWithHttpOverrides(() async {
      final releaseSlowSeg = Completer<void>();
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async {
        if (!releaseSlowSeg.isCompleted) releaseSlowSeg.complete();
        await server.close(force: true);
      });

      final base = 'http://127.0.0.1:${server.port}';
      final initPayload = List<int>.filled(64, 0x11);
      final seg0Payload = List<int>.filled(128, 0x22);
      final seg1Payload = List<int>.filled(128, 0x33);
      final seg2Payload = List<int>.filled(128, 0x44);
      final seg3Payload = List<int>.filled(128, 0x55);
      final seg4Payload = List<int>.filled(128, 0x66);

      server.listen((req) async {
        switch (req.uri.path) {
          case '/playlist.m3u8':
            req.response
              ..statusCode = 200
              ..write(
                '#EXTM3U\n'
                '#EXT-X-MAP:URI="$base/init.mp4"\n'
                '#EXTINF:4.0,\n$base/seg0.m4s\n'
                '#EXTINF:4.0,\n$base/seg1.m4s\n'
                '#EXTINF:4.0,\n$base/seg2.m4s\n'
                '#EXTINF:4.0,\n$base/seg3.m4s\n'
                '#EXTINF:4.0,\n$base/seg4.m4s\n'
                '#EXT-X-ENDLIST\n',
              );
            await req.response.close();
          case '/init.mp4':
            req.response.add(initPayload);
            await req.response.close();
          case '/seg0.m4s':
            req.response.add(seg0Payload);
            await req.response.close();
          case '/seg1.m4s':
            req.response.add(seg1Payload);
            await req.response.close();
          case '/seg2.m4s':
            req.response.add(seg2Payload);
            await req.response.close();
          case '/seg3.m4s':
            // Hold segment 3 to simulate CDN tail latency in the 4-wide window.
            await releaseSlowSeg.future;
            req.response.add(seg3Payload);
            await req.response.close();
          case '/seg4.m4s':
            req.response.add(seg4Payload);
            await req.response.close();
          default:
            req.response.statusCode = 404;
            await req.response.close();
        }
      });

      final started = await ExternalSourceService.startHlsVodRamStream(
        videoId: 'ext_sc_sliding_test',
        m3u8Url: '$base/playlist.m3u8',
        ext: 'm4a',
        headers: const {},
        isStale: () => false,
      );
      expect(started, isNotNull);

      // Wait for segments 1 and 2 to append while segment 3 is still blocked.
      final wantBeforeSeg3 =
          initPayload.length + seg0Payload.length + seg1Payload.length + seg2Payload.length;
      await started!.buffer.waitForMore(
        wantBeforeSeg3 - 1,
        const Duration(seconds: 2),
      );
      expect(started.buffer.length, equals(wantBeforeSeg3));
      expect(started.buffer.isComplete, isFalse);

      // Unblock segment 3 and verify ordered completion of all segments.
      releaseSlowSeg.complete();
      await started.done.timeout(const Duration(seconds: 3));
      expect(started.buffer.isComplete, isTrue);
      final all = started.buffer.toBytes();
      expect(
        all.length,
        equals(wantBeforeSeg3 + seg3Payload.length + seg4Payload.length),
      );
      expect(all[0], equals(0x11));
      expect(all[initPayload.length], equals(0x22));
      expect(all[initPayload.length + seg0Payload.length], equals(0x33));
      expect(all[initPayload.length + seg0Payload.length + seg1Payload.length], equals(0x44));
      expect(all[wantBeforeSeg3], equals(0x55));
      expect(all[wantBeforeSeg3 + seg3Payload.length], equals(0x66));
    }, _RealHttpOverrides());
  });

  group('PlayerScreen orientation queue transitions', () {
    Future<({Widget app, PlayerService player})> buildPhonePlayer() async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final identity = IdentityService(prefs);
      final library = LibraryService();
      final history = HistoryService(prefs);
      final fake = _NoopPlayer(isPlaying: false);
      final player = PlayerService(
        library,
        identity: identity,
        history: history,
        player: fake,
      );
      final songs = [
        for (var i = 0; i < 6; i++)
          Song(
            id: 'ori_$i',
            title: 'Orientation Song $i',
            artist: 'Artist $i',
            fileName: 'ori_$i.m4a',
            size: 1024,
            checksum: 'ori_$i',
            sourceDeviceId: 'local',
            addedAt: DateTime(2026, 12, 13),
          ),
      ];
      player.updateQueue(songs);
      player.currentSong = songs.first;
      final controller = AppController(
        identity: identity,
        library: library,
        player: player,
        youtube: YoutubeService(),
        history: history,
      );
      final playerTheme = PlayerTheme(player);
      final app = MultiProvider(
        providers: [
          ChangeNotifierProvider<AppController>.value(value: controller),
          ChangeNotifierProvider<PlayerService>.value(value: player),
          ChangeNotifierProvider<IdentityService>.value(value: identity),
          ChangeNotifierProvider<LibraryService>.value(value: library),
          ChangeNotifierProvider<HistoryService>.value(value: history),
          ChangeNotifierProvider<PlayerTheme>.value(value: playerTheme),
        ],
        child: const MaterialApp(home: PlayerScreen()),
      );
      return (app: app, player: player);
    }

    void setPhoneSize(WidgetTester tester, Size size) {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = size;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
    }

    testWidgets(
      'portrait expanded queue -> landscape -> portrait clears scrim and stays interactive',
      (tester) async {
        setPhoneSize(tester, const Size(400, 840));
        final env = await buildPhonePlayer();
        addTearDown(env.player.dispose);

        await tester.pumpWidget(env.app);
        await tester.pumpAndSettle();

        expect(find.byType(ExpandableQueueSheet), findsOneWidget);
        QueueSheetController.active!.expand();
        await tester.pumpAndSettle();
        expect(QueueSheetController.active!.progress, greaterThan(0.9));

        // Rotate sideways (phone landscape): ExpandableQueueSheet unmounts.
        tester.view.physicalSize = const Size(840, 400);
        await tester.pumpAndSettle();
        expect(find.byType(ExpandableQueueSheet), findsNothing);
        expect(QueueSheetController.active, isNull);

        // Rotate back to portrait: sheet remounts collapsed and scrim must be clear.
        tester.view.physicalSize = const Size(400, 840);
        await tester.pumpAndSettle();
        expect(find.byType(ExpandableQueueSheet), findsOneWidget);
        expect(QueueSheetController.active!.progress, equals(0.0));

        // Top close button must not be blocked by a stuck scrim.
        final closeBtn = find.byTooltip('Close player');
        expect(closeBtn, findsOneWidget);
        expect(tester.widget<IgnorePointer>(
          find.ancestor(
            of: find.byWidgetPredicate(
              (w) => w is Container && w.color == Colors.black.withValues(alpha: 0.0),
            ),
            matching: find.byType(IgnorePointer),
          ).first,
        ).ignoring, isTrue);
      },
    );

    testWidgets(
      'landscape queue modal -> portrait hands off cleanly to 50% portrait queue sheet',
      (tester) async {
        setPhoneSize(tester, const Size(840, 400));
        final env = await buildPhonePlayer();
        addTearDown(env.player.dispose);

        await tester.pumpWidget(env.app);
        await tester.pumpAndSettle();

        // Open the queue modal while in landscape.
        final queueBtn = find.byTooltip('Queue');
        expect(queueBtn, findsOneWidget);
        await tester.tap(queueBtn);
        await tester.pumpAndSettle();
        expect(find.byType(PlayerQueuePanel), findsOneWidget);

        // Rotate to portrait: landscape modal should hand off to portrait sheet
        // capped at 50% height (420 px), never 90% (756 px).
        tester.view.physicalSize = const Size(400, 840);
        await tester.pumpAndSettle();

        expect(find.byType(PlayerQueuePanel), findsNothing);
        expect(find.byType(ExpandableQueueSheet), findsOneWidget);
        expect(QueueSheetController.active!.progress, greaterThan(0.9));

        final sheetSize = tester.getSize(find.byType(ExpandableQueueSheet));
        expect(sheetSize.height, lessThanOrEqualTo(840 * 0.50 + 1.0));
        expect(sheetSize.height, greaterThan(200.0));
      },
    );
  });
}
