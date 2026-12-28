import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerm_app/services/desktop_raster_cache.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'overlapping players release the cache only after the last close',
    () async {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final limits = <int>[];
      messenger.setMockMethodCallHandler(SystemChannels.skia, (call) async {
        expect(call.method, 'Skia.setResourceCacheMaxBytes');
        limits.add(call.arguments as int);
        return true;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.skia, null),
      );
      final a = Object();
      final b = Object();
      DesktopRasterCache.initialize();
      DesktopRasterCache.attach(a);
      DesktopRasterCache.attach(a);
      DesktopRasterCache.attach(b);
      DesktopRasterCache.detach(a);
      DesktopRasterCache.detach(a);
      await messenger.platformMessagesFinished;
      expect(limits, Platform.isWindows ? [2097152, 5242880] : isEmpty);
      DesktopRasterCache.detach(b);
      await messenger.platformMessagesFinished;
      expect(
        limits,
        Platform.isWindows ? [2097152, 5242880, 2097152] : isEmpty,
      );
    },
  );
}
