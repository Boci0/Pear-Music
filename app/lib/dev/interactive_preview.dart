import 'dart:io';

import '../main.dart' as app;
import '../screens/home_feed_screen.dart';
import '../services/update_service.dart';
import 'transition_preview.dart';

/// Uses the regular bootstrap and real playback in a separate Android sandbox.
Future<void> main() async {
  if (!Platform.isAndroid ||
      File('/proc/self/cmdline').readAsStringSync().split('\x00').first !=
          'com.peerm.peerm_app.preview') {
    throw StateError('Pear Preview requires its own Android application ID.');
  }
  UpdateService.interactivePreview = true;
  HomeFeedScreen.animationPreview = (_) => const TransitionPreview();
  await app.main();
}
