import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:path/path.dart' as p;
import 'package:peerm_app/models/song.dart';
import 'package:peerm_app/services/library_service.dart';
import 'package:peerm_app/services/loudness_meter.dart';
import 'package:peerm_app/services/loudness_service.dart';
import 'package:peerm_app/services/player_service.dart';
import 'package:peerm_app/services/stream_cache_manager.dart';

Song _streamSong(String videoId) => Song(
      id: 'stream_$videoId',
      title: 'Song $videoId',
      fileName: 'stream_$videoId.m4a',
      size: 0,
      checksum: 'stream_$videoId',
      sourceDeviceId: 'stream',
      addedAt: DateTime(2026, 9, 26),
    );

/// Records what playback asks of an engine. The main player reports a
/// one-minute song and whatever [position] a test sets. With [advances] the
/// position also moves on in real time while playing, like a real engine
/// (the crossfade tail relies on that to know it is audible).
class _FakePlayer extends AudioPlayer {
  _FakePlayer({this.advances = false, this.startUp = Duration.zero})
      : super(handleAudioSessionActivation: false);

  final bool advances;

  /// How long after play or a seek its output takes to start moving.
  final Duration startUp;
  final List<String> loaded = [];
  final List<double> volumes = [];
  final List<double> openVolumes = [];
  Duration position_ = Duration.zero;
  final Stopwatch _clock = Stopwatch();
  double _volume = 1.0;
  bool _playing = false;
  int stops = 0;
  int disposes = 0;

  @override
  double get volume => _volume;

  @override
  bool get playing => _playing;

  @override
  Duration get position {
    if (!advances || !_playing || _clock.elapsed <= startUp) return position_;
    return position_ + _clock.elapsed - startUp;
  }

  void _settleClock() {
    position_ = position;
    _clock
      ..stop()
      ..reset();
  }

  @override
  Duration? get duration => const Duration(minutes: 1);

  @override
  Future<void> setVolume(double volume) async {
    _volume = volume;
    volumes.add(volume);
  }

  @override
  Future<Duration?> setAudioSource(
    AudioSource source, {
    bool preload = true,
    int? initialIndex,
    Duration? initialPosition,
  }) async {
    openVolumes.add(volume);
    loaded.add(p.basename((source as UriAudioSource).uri.toFilePath()));
    _settleClock();
    if (initialPosition != null) position_ = initialPosition;
    return const Duration(minutes: 1);
  }

  int seeks = 0;

  @override
  Future<void> seek(Duration? position, {int? index}) async {
    seeks++;
    _settleClock();
    if (position != null) position_ = position;
    if (_playing) _clock.start();
  }

  @override
  Future<void> play() async {
    _playing = true;
    _clock.start();
  }

  @override
  Future<void> pause() async {
    _settleClock();
    _playing = false;
  }

  @override
  Future<void> stop() async {
    _settleClock();
    _playing = false;
    stops++;
  }

  @override
  Future<void> dispose() async {
    _settleClock();
    _playing = false;
    disposes++;
  }

  @override
  Future<void> setSpeed(double speed) async {}

  @override
  Future<void> setLoopMode(LoopMode mode) async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final sandbox = Directory.systemTemp.createTempSync('peerm_crossfade_');
  setUpAll(() async {
    // A song that is not cached fails at once instead of starting a real
    // yt-dlp, which a dev machine may have on PATH.
    StreamCacheManager.debugEnsureStreamCachedOverride =
        (videoId, {required isPreload}) async => null;
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (_) async => sandbox.path);
    // Both songs are already cached, like a preloaded next song.
    final cache = await StreamCacheManager.getCacheDirectory();
    for (final id in ['aaaaaaaaaaa', 'bbbbbbbbbbb']) {
      File(p.join(cache.path, '$id.m4a')).writeAsBytesSync(List.filled(60000, 1));
      await StreamCacheManager.getCachedFile(id);
    }
  });
  tearDownAll(() {
    try {
      sandbox.deleteSync(recursive: true);
    } catch (_) {}
  });

  Future<(_FakePlayer, _FakePlayer, PlayerService)> playFirst({
    required int crossfadeSeconds,
  }) async {
    final main = _FakePlayer();
    final tail = _FakePlayer(advances: true);
    final player = PlayerService(
      LibraryService(),
      player: main,
      tailPlayerFactory: () => tail,
    );
    await player.setLoudnessNormalization(false);
    await player.setCrossfadeSeconds(crossfadeSeconds);
    final first = _streamSong('aaaaaaaaaaa');
    final second = _streamSong('bbbbbbbbbbb');
    await player.playSong(first, queue: [first, second]);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    return (main, tail, player);
  }

  /// The handover waits for the tail to be playing for a moment, so wait for
  /// the song to change (plus a beat for it to load) rather than a fixed time.
  Future<void> untilSong(PlayerService player, String id) async {
    final deadline = DateTime.now().add(const Duration(seconds: 3));
    while (DateTime.now().isBefore(deadline) && player.currentSong?.id != id) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }

  test('local open is muted once and volume still fades in', () async {
    final library = LibraryService();
    await library.init();
    final source = File(p.join(sandbox.path, 'handoff.mp3'))
      ..writeAsBytesSync(List.filled(4096, 7));
    final song = (await library.addLocalFiles([source])).single;
    final engine = _FakePlayer();
    final player = PlayerService(library, player: engine);
    await player.setLoudnessNormalization(false);
    for (var play = 0; play < 2; play++) {
      engine.volumes.clear();
      await player.playSong(song, queue: [song]);
      expect(engine.openVolumes.last, 0);
      expect(engine.volumes.where((v) => v == 0), hasLength(1));
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(engine.volume, greaterThan(0));
      expect(engine.volumes.any((v) => v > 0 && v < engine.volume), isTrue);
    }
    await player.pause();
  });


  test('near the end the song hands over to the next one while it fades out',
      () async {
    final (main, tail, player) = await playFirst(crossfadeSeconds: 1);
    main.position_ = const Duration(seconds: 59, milliseconds: 200);

    player.debugCrossfadeTick(main.position_);
    await untilSong(player, 'stream_bbbbbbbbbbb');

    expect(tail.loaded, ['aaaaaaaaaaa.m4a'],
        reason: 'the tail finishes the ending song from its own file');
    expect(tail.position_,
        greaterThanOrEqualTo(const Duration(seconds: 59, milliseconds: 200)),
        reason: 'it picks up where the main player is (a little ahead, so '
            'it lines up once its output is running)');
    expect(tail.playing, isTrue);
    expect(main.loaded, ['aaaaaaaaaaa.m4a', 'bbbbbbbbbbb.m4a'],
        reason: 'the main player moves on without waiting for the end');
    expect(player.currentSong?.id, 'stream_bbbbbbbbbbb');

    // The fades run on real timers; wait for them rather than a fixed time
    // so a busy machine does not fail the test.
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (DateTime.now().isBefore(deadline) &&
        (tail.disposes == 0 || (main.volume - player.volume).abs() > 0.001)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(tail.volumes.last, closeTo(0, 0.001));
    expect(tail.stops, greaterThan(0), reason: 'the tail stops once faded out');
    expect(tail.disposes, greaterThan(0),
        reason: 'the tail player is disposed once faded out');
    expect(main.volume, closeTo(player.volume, 0.001),
        reason: 'the next song has faded all the way in');
  });

  test('the ending song stays audible until the tail is actually playing',
      () async {
    // Both engines keep time here, so the tail's start-up delay shows up as
    // a real lag behind the main player.
    final main = _FakePlayer(advances: true);
    final tail = _FakePlayer(
      advances: true,
      startUp: const Duration(milliseconds: 150),
    );
    final player = PlayerService(
      LibraryService(),
      player: main,
      tailPlayerFactory: () => tail,
    );
    await player.setLoudnessNormalization(false);
    await player.setCrossfadeSeconds(1);
    final first = _streamSong('aaaaaaaaaaa');
    final second = _streamSong('bbbbbbbbbbb');
    await player.playSong(first, queue: [first, second]);
    final settle = DateTime.now().add(const Duration(seconds: 3));
    while (DateTime.now().isBefore(settle) &&
        (main.volume - player.volume).abs() > 0.001) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    final playingVolume = main.volume;
    expect(playingVolume, greaterThan(0));

    await main.seek(const Duration(seconds: 59, milliseconds: 200));
    player.debugCrossfadeTick(main.position);
    await Future<void>.delayed(const Duration(milliseconds: 60));

    // The tail is still starting up: it is muted and the main player still
    // carries the song, so there is no gap.
    expect(tail.playing, isTrue);
    expect(tail.volume, 0);
    expect(main.volume, playingVolume);

    final deadline = DateTime.now().add(const Duration(seconds: 3));
    while (DateTime.now().isBefore(deadline) &&
        player.currentSong?.id != 'stream_bbbbbbbbbbb') {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(player.currentSong?.id, 'stream_bbbbbbbbbbb');
    expect(tail.volumes, contains(playingVolume),
        reason: 'the tail took over at the level the song was playing at');
    // It started ahead by its start-up time, so the slice the main player
    // already played is not heard twice, and it was never seeked into line:
    // on Android a seek restarts the output, which is itself a gap.
    expect(tail.position_,
        greaterThan(const Duration(seconds: 59, milliseconds: 300)));
    expect(tail.seeks, 0);
    // The sound moved across in a few steps, not one hard switch.
    expect(tail.volumes.where((v) => v > 0 && v < playingVolume), isNotEmpty);
  });

  test('crossfade off lets the song play to its end', () async {
    final (main, tail, player) = await playFirst(crossfadeSeconds: 0);
    main.position_ = const Duration(seconds: 59, milliseconds: 200);
    player.debugCrossfadeTick(main.position_);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(tail.loaded, isEmpty);
    expect(main.loaded, ['aaaaaaaaaaa.m4a']);
  });

  test('before the fade window nothing happens', () async {
    final (main, tail, player) = await playFirst(crossfadeSeconds: 1);
    main.position_ = const Duration(seconds: 50);
    player.debugCrossfadeTick(main.position_);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(tail.loaded, isEmpty);
    expect(player.currentSong?.id, 'stream_aaaaaaaaaaa');
  });

  test('pausing during the fade silences the ending song too', () async {
    final (main, tail, player) = await playFirst(crossfadeSeconds: 1);
    main.position_ = const Duration(seconds: 59, milliseconds: 200);
    player.debugCrossfadeTick(main.position_);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(tail.playing, isTrue);

    await player.pause();
    expect(tail.playing, isFalse);
  });

  test('the last song in the queue is not crossfaded', () async {
    final main = _FakePlayer();
    final tail = _FakePlayer(advances: true);
    final player = PlayerService(
      LibraryService(),
      player: main,
      tailPlayerFactory: () => tail,
    );
    await player.setCrossfadeSeconds(1);
    final only = _streamSong('aaaaaaaaaaa');
    await player.playSong(only, queue: [only]);
    main.position_ = const Duration(seconds: 59, milliseconds: 200);
    player.debugCrossfadeTick(main.position_);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(tail.loaded, isEmpty);
  });

  group('with shuffle on', () {
    Future<(_FakePlayer, _FakePlayer, PlayerService)> playShuffled(
      List<String> ids,
    ) async {
      final main = _FakePlayer();
      final tail = _FakePlayer(advances: true);
      final player = PlayerService(
        LibraryService(),
        player: main,
        tailPlayerFactory: () => tail,
      );
      await player.setLoudnessNormalization(false);
      await player.setCrossfadeSeconds(1);
      final songs = [for (final id in ids) _streamSong(id)];
      player.toggleShuffle();
      await player.playSong(songs.first, queue: songs);
      await Future<void>.delayed(const Duration(milliseconds: 150));
      return (main, tail, player);
    }

    test('the fade moves to a song that is ready, never one still to download',
        () async {
      for (var run = 0; run < 5; run++) {
        final (main, tail, player) = await playShuffled(
          ['aaaaaaaaaaa', 'ccccccccccc', 'bbbbbbbbbbb', 'ddddddddddd'],
        );
        main.position_ = const Duration(seconds: 59, milliseconds: 200);
        player.debugCrossfadeTick(main.position_);
        await untilSong(player, 'stream_bbbbbbbbbbb');
        expect(tail.loaded, ['aaaaaaaaaaa.m4a']);
        expect(player.currentSong?.id, 'stream_bbbbbbbbbbb');
      }
    });

    test('when nothing is ready the song plays out without a fade', () async {
      final (main, tail, player) =
          await playShuffled(['aaaaaaaaaaa', 'ccccccccccc']);
      main.position_ = const Duration(seconds: 59, milliseconds: 200);
      player.debugCrossfadeTick(main.position_);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(tail.loaded, isEmpty);
      expect(player.currentSong?.id, 'stream_aaaaaaaaaaa');
    });
  });

  group('silence skipping', () {
    // Music from 2 s to 55 s of a one-minute file.
    const span = LoudnessAnalysis(
      lufs: -14,
      musicStart: 2,
      musicEnd: 55,
      length: 60,
    );
    setUp(() {
      LoudnessService.resetForTesting();
      LoudnessService.setSpanForTesting('aaaaaaaaaaa', span);
    });
    tearDown(LoudnessService.resetForTesting);

    test('a silent intro is skipped, keeping a moment of lead-in', () async {
      final (main, _, _) = await playFirst(crossfadeSeconds: 0);
      expect(main.position_, const Duration(milliseconds: 1500));
    });

    test('a silent outro moves on to the next song', () async {
      final (main, tail, player) = await playFirst(crossfadeSeconds: 0);
      main.position_ = const Duration(seconds: 54, milliseconds: 900);
      player.debugCrossfadeTick(main.position_);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(player.currentSong?.id, 'stream_aaaaaaaaaaa',
          reason: 'the music is not over yet');

      main.position_ = const Duration(seconds: 55, milliseconds: 100);
      player.debugCrossfadeTick(main.position_);
      await Future<void>.delayed(const Duration(milliseconds: 600));
      expect(player.currentSong?.id, 'stream_aaaaaaaaaaa',
          reason: 'the tail fades out before the next song starts');
      expect(main.volume, lessThan(0.6));

      // Moving on follows the fade and loading the next song.
      for (var i = 0; i < 60 && player.currentSong?.id != 'stream_bbbbbbbbbbb'; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(player.currentSong?.id, 'stream_bbbbbbbbbbb');
      expect(tail.loaded, isEmpty);
    });

    test('seeking back during the outro fade stays on the song', () async {
      final (main, _, player) = await playFirst(crossfadeSeconds: 0);
      main.position_ = const Duration(seconds: 55, milliseconds: 100);
      player.debugCrossfadeTick(main.position_);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(main.volume, lessThan(player.volume), reason: 'fading out');
      await player.seek(const Duration(seconds: 30));
      main.position_ = const Duration(seconds: 30);
      expect(main.volume, closeTo(player.volume, 0.001),
          reason: 'the seek brings the volume straight back');
      await Future<void>.delayed(const Duration(milliseconds: 1600));
      expect(player.currentSong?.id, 'stream_aaaaaaaaaaa');
      expect(main.volume, closeTo(player.volume, 0.001));
    });

    test('a crossfade ends where the music does, not at the end of the file',
        () async {
      final (main, tail, player) = await playFirst(crossfadeSeconds: 1);
      main.position_ = const Duration(seconds: 54, milliseconds: 400);
      player.debugCrossfadeTick(main.position_);
      await untilSong(player, 'stream_bbbbbbbbbbb');
      expect(tail.loaded, ['aaaaaaaaaaa.m4a']);
      expect(player.currentSong?.id, 'stream_bbbbbbbbbbb');
    });

    test('a span from a different file length is ignored', () async {
      LoudnessService.setSpanForTesting(
        'aaaaaaaaaaa',
        const LoudnessAnalysis(lufs: -14, musicStart: 0, musicEnd: 55, length: 1200),
      );
      final (main, _, player) = await playFirst(crossfadeSeconds: 0);
      main.position_ = const Duration(seconds: 56);
      player.debugCrossfadeTick(main.position_);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(player.currentSong?.id, 'stream_aaaaaaaaaaa');
    });
  });

  group('inactivity guard', () {
    test('songs that start on their own do not count as the listener being there',
        () async {
      final (_, _, player) = await playFirst(crossfadeSeconds: 0);
      final away = DateTime.now().subtract(const Duration(hours: 3));
      player.debugLastInteraction = away;

      await player.next();
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(player.currentSong?.id, 'stream_bbbbbbbbbbb');
      expect(player.debugLastInteraction, away);

      await player.next(userAction: true);
      expect(player.debugLastInteraction.isAfter(away), isTrue);
    });
  });
}
