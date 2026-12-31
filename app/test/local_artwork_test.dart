import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:peerm_app/widgets/local_artwork.dart';

void main() {
  testWidgets('JPEG releases while paused and restores identical pixels', (
    tester,
  ) async {
    final source = img.Image(width: 72, height: 72);
    for (final p in source) {
      p.setRgb(p.x * 3, p.y * 3, 94);
    }
    final bytes = img.encodeJpg(source);
    final key = GlobalKey();
    final binding = tester.binding;
    void lifecycle(AppLifecycleState state) =>
        binding.handleAppLifecycleStateChanged(state);
    addTearDown(() => lifecycle(AppLifecycleState.resumed));
    Widget cover(Uint8List data) => LocalArtwork.memory(
      data,
      width: 64,
      height: 64,
      cacheWidth: 64,
      fit: BoxFit.cover,
      gaplessPlayback: true,
      errorBuilder: (_, _, _) => const Text('decode failed'),
    );
    expect(cover(img.encodePng(source)), isA<Image>());
    await tester.pumpWidget(
      MaterialApp(
        home: Center(
          child: RepaintBoundary(key: key, child: cover(bytes)),
        ),
      ),
    );
    Future<Uint8List> pixels() async {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 200)),
      );
      await tester.pump();
      expect(tester.widget<RawImage>(find.byType(RawImage)).image, isNotNull);
      final boundary =
          key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      return (await tester.runAsync(() async {
        final image = await boundary.toImage();
        try {
          return (await image.toByteData())!.buffer.asUint8List();
        } finally {
          image.dispose();
        }
      }))!;
    }

    final before = await pixels();
    lifecycle(AppLifecycleState.paused);
    await tester.pump(const Duration(milliseconds: 100));
    lifecycle(AppLifecycleState.resumed);
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(Image), findsOneWidget);
    lifecycle(AppLifecycleState.paused);
    binding.imageCache.clearLiveImages();
    binding.imageCache.clear();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    expect(find.byType(Image), findsNothing);
    expect(tester.getSize(find.byKey(key)), const Size.square(64));
    lifecycle(AppLifecycleState.inactive);
    lifecycle(AppLifecycleState.resumed);
    await tester.pump();
    expect(await pixels(), orderedEquals(before));
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
