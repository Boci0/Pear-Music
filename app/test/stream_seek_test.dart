import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:peerm_app/models/song.dart';
import 'package:peerm_app/services/library_service.dart';
import 'package:peerm_app/services/player_service.dart';
import 'package:peerm_app/services/player_service/stream_resolver.dart';
import 'package:peerm_app/services/ram_audio_source.dart';
import 'package:peerm_app/services/stream_cache_manager.dart';
import 'package:peerm_app/widgets/player/player_controls.dart';
import 'package:provider/provider.dart';

const full = Duration(minutes: 30, seconds: 57);
const partial = Duration(minutes: 4, seconds: 33);

class _Cache extends StreamCachePort {
  _Cache(String id, {int? length})
    : buffer = RamAudioBuffer(videoId: id, ext: 'm4a', expectedLength: length)
        ..append([0, 0, 0, 0]);

  final RamAudioBuffer buffer;
  final done = Completer<File?>();

  @override
  Future<File?> getCachedFile(String videoId) async => null;

  @override
  Future<File?> ensureStreamCached(
    String videoId, {
    bool skipFastExternal = false,
    void Function(ResolvedStream stream)? onStreamUrl,
  }) {
    onStreamUrl!(
      ResolvedStream(url: 'http://127.0.0.1/', ext: 'm4a', ramBuffer: buffer),
    );
    return done.future;
  }

  void finish({bool writeCache = true}) {
    buffer.markComplete();
    if (writeCache) {
      StreamCacheManager.adoptExternalRamBuffer(buffer.videoId, buffer);
    }
    done.complete(null);
  }
}

class _Engine extends AudioPlayer {
  _Engine() : super(handleAudioSessionActivation: false);

  final sources = <AudioSource>[];
  final seeks = <Duration?>[];
  final opening = Completer<void>();
  Completer<void>? holdOpen;
  @override
  Duration? duration;
  @override
  bool playing = false;

  @override
  Future<Duration?> setAudioSource(
    AudioSource source, {
    bool preload = true,
    int? initialIndex,
    Duration? initialPosition,
  }) async {
    sources.add(source);
    duration =
        source is RamAudioSource &&
            !(await source.request()).rangeRequestsSupported
        ? partial
        : full;
    if (!opening.isCompleted) opening.complete();
    await holdOpen?.future;
    return duration;
  }

  @override
  Future<void> seek(Duration? position, {int? index}) async =>
      seeks.add(position);
  @override
  Future<void> play() async => playing = true;
  @override
  Future<void> pause() async => playing = false;
  @override
  Future<void> stop() async => playing = false;
  @override
  Future<void> setLoopMode(LoopMode mode) async {}
  @override
  Future<void> setVolume(double volume) async {}
  @override
  Future<void> dispose() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final dir = Directory.systemTemp.createTempSync('pear_stream_seek');
  setUpAll(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => dir.path,
        );
  });
  tearDownAll(() async {
    if (dir.existsSync()) await dir.delete(recursive: true);
  });

  late _Cache cache;
  late _Engine engine;
  late PlayerService player;
  var index = 0;

  Future<void> start({int? length, Completer<void>? hold}) {
    final id = 'streamtest${index++}';
    cache = _Cache(id, length: length);
    engine = _Engine()..holdOpen = hold;
    player = PlayerService(
      LibraryService(),
      player: engine,
      streamResolver: StreamPlaybackResolver(cache: cache),
    );
    addTearDown(player.dispose);
    return player.playSong(
      Song(
        id: 'stream_$id',
        title: 'Silent test',
        fileName: '$id.m4a',
        size: 0,
        checksum: id,
        sourceDeviceId: 'stream',
        durationMs: full.inMilliseconds,
        addedAt: DateTime(2026),
      ),
    );
  }

  test(
    'partial duration never becomes the end and the latest tap wins',
    () async {
      await start();
      expect(engine.duration, partial);
      expect(player.duration, full);
      final pending = player.seek(partial);
      await player.seek(const Duration(minutes: 24));
      expect(engine.seeks, isEmpty);
      expect(player.pendingSeek, const Duration(minutes: 24));
      cache.finish();
      await pending;
      expect(engine.sources.last, isA<UriAudioSource>());
      expect(engine.seeks, [const Duration(minutes: 24)]);
      expect(player.pendingSeek, isNull);
      expect(player.playing, isTrue);
      await player.seek(const Duration(minutes: 2));
      expect(engine.sources, hasLength(2));
      expect(engine.seeks.last, const Duration(minutes: 2));
    },
  );

  test('a tap during open is applied once, and a pause stays paused', () async {
    final hold = Completer<void>();
    final started = start(hold: hold);
    await engine.opening.future;
    expect(player.duration, full);
    await player.seek(const Duration(minutes: 12));
    expect(engine.seeks, isEmpty);
    hold.complete();
    await started;
    await player.pause();
    final settled = Completer<void>();
    player.addListener(() {
      if (player.pendingSeek == null && !settled.isCompleted) {
        settled.complete();
      }
    });
    cache.finish(writeCache: false);
    await settled.future.timeout(const Duration(seconds: 3));
    expect(engine.seeks, [const Duration(minutes: 12)]);
    expect(engine.playing, isFalse);
    expect(engine.sources.last, isA<RamAudioSource>());
  });

  test('stopping abandons a seek before the old download finishes', () async {
    await start();
    final pending = player.seek(const Duration(minutes: 15));
    await player.stop();
    cache.finish(writeCache: false);
    await pending;
    expect(engine.sources, hasLength(1));
    expect(engine.seeks, isEmpty);
    expect(player.pendingSeek, isNull);
  });

  testWidgets('a tap holds the requested time while the stream opens', (
    tester,
  ) async {
    engine = _Engine();
    player = PlayerService(LibraryService(), player: engine);
    addTearDown(player.dispose);
    player.currentSong = Song(
      id: 'stream_silenttrack',
      title: 'Silent test',
      fileName: 'silent.m4a',
      size: 0,
      checksum: 'silent',
      sourceDeviceId: 'stream',
      durationMs: full.inMilliseconds,
      addedAt: DateTime(2026),
    );
    player.setBufferingForTesting(true);
    await tester.pumpWidget(
      ChangeNotifierProvider<PlayerService>.value(
        value: player,
        child: MaterialApp(
          home: Scaffold(
            body: PlayerSeekBar(player: player, duration: player.duration!),
          ),
        ),
      ),
    );
    final bar = tester.getRect(find.byType(PlayerSeekBar));
    await tester.tapAt(Offset(bar.center.dx, bar.top + 12));
    await tester.pump();
    expect(player.pendingSeek, full ~/ 2);
    expect(find.text('15:28'), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('15:28'), findsOneWidget);
    expect(engine.seeks, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('range capable streams seek immediately without a reload', () async {
    await start(length: 100);
    await player.seek(const Duration(minutes: 5));
    expect(engine.seeks, [const Duration(minutes: 5)]);
    expect(engine.sources, hasLength(1));
    cache.finish(writeCache: false);
  });
}
