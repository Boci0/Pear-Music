import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:peerm_app/models/song.dart';
import 'package:peerm_app/services/external_source_service.dart';
import 'package:peerm_app/services/library_service.dart';
import 'package:peerm_app/services/player_service/stream_resolver.dart';
import 'package:peerm_app/services/ram_audio_source.dart';
import 'package:peerm_app/services/stream_cache_manager.dart';

class _FakeCachePort extends StreamCachePort {
  int diskReads = 0;
  File? diskHit;
  RamAudioBuffer? ramHit;
  RamAudioBuffer? ramAfter;
  bool knownLive = false;
  bool evicted = false;
  StreamFetchFailure? failure;
  final List<File?> queuedDownloads = [];
  void Function(void Function(ResolvedStream)?)? onEnsure;

  @override
  void cancelPreload({String? exceptVideoId}) {}

  @override
  void cancelActiveDownload({String? exceptVideoId}) {}

  @override
  Future<File?> getCachedFile(String videoId) async {
    diskReads++;
    return diskHit;
  }

  @override
  Future<void> markPlayed(File file) async {}

  @override
  RamAudioBuffer? getRamCachedBuffer(String videoId) => ramHit ?? ramAfter;

  @override
  bool isStreamCachedSync(String videoId) => diskHit != null;

  @override
  bool isKnownLive(String videoId) => knownLive;

  @override
  Future<void> evictUnplayable(File file) async {
    evicted = true;
  }

  @override
  Future<File?> ensureStreamCached(
    String videoId, {
    bool skipFastExternal = false,
    void Function(ResolvedStream stream)? onStreamUrl,
  }) async {
    onEnsure?.call(onStreamUrl);
    if (queuedDownloads.isNotEmpty) {
      return queuedDownloads.removeAt(0);
    }
    return null;
  }

  @override
  StreamFetchFailure? takeFetchFailure(String videoId) => failure;
}

void main() {
  late Directory tempDir;
  late LibraryService library;

  setUp(() async {
    tempDir = Directory.systemTemp.createTempSync('peerm_resolver_test_');
    library = LibraryService()..debugBaseDirectory = tempDir;
    await library.init();
  });

  tearDown(() {
    library.dispose();
    if (tempDir.existsSync()) {
      try {
        tempDir.deleteSync(recursive: true);
      } catch (_) {}
    }
  });

  Song streamSong([String id = 'abcdefghijk']) => Song(
    id: 'stream_$id',
    title: 'Test Track',
    fileName: 'Test Track [$id].m4a',
    size: 1000,
    checksum: 'stream_$id',
    sourceDeviceId: 'stream',
    addedAt: DateTime(2026),
  );

  Future<File> save(String id, int byte) async {
    final audio = File('${tempDir.path}/track [$id].m4a');
    await audio.writeAsBytes([byte, 2, 3]);
    final saved = await library.addScrapedFile(audio, title: 'Saved track');
    return library.songFile(saved!);
  }

  Future<StreamResolutionOutcome> playOffline(
    String id,
    _FakeCachePort port,
    File expected, {
    StreamRouteType route = StreamRouteType.local,
    bool reject = false,
    bool Function()? stale,
  }) async {
    final stalledNetwork = Completer<void>();
    port.onEnsure = (_) => fail('Tried downloading a saved song');
    return StreamPlaybackResolver(cache: port)
        .resolveAndOpen(
          song: streamSong(id),
          library: library,
          stopwatch: Stopwatch()..start(),
          earlyStreamOpenTimeout: const Duration(seconds: 5),
          isStale: stale ?? () => false,
          openSource: (source, {timeout}) async {
            final uri = (source as UriAudioSource).uri;
            if (!uri.isScheme('file')) return stalledNetwork.future;
            expect(uri, expected.uri);
            if (reject) throw StateError('Decoder failed');
          },
          onMetadata: (meta) {
            expect(meta.loadedFile?.path, expected.path);
            expect(meta.routeType, route);
            expect(meta.buffering, isFalse);
          },
          onBuffering: ({required buffering, videoId}) =>
              fail('Network lookup'),
          onOpened: () {},
          tryOpenLive: (_) async => fail('Tried live stream'),
          cachedRouteType: StreamRouteType.cached,
          directRouteType: StreamRouteType.direct,
        )
        .timeout(const Duration(seconds: 2));
  }

  test('saved file wins over a direct URL even when the host stalls', () async {
    final entry = ExternalSourceService.register(
      kind: ExternalSourceKind.directAudio,
      url: 'https://example.invalid/stalled.mp3',
      isDirectStream: true,
    );
    final file = await save(entry.id, 1);
    final port = _FakeCachePort();
    expect(
      await playOffline(entry.id, port, file),
      isA<StreamResolutionOpened>(),
    );
    expect(port.diskReads, 0);
  });

  test('provider download keeps its playlist ID after a restart', () async {
    final entry = ExternalSourceService.register(
      kind: ExternalSourceKind.soundcloud,
      url: 'https://example.invalid/track/offline',
    );
    final audio = File('${tempDir.path}/title [123456].m4a')
      ..writeAsBytesSync([7, 8, 9]);
    final saved = await library.addScrapedFile(
      audio,
      title: 'Saved',
      externalTrackId: ExternalSourceService.registeredIdForUrl(entry.url),
    );
    expect(
      ExternalSourceService.registeredIdForUrl('${entry.url}/other'),
      isNull,
    );
    await library.flushSaveIndex();
    library.dispose();
    library = LibraryService()..debugBaseDirectory = tempDir;
    await library.init();
    final existing = library.findLocalByVideoId(entry.id);
    expect(existing?.id, saved!.id);
    expect(
      await playOffline(
        entry.id,
        _FakeCachePort(),
        library.songFile(existing!),
      ),
      isA<StreamResolutionOpened>(),
    );
    final again = await StreamCacheManager.saveToLibrary(
      streamSong(entry.id),
      library,
    );
    expect(again?.id, saved.id);
    expect(library.songs, hasLength(1));
  });

  test('cached external song skips missing provider recovery', () async {
    final file = File('${tempDir.path}/cached.m4a')
      ..writeAsBytesSync([1, 2, 3]);
    final port = _FakeCachePort()..diskHit = file;
    expect(
      await playOffline(
        'ext_sc_abcdef123456',
        port,
        file,
        route: StreamRouteType.cached,
      ),
      isA<StreamResolutionOpened>(),
    );
  });

  test('missing and empty copies do not mask a valid later download', () async {
    const id = 'abcdefghijk';
    await (await save(id, 1)).delete();
    await (await save(id, 2)).writeAsBytes([]);
    final valid = await save(id, 3);
    final port = _FakeCachePort()..diskHit = File('${tempDir.path}/cache.m4a');
    expect(await playOffline(id, port, valid), isA<StreamResolutionOpened>());
    expect(port.diskReads, 0);
  });

  test('a decoder error never evicts a saved song', () async {
    const id = 'abcdefghijk';
    final saved = await save(id, 1);
    final port = _FakeCachePort();
    await expectLater(
      playOffline(id, port, saved, reject: true),
      throwsStateError,
    );
    expect(port.evicted, isFalse);
    expect(saved.existsSync(), isTrue);
  });

  test('skip during a disk check does not open the old track', () async {
    const id = 'abcdefghijk';
    final saved = await save(id, 1);
    var checks = 0;
    expect(
      await playOffline(
        id,
        _FakeCachePort(),
        saved,
        reject: true,
        stale: () => ++checks > 1,
      ),
      isA<StreamResolutionSuperseded>(),
    );
  });

  test(
    'a finished file replaces a hung early open before its timeout',
    () async {
      final file = File('${tempDir.path}/done.m4a');
      await file.writeAsBytes([1, 2, 3, 4]);
      final port = _FakeCachePort()
        ..queuedDownloads.add(file)
        ..onEnsure = (ready) =>
            ready!(ResolvedStream(url: '', localPath: file.path));
      final hung = Completer<void>();
      final events = <String>[];
      final outcome = await StreamPlaybackResolver(cache: port)
          .resolveAndOpen(
            song: streamSong(),
            library: library,
            stopwatch: Stopwatch()..start(),
            earlyStreamOpenTimeout: const Duration(seconds: 10),
            isStale: () => false,
            openSource: (source, {timeout}) async {
              if (timeout != null) {
                events.add('stream');
                await hung.future;
              } else {
                events.add('file');
              }
            },
            abandonPendingOpen: () async {
              events.add('stop');
              hung.completeError(PlayerInterruptedException('reset'));
            },
            onMetadata: (_) {},
            onBuffering: ({required buffering, videoId}) {},
            onOpened: () => events.add('ready'),
            tryOpenLive: (_) async => false,
            cachedRouteType: StreamRouteType.cached,
            directRouteType: StreamRouteType.direct,
          )
          .timeout(const Duration(seconds: 3));
      expect(outcome, isA<StreamResolutionOpened>());
      expect(events, ['stream', 'stop', 'file', 'ready']);
      expect(port.evicted, isFalse);
    },
  );

  test(
    'opens disk cache hit immediately without calling ensureStreamCached',
    () async {
      final cached = File('${tempDir.path}${Platform.pathSeparator}cached.m4a');
      await cached.writeAsBytes([1, 2, 3, 4]);

      final port = _FakeCachePort()..diskHit = cached;
      final resolver = StreamPlaybackResolver(cache: port);
      final openedSources = <AudioSource>[];
      final metadataEvents = <StreamLoadMetadata>[];
      var markedOpened = false;

      final outcome = await resolver.resolveAndOpen(
        song: streamSong(),
        library: library,
        stopwatch: Stopwatch()..start(),
        earlyStreamOpenTimeout: const Duration(seconds: 5),
        isStale: () => false,
        openSource: (source, {timeout}) async => openedSources.add(source),
        onMetadata: metadataEvents.add,
        onBuffering: ({required buffering, videoId}) {},
        onOpened: () => markedOpened = true,
        tryOpenLive: (_) async => false,
        cachedRouteType: StreamRouteType.cached,
        directRouteType: StreamRouteType.direct,
      );

      expect(outcome, isA<StreamResolutionOpened>());
      expect(markedOpened, isTrue);
      expect(openedSources.length, 1);
      expect(metadataEvents.single.routeType, StreamRouteType.cached);
      expect(metadataEvents.single.loadedFile?.path, cached.path);
    },
  );

  test('evicts unplayable cached file and rethrows on open failure', () async {
    final cached = File('${tempDir.path}${Platform.pathSeparator}bad.m4a');
    await cached.writeAsBytes([1, 2, 3, 4]);

    final port = _FakeCachePort()..diskHit = cached;
    final resolver = StreamPlaybackResolver(cache: port);

    await expectLater(
      () => resolver.resolveAndOpen(
        song: streamSong(),
        library: library,
        stopwatch: Stopwatch()..start(),
        earlyStreamOpenTimeout: const Duration(seconds: 5),
        isStale: () => false,
        openSource: (source, {timeout}) async => throw StateError('bad file'),
        onMetadata: (_) {},
        onBuffering: ({required buffering, videoId}) {},
        onOpened: () {},
        tryOpenLive: (_) async => false,
        cachedRouteType: StreamRouteType.cached,
        directRouteType: StreamRouteType.direct,
      ),
      throwsStateError,
    );
    expect(port.evicted, isTrue);
  });

  test('opens RAM cache hit and returns RamAudioSource in outcome', () async {
    final buf =
        RamAudioBuffer(videoId: 'abcdefghijk', ext: 'webm', expectedLength: 4)
          ..append([9, 8, 7, 6])
          ..markComplete();
    final port = _FakeCachePort()..ramHit = buf;
    final resolver = StreamPlaybackResolver(cache: port);
    var opened = false;

    final outcome = await resolver.resolveAndOpen(
      song: streamSong(),
      library: library,
      stopwatch: Stopwatch()..start(),
      earlyStreamOpenTimeout: const Duration(seconds: 5),
      isStale: () => false,
      openSource: (source, {timeout}) async {
        expect(source, isA<RamAudioSource>());
      },
      onMetadata: (m) => expect(m.loadedFormat, 'webm'),
      onBuffering: ({required buffering, videoId}) {},
      onOpened: () => opened = true,
      tryOpenLive: (_) async => false,
      cachedRouteType: StreamRouteType.cached,
      directRouteType: StreamRouteType.direct,
    );

    expect(opened, isTrue);
    expect(outcome, isA<StreamResolutionOpened>());
    final ramOutcome = outcome as StreamResolutionOpened;
    expect(ramOutcome.ramSource, isNotNull);
    ramOutcome.ramSource?.close();
  });

  test(
    'retries once on null fetch and opens second attempt download',
    () async {
      final downloaded = File('${tempDir.path}${Platform.pathSeparator}dl.m4a');
      await downloaded.writeAsBytes([5, 6, 7, 8]);

      final port = _FakeCachePort()..queuedDownloads.addAll([null, downloaded]);
      final resolver = StreamPlaybackResolver(cache: port);
      final bufferingStates = <bool>[];

      final outcome = await resolver.resolveAndOpen(
        song: streamSong(),
        library: library,
        stopwatch: Stopwatch()..start(),
        earlyStreamOpenTimeout: const Duration(seconds: 5),
        isStale: () => false,
        openSource: (source, {timeout}) async {},
        onMetadata: (_) {},
        onBuffering: ({required buffering, videoId}) =>
            bufferingStates.add(buffering),
        onOpened: () {},
        tryOpenLive: (_) async => false,
        cachedRouteType: StreamRouteType.cached,
        directRouteType: StreamRouteType.direct,
        retryDelay: const Duration(milliseconds: 10),
      );

      expect(outcome, isA<StreamResolutionOpened>());
      expect(bufferingStates, [true, false]);
    },
  );

  test('falls back to live stream when isKnownLive is true', () async {
    final port = _FakeCachePort()..knownLive = true;
    final resolver = StreamPlaybackResolver(cache: port);
    var triedLive = false;

    final outcome = await resolver.resolveAndOpen(
      song: streamSong(),
      library: library,
      stopwatch: Stopwatch()..start(),
      earlyStreamOpenTimeout: const Duration(seconds: 5),
      isStale: () => false,
      openSource: (source, {timeout}) async {},
      onMetadata: (_) {},
      onBuffering: ({required buffering, videoId}) {},
      onOpened: () {},
      tryOpenLive: (_) async {
        triedLive = true;
        return true;
      },
      cachedRouteType: StreamRouteType.cached,
      directRouteType: StreamRouteType.direct,
      retryDelay: Duration.zero,
    );

    expect(triedLive, isTrue);
    expect(outcome, isA<StreamResolutionOpened>());
  });

  test(
    'returns StreamResolutionFailed with takeFetchFailure when all paths fail',
    () async {
      const failure = StreamFetchFailure(
        kind: StreamFetchFailureKind.unavailable,
        detail: 'Video unavailable',
        videoId: 'abcdefghijk',
      );
      final port = _FakeCachePort()..failure = failure;
      final resolver = StreamPlaybackResolver(cache: port);

      final outcome = await resolver.resolveAndOpen(
        song: streamSong(),
        library: library,
        stopwatch: Stopwatch()..start(),
        earlyStreamOpenTimeout: const Duration(seconds: 5),
        isStale: () => false,
        openSource: (source, {timeout}) async {},
        onMetadata: (_) {},
        onBuffering: ({required buffering, videoId}) {},
        onOpened: () {},
        tryOpenLive: (_) async => false,
        cachedRouteType: StreamRouteType.cached,
        directRouteType: StreamRouteType.direct,
        retryDelay: Duration.zero,
      );

      expect(outcome, isA<StreamResolutionFailed>());
      expect((outcome as StreamResolutionFailed).failure, failure);
    },
  );

  test('returns StreamResolutionSuperseded when token turns stale', () async {
    final port = _FakeCachePort();
    final resolver = StreamPlaybackResolver(cache: port);
    var stale = false;
    port.onEnsure = (_) => stale = true;

    final outcome = await resolver.resolveAndOpen(
      song: streamSong(),
      library: library,
      stopwatch: Stopwatch()..start(),
      earlyStreamOpenTimeout: const Duration(seconds: 5),
      isStale: () => stale,
      openSource: (source, {timeout}) async {},
      onMetadata: (_) {},
      onBuffering: ({required buffering, videoId}) {},
      onOpened: () {},
      tryOpenLive: (_) async => false,
      cachedRouteType: StreamRouteType.cached,
      directRouteType: StreamRouteType.direct,
    );

    expect(outcome, isA<StreamResolutionSuperseded>());
  });
}
