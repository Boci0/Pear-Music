import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:peerm_app/services/equalizer.dart';
import 'package:peerm_app/services/identity_service.dart';
import 'package:peerm_app/services/library_service.dart';
import 'package:peerm_app/services/player_service.dart';
import 'package:peerm_app/widgets/player/equalizer_dialog.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakePlayer extends AudioPlayer {
  _FakePlayer() : super(handleAudioSessionActivation: false);

  final List<double> recordedVolumes = [];

  @override
  bool get playing => true;

  @override
  Future<void> setVolume(double volume) async {
    recordedVolumes.add(volume);
  }

  @override
  Future<void> setSpeed(double speed) async {}

  @override
  Future<void> setLoopMode(LoopMode mode) async {}

  @override
  Future<void> dispose() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('EqualizerProfile', () {
    test('sanitizeBands clamps values, handles non-finite, and pads to count', () {
      expect(
        EqualizerProfile.sanitizeBands([20.0, -25.0, double.nan]),
        equals([12.0, -12.0, 0.0, 0.0, 0.0]),
      );
      expect(
        EqualizerProfile.sanitizeBands(null, bandCount: 10),
        equals(List<double>.filled(10, 0.0)),
      );
    });

    test('buildMpvAudioFilter bypasses when disabled or flat', () {
      expect(
        EqualizerProfile.buildMpvAudioFilter(
          enabled: false,
          gainsDb: [4.5, 2.0, 0.0, 0.0, 0.0],
        ),
        isEmpty,
      );
      expect(
        EqualizerProfile.buildMpvAudioFilter(
          enabled: true,
          gainsDb: [0.0, 0.02, -0.02, 0.0, 0.0],
        ),
        isEmpty,
      );
    });

    test('buildMpvAudioFilter builds single lavfi graph skipping zero bands', () {
      final filter = EqualizerProfile.buildMpvAudioFilter(
        enabled: true,
        gainsDb: [4.5, 0.0, -2.5, 0.0, 3.0],
      );
      expect(
        filter,
        equals(
          'format=format=doublep:channels=stereo,'
          'lavfi=[equalizer=f=60:t=o:w=1.2:g=4.5,'
          'equalizer=f=910:t=o:w=1.2:g=-2.5,'
          'equalizer=f=10000:t=o:w=1.2:g=3.0]',
        ),
      );
    });

    test('buildMpvLabeledFilterGraph keeps stable topology for zero-stutter af-command', () {
      final onGraph = EqualizerProfile.buildMpvLabeledFilterGraph(
        enabled: true,
        gainsDb: [5.5, 4.5, 3.0, 1.5, 0.0, -0.5, 0.0, 0.0, 0.5, 0.5],
      );
      final offGraph = EqualizerProfile.buildMpvLabeledFilterGraph(
        enabled: false,
        gainsDb: [5.5, 4.5, 3.0, 1.5, 0.0, -0.5, 0.0, 0.0, 0.5, 0.5],
      );
      expect(onGraph.signature, equals(offGraph.signature));
      expect(onGraph.bypassed, isFalse);
      expect(offGraph.bypassed, isTrue);
      expect(onGraph.fullFilter, contains('@eq0:lavfi=[equalizer=f=31:t=o:w=0.9:g=5.5]'));
      expect(onGraph.fullFilter, contains('@eq9:lavfi=[equalizer=f=14000:t=o:w=0.9:g=0.5]'));
      expect(offGraph.effectiveGains, equals(List<double>.filled(10, 0.0)));
    });

    test('autoHeadroomDb protects single-band peak boosts against clipping', () {
      expect(EqualizerProfile.autoHeadroomDb([0.0, -3.0, -6.0]), equals(0.0));
      // +12 dB on 1 of 10 bands: peak*0.5 (6.0) + avg*0.35 (0.42) = 6.42 dB.
      final singleBoost = EqualizerProfile.autoHeadroomDb([
        12.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0,
      ]);
      expect(singleBoost, closeTo(6.42, 0.05));
      // Extreme all-band boost caps at 9.0 dB.
      expect(
        EqualizerProfile.autoHeadroomDb(List<double>.filled(10, 12.0)),
        equals(9.0),
      );
    });

    test('headroomLinearGain attenuates positive boosts and respects preamp/autoHeadroom', () {
      expect(
        EqualizerProfile.headroomLinearGain(
          enabled: false,
          gainsDb: [6.0, 0.0, 0.0, 0.0, 0.0],
        ),
        equals(1.0),
      );
      expect(
        EqualizerProfile.headroomLinearGain(
          enabled: true,
          gainsDb: [0.0, -3.0, -6.0, 0.0, 0.0],
        ),
        equals(1.0),
      );
      expect(
        EqualizerProfile.headroomLinearGain(
          enabled: true,
          gainsDb: [6.0, 2.0, 0.0, 0.0, 0.0],
          autoHeadroom: true,
        ),
        lessThan(1.0),
      );
      expect(
        EqualizerProfile.headroomLinearGain(
          enabled: true,
          gainsDb: [6.0, 2.0, 0.0, 0.0, 0.0],
          autoHeadroom: false,
          preampDb: 0.0,
        ),
        equals(1.0),
      );
    });

    test('matchingPresetId identifies presets and custom curves', () {
      expect(
        EqualizerProfile.matchingPresetId([4.5, 2.0, -0.5, 0.0, 0.5]),
        equals('bass_boost'),
      );
      expect(
        EqualizerProfile.matchingPresetId([4.5, 0.0, 0.0, 0.0, 0.5]),
        equals(EqualizerProfile.customPresetId),
      );
    });

    test('resampleBands converts smoothly between 5-band and 10-band', () {
      final resampled = EqualizerProfile.resampleBands(
        [6.0, 0.0, 0.0, 0.0, -6.0],
        toBandCount: 10,
      );
      expect(resampled.length, equals(10));
      expect(resampled.first, equals(6.0));
      expect(resampled.last, equals(-6.0));
    });
  });

  group('IdentityService & PlayerService equalizer state', () {
    test('persists, restores, resamples, and saves custom presets', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final identity = IdentityService(prefs);
      expect(identity.equalizerEnabled, isFalse);
      expect(identity.equalizerPreset, equals('flat'));
      expect(identity.equalizerBandCount, equals(10));
      expect(identity.equalizerBands, equals(List<double>.filled(10, 0.0)));

      final fake = _FakePlayer();
      final player = PlayerService(
        LibraryService(),
        identity: identity,
        player: fake,
      );
      final applied = <String>[];
      player.debugDesktopFilterOverride = (f) async => applied.add(f);

      await player.setEqualizerPreset('bass_boost');
      expect(player.equalizerEnabled, isTrue);
      expect(player.equalizerPresetId, equals('bass_boost'));
      expect(player.equalizerBands.length, equals(10));
      expect(applied.last, contains('equalizer=f=31:t=o:w=0.9:g=5.5'));
      expect(fake.recordedVolumes.last, closeTo(0.75, 0.001));

      await player.setEqualizerAutoHeadroom(true);
      expect(fake.recordedVolumes.last, lessThan(0.75));

      await player.setEqualizerBand(2, -3.5, commit: true);
      expect(player.equalizerPresetId, equals('custom'));
      expect(player.equalizerBands[2], equals(-3.5));

      await player.saveCustomEqualizerPreset('My Club Curve');
      expect(player.customEqualizerPresets.length, equals(1));
      final savedId = player.customEqualizerPresets.first.id;
      expect(player.equalizerPresetId, equals(savedId));

      // Saving again with the same name (case-insensitive) updates in place.
      await player.setEqualizerBand(0, 6.0, commit: true);
      await player.saveCustomEqualizerPreset('my club curve');
      expect(player.customEqualizerPresets.length, equals(1));
      expect(player.customEqualizerPresets.first.id, equals(savedId));
      expect(player.customEqualizerPresets.first.gains[0], equals(6.0));

      // No-op persistence should not broadcast redundant IdentityService notifications.
      var identityNotifications = 0;
      void onIdentity() => identityNotifications++;
      identity.addListener(onIdentity);
      await identity.setEqualizerState(
        enabled: identity.equalizerEnabled,
        preset: identity.equalizerPreset,
        bands: identity.equalizerBands,
        bandCount: identity.equalizerBandCount,
        preampDb: identity.equalizerPreampDb,
        autoHeadroom: identity.equalizerAutoHeadroom,
        customPresets: identity.customEqualizerPresets,
      );
      identity.removeListener(onIdentity);
      expect(identityNotifications, equals(0));

      await player.setEqualizerBandCount(5);
      expect(player.equalizerBandCount, equals(5));
      expect(player.equalizerBands.length, equals(5));

      await player.setEqualizerEnabled(false);
      expect(applied.last, isEmpty);
      expect(fake.recordedVolumes.last, closeTo(0.75, 0.001));

      final identity2 = IdentityService(prefs);
      final player2 = PlayerService(
        LibraryService(),
        identity: identity2,
        player: _FakePlayer(),
      );
      expect(player2.equalizerEnabled, isFalse);
      expect(player2.equalizerBandCount, equals(5));
      expect(player2.customEqualizerPresets.length, equals(1));

      await player2.deleteCustomEqualizerPreset(savedId);
      expect(player2.customEqualizerPresets, isEmpty);

      await player2.setEqualizerEnabled(true);
      await player2.resetEqualizer();
      expect(player2.equalizerEnabled, isTrue);
      expect(player2.equalizerPresetId, equals('flat'));
      expect(player2.isEqualizerFlat, isTrue);

      player.dispose();
      player2.dispose();
    });
  });

  group('EqualizerDialog widget & layout stability', () {
    testWidgets('EqualizerButton keeps constant size when toggled on and off', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final player = PlayerService(
        LibraryService(),
        identity: IdentityService(prefs),
        player: _FakePlayer(),
      );
      player.debugDesktopFilterOverride = (_) async {};

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Row(
              children: [EqualizerButton(player: player)],
            ),
          ),
        ),
      );
      final offSize = tester.getSize(find.byType(EqualizerButton));

      await player.setEqualizerPreset('bass_boost');
      await tester.pumpAndSettle();
      final onSize = tester.getSize(find.byType(EqualizerButton));
      expect(onSize, equals(offSize));

      await player.setEqualizerEnabled(false);
      await tester.pumpAndSettle();
      expect(tester.getSize(find.byType(EqualizerButton)), equals(offSize));

      player.dispose();
    });

    testWidgets('shows 10-band/5-band toggle, preamp, presets, and reset behavior', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final player = PlayerService(
        LibraryService(),
        identity: IdentityService(prefs),
        player: _FakePlayer(),
      );
      player.debugDesktopFilterOverride = (_) async {};

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => Center(
                child: EqualizerButton(player: player),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.byType(EqualizerButton));
      await tester.pumpAndSettle();

      expect(find.text('Equalizer'), findsOneWidget);
      for (var i = 0; i < 10; i++) {
        expect(find.byKey(ValueKey('eq_band_$i')), findsOneWidget);
      }
      expect(find.byKey(const ValueKey('eq_preamp_slider')), findsOneWidget);
      expect(find.byKey(const ValueKey('eq_auto_headroom_pill')), findsOneWidget);
      expect(find.byKey(const ValueKey('eq_reset_button')), findsNothing);

      // Switch to 5-band mode.
      await tester.tap(find.byKey(const ValueKey('eq_mode_5_bands')));
      await tester.pumpAndSettle();
      expect(player.equalizerBandCount, equals(5));
      expect(find.byKey(const ValueKey('eq_band_4')), findsOneWidget);
      expect(find.byKey(const ValueKey('eq_band_5')), findsNothing);

      // Select preset & reset.
      await tester.tap(find.byKey(const ValueKey('eq_preset_bass_boost')));
      await tester.pumpAndSettle();
      expect(player.equalizerEnabled, isTrue);
      expect(player.equalizerPresetId, equals('bass_boost'));
      expect(find.byKey(const ValueKey('eq_reset_button')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('eq_reset_button')));
      await tester.pumpAndSettle();
      expect(player.isEqualizerFlat, isTrue);
      expect(player.equalizerPresetId, equals('flat'));
      expect(find.byKey(const ValueKey('eq_reset_button')), findsNothing);

      await tester.tap(find.byKey(const ValueKey('eq_enable_switch')));
      await tester.pumpAndSettle();
      expect(player.equalizerEnabled, isFalse);

      player.dispose();
    });

    testWidgets('Windows preserves edits across resize and keyboard save', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1200, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      SharedPreferences.setMockInitialValues({});
      final player = PlayerService(
        LibraryService(),
        identity: IdentityService(await SharedPreferences.getInstance()),
        player: _FakePlayer(),
      );
      player.debugDesktopFilterOverride = (_) async {};
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark().copyWith(platform: TargetPlatform.windows),
          home: Scaffold(
            body: Center(child: EqualizerButton(player: player)),
          ),
        ),
      );
      await tester.tap(find.byType(EqualizerButton));
      await tester.pumpAndSettle();
      expect(find.text('Presets'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('eq_preset_rock')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('eq_save_preset_button')));
      await tester.pumpAndSettle();
      const name = 'My long evening mix 2026';
      await tester.enterText(find.byType(TextField), name);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      final id = player.customEqualizerPresets.single.id;
      tester.view.physicalSize = const Size(630, 500);
      await tester.pumpAndSettle();
      expect(find.text('Presets'), findsNothing);
      await tester.tap(find.byKey(const ValueKey('eq_reset_button')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(ValueKey('eq_custom_preset_$id')));
      await tester.pumpAndSettle();
      expect(player.equalizerPresetId, id);
      await tester.tap(find.byTooltip('Delete $name'));
      await tester.pumpAndSettle();
      expect(player.customEqualizerPresets, isEmpty);
      await tester.tap(find.byTooltip('Close equalizer'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('eq_curve')), findsNothing);
      player.dispose();
    });

    testWidgets(
      'renders 10-band equalizer cleanly on narrow 360px phone viewport and saves presets safely',
      (tester) async {
        tester.view.physicalSize = const Size(360, 740);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        SharedPreferences.setMockInitialValues({});
        final prefs = await SharedPreferences.getInstance();
        final player = PlayerService(
          LibraryService(),
          identity: IdentityService(prefs),
          player: _FakePlayer(),
        );
        player.debugDesktopFilterOverride = (_) async {};

        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData.dark(useMaterial3: true),
            home: Scaffold(
              body: Center(child: EqualizerButton(player: player)),
            ),
          ),
        );

        await tester.tap(find.byType(EqualizerButton));
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(find.byKey(const ValueKey('eq_band_0')), findsOneWidget);
        expect(find.byKey(const ValueKey('eq_band_9')), findsOneWidget);

        final curve = find.byKey(const ValueKey('eq_curve'));
        await tester.drag(curve, const Offset(100, -36));
        await tester.pumpAndSettle();
        expect(player.equalizerBands.any((gain) => gain > 0), isTrue);
        final slider = find.descendant(
          of: find.byKey(const ValueKey('eq_band_0')),
          matching: find.byType(Slider),
        );
        await tester.drag(slider, const Offset(0, 42));
        await tester.pumpAndSettle();
        expect(player.equalizerBands.first, lessThan(0));
        final auto = player.equalizerAutoHeadroom;
        await tester.tap(find.byKey(const ValueKey('eq_auto_headroom_pill')));
        await tester.pumpAndSettle();
        expect(player.equalizerAutoHeadroom, !auto);

        // Save a custom preset via the dialog and ensure no disposal error.
        await tester.tap(find.byKey(const ValueKey('eq_save_preset_button')));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField), 'Android Night');
        await tester.tap(find.text('Save'));
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(player.customEqualizerPresets.length, equals(1));
        expect(player.customEqualizerPresets.first.name, equals('Android Night'));

        player.dispose();
      },
    );
  });
}
