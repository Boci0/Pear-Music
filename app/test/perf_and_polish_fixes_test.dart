import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:peerm_app/controllers/app_controller.dart';
import 'package:peerm_app/models/song.dart';
import 'package:peerm_app/screens/playlist_detail_screen.dart';
import 'package:peerm_app/services/history_service.dart';
import 'package:peerm_app/services/identity_service.dart';
import 'package:peerm_app/services/library_service.dart';
import 'package:peerm_app/services/player_service.dart';
import 'package:peerm_app/services/stream_cache_manager.dart';
import 'package:peerm_app/services/youtube_service.dart';
import 'package:peerm_app/widgets/player/player_controls.dart';
import 'package:peerm_app/widgets/player/ribbon_paths.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _StartupPlayer extends PlayerService {
  _StartupPlayer(super.library);

  int starts = 0;

  @override
  Future<void> init() async {
    starts++;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final sandbox = Directory.systemTemp.createTempSync('peerm_perf_polish_');

  setUpAll(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => sandbox.path,
        );
  });

  tearDownAll(() {
    StreamCacheManager.resetDisposedForTesting();
    try {
      sandbox.deleteSync(recursive: true);
    } catch (_) {}
  });

  test('ribbonPointsInto and ribbonCurveInto match allocating helpers and reuse buffers', () {
    const levels = [0.1, 0.5, 0.9, 0.3, 0.7];
    final expectedPoints = ribbonPoints(
      levels,
      width: 240,
      baseY: 100,
      maxHeight: 40,
      padding: 8,
      floor: 2,
      scale: 0.85,
    );

    final buf = <Offset>[];
    final first = ribbonPointsInto(
      buf,
      levels,
      width: 240,
      baseY: 100,
      maxHeight: 40,
      padding: 8,
      floor: 2,
      scale: 0.85,
    );
    expect(identical(first, buf), isTrue);
    expect(first, expectedPoints);

    final second = ribbonPointsInto(
      buf,
      levels,
      width: 240,
      baseY: 100,
      maxHeight: 40,
      padding: 8,
      floor: 2,
      scale: 0.85,
    );
    expect(identical(second, buf), isTrue);
    expect(second, expectedPoints);

    final expectedPath = ribbonCurve(expectedPoints, closeAtY: 110);
    final reusedPath = Path();
    final filledPath = ribbonCurveInto(reusedPath, buf, closeAtY: 110);
    expect(identical(filledPath, reusedPath), isTrue);
    expect(filledPath.getBounds(), expectedPath.getBounds());
  });

  test('StreamCacheManager warmUp indexes cached paths and short-circuits misses', () async {
    StreamCacheManager.resetDisposedForTesting();
    final dir = await StreamCacheManager.getCacheDirectory();
    final f = File(p.join(dir.path, 'fastpath123.m4a'))
      ..writeAsBytesSync(List.filled(60000, 7));

    await StreamCacheManager.warmUp();

    final hit = await StreamCacheManager.getCachedFile('fastpath123');
    expect(hit?.path, f.path);
    expect(await StreamCacheManager.getCachedFile('absent99999'), isNull);

    await StreamCacheManager.evictUnplayable(f);
    expect(await StreamCacheManager.getCachedFile('fastpath123'), isNull);

    StreamCacheManager.dispose();
    // Should return cleanly without spawning a spare yt-dlp process.
    await StreamCacheManager.prewarmDesktopYtDlp();
    StreamCacheManager.resetDisposedForTesting();
  });

  test('preloaded startup keeps the same library and attaches listeners once',
      () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final library = LibraryService()..debugBaseDirectory = sandbox;
    await library.init();
    final player = _StartupPlayer(library);
    final controller = AppController(
      identity: IdentityService(prefs),
      library: library,
      player: player,
      youtube: YoutubeService(),
    );
    addTearDown(() {
      controller.dispose();
      player.dispose();
      library.dispose();
    });

    var libraryChanges = 0;
    library.addListener(() => libraryChanges++);
    await controller.initWithLoadedLibrary();
    expect(libraryChanges, 0, reason: 'a second library.init would notify');
    expect(player.starts, 1);

    var forwarded = 0;
    controller.addListener(() => forwarded++);
    await library.init();
    expect(forwarded, 1);
  });

  test('AppController.disposeAll prevents post-dispose notifyListeners crashes', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final identity = IdentityService(prefs);
    final library = LibraryService();
    final history = HistoryService(prefs);
    final player = PlayerService(library, identity: identity, history: history);
    final controller = AppController(
      identity: identity,
      library: library,
      player: player,
      youtube: YoutubeService(),
      history: history,
    );

    await controller.disposeAll();
    expect(() => controller.notifyListeners(), returnsNormally);
    StreamCacheManager.resetDisposedForTesting();
  });

  testWidgets('PlayerVolumeSlider stays synced with external volume changes after mute', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final identity = IdentityService(prefs);
    final library = LibraryService();
    final history = HistoryService(prefs);
    final player = PlayerService(library, identity: identity, history: history);
    addTearDown(player.dispose);

    // setVolume updates volumeNotifier synchronously before awaiting the
    // unmocked just_audio channel in widget tests.
    unawaited(player.setVolume(0.6));

    await tester.pumpWidget(
      ChangeNotifierProvider<PlayerService>.value(
        value: player,
        child: const MaterialApp(
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 260,
                child: PlayerVolumeSlider(accent: Colors.green),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.text('60%'), findsOneWidget);

    // Tap the Mute icon: volume drops to 0% without pinning _dragValue.
    await tester.tap(find.byTooltip('Mute'));
    await tester.pump();
    expect(find.text('0%'), findsOneWidget);

    // External volume change (e.g. from another slider) must immediately reflect.
    unawaited(player.setVolume(0.75));
    await tester.pump();
    expect(find.text('75%'), findsOneWidget);
  });

  testWidgets('PlayerTransport exposes Previous and Next tooltips', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final identity = IdentityService(prefs);
    final library = LibraryService();
    final history = HistoryService(prefs);
    final player = PlayerService(library, identity: identity, history: history);
    final controller = AppController(
      identity: identity,
      library: library,
      player: player,
      youtube: YoutubeService(),
      history: history,
    );
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<AppController>.value(value: controller),
          ChangeNotifierProvider<PlayerService>.value(value: player),
        ],
        child: MaterialApp(
          home: Scaffold(
            body: Center(
              child: PlayerTransport(player: player, controller: controller),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.byTooltip('Previous'), findsOneWidget);
    expect(find.byTooltip('Next'), findsOneWidget);
  });

  testWidgets('PlaylistDetailScreen filter keeps keyboard focus on 0-match transition', (tester) async {
    tester.view.physicalSize = const Size(1100, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    late Directory libDir;
    late LibraryService library;
    late IdentityService identity;
    late HistoryService history;
    late String playlistId;

    await tester.runAsync(() async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      identity = IdentityService(prefs);
      libDir = await Directory.systemTemp.createTemp('peerm_focus_lib_');
      library = LibraryService()..debugBaseDirectory = libDir;
      await library.init();
      history = HistoryService(prefs);
      final fileA = File(p.join(libDir.path, 'alpha.mp3'))
        ..writeAsBytesSync(List<int>.generate(10000, (i) => (i * 3) % 256));
      final fileB = File(p.join(libDir.path, 'beta.mp3'))
        ..writeAsBytesSync(List<int>.generate(10000, (i) => (i * 7) % 256));
      final added = await library.addLocalFiles([fileA, fileB]);
      final playlist = await library.createPlaylist('Focus Test');
      await library.addSongToPlaylist(playlist.id, added[0].id);
      await library.addSongToPlaylist(playlist.id, added[1].id);
      playlistId = playlist.id;
    });
    addTearDown(() async {
      await tester.runAsync(() async {
        try {
          if (await libDir.exists()) await libDir.delete(recursive: true);
        } catch (_) {}
      });
    });

    final player = PlayerService(library, identity: identity, history: history);
    final controller = AppController(
      identity: identity,
      library: library,
      player: player,
      youtube: YoutubeService(),
      history: history,
    );
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<AppController>.value(value: controller),
          ChangeNotifierProvider<PlayerService>.value(value: player),
          ChangeNotifierProvider<IdentityService>.value(value: identity),
          ChangeNotifierProvider<LibraryService>.value(value: library),
        ],
        child: MaterialApp(
          home: PlaylistDetailScreen(playlistId: playlistId),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final filterFinder = find.byKey(const ValueKey('playlist_filter'));
    expect(filterFinder, findsOneWidget);

    await tester.tap(filterFinder);
    await tester.pump();
    await tester.enterText(filterFinder, 'zzzzz');
    await tester.pump();

    expect(find.text('No songs in this playlist match "zzzzz"'), findsOneWidget);
    final editable = tester.widget<EditableText>(
      find.descendant(of: filterFinder, matching: find.byType(EditableText)),
    );
    expect(
      editable.focusNode.hasFocus,
      isTrue,
      reason: 'filter field must stay mounted and focused when results drop to zero',
    );
  });

  test('LibraryService O(1) checksum/videoId indices and single-pass pruneMissingSongs', () async {
    final dir = await Directory.systemTemp.createTemp('peerm_lib_idx_');
    addTearDown(() async {
      try {
        if (await dir.exists()) await dir.delete(recursive: true);
      } catch (_) {}
    });

    final lib = LibraryService()..debugBaseDirectory = dir;
    await lib.init();
    final srcA = File(p.join(dir.path, 'Track [dQw4w9WgXcQ].mp3'))
      ..writeAsBytesSync(List<int>.generate(4096, (i) => (i * 11) % 256));
    final srcB = File(p.join(dir.path, 'Plain Local.mp3'))
      ..writeAsBytesSync(List<int>.generate(4096, (i) => (i * 17) % 256));
    final added = await lib.addLocalFiles([srcA, srcB]);
    expect(added, hasLength(2));

    // O(1) checksum lookup
    expect(lib.findByChecksum(added[0].checksum)?.id, added[0].id);
    expect(lib.findByChecksum(''), isNull);

    // O(1) videoId lookup (and removal when pruned)
    final songWithVid = added[0];
    expect(lib.findByVideoId('dQw4w9WgXcQ'), isEmpty); // addLocalFiles renames to uuid.ext
    // Test index directly via setSongsForTesting with a bracketed fileName.
    final indexed = Song(
      id: songWithVid.id,
      title: songWithVid.title,
      fileName: 'Song [dQw4w9WgXcQ].m4a',
      size: songWithVid.size,
      checksum: songWithVid.checksum,
      addedAt: songWithVid.addedAt,
    );
    await File(p.join(lib.libraryDir.path, indexed.fileName))
        .writeAsBytes(List<int>.filled(1024, 3));
    lib.setSongsForTesting([indexed, added[1]]);
    lib.debugMarkFilesOnDisk([indexed.id, added[1].id]);
    expect(lib.findByVideoId('dQw4w9WgXcQ').single.id, indexed.id);
    expect(lib.findLocalByVideoId('dQw4w9WgXcQ')?.id, indexed.id);

    // Delete added[1]'s audio file on disk and verify single-pass prune removes it.
    await lib.songFile(added[1]).delete();
    final pruned = await lib.pruneMissingSongs();
    expect(pruned, 1);
    expect(lib.findById(added[1].id), isNull);
    expect(lib.findByChecksum(added[1].checksum), isNull);
    expect(lib.findLocalByVideoId('dQw4w9WgXcQ')?.id, indexed.id);
  });
}
