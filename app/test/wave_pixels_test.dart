import 'dart:ui' as ui;
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerm_app/widgets/player/visual_synthesizer_bar.dart';

Future<Uint8List> draw(
  double width,
  double height,
  double dpr,
  bool crop,
  bool bright,
  double fade,
) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder)..scale(dpr);
  final inset = crop ? ArtworkVisualizer.waveInset(height, dpr) : 0.0;
  final tick = ValueNotifier(0);
  final p = ArtworkVisualizerPainter(
    topInset: inset,
    accentColor: Colors.teal,
    onBrightArt: bright,
    topFade: fade,
    activity: () => 1.0,
    liveBins: List.generate(24, (i) => i.isEven ? 1.0 : i / 24),
    trailBins: List.generate(24, (i) => 1 - i / 24),
    repaint: tick,
  );
  canvas.translate(0, inset);
  canvas.clipRect(Rect.fromLTWH(0, 0, width, height - inset));
  p.paint(canvas, Size(width, height - inset));
  final picture = recorder.endRecording();
  final img = await picture.toImage(
    (width * dpr).ceil(),
    (height * dpr).ceil(),
  );
  final bytes = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
  tick.dispose();
  img.dispose();
  picture.dispose();
  return bytes!.buffer.asUint8List();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'wave full canvas matches bounded repaint at different pixel ratios',
    () async {
      for (final size in [150.0, 317.5, 560.0]) {
        for (final dpr in [1.0, 1.25, 1.5, 1.75, 2.0, 2.625, 3.0, 3.5]) {
          for (final bright in [false, true]) {
            final a = await draw(
              size,
              size,
              dpr,
              false,
              bright,
              bright ? 0.35 : 1,
            );
            final b = await draw(
              size,
              size,
              dpr,
              true,
              bright,
              bright ? 0.35 : 1,
            );
            expect(a.any((x) => x != 0), isTrue);
            expect(a.length, b.length);
            for (int i = 0; i < a.length; i++) {
              if (a[i] != b[i]) {
                fail(
                  'At $size logical pixels, ratio $dpr, bright $bright, byte $i differs',
                );
              }
            }
          }
        }
      }
    },
  );
}
