import 'package:path/path.dart' as p;
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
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

/// Remembers every volume playback asks for instead of touching an engine.
class _VolumePlayer extends AudioPlayer {
  double _volume = 1.0;
  final List<double> volumes = [];

  @override
  double get volume => _volume;

  @override
  bool get playing => true;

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
  }) async =>
      const Duration(minutes: 3);

  @override
  Future<void> play() async {}

  @override
  Future<void> pause() async {}

  @override
  Future<void> setSpeed(double speed) async {}

  @override
  Future<void> setLoopMode(LoopMode mode) async {}
}

double _db(double gain) => 20 * math.log(gain) / math.ln10;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final sandbox = Directory.systemTemp.createTempSync('peerm_loudness_');
  setUpAll(() {
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (_) async => sandbox.path);
  });
  tearDownAll(() {
    try {
      if (sandbox.existsSync()) sandbox.deleteSync(recursive: true);
    } catch (_) {}
  });
  setUp(() {
    LoudnessService.resetForTesting();
    PlayerService.debugCubicVolumeOverride = false;
  });
  tearDown(() {
    LoudnessService.debugSupportedOverride = null;
    StreamCacheManager.debugEnsureStreamCachedOverride = null;
    PlayerService.debugCubicVolumeOverride = null;
  });

  test('Playback skips abandoned analysis during the settling delay', () async {
    LoudnessService.debugSettleDelayOverride = const Duration(milliseconds: 1);
    final song = _streamSong('skiptesting');
    var checks = 0;
    final result = await LoudnessService.measure(
      song,
      p.join(sandbox.path, 'skipped.wav'),
      stillWanted: () => ++checks == 1,
    );
    expect(checks, 2);
    expect(result, isNull);
    expect(LoudnessService.isMeasured(song), isFalse);
  }, skip: !Platform.isWindows && !Platform.isAndroid);

  test('A skip followed by replay only queues the current request', () async {
    LoudnessService.debugSettleDelayOverride = const Duration(milliseconds: 5);
    final song = _streamSong('replaycheck');
    final path = p.join(sandbox.path, 'missing-replay.wav');
    var oldChecks = 0;
    var newChecks = 0;
    await Future.wait([
      LoudnessService.measure(song, path, stillWanted: () => ++oldChecks == 1),
      LoudnessService.measure(song, path, stillWanted: () => ++newChecks > 0),
    ]);
    expect(oldChecks, 2);
    expect(newChecks, 2);
    expect(LoudnessService.isMeasured(song), isFalse);
  }, skip: !Platform.isWindows && !Platform.isAndroid);

  group('onsets', () {
    test('survive the compact encoding (to the nearest 10 ms)', () {
      const onsets = [0, 120, 125, 480, 1000, 61234, 200000];
      final decoded =
          LoudnessService.decodeOnsets(LoudnessService.encodeOnsets(onsets));
      expect(decoded, hasLength(onsets.length));
      for (var i = 0; i < onsets.length; i++) {
        expect((decoded[i] - onsets[i]).abs(), lessThanOrEqualTo(5));
      }
    });

    test('the store is written by a background isolate and reads back',
        () async {
      final store = File(p.join(sandbox.path, 'loudness.json'));
      addTearDown(() {
        if (store.existsSync()) store.deleteSync();
      });
      await LoudnessService.load();
      LoudnessService.setSpanForTesting(
        'ddddddddddd',
        const LoudnessAnalysis(
          lufs: -12.5,
          musicStart: 1.5,
          musicEnd: 200.0,
          length: 201.0,
          onsetsMs: [1000, 1500],
        ),
      );

      await LoudnessService.saveNowForTesting();

      final saved = jsonDecode(store.readAsStringSync()) as Map;
      expect(saved['ddddddddddd']['lufs'], -12.5);
      expect(saved['ddddddddddd']['end'], 200.0);
      expect(
        LoudnessService.decodeOnsets(saved['ddddddddddd']['on'] as String),
        [1000, 1500],
      );
      expect(File('${store.path}.tmp').existsSync(), isFalse);
    });

    test('a song saved before onsets keeps its level but is measured again',
        () async {
      final store = File(p.join(sandbox.path, 'loudness.json'));
      addTearDown(() {
        if (store.existsSync()) store.deleteSync();
      });
      store.writeAsStringSync(jsonEncode({
        'aaaaaaaaaaa': {'lufs': -9.0, 'start': 0.5, 'end': 180.0, 'len': 181.0, 'v': 2},
        'bbbbbbbbbbb': {
          'lufs': -10.0, 'start': 0.0, 'end': 100.0, 'len': 100.0, 'v': 2,
          'on': LoudnessService.encodeOnsets(const [1000, 1500]), 'ov': 2,
        },
        // Onsets from the first rule, which also took drum hits.
        'ccccccccccc': {
          'lufs': -11.0, 'start': 0.0, 'end': 90.0, 'len': 90.0, 'v': 2,
          'on': LoudnessService.encodeOnsets(const [500]),
        },
      }));
      await LoudnessService.load();
      final old = _songWithId('aaaaaaaaaaa');
      final fresh = _songWithId('bbbbbbbbbbb');

      expect(LoudnessService.lufsFor(old), -9.0);
      expect(LoudnessService.spanFor(old)?.musicStart, 0.5);
      expect(LoudnessService.isMeasured(old), isFalse,
          reason: 'measured once more to find its onsets');
      expect(LoudnessService.onsetsFor(old), isNull);

      final firstRule = _songWithId('ccccccccccc');
      expect(LoudnessService.lufsFor(firstRule), -11.0);
      expect(LoudnessService.isMeasured(firstRule), isFalse,
          reason: 'onsets from the old rule are found again');
      expect(LoudnessService.onsetsFor(firstRule), isNull);

      expect(LoudnessService.isMeasured(fresh), isTrue);
      expect(LoudnessService.onsetsFor(fresh),
          [const Duration(seconds: 1), const Duration(milliseconds: 1500)]);
    });
  });

  group('gain', () {
    test('an unmeasured song plays unchanged', () {
      expect(LoudnessService.gainForLufs(null), 1.0);
    });

    test('a loud master is turned down to the target', () {
      expect(_db(LoudnessService.gainForLufs(-8)), closeTo(-6, 0.01));
    });

    test('a quiet song is lifted, but by no more than the cap', () {
      expect(_db(LoudnessService.gainForLufs(-17)), closeTo(3, 0.01));
      expect(
        _db(LoudnessService.gainForLufs(-40)),
        closeTo(LoudnessService.maxBoostDb, 0.01),
      );
    });

    test('a stream and its library copy share one measurement', () {
      final stream = _streamSong('dQw4w9WgXcQ');
      final saved = Song(
        id: 'b2c9e2f0-0000-4000-8000-000000000000',
        title: 'Saved copy',
        fileName: 'Saved copy [dQw4w9WgXcQ].m4a',
        size: 1,
        checksum: 'x',
        addedAt: DateTime(2026, 9, 26),
      );
      expect(LoudnessService.keyFor(saved), LoudnessService.keyFor(stream));
    });
  });

  group('playback', () {
    Future<(_VolumePlayer, PlayerService)> playMeasured({
      required bool normalize,
    }) async {
      final file = File('${sandbox.path}/cached.m4a')..writeAsBytesSync([0]);
      StreamCacheManager.debugEnsureStreamCachedOverride =
          (videoId, {required isPreload}) async => file;
      final audio = _VolumePlayer();
      final player = PlayerService(LibraryService(), player: audio);
      await player.setLoudnessNormalization(normalize);
      await player.setVolume(0.8);
      final song = _streamSong('aaaaaaaaaaa');
      LoudnessService.setForTesting('aaaaaaaaaaa', -8);
      await player.playSong(song, queue: [song]);
      // Let the short fade-in finish.
      await Future<void>.delayed(const Duration(milliseconds: 300));
      return (audio, player);
    }

    test('a measured song fades in at its levelled volume', () async {
      final (audio, _) = await playMeasured(normalize: true);
      expect(audio.volume, closeTo(0.8 * LoudnessService.gainForLufs(-8), 0.001));
    });

    test('an unmeasured song starts at the typical level, not unlevelled',
        () async {
      LoudnessService.debugSupportedOverride = true;
      final file = File('${sandbox.path}/fresh.m4a')..writeAsBytesSync([0]);
      StreamCacheManager.debugEnsureStreamCachedOverride =
          (videoId, {required isPreload}) async => file;
      final audio = _VolumePlayer();
      final player = PlayerService(LibraryService(), player: audio);
      await player.setLoudnessNormalization(true);
      await player.setVolume(0.8);
      // The listener's music so far sits around -12 LUFS.
      for (var i = 0; i < 6; i++) {
        LoudnessService.setForTesting('known$i', -12.0 + (i.isEven ? 0.5 : -0.5));
      }
      final song = _streamSong('bbbbbbbbbbb');
      await player.playSong(song, queue: [song]);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      final expected = LoudnessService.gainForLufs(LoudnessService.typicalLufs);
      expect(LoudnessService.typicalLufs, closeTo(-12, 0.51));
      expect(audio.volume, closeTo(0.8 * expected, 0.001));
    });

    test('where songs can never be measured they play as they are', () {
      LoudnessService.debugSupportedOverride = false;
      expect(LoudnessService.startGainFor(_streamSong('ccccccccccc')), 1.0);
      LoudnessService.debugSupportedOverride = true;
      expect(
        LoudnessService.startGainFor(_streamSong('ccccccccccc')),
        LoudnessService.gainForLufs(LoudnessService.defaultTypicalLufs),
      );
    });

    test('with too little measured, the typical level is a modern master', () {
      expect(LoudnessService.typicalLufs, LoudnessService.defaultTypicalLufs);
    });

    test('with normalisation off the song plays at the user volume', () async {
      final (audio, _) = await playMeasured(normalize: false);
      expect(audio.volume, closeTo(0.8, 0.001));
    });

    test('the volume slider still means the same thing on a levelled song',
        () async {
      final (audio, player) = await playMeasured(normalize: true);
      await player.setVolume(0.5);
      expect(player.volume, 0.5);
      expect(audio.volume, closeTo(0.5 * LoudnessService.gainForLufs(-8), 0.001));
    });

    test('on a cubic engine the level is applied as the cube root', () async {
      // mpv (Windows) scales the sound by volume^3: a -6 dB song must ask
      // for cbrt(0.5) of the user volume, or it ends up 18 dB down.
      PlayerService.debugCubicVolumeOverride = true;
      final (audio, _) = await playMeasured(normalize: true);
      final gain = LoudnessService.gainForLufs(-8);
      expect(audio.volume, closeTo(0.8 * math.pow(gain, 1 / 3), 0.001));
      final heard = math.pow(audio.volume, 3) / math.pow(0.8, 3);
      expect(_db(heard.toDouble()), closeTo(-6, 0.01));
    });
  });
}

Song _songWithId(String videoId) => Song(
      id: 'stream_$videoId',
      title: videoId,
      fileName: 'stream_$videoId.m4a',
      size: 0,
      checksum: videoId,
      sourceDeviceId: 'stream',
      addedAt: DateTime(2026, 9, 30),
    );
