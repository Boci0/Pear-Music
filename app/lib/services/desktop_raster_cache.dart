import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// The Skia limit belongs to the whole engine. During a route transition
/// two player cards can coexist, so only the last one restores the idle cap.
abstract final class DesktopRasterCache {
  static const _idle = 2 * 1024 * 1024;
  static const _player = 5 * 1024 * 1024;
  static final _cards = Set<Object>.identity();
  static bool get _enabled => !kIsWeb && Platform.isWindows;

  static void initialize() {
    if (_enabled) unawaited(_setLimit(_cards.isEmpty ? _idle : _player));
  }

  static void attach(Object card) {
    if (_enabled && _cards.add(card) && _cards.length == 1) {
      // Keep the cover texture and glyphs resident across spectrum frames.
      unawaited(_setLimit(_player));
    }
  }

  static void detach(Object card) {
    if (_enabled && _cards.remove(card) && _cards.isEmpty) {
      unawaited(_setLimit(_idle));
    }
  }

  static Future<void> _setLimit(int bytes) async {
    try {
      await SystemChannels.skia.invokeMethod<bool>(
        'Skia.setResourceCacheMaxBytes',
        bytes,
      );
    } on MissingPluginException {
      // Renderers without this channel manage their own cache.
    } on PlatformException catch (error) {
      debugPrint('[renderer] Could not set the cache budget: $error');
    }
  }
}
