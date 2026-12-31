import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerm_app/controllers/app_controller.dart';
import 'package:peerm_app/screens/home_feed_screen.dart';
import 'package:peerm_app/widgets/song_tile.dart';
import 'package:peerm_app/services/history_service.dart';
import 'package:peerm_app/services/identity_service.dart';
import 'package:peerm_app/services/library_service.dart';
import 'package:peerm_app/services/player_service.dart';
import 'package:peerm_app/services/player_theme.dart';
import 'package:peerm_app/services/youtube_service.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:peerm_app/dev/gallery_main.dart';
import 'package:peerm_app/dev/transition_preview.dart';
import 'package:peerm_app/widgets/playlist_artwork.dart';
import 'package:peerm_app/screens/playlist_detail_screen.dart';
import 'package:peerm_app/widgets/beat_sparks.dart';
import 'package:peerm_app/screens/player_screen.dart';
import 'package:peerm_app/models/song.dart';
import 'package:peerm_app/services/youtube_search_service.dart';
import 'package:peerm_app/widgets/player/theater_view.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => Directory.systemTemp.path,
        );
  });

  Future<Widget> buildShell({bool dots = false, bool reduced = false, Widget? demo}) async {
    SharedPreferences.setMockInitialValues({
      'peerm_beat_shake': dots,
      'peerm_reduced_effects': reduced,
    });
    final prefs = await SharedPreferences.getInstance();
    final identity = IdentityService(prefs);
    final tmp = await Directory.systemTemp.createTemp('pear_review_test');
    addTearDown(() => tmp.delete(recursive: true));
    final library = LibraryService()..debugBaseDirectory = tmp;
    await library.init();
    final history = HistoryService(prefs);
    final player = PlayerService(library, identity: identity, history: history);
    final songs = [
      for (final id in ['a', 'b', 'c', 'd'])
        Song(
          id: id,
          title: 'Song $id',
          fileName: '$id.mp3',
          size: 1000,
          checksum: id,
          addedAt: DateTime(2026),
        ),
    ];
    library.setSongsForTesting(songs);
    final pl = await library.createPlaylist('After dark');
    for (final song in songs) {
      await library.addSongToPlaylist(pl.id, song.id);
    }
    for (final song in songs) {
      await identity.toggleFavorite(song.id, song: song);
    }
    history.record(songs.first);
    player.currentSong = songs.first;
    player.updateQueue(songs);
    final controller = AppController(
      identity: identity,
      library: library,
      player: player,
      youtube: YoutubeService(),
      history: history,
    );
    return MultiProvider(
      providers: [
        ChangeNotifierProvider<AppController>.value(value: controller),
        ChangeNotifierProvider<PlayerService>.value(value: player),
        ChangeNotifierProvider<IdentityService>.value(value: identity),
        ChangeNotifierProvider<LibraryService>.value(value: library),
        ChangeNotifierProvider<HistoryService>.value(value: history),
        ChangeNotifierProvider<PlayerTheme>.value(value: PlayerTheme(player)),
      ],
      child: MaterialApp(
        theme: PlayerTheme.forArtwork(Colors.blue),
        home: demo ?? const Scaffold(body: GalleryReview()),
      ),
    );
  }

  Future<void> useSize(WidgetTester tester, Size size) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
  }

  testWidgets('Home shortcut opens the preview and returns without editing the library', (tester) async {
    await useSize(tester, const Size(360, 800));
    HomeFeedScreen.animationPreview = (_) => const TransitionPreview();
    addTearDown(() => HomeFeedScreen.animationPreview = null);
    final app = await tester.runAsync(() => buildShell(demo: HomeFeedScreen(onOpenTab: (_) {})));
    await tester.pumpWidget(app!);
    final library = tester.element(find.byType(HomeFeedScreen)).read<LibraryService>();
    final original = library.songs.toList();
    await tester.tap(find.byTooltip('Animations'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    final menu = tester.widget<DropdownButton<int>>(find.byType(DropdownButton<int>).first);
    final remove = menu.items!.indexWhere((item) => (item.child as Text).data == 'Remove song');
    menu.onChanged!(remove);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('Remove').hitTestable(), findsNothing);
    expect(find.text('Remove'), findsOneWidget);
    await tester.tap(find.byTooltip('Back').first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 550));
    await tester.pump(const Duration(seconds: 2));
    expect(find.byType(TransitionPreview), findsNothing);
    expect(library.songs, original);
  });

  for (final phone in [true, false]) {
    testWidgets('replay transitions with phone layout $phone', (tester) async {
      await useSize(tester, phone ? const Size(360, 800) : const Size(1280, 800));
      final app = await tester.runAsync(() => buildShell(demo: TransitionPreview(phone: phone)));
      await tester.pumpWidget(app!);
      await tester.pump();
      final menu = find.byType(DropdownButton<int>).first;
      final count = tester.widget<DropdownButton<int>>(menu).items!.length;
      for (var i = 0; i < count; i++) {
        tester.widget<DropdownButton<int>>(menu).onChanged!(i);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 450));
        expect(tester.takeException(), isNull, reason: 'preview $i');
        expect(find.text('Close'), findsWidgets);
        await tester.pump(const Duration(milliseconds: 1100));
        await tester.pump(const Duration(milliseconds: 500));
        expect(find.text('Replay'), findsOneWidget);
      }
      await tester.tap(find.text('Replay'));
      await tester.pump();
      await tester.tap(find.byTooltip('Next animation'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.tap(find.byTooltip('Loop animation'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 2300));
      expect(find.byTooltip('Stop looping'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 3));
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets(
    'review can show every destination and switch covers on both layouts',
    (tester) async {
      await useSize(tester, const Size(1280, 800));
      PlayerScreen.debugPhoneLayout = true;
      YouTubeSearchService.debugSearchOverride =
          (query, {required limit, required enableVideos}) async => [];
      addTearDown(() {
        PlayerScreen.debugPhoneLayout = false;
        YouTubeSearchService.debugSearchOverride = null;
      });
      final shell = await tester.runAsync(() => buildShell(dots: true));
      await tester.pumpWidget(shell!);
      expect(find.byType(BeatSparks), findsOneWidget);
      await tester.tap(find.text('Dots'));
      await tester.pump();
      expect(find.byType(BeatSparks), findsNothing);
      await tester.tap(find.text('Dots'));
      await tester.pump();
      expect(find.byType(BeatSparks), findsOneWidget);
      for (final phone in [true, false]) {
        if (!phone) await tester.tap(find.text('Windows').first);
        await tester.pump(const Duration(milliseconds: 400));
        for (final tab in [
          5,
          0,
          2,
          9,
          3,
          1,
          10,
          11,
          4,
          7,
          8,
          12,
          13,
          14,
          15,
          16,
          17,
          18,
          19,
          20,
          21,
          22,
          23,
          24,
          25,
          26,
          27,
          28,
          for (var review = 29; review <= 69; review++)
            if (phone
                ? ![36, 58, 60, 64, 65, 66].contains(review)
                : ![46, 47, 48, 56, 57].contains(review))
              review,
          6,
        ]) {
          tester
              .widget<DropdownButton<int>>(
                find.byType(DropdownButton<int>).first,
              )
              .onChanged!(tab);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
          await tester.pump();
          // Check the live Gallery subtree, including open popup routes.
          for (final layer in tester.widgetList<DecoratedBox>(
            find.byType(DecoratedBox),
          )) {
            final paint = layer.decoration;
            if (paint is BoxDecoration) {
              expect(
                paint.gradient,
                isNot(isA<RadialGradient>()),
                reason: 'Unexpected radial background on tab $tab, phone $phone',
              );
            }
          }
          if (tab >= 29) {
            await tester.pump(const Duration(milliseconds: 500));
            if (tab == 29) {
              expect(
                find.byKey(const ValueKey('lyrics_text_size')),
                findsOneWidget,
              );
              await tester.tap(find.text('Dots'));
              await tester.pump();
              expect(find.byType(BeatSparks), findsNothing);
              await tester.tap(find.text('Dots'));
              await tester.pump();
            }
            if (tab == 33) expect(find.text('Remove All'), findsOneWidget);
            if (tab == 42) {
              expect(find.textContaining('Downloading update'), findsOneWidget);
            }
            if (tab == 55) {
              expect(find.byTooltip('Exit fullscreen'), findsOneWidget);
            }
            if (tab == 63) {
              expect(find.byType(PopupMenuItem<String>), findsWidgets);
            }
            if (tab == 64) {
              expect(find.text('Add audio files...'), findsOneWidget);
            }
          }
          if (tab == 27 || tab == 28) {
            await tester.pump(const Duration(milliseconds: 500));
            if (tab == 27) {
              expect(find.text('Choose files'), findsOneWidget);
              await tester.tap(find.text('62%'));
              await tester.pump();
              await tester.pump(const Duration(milliseconds: 500));
            }
            expect(find.text('Audio download'), findsOneWidget);
            await tester.tap(find.text('Keep browsing'));
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 500));
          }
          if (tab >= 23 && tab <= 26) {
            await tester.pump(const Duration(milliseconds: 500));
            if (tab == 23) {
              await tester.tap(find.text('Restore backup'));
              await tester.pump();
              await tester.pump(const Duration(milliseconds: 500));
              await tester.pump(const Duration(milliseconds: 500));
            }
            expect(
              find.descendant(
                of: find.byType(Dialog),
                matching: find.text(
                  tab == 26
                      ? 'Import complete'
                      : tab == 25
                      ? 'Importing playlists'
                      : 'Restoring library backup',
                ),
              ),
              findsOneWidget,
            );
            await tester.tap(find.text(tab == 26 ? 'Later' : 'Cancel').last);
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 500));
          }
          if (tab >= 20 && tab <= 22) {
            await tester.pump(const Duration(milliseconds: 500));
            expect(
              find.text(['Create', 'Rename', 'Delete'][tab - 20]),
              findsOneWidget,
            );
            expect(
              find.byType(TextFormField),
              tab == 22 ? findsNothing : findsOneWidget,
            );
            await tester.tap(find.text('Cancel').last);
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 500));
          }
          if (tab == 18 || tab == 19) {
            await tester.pump(const Duration(milliseconds: 500));
            final menu = find.byKey(
              ValueKey(tab == 18 ? 'playlist_picker' : 'playlist_options'),
            );
            expect(menu, findsOneWidget);
            await tester.tap(
              find.byKey(
                ValueKey(
                  tab == 18 ? 'picker_create' : 'playlist_option_rename',
                ),
              ),
            );
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 500));
            expect(find.byType(TextFormField), findsOneWidget);
            await tester.tap(find.text('Cancel').last);
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 500));
            expect(menu, tab == 18 ? findsOneWidget : findsNothing);
          }
          if (tab == 16 || tab == 17) {
            await tester.pump(const Duration(milliseconds: 500));
            final menu = find.byKey(const ValueKey('song_options_panel'));
            expect(menu, findsOneWidget);
            expect(find.byKey(const ValueKey('option_queue')), findsOneWidget);
            expect(
              find.byKey(const ValueKey('option_remove')),
              tab == 16 ? findsOneWidget : findsNothing,
            );
            expect(
              find.byKey(const ValueKey('option_audio')),
              tab == 17 ? findsOneWidget : findsNothing,
            );
            expect(
              find.byKey(const ValueKey('option_video')),
              tab == 17 && !phone && Platform.isWindows
                  ? findsOneWidget
                  : findsNothing,
            );
            await tester.tap(find.text('Dots'));
            await tester.pump();
            expect(find.byType(BeatSparks), findsNothing);
            await tester.tap(find.text('Dots'));
            await tester.pump();
            if (tab == 17) {
              await tester.tap(find.text('Next cover'));
              await tester.pump();
              await tester.pump(const Duration(milliseconds: 500));
              await tester.pump(const Duration(milliseconds: 500));
              expect(menu, findsOneWidget);
            }
            await tester.tap(find.byKey(const ValueKey('option_favorite')));
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 500));
            expect(menu, findsNothing);
          }
          if (tab == 15) {
            await tester.pump(const Duration(milliseconds: 500));
            final location = find.byKey(const ValueKey('track_info_location'));
            final player = Provider.of<PlayerService>(
              tester.element(location),
              listen: false,
            );
            final original = player.currentSong!;
            expect(find.text(original.fileName), findsOneWidget);
            expect(find.text('MP3'), findsOneWidget);
            expect(find.text('Copy path'), findsOneWidget);
            await tester.tap(location);
            await tester.pump();
            expect(find.text(player.library.libraryDir.path), findsOneWidget);
            await tester.tap(find.text('Next cover'));
            await tester.pump();
            expect(find.text(original.fileName), findsNothing);
            expect(find.text(player.currentSong!.fileName), findsOneWidget);
            expect(find.text(player.library.libraryDir.path), findsNothing);
            player.currentSong = original;
            player.updateQueue(player.library.songs);
            await tester.pump();
          }
          if (tab == 13 || tab == 14) {
            await tester.pump(const Duration(milliseconds: 500));
            final tool = tab == 13
                ? find.byKey(const ValueKey('speed_ruler'))
                : find.text('End of queue');
            expect(tool, findsOneWidget);
            expect(
              Navigator.of(tester.element(tool)),
              isNot(
                same(Navigator.of(tester.element(find.byType(GalleryReview)))),
              ),
            );
            await tester.tap(find.text('Dots'));
            await tester.pump();
            expect(find.byType(BeatSparks), findsNothing);
            await tester.tap(find.text('Dots'));
            await tester.pump();
            await tester.tap(find.byTooltip('Reopen tool'));
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 500));
            expect(tool, findsOneWidget);
          }
          if (tab == 12) {
            await tester.pump(const Duration(milliseconds: 500));
            final curve = find.byKey(const ValueKey('eq_curve'));
            expect(curve, findsOneWidget);
            expect(
              find.byTooltip('Close equalizer'),
              phone ? findsNothing : findsOneWidget,
            );
            await tester.tap(find.text('Dots'));
            await tester.pump();
            expect(find.byType(BeatSparks), findsNothing);
            await tester.tap(find.text('Dots'));
            await tester.pump();
            await tester.tap(
              find.byKey(const ValueKey('eq_save_preset_button')),
            );
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 400));
            final field = find.descendant(
              of: find.byType(AlertDialog),
              matching: find.byType(TextField),
            );
            expect(
              Navigator.of(tester.element(field)),
              same(Navigator.of(tester.element(curve))),
            );
            await tester.tap(find.text('Cancel'));
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 400));
            expect(curve, findsOneWidget);
          }
          if (tab == 7 || tab == 8) {
            await tester.pump(const Duration(milliseconds: 480));
            await tester.pump();
            if (tab == 7) {
              expect(find.byTooltip('Remove from queue'), findsWidgets);
              if (!phone) {
                await tester.tap(find.byTooltip('Restore large cover'));
                await tester.pump();
                expect(
                  find.byTooltip('Expand queue and lyrics'),
                  findsOneWidget,
                );
              }
            } else {
              expect(find.text('Somewhere past the harbour'), findsOneWidget);
            }
          }
          if (tab == 0) {
            await tester.enterText(
              find.widgetWithText(TextField, 'Search your music or online'),
              'Night',
            );
            await tester.pump(const Duration(milliseconds: 250));
            await tester.tap(find.byKey(const ValueKey('search_online')));
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 450));
            expect(find.text('Night Ferry'), findsOneWidget);
          }
          if (tab == 2) expect(find.text('Quick radio mix'), findsOneWidget);
          if (tab == 9) {
            expect(find.text('Night Ferry'), findsOneWidget);
            expect(find.text('Glass Harbour'), findsNothing);
            await tester.tap(find.text('Live').first);
            await tester.pump();
            expect(find.text('Late Night Radio'), findsOneWidget);
            expect(find.text('Night Ferry'), findsNothing);
            await tester.tap(find.byTooltip('Clear search').last);
            await tester.pump();
            expect(find.text('Quick radio mix'), findsOneWidget);
          }
          if (tab == 10 || tab == 11) {
            await tester.pump(const Duration(milliseconds: 450));
            await tester.pump();
            if (tab == 10) {
              expect(find.byType(PlaylistDetailScreen), findsOneWidget);
            } else {
              final page = find.byType(LikedPage);
              expect(page, findsOneWidget);
              if (phone) {
                await tester.tap(find.text('Filter'));
                await tester.pump();
              }
              await tester.enterText(
                find.byKey(const ValueKey('liked_filter')),
                'Song c',
              );
              await tester.pump();
              final matches = find.descendant(
                of: page,
                matching: find.byType(SongTile),
              );
              expect(matches, findsOneWidget);
              final row = tester.widget<SongTile>(matches);
              expect(row.song.id, 'c');
              expect(row.queue, hasLength(4));
              await tester.tap(find.byTooltip('Clear filter'));
              await tester.pump();
              expect(matches, findsNWidgets(4));
            }
          }
          if (tab == 1) {
            final cover = find.byType(PlaylistCover);
            expect(cover, findsOneWidget);
            await tester.tap(cover);
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 500));
            await tester.pump();
            expect(find.byType(PlaylistDetailScreen), findsOneWidget);
            expect(
              find.descendant(
                of: cover,
                matching: find.byType(PlaylistArtwork),
              ),
              findsNWidgets(4),
            );
          }
          expect(
            tester.takeException(),
            isNull,
            reason: 'phone $phone tab $tab',
          );
        }
        expect(
          phone ? find.byType(PlayerScreen) : find.byType(TheaterView),
          findsOneWidget,
        );
        await tester.tap(find.text('Next cover'));
        await tester.pump();
        expect(
          Provider.of<PlayerService>(
            tester.element(find.byType(GalleryReview)),
            listen: false,
          ).currentSong?.id,
          phone ? 'b' : 'c',
        );
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 2));
    },
  );
}
