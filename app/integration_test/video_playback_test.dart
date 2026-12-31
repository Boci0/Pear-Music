import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:peerm_app/models/song.dart';
import 'package:peerm_app/services/library_service.dart';
import 'package:peerm_app/services/player_service.dart';
import 'package:peerm_app/services/video_relay.dart';
import 'package:peerm_app/services/video_service.dart';

/// Windows native decoder check. Requires ffmpeg on PATH, no online media.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('the native player decodes a relayed picture', (tester) async {
    final dir = await File(
      Platform.resolvedExecutable,
    ).parent.createTemp('pear_picture_');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/fixture.mp4');
    final generated = await Process.run('ffmpeg', [
      '-v',
      'error',
      '-f',
      'lavfi',
      '-i',
      'testsrc2=size=320x180:rate=24',
      '-t',
      '18',
      '-an',
      '-c:v',
      'libx264',
      '-preset',
      'ultrafast',
      '-movflags',
      '+faststart',
      file.path,
    ]);
    expect(generated.exitCode, 0, reason: generated.stderr.toString());
    final size = await file.length();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      final range = VideoRelay.parseRange(req.headers.value('range'));
      final start = range?.start ?? 0;
      final end = (range?.end ?? size - 1).clamp(0, size - 1);
      final res = req.response;
      res.statusCode = 206;
      res.headers.set('content-range', 'bytes $start-$end/$size');
      res.headers.set('content-type', 'video/mp4');
      res.contentLength = end - start + 1;
      try {
        await res.addStream(file.openRead(start, end + 1));
        await res.close();
      } on SocketException {
        // The decoder can cancel a range on seek.
      }
    });
    final library = LibraryService()..debugBaseDirectory = dir;
    await library.init();
    addTearDown(library.dispose);
    final player = PlayerService(library);
    addTearDown(player.dispose);
    player.currentSong = Song(
      id: 'local-audio',
      title: 'Silent fixture',
      fileName: 'fixture.m4a',
      checksum: 'fixture',
      size: 0,
      addedAt: DateTime(2026),
    );
    VideoService.debugPictureBase = 'http://127.0.0.1:${server.port}';
    addTearDown(() => VideoService.debugPictureBase = null);
    final video = VideoService(player, library);
    addTearDown(video.dispose);
    await tester.pumpWidget(const SizedBox());
    video.show();
    final clock = Stopwatch()..start();
    while (video.controller == null &&
        video.failure == null &&
        clock.elapsed < const Duration(seconds: 24)) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    debugPrint('Pear native picture: ${video.status}');
    expect(video.controller, isNotNull, reason: video.failure);
    expect(VideoRelay.bytesUsed.value, greaterThan(0));
    video.hide();
    expect(video.isShown, isFalse);
  }, skip: !Platform.isWindows);
}
