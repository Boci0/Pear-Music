import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerm_app/controllers/app_controller.dart';
import 'package:peerm_app/screens/settings_screen.dart';
import 'package:peerm_app/services/identity_service.dart';
import 'package:peerm_app/services/library_service.dart';
import 'package:peerm_app/services/player_service.dart';
import 'package:peerm_app/services/youtube_service.dart';
import 'package:peerm_app/widgets/audio_engine_card.dart';
import 'package:peerm_app/widgets/pear_app_bar.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Every setting's title, in screen order.
const _settings = [
  'Master volume',
  'Loudness normalization',
  'Equalizer',
  'Crossfade',
  'Visualizer',
  'Wave on the mini player',
  'Reactive halftone dots',
  'Colour filter',
  'Soft blur',
  'Reduced effects',
  'Endless play',
  'Refresh recommendations',
  'Recommendation batch size',
  'Expanded search',
  'External audio sources',
  'Video quality',
  'Fast audio engine',
  'Backup audio engine',
  'Clear streaming cache',
  'Check for updates',
  'About Pear Music',
  'Resource overlay',
];

Future<void> _pump(
  WidgetTester tester, {
  required Size size,
  TargetPlatform platform = TargetPlatform.windows,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  SharedPreferences.setMockInitialValues({});
  final prefs = await SharedPreferences.getInstance();
  final identity = IdentityService(prefs);
  final library = LibraryService();
  final player = PlayerService(library, identity: identity);
  final controller = AppController(
    identity: identity,
    library: library,
    player: player,
    youtube: YoutubeService(),
  );
  await tester.pumpWidget(
    MultiProvider(
      providers: [
        ChangeNotifierProvider.value(value: controller),
        ChangeNotifierProvider.value(value: player),
      ],
      child: MaterialApp(
        theme: ThemeData.dark().copyWith(platform: platform),
        home: const SettingsScreen(),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void _expectEverySettingInOrder(WidgetTester tester) {
  var lastY = -1.0;
  for (final title in _settings) {
    final found = find.text(title);
    expect(found, findsOneWidget, reason: '$title is still on the screen');
    final y = tester.getTopLeft(found).dy;
    expect(y, greaterThan(lastY), reason: '$title keeps its place');
    lastY = y;
  }
}

Finder _heading(String title) => find.byKey(ValueKey('heading_$title'));
Finder _jump(String title) => find.byKey(ValueKey('jump_$title'));
bool _marked(WidgetTester tester, String title) =>
    tester.widget<ListTile>(_jump(title)).selected;

void main() {
  for (final size in const [
    Size(320, 700),
    Size(430, 920),
    Size(672, 840),
    Size(1440, 900),
  ]) {
    testWidgets('settings at $size retain all controls in their groups', (
      tester,
    ) async {
      final phone = size.width < 600;
      await _pump(
        tester,
        size: size,
        platform: phone ? TargetPlatform.android : TargetPlatform.windows,
      );
      expect(find.byType(PearTabTitle), findsNothing);
      expect(find.text('SETTINGS'), findsOneWidget);
      expect(find.text('Preferences'), findsNothing);
      expect(find.text('New design'), findsNothing);
      _expectEverySettingInOrder(tester);
      expect(
        find.text('Hardware audio offload'),
        phone ? findsOneWidget : findsNothing,
      );
      expect(
        find.byType(AudioEngineCard),
        phone ? findsNothing : findsOneWidget,
      );
      expect(_jump('Playback'), phone ? findsNothing : findsOneWidget);
      expect(
        find.byTooltip('Jump to section'),
        phone ? findsOneWidget : findsNothing,
      );
      for (final title in [
        'Playback',
        'Appearance',
        'Discovery',
        'Streaming',
        'About',
      ]) {
        expect(
          tester.getSize(find.byKey(ValueKey('panel_$title'))).width,
          lessThanOrEqualTo(760),
        );
        expect(
          tester.getSize(_heading(title)).height,
          greaterThanOrEqualTo(tester.getSize(find.text('Crossfade')).height),
        );
      }
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('Windows centre pane jumps to sections and follows scrolling', (
    tester,
  ) async {
    await _pump(tester, size: const Size(672, 820));
    expect(_marked(tester, 'Playback'), isTrue);
    await tester.tap(_jump('Discovery'));
    await tester.pumpAndSettle();
    expect(_marked(tester, 'Discovery'), isTrue);
    expect(_heading('Discovery').hitTestable(), findsOneWidget);
    expect(find.byType(TextField).hitTestable(), findsOneWidget);
    await tester.drag(_heading('Discovery'), const Offset(0, 2000));
    await tester.pumpAndSettle();
    expect(_marked(tester, 'Playback'), isTrue);
    await tester.drag(find.text('Equalizer'), const Offset(0, -4000));
    await tester.pumpAndSettle();
    expect(_marked(tester, 'About'), isTrue);
  });

  testWidgets('Android jump menu can reach the end and return', (tester) async {
    await _pump(
      tester,
      size: const Size(390, 760),
      platform: TargetPlatform.android,
    );
    for (final title in ['About', 'Playback']) {
      await tester.tap(find.byTooltip('Jump to section'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(PopupMenuItem<String>, title));
      await tester.pumpAndSettle();
      expect(_heading(title).hitTestable(), findsOneWidget);
    }
  });

  testWidgets(
    'search filters settings and lets users change the matching row',
    (tester) async {
      await _pump(
        tester,
        size: const Size(390, 760),
        platform: TargetPlatform.android,
      );
      final field = find.byType(TextField);
      await tester.enterText(field, 'DOTS  reactive');
      await tester.pumpAndSettle();
      expect(find.text('Reactive halftone dots'), findsOneWidget);
      expect(find.text('Crossfade'), findsNothing);
      final identity = Provider.of<AppController>(
        tester.element(find.byType(SettingsScreen)),
        listen: false,
      ).identity;
      final wasOn = identity.beatSparks;
      await tester.tap(find.text('Reactive halftone dots'));
      await tester.pumpAndSettle();
      expect(identity.beatSparks, !wasOn);
      await tester.enterText(field, 'storage');
      await tester.pumpAndSettle();
      expect(find.text('Clear streaming cache'), findsOneWidget);
      await tester.enterText(field, 'missing setting');
      await tester.pumpAndSettle();
      expect(find.text('No matching settings'), findsOneWidget);
      await tester.tap(find.text('Show all settings'));
      await tester.pumpAndSettle();
      _expectEverySettingInOrder(tester);
      expect(identity.beatSparks, !wasOn);
    },
  );
}
