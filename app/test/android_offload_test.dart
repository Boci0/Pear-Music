import 'package:flutter_test/flutter_test.dart';
import 'package:peerm_app/services/identity_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late SharedPreferences prefs;
  late IdentityService user;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    user = IdentityService(prefs);
  });

  test(
    'offload requires explicit consent and preserves visualizer settings',
    () async {
      expect(user.audioOffload, isFalse);
      expect(user.audioOffloadAllowed, isFalse);
      await user.setAudioOffload(true);
      expect(user.synthesizerBar, isTrue);
      expect(user.audioOffloadAllowed, isFalse);
      await user.setSynthesizerBar(false);
      expect(user.audioOffloadAllowed, isTrue);
      expect(IdentityService(prefs).audioOffloadAllowed, isTrue);
      await user.setAudioOffload(false);
      expect(IdentityService(prefs).audioOffloadAllowed, isFalse);
    },
  );

  test(
    'effects take precedence without clearing the offload preference',
    () async {
      await user.setSynthesizerBar(false);
      await user.setAudioOffload(true);
      final changes = <bool>[];
      user.addListener(() => changes.add(user.audioOffloadAllowed));
      await user.setCrossfadeSeconds(4);
      await user.setCrossfadeSeconds(0);
      await user.setPlaybackSpeed(1.25);
      await user.setPlaybackSpeed(1);
      for (final enabled in [true, false]) {
        await user.setEqualizerState(
          enabled: enabled,
          preset: user.equalizerPreset,
          bands: user.equalizerBands,
        );
      }
      await user.setSynthesizerBar(true);
      await user.setSynthesizerBar(false);
      expect(changes, [false, true, false, true, false, true, false, true]);
      expect(user.audioOffload, isTrue);
    },
  );
}
