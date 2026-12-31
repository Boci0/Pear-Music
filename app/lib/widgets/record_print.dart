import 'dart:math' as math;
import 'package:flutter/material.dart';

/// A stable printed landscape for tracks without a cover. No bitmap cache,
/// animation or file access. The same track gets the same print at every size.
class RecordPrint extends StatelessWidget {
  const RecordPrint(this.id, {super.key, required this.size, this.radius = 10});
  final String id;
  final double size;
  final double radius;

  @override
  Widget build(BuildContext context) => ClipRRect(
    borderRadius: BorderRadius.circular(radius),
    child: CustomPaint(size: Size.square(size), painter: _PrintPainter(id)),
  );
}

class _PrintPainter extends CustomPainter {
  const _PrintPainter(this.id);
  final String id;

  static const inks = [
    [0xff204963, 0xffef9b87, 0xffffedb0, 0xff182438],
    [0xff392454, 0xffe48296, 0xffffcf9f, 0xff191737],
    [0xff0e525e, 0xff92dfbf, 0xfff7efa7, 0xff112d3c],
    [0xff973d42, 0xffffb463, 0xffffe5a5, 0xff401934],
    [0xff233870, 0xff89badf, 0xffd6f4f9, 0xff111936],
    [0xff54458b, 0xffd5b5ff, 0xfffff1e5, 0xff271c4e],
  ];

  @override
  void paint(Canvas canvas, Size size) {
    var seed = 0;
    for (final unit in id.codeUnits) {
      seed = (seed * 31 + unit) & 0x7fffffff;
    }
    final palette = inks[seed % inks.length];
    final sky = Color(palette[0]);
    final haze = Color(palette[1]);
    final night = Color(palette[3]);
    final bounds = Offset.zero & size;
    final brush = Paint()
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [sky, haze, night],
        stops: const [0, .58, 1],
      ).createShader(bounds);
    canvas.drawRect(bounds, brush);
    canvas.save();
    canvas.scale(size.width / 100);
    brush
      ..shader = null
      ..color = Color(palette[2]);
    canvas.drawCircle(
      Offset(30 + (seed * 17 % 44).toDouble(), 35),
      13.0 + seed % 9,
      brush,
    );
    for (var i = 0; i < 4; i++) {
      final ridge = Path()..moveTo(0, 100);
      for (var x = 0; x <= 100; x += 4) {
        final y =
            47 +
            11 * i +
            10 * math.sin(x * .048 + seed % 17 + i * 2) +
            3 * math.cos(x * .13 + i + seed % 23);
        ridge.lineTo(x.toDouble(), y);
      }
      ridge
        ..lineTo(100, 100)
        ..close();
      brush.color = Color.lerp(haze, night, .34 + i * .22)!;
      canvas.drawPath(ridge, brush);
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_PrintPainter oldDelegate) => id != oldDelegate.id;
}
