import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerm_app/controllers/app_controller.dart';
import 'package:peerm_app/models/song.dart';
import 'package:peerm_app/services/history_service.dart';
import 'package:peerm_app/services/identity_service.dart';
import 'package:peerm_app/services/library_service.dart';
import 'package:peerm_app/services/player_service.dart';
import 'package:peerm_app/services/youtube_service.dart';
import 'package:peerm_app/theme/glass.dart';
import 'package:peerm_app/screens/home_screen.dart';
import 'package:peerm_app/widgets/pear_app_bar.dart';
import 'package:peerm_app/widgets/pear_sheet.dart';
import 'package:peerm_app/widgets/song_tile.dart';
import 'package:peerm_app/widgets/song_options.dart';
import 'package:peerm_app/services/youtube_search_service.dart';
import 'package:peerm_app/widgets/youtube_song_tile.dart';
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

/// Windows menus at 1440x900: the right-click menu, the app bar menu and the
/// library sort popup use the Graphite look with New design on, and stay the
/// plain Material ones with it off. Every action keeps firing.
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
          theme: ThemeData.dark(),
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

  testWidgets(
    'song popup aligns the cover, shortcuts and actions at phone width',
    (tester) async {
      final song = Song(
        id: 'track',
        title: 'Northbound - The Quiet Hours',
        artist: 'The Quiet Hours',
        fileName: 'track',
        size: 0,
        checksum: 'track',
        sourceDeviceId: 'stream',
        addedAt: DateTime(2026),
      );
      await pump(
        tester,
        width: 340,
        open: (ctx) => SongTile.showMenuFor(ctx, song),
      );
      await open(tester);
      expect(find.text('Northbound'), findsOneWidget);
      expect(find.text('The Quiet Hours'), findsOneWidget);
      final panel = tester.getRect(
        find.byKey(const ValueKey('song_options_panel')),
      );
      expect(panel.left, greaterThanOrEqualTo(0));
      expect(panel.right, lessThanOrEqualTo(340));
      expect(find.text('Save to library'), findsOneWidget);
      expect(find.text('Remove from library'), findsNothing);
      expect(
        tester.getRect(find.text('Play next')).top,
        lessThan(tester.getRect(find.text('Add to queue')).top),
      );
      expect(tester.takeException(), isNull);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );

  testWidgets('song right-click menu', (tester) async {
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String?;
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    await pump(
      tester,
      width: 1440,
      open: (c) =>
          SongTile.showContextMenuFor(c, _song(), const Offset(600, 300)),
    );
    await open(tester);
    expect(tester.takeException(), isNull);
    expect(find.text('Add to queue'), findsOneWidget);
    expect(find.byIcon(Icons.queue_music_rounded), findsOneWidget);
    expect(find.byType(PopupMenuDivider), findsNothing);
    expect(
      tester.getRect(find.byKey(const ValueKey('song_options_panel'))).left,
      600,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Copy title'));
    await tester.pumpAndSettle();
    expect(copied, _song().title);
    expect(find.text('Add to queue'), findsNothing);
  });

  testWidgets(
    'keyboard navigation from a corner menu queues the selected track',
    (tester) async {
      await pump(
        tester,
        width: 640,
        open: (ctx) =>
            SongTile.showContextMenuFor(ctx, _song(), const Offset(635, 915)),
      );
      await open(tester);
      final rect = tester.getRect(
        find.byKey(const ValueKey('song_options_panel')),
      );
      expect(rect.right, lessThanOrEqualTo(640));
      expect(rect.bottom, lessThan(915));
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(player.queue.map((s) => s.id), contains('s1'));
      await open(tester);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('song_options_panel')), findsNothing);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );

  testWidgets(
    'a pending audio download disables repeats and respects source capability',
    (tester) async {
      final result = YouTubeSearchResult(
        videoId: 'ext_sc_sample',
        title: 'Still water',
        author: 'April West',
      );
      await pump(
        tester,
        width: 660,
        open: (ctx) => showSongOptions(
          ctx,
          result.toSong(),
          result: result,
          downloading: true,
        ),
      );
      await open(tester);
      expect(
        tester
            .widget<InkWell>(find.byKey(const ValueKey('option_audio')))
            .onTap,
        isNull,
      );
      expect(find.text('Download video'), findsNothing);
      expect(find.text('Stream now'), findsOneWidget);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );

  for (final platform in [TargetPlatform.android, TargetPlatform.windows]) {
    testWidgets(
      'stream options queue the correct search result on $platform',
      (tester) async {
        final result = YouTubeSearchResult(
          videoId: 'preview-track',
          title: 'Northbound',
          author: 'The Quiet Hours',
          duration: const Duration(seconds: 186),
        );
        await pump(
          tester,
          width: platform == TargetPlatform.android ? 320 : 850,
          open: (_) {},
          extra: SizedBox(height: 88, child: YouTubeSongTile(result: result)),
        );
        await tester.tap(find.byTooltip('Song options'));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('option_stream')), findsOneWidget);
        expect(find.text('Download audio'), findsOneWidget);
        expect(find.text('Remove from library'), findsNothing);
        await tester.tap(find.byKey(const ValueKey('option_queue')));
        await tester.pumpAndSettle();
        expect(player.queue.map((s) => s.id), contains('stream_preview-track'));
      },
      variant: TargetPlatformVariant.only(platform),
    );
  }

  testWidgets('removal still requires explicit confirmation', (tester) async {
    await pump(
      tester,
      width: 380,
      open: (ctx) => SongTile.showMenuFor(ctx, _song()),
    );
    await open(tester);
    await tester.tap(find.byKey(const ValueKey('option_remove')));
    await tester.pumpAndSettle();
    expect(find.textContaining('permanently deletes'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(find.textContaining('permanently deletes'), findsNothing);
  });

  testWidgets('app bar menu', (tester) async {
    String? picked;
    await pump(
      tester,
      width: 1440,
      open: (_) {},
      extra: PearMenuButton<String>(
        tooltip: 'More',
        icon: Icons.more_vert_rounded,
        onSelected: (v) => picked = v,
        itemBuilder: (_) => const [
          PopupMenuItem(value: 'rename', child: Text('Rename')),
        ],
      ),
    );
    await tester.tap(find.byTooltip('More'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(
      tester
          .widget<PopupMenuButton<String>>(find.byType(PopupMenuButton<String>))
          .color,
      PearGlassTokens.angularPanel,
    );
    await tester.tap(find.text('Rename'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(picked, 'rename');
  });

  testWidgets('library sort popup', (tester) async {
    await pump(
      tester,
      width: 1440,
      open: (c) => showLibrarySortSheet(c, controller),
    );
    await open(tester);
    expect(tester.takeException(), isNull);
    expect(find.byType(PearSheetRow), findsNWidgets(3));
    await tester.tap(find.text('Title (A-Z)'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(controller.sortOption, SortOption.title);
  });
}
