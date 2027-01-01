import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerm_app/controllers/app_controller.dart';
import 'package:peerm_app/screens/history_screen.dart';
import 'package:peerm_app/screens/home_feed_screen.dart';
import 'package:peerm_app/screens/home_screen.dart';
import 'package:peerm_app/screens/home_shell.dart';
import 'package:peerm_app/screens/settings_screen.dart';
import 'package:peerm_app/services/history_service.dart';
import 'package:peerm_app/services/identity_service.dart';
import 'package:peerm_app/services/library_service.dart';
import 'package:peerm_app/services/player_service.dart';
import 'package:peerm_app/services/player_theme.dart';
import 'package:peerm_app/services/youtube_service.dart';
import 'package:peerm_app/widgets/wide_rail.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// With New design on, a phone-shaped window opens on Home and its bar holds
/// Home, Explore and Library; with it off the five classic tabs stay.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => Directory.systemTemp.path,
        );
  });

  Future<Widget> buildShell({bool dots = false, bool reduced = false}) async {
    SharedPreferences.setMockInitialValues({
      'peerm_beat_shake': dots,
      'peerm_reduced_effects': reduced,
    });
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
    return MultiProvider(
      providers: [
        ChangeNotifierProvider<AppController>.value(value: controller),
        ChangeNotifierProvider<PlayerService>.value(value: player),
        ChangeNotifierProvider<IdentityService>.value(value: identity),
        ChangeNotifierProvider<LibraryService>.value(value: library),
        ChangeNotifierProvider<HistoryService>.value(value: history),
        ChangeNotifierProvider<PlayerTheme>.value(value: PlayerTheme(player)),
      ],
      child: const MaterialApp(home: HomeShell()),
    );
  }

  Future<void> useSize(WidgetTester tester, Size size) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
  }

  /// A tab on the phone bar, by name (only the selected one shows it).
  Finder barLabel(String text) => find.byKey(ValueKey('nav_tab_$text'));

  testWidgets('dot intensity follows the active tab and restores on return', (
    tester,
  ) async {
    await useSize(tester, const Size(390, 844));
    await tester.pumpWidget(await buildShell(dots: true));
    await tester.pumpAndSettle();
    Color? surface() =>
        tester.widget<Scaffold>(find.byType(Scaffold).first).backgroundColor;
    expect(surface()!.a, closeTo(.50, .001));
    for (final (tab, opacity) in [
      (0, .60),
      (2, .60),
      (4, .75),
      (3, .60),
      (5, .50),
    ]) {
      HomeShell.requestTab(tab);
      await tester.pumpAndSettle();
      expect(surface()?.a, closeTo(opacity, .001));
    }
  });

  testWidgets('Press fills replace ripples in the theme and Home banner', (
    tester,
  ) async {
    final theme = PlayerTheme.buildFromScheme(const ColorScheme.dark());
    expect(theme.splashFactory, NoSplash.splashFactory);
    expect(theme.highlightColor.a, greaterThan(0));
    expect(theme.hoverColor.a, greaterThan(0));
    expect(theme.focusColor.a, greaterThan(0));
    await useSize(tester, const Size(390, 844));
    await tester.pumpWidget(await buildShell());
    await tester.pumpAndSettle();
    final banner = find.byKey(const ValueKey('home_feature'));
    expect(tester.widget<InkWell>(banner).splashFactory, NoSplash.splashFactory);
    final gesture = await tester.startGesture(tester.getCenter(banner));
    await tester.pump(const Duration(milliseconds: 50));
    await gesture.cancel();
    await tester.pumpAndSettle();
    expect(find.byType(HomeFeedScreen), findsOneWidget);
    await tester.tap(banner);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  }, variant: TargetPlatformVariant(<TargetPlatform>{
    TargetPlatform.android,
    TargetPlatform.windows,
  }));

  testWidgets('reduced effects leave the shell untinted', (tester) async {
    await useSize(tester, const Size(390, 844));
    await tester.pumpWidget(await buildShell(dots: true, reduced: true));
    final banner = find.byKey(const ValueKey('home_feature'));
    expect(tester.widget<InkWell>(banner).splashFactory, NoSplash.splashFactory);
    await tester.pumpAndSettle();
    expect(
      tester.widget<Scaffold>(find.byType(Scaffold).first).backgroundColor,
      isNull,
    );
  });

  for (final size in const [Size(360, 720), Size(430, 920)]) {
    testWidgets('opens on Home with three tabs at $size', (tester) async {
      await useSize(tester, size);
      await tester.pumpWidget(await buildShell());
      await tester.pumpAndSettle();

      expect(find.byType(HomeFeedScreen), findsOneWidget);
      for (final label in ['Home', 'Explore', 'Library']) {
        expect(barLabel(label), findsOneWidget);
      }
      for (final label in ['Playlists', 'History', 'Settings']) {
        expect(barLabel(label), findsNothing);
      }
      expect(find.text('Liked'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets(
    'History opens from Home, lights Library, and back returns Home',
    (tester) async {
      await useSize(tester, const Size(412, 820));
      await tester.pumpWidget(await buildShell());
      await tester.pumpAndSettle();

      final indicator = find.byKey(const ValueKey('nav_indicator'));
      final homeX = tester.getRect(indicator).center.dx;

      await tester.tap(find.byKey(const ValueKey('home_history')));
      await tester.pumpAndSettle();
      final historyX = tester.getRect(indicator).center.dx;
      expect(historyX, closeTo(tester.getCenter(barLabel('Library')).dx, 1));
      expect(historyX, greaterThan(homeX));

      await tester.tap(barLabel('Home'));
      await tester.pumpAndSettle();
      expect(tester.getRect(indicator).center.dx, closeTo(homeX, 1));
    },
  );

  testWidgets('Settings button opens Settings and lights Home', (tester) async {
    await useSize(tester, const Size(412, 820));
    await tester.pumpWidget(await buildShell());
    await tester.pumpAndSettle();

    final indicator = find.byKey(const ValueKey('nav_indicator'));
    final homeX = tester.getRect(indicator).center.dx;
    await tester.tap(find.byTooltip('Settings'));
    await tester.pumpAndSettle();
    expect(find.byType(HomeFeedScreen), findsNothing);
    expect(tester.getRect(indicator).center.dx, closeTo(homeX, 1));
  });

  testWidgets('a wide window opens on Home in the wide rail', (tester) async {
    await useSize(tester, const Size(1440, 900));
    await tester.pumpWidget(await buildShell());
    await tester.pumpAndSettle();
    expect(find.byType(HomeFeedScreen), findsOneWidget);
    expect(find.byType(WideRail), findsOneWidget);
    expect(find.byKey(const ValueKey('nav_bar')), findsNothing);
  });

  testWidgets(
    'Home stacks shortcuts on small phones and avoids repeating the wide rail',
    (tester) async {
      await useSize(tester, const Size(320, 700));
      await tester.pumpWidget(await buildShell());
      await tester.pumpAndSettle();
      final liked = find.byKey(const ValueKey('home_liked'));
      final history = find.byKey(const ValueKey('home_history'));
      expect(
        tester.getTopLeft(history).dy,
        greaterThan(tester.getBottomLeft(liked).dy),
      );
      tester.view.physicalSize = const Size(1600, 900);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('home_feature')), findsOneWidget);
      expect(liked, findsNothing);
      expect(history, findsNothing);
      expect(find.byKey(const ValueKey('rail_liked')), findsOneWidget);
      expect(find.text('History'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('asking for Home in a wide window shows Home', (tester) async {
    await useSize(tester, const Size(1440, 900));
    await tester.pumpWidget(await buildShell());
    await tester.pumpAndSettle();
    HomeShell.requestTab(4);
    await tester.pumpAndSettle();
    HomeShell.requestTab(5);
    await tester.pumpAndSettle();
    expect(find.byType(HomeFeedScreen), findsOneWidget);
    expect(find.byType(SettingsScreen), findsNothing);
  });

  testWidgets('empty History goes to Library and lights it', (tester) async {
    await useSize(tester, const Size(412, 820));
    await tester.pumpWidget(await buildShell());
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('home_history')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('GO TO LIBRARY'));
    await tester.pumpAndSettle();

    expect(find.byType(HomeScreen), findsOneWidget);
    expect(find.byType(HistoryScreen), findsNothing);
    final indicator = find.byKey(const ValueKey('nav_indicator'));
    expect(
      tester.getRect(indicator).center.dx,
      closeTo(tester.getCenter(barLabel('Library')).dx, 1),
    );
  });

  testWidgets('Library Add music sits above the dock', (tester) async {
    await useSize(tester, const Size(430, 920));
    await tester.pumpWidget(await buildShell());
    await tester.pumpAndSettle();
    await tester.tap(barLabel('Library'));
    await tester.pumpAndSettle();
    final fab = tester.getRect(find.byKey(const ValueKey('add_music')));
    final bar = tester.getRect(find.byKey(const ValueKey('nav_bar')));
    expect(fab.bottom, lessThanOrEqualTo(bar.top), reason: '$fab vs $bar');
  });

  testWidgets('Library Add music hides while the keyboard is up', (
    tester,
  ) async {
    await useSize(tester, const Size(430, 920));
    await tester.pumpWidget(await buildShell());
    await tester.pumpAndSettle();
    await tester.tap(barLabel('Library'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('add_music')), findsOneWidget);
    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('add_music')), findsNothing);
  });
}
