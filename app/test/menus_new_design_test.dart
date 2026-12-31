import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerm_app/controllers/app_controller.dart';
import 'package:peerm_app/controllers/music_downloads.dart';
import 'package:peerm_app/widgets/add_music.dart';
import 'package:peerm_app/widgets/download_progress.dart';
import 'package:peerm_app/models/song.dart';
import 'package:peerm_app/services/history_service.dart';
import 'package:peerm_app/services/identity_service.dart';
import 'package:peerm_app/services/library_service.dart';
import 'package:peerm_app/services/player_service.dart';
import 'package:peerm_app/services/youtube_service.dart';
import 'package:peerm_app/widgets/import_export_sheet.dart';
import 'package:peerm_app/widgets/pear_sheet.dart';
import 'package:peerm_app/widgets/playlist_actions.dart';
import 'package:peerm_app/widgets/playlist_options.dart';
import 'package:peerm_app/widgets/playlist_dialogs.dart';
import 'package:peerm_app/screens/playlists_screen.dart';
import 'package:peerm_app/widgets/player/playback_speed_dialog.dart';
import 'package:peerm_app/widgets/player/queue_bottom_sheet.dart';
import 'package:peerm_app/widgets/player/sleep_timer_dialog.dart';
import 'package:peerm_app/widgets/song_tile.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

Song _song() => Song(
      id: 's1',
      title: 'A rather long song title that needs to be cut off somewhere',
      fileName: 'a.mp3',
      size: 7 * 1024 * 1024,
      checksum: 'chk',
      durationMs: 3 * 60 * 1000,
      addedAt: DateTime(2026, 1, 1),
    );

/// With New design on the Android menus, sheets and dialogs use the Graphite
/// frame; with it off they stay as they were. Actions keep firing either way.
void main() {
  setUpAll(() {
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      return Directory.systemTemp.path;
    });
  });

  late AppController controller;
  late PlayerService player;

  /// Pumps a single button that runs [open] when tapped.
  Future<void> pump(
    WidgetTester tester, {
    required double width,
    required void Function(BuildContext) open,
    Widget? extra,
    TargetPlatform? platform,
  }) async {
    tester.view.physicalSize = Size(width, 920);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final identity = IdentityService(prefs);
    final library = LibraryService();
    final history = HistoryService(prefs);
    player = PlayerService(library, identity: identity, history: history);
    controller = AppController(
      identity: identity,
      library: library,
      player: player,
      youtube: YoutubeService(),
      history: history,
    );
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<AppController>.value(value: controller),
          ChangeNotifierProvider<PlayerService>.value(value: player),
          ChangeNotifierProvider<IdentityService>.value(value: identity),
          ChangeNotifierProvider<LibraryService>.value(value: library),
          ChangeNotifierProvider<HistoryService>.value(value: history),
        ],
        child: MaterialApp(
          theme: ThemeData.dark().copyWith(platform: platform),
          home: Scaffold(
            body: Builder(
              builder: (context) => Column(
                children: [
                  TextButton(
                    onPressed: () => open(context),
                    child: const Text('OPEN'),
                  ),
                  ?extra,
                ],
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  Future<void> open(WidgetTester tester) async {
    await tester.tap(find.text('OPEN'));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 400));
  }

  for (final platform in [TargetPlatform.android, TargetPlatform.windows]) {
    final width = platform == TargetPlatform.android ? 320.0 : 1100.0;

    testWidgets('follow a download across panels on $platform', (tester) async {
      await pump(tester, width: width, platform: platform,
        open: (c) => openAddMusic(c, controller));
      final token = DownloadCancellation();
      final job = MusicDownload(_song(), cancelToken: token);
      final downloads = controller.downloads;
      var changes = 0;
      downloads.addListener(() => changes++);
      downloads.start(job);
      await open(tester);
      expect(find.text('Choose files'), findsOneWidget);
      expect(find.text('Preparing…'), findsOneWidget);
      job.update(100, 0);
      await tester.pump();
      expect(find.text('Downloading'), findsOneWidget);
      job.update(100, 400);
      await tester.pump();
      expect(changes, 1);
      await tester.tap(find.text('25%'));
      await tester.pumpAndSettle();
      expect(find.text('100 B of 400 B'), findsOneWidget);
      await tester.tap(find.text('Keep browsing'));
      await tester.pumpAndSettle();
      expect(token.isCancelled, isFalse);
      expect(downloads.forSong('s1'), same(job));
      await tester.tap(find.byType(ActiveDownload));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel'));
      await tester.pump();
      expect(token.isCancelled, isTrue);
      downloads.finish(job, error: 'Cancelled.');
      await tester.pumpAndSettle();
      expect(find.text('Cancelled'), findsOneWidget);
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      expect(find.byType(ActiveDownload), findsNothing);
      expect(changes, 2);
    });

    testWidgets('completed download clears the row on $platform', (tester) async {
      await pump(tester, width: width, platform: platform, open: (_) {},
        extra: Builder(builder: (context) => DownloadIndicator(controller, 's1')));
      final job = MusicDownload(_song(), videoHeight: 720)..update(44, 100);
      controller.downloads.start(job);
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Download progress'));
      await tester.pumpAndSettle();
      expect(find.textContaining('720p'), findsOneWidget);
      job.update(100, 100);
      await tester.pump();
      expect(find.text('Finishing…'), findsOneWidget);
      controller.downloads.finish(job);
      await tester.pumpAndSettle();
      expect(find.text('Saved to library'), findsOneWidget);
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      expect(find.byTooltip('Download progress'), findsNothing);
    });

    testWidgets('playlist name validation and keyboard on $platform', (tester) async {
      String? result;
      await pump(tester, width: width, platform: platform, open: (c) async {
        result = await askPlaylistName(c);
      });
      await open(tester);
      if (platform == TargetPlatform.android) {
        tester.view.physicalSize = const Size(320, 600);
        tester.view.viewInsets = const FakeViewPadding(bottom: 310);
        await tester.pumpAndSettle();
      }
      final input = find.byType(TextFormField);
      await tester.enterText(input, '   ');
      await tester.pump();
      expect(tester.widget<FilledButton>(find.byType(FilledButton)).onPressed, isNull);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(input, findsOneWidget);
      await tester.enterText(input, '  Coast  ');
      await tester.pumpAndSettle();
      expect(find.text('Create').hitTestable(), findsOneWidget);
      await tester.tap(find.text('Create'));
      await tester.pumpAndSettle();
      expect(result, 'Coast');
      expect(tester.takeException(), isNull);
    });

    testWidgets('filter and add missing tracks on $platform', (tester) async {
      final first = _song();
      final second = Song(
        id: 's2', title: 'Second', fileName: 'second.mp3',
        size: 1, checksum: 'b', addedAt: DateTime(2026),
      );
      await pump(tester, width: width, platform: platform,
        open: (c) => addSongsToPlaylist(c, controller, [first, second]));
      final list = await controller.createPlaylist('Quiet');
      await controller.createPlaylist('Other');
      await controller.addSongToPlaylist(list.id, first.id, song: first);
      await open(tester);
      expect(find.text('1 of 2 already added'), findsOneWidget);
      await tester.enterText(find.byKey(const ValueKey('playlist_search')), 'QUI');
      await tester.pump();
      expect(find.text('Other'), findsNothing);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(controller.playlists.firstWhere((p) => p.id == list.id).songIds,
        ['s1', 's2']);
    });

    testWidgets('create, rename and confirm deletion on $platform', (tester) async {
      await pump(tester, width: width, platform: platform, open: (c) {
        if (controller.playlists.isEmpty) {
          addSongsToPlaylist(c, controller, [_song()]);
        } else {
          openPlaylistOptions(c, controller.playlists.single);
        }
      });
      Future<void> choose(String key) async {
        await tester.tap(find.byKey(ValueKey(key)));
        await tester.pumpAndSettle();
      }
      Future<void> submit(String name) async {
        await tester.enterText(find.byType(TextFormField), name);
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await tester.pumpAndSettle();
      }
      await open(tester);
      await choose('picker_create');
      await submit('Dusk');
      expect(controller.playlists.single.songIds, ['s1']);
      await open(tester);
      await choose('playlist_option_rename');
      await submit('Night');
      expect(controller.playlists.single.name, 'Night');
      for (final action in ['Cancel', 'Delete']) {
        await open(tester);
        await choose('playlist_option_delete');
        await tester.tap(find.text(action).last);
        await tester.pumpAndSettle();
        expect(controller.playlists.length, action == 'Cancel' ? 1 : 0);
      }
    });

    testWidgets('fine speed adjustment and reset on $platform', (tester) async {
      await pump(
        tester,
        width: width,
        platform: platform,
        open: (c) => showPlaybackSpeedDialog(c, player),
      );
      await open(tester);
      await tester.tap(find.byTooltip('Faster'));
      await tester.pumpAndSettle();
      expect(player.speed, 1.05);
      final ruler = find.byKey(const ValueKey('speed_ruler'));
      await tester.drag(ruler, const Offset(80, 0));
      await tester.pumpAndSettle();
      expect(player.speed, greaterThan(1.25));
      expect(player.speed * 20, closeTo((player.speed * 20).round(), .001));
      await tester.tap(find.byTooltip('Reset'));
      await tester.pumpAndSettle();
      expect(player.speed, 1);
      expect(ruler, findsNothing);
    });

    testWidgets('replace and cancel sleep timer on $platform', (tester) async {
      await pump(
        tester,
        width: width,
        platform: platform,
        open: (c) => showSleepTimerDialog(c, player),
      );
      await open(tester);
      await tester.tap(find.text('1 hour'));
      await tester.pumpAndSettle();
      expect(player.sleepTimerRemaining!.inMinutes, greaterThanOrEqualTo(59));
      await open(tester);
      expect(find.textContaining('Stops at'), findsOneWidget);
      await tester.tap(find.text('End of song'));
      await tester.pumpAndSettle();
      expect(player.sleepTimerEndOfSong, isTrue);
      await open(tester);
      await tester.tap(find.text('End of queue'));
      await tester.pumpAndSettle();
      expect(player.sleepTimerEndOfQueue, isTrue);
      await open(tester);
      await tester.tap(find.text('Cancel timer'));
      await tester.pumpAndSettle();
      expect(player.isSleepTimerActive, isFalse);
    });
  }

  for (final width in [320.0, 430.0]) {
    testWidgets('sleep timer sheet @$width', (tester) async {
      await pump(
        tester,
        width: width,
        open: (c) => showSleepTimerDialog(c, player),
      );
      await open(tester);
      expect(tester.takeException(), isNull);
      expect(find.text('End of queue'), findsOneWidget);
      // 15 minutes sets the timer and closes the sheet.
      await tester.tap(find.text('15 min'));
      await tester.pump(const Duration(milliseconds: 400));
      expect(player.isSleepTimerActive, isTrue);
      player.cancelSleepTimer();
    });

    testWidgets('speed sheet @$width', (tester) async {
      await pump(
        tester,
        width: width,
        open: (c) => showPlaybackSpeedDialog(c, player),
      );
      await open(tester);
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('speed_ruler')), findsOneWidget);
      await tester.tap(find.text('1.5x'));
      await tester.pump(const Duration(milliseconds: 400));
      expect(player.speed, 1.5);
    });

    testWidgets('import and export sheet @$width', (tester) async {
      ImportExportAction? picked;
      await pump(
        tester,
        width: width,
        open: (c) async {
          picked = await showImportExportSheet(c, controller);
        },
      );
      await open(tester);
      expect(tester.takeException(), isNull);
      expect(find.text('Restore backup'), findsOneWidget);
      await tester.tap(
        find.byKey(const ValueKey('import_export_import_playlists')),
      );
      await tester.pump(const Duration(milliseconds: 400));
      expect(picked, ImportExportAction.importPlaylists);
    });

    testWidgets('confirm dialog @$width', (tester) async {
      bool? result;
      await pump(
        tester,
        width: width,
        open: (c) async {
          result = await showDialog<bool>(
            context: c,
            builder: (ctx) => PearAlertDialog(
              title: const Text('Clear listening history?'),
              content: const Text('Recently played starts fresh.'),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx, false),
                  child: const Text('Cancel'),
                ),
                FilledButton(
                  onPressed: () => Navigator.pop(ctx, true),
                  child: const Text('Clear'),
                ),
              ],
            ),
          );
        },
      );
      await open(tester);
      expect(tester.takeException(), isNull);
      await tester.tap(find.text('Clear'));
      await tester.pump(const Duration(milliseconds: 400));
      expect(result, isTrue);
    });

    testWidgets('playlist options sheet @$width', (tester) async {
      await pump(
        tester,
        width: width,
        open: (c) => showPlaylistOptionsFor(
          c,
          controller.playlists.first,
        ),
      );
      await tester.runAsync(() => controller.createPlaylist('Road trip'));
      await open(tester);
      expect(tester.takeException(), isNull);
      expect(find.text('Road trip'), findsOneWidget);
      expect(find.byKey(const ValueKey('playlist_option_play')), findsOneWidget);
      expect(find.byKey(const ValueKey('playlist_option_shuffle')), findsOneWidget);
      expect(find.text('Export as .m3u8'), findsOneWidget);
      await tester.tap(find.text('Shuffle'));
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('Road trip'), findsNothing);
    });

    testWidgets('queue title @$width', (tester) async {
      final sheet = QueueSheetController();
      await pump(
        tester,
        width: width,
        open: (_) {},
        extra: SizedBox(
          height: 800,
          child: Builder(
            builder: (context) => Stack(
              children: [
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 0,
                  child: ExpandableQueueSheet(
                    player: context.read<PlayerService>(),
                    controller: context.read<AppController>(),
                    accent: Colors.teal,
                    minChildSize: 0.08,
                    sheetController: sheet,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.tap(find.text('UP NEXT'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('QUEUE'), findsOneWidget);
      expect(find.text('Queue'), findsNothing);
    });

    testWidgets('song options sheet @$width', (tester) async {
      await pump(
        tester,
        width: width,
        open: (_) {},
        extra: SizedBox(
          height: 80,
          child: SongTile(song: _song()),
        ),
      );
      await tester.longPress(find.byType(SongTile));
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 400));
      expect(tester.takeException(), isNull);
      final panel = find.byKey(const ValueKey('song_options_panel'));
      final title = tester.getRect(find.text(_song().title).last);
      expect(title.left, greaterThan(tester.getRect(panel).left + 76));
      final playlist = find.byKey(const ValueKey('option_playlist'));
      expect(find.descendant(of: playlist, matching: find.byIcon(Icons.chevron_right_rounded)), findsOneWidget);
      final quick = ['next', 'queue', 'radio'].map(
        (id) => find.byKey(ValueKey('option_$id')),
      ).toList();
      for (final action in quick) {
        expect(tester.getSize(action).width, closeTo(tester.getSize(quick.first).width, .5));
        expect(tester.getSize(action).height, greaterThanOrEqualTo(48));
      }
      await tester.tap(quick[1]);
      await tester.pump(const Duration(milliseconds: 400));
      expect(player.queue.map((s) => s.id), contains('s1'));
    });
  }
}
