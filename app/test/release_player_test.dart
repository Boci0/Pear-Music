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

class _Cache extends StreamCachePort {
  final done = Completer<File?>();
  final bytes = RamAudioBuffer(videoId: 'silenttrack', ext: 'm4a')
    ..append([0, 0, 0, 0]);
  @override
  Future<File?> getCachedFile(String videoId) async => null;
  @override
  Future<File?> ensureStreamCached(
    String videoId, {
    bool skipFastExternal = false,
    void Function(ResolvedStream stream)? onStreamUrl,
  }) {
    onStreamUrl!(
      ResolvedStream(url: 'http://127.0.0.1/', ramBuffer: bytes, ext: 'm4a'),
    );
    return done.future;
  }
}

class _Player extends AudioPlayer {
  _Player() : super(handleAudioSessionActivation: false);
  final sources = <AudioSource>[];
  final seeks = <Duration?>[];
  bool failRam = false;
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
    if (source is! RamAudioSource || failRam) throw StateError('unreadable');
    await source.request();
    return const Duration(seconds: 60);
  }

  @override
  Future<void> seek(Duration? position, {int? index}) async =>
      seeks.add(position);
  @override
  Future<void> setLoopMode(LoopMode mode) async {}
  @override
  Future<void> setVolume(double volume) async {}
  @override
  Future<void> pause() async => playing = false;
  @override
  Future<void> play() async => playing = true;
  @override
  Future<void> dispose() async {}
}

Song _song(String id) => Song(
  id: 'stream_$id',
  title: 'Silent test',
  fileName: '$id.m4a',
  size: 4,
  checksum: id,
  sourceDeviceId: 'stream',
  durationMs: 60000,
  addedAt: DateTime(2026),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final temp = Directory.systemTemp.createTempSync('pear_release_player');
  setUpAll(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => temp.path,
        );
  });
  tearDownAll(() async {
    if (temp.existsSync()) await temp.delete(recursive: true);
  });

  for (final failRam in [false, true]) {
    test(
      failRam
          ? 'both sources failed: Play offers a fresh load'
          : 'a lost cache file falls back to the completed memory buffer',
      () async {
        final engine = _Player();
        final cache = _Cache();
        final service = PlayerService(
          LibraryService(),
          player: engine,
          streamResolver: StreamPlaybackResolver(cache: cache),
        );
        addTearDown(service.dispose);
        await service.playSong(_song('silenttrack'));
        final pending = service.seek(const Duration(seconds: 37));
        engine.failRam = failRam;
        cache.bytes.markComplete();
        StreamCacheManager.adoptExternalRamBuffer('silenttrack', cache.bytes);
        cache.done.complete(null);
        await pending;
        expect(engine.sources, [
          isA<RamAudioSource>(),
          isA<UriAudioSource>(),
          isA<RamAudioSource>(),
        ]);
        expect(service.pendingSeek, isNull);
        expect(service.playing, !failRam);
        if (failRam) {
          expect(service.playbackError, isNotNull);
          expect(engine.seeks, isEmpty);
        } else {
          expect(service.playbackError, isNull);
          expect(engine.seeks, [const Duration(seconds: 37)]);
        }
      },
    );
  }

  testWidgets('changing songs cancels a drag even when lengths match', (
    tester,
  ) async {
    final engine = _Player();
    final service = PlayerService(LibraryService(), player: engine);
    addTearDown(service.dispose);
    Future<void> show(String id) async {
      service.currentSong = _song(id);
      await tester.pumpWidget(
        ChangeNotifierProvider<PlayerService>.value(
          value: service,
          child: MaterialApp(
            home: Scaffold(
              body: PlayerSeekBar(
                player: service,
                duration: const Duration(minutes: 1),
              ),
            ),
          ),
        ),
      );
    }

    await show('silenttrack');
    final gesture = await tester.startGesture(const Offset(120, 12));
    await gesture.moveBy(const Offset(240, 0));
    await tester.pump();
    expect(service.scrubbingPosition, isNotNull);
    await show('other');
    await gesture.up();
    await tester.pump();
    expect(engine.seeks, isEmpty);
    expect(find.text('00:00'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
