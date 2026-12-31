import 'dart:typed_data';
import 'dart:ui';

/// Reuses horizontal Bezier controls for both moving ribbons. Only the
/// heights depend on the current spectrum. All coordinates stay double.
class RibbonGeometry {
  double _width = -1;
  Float64List _x = Float64List(0);
  Float64List _y = Float64List(0);
  Float64List _left = Float64List(0);
  Float64List _right = Float64List(0);

  void _layout(int n, double width) {
    if (_x.length == n && _width == width) return;
    _width = width;
    if (_x.length != n) {
      _x = Float64List(n);
      _y = Float64List(n);
      _left = Float64List(n);
      _right = Float64List(n);
    }
    final step = width / (n - 1);
    for (var i = 0; i < n; i++) {
      _x[i] = i * step;
    }
    for (var i = 0; i < n - 1; i++) {
      final prev = i == 0 ? 0 : i - 1;
      final next = i + 2 < n ? i + 2 : i + 1;
      _left[i] = _x[i] + (_x[i + 1] - _x[prev]) / 6;
      _right[i] = _x[i + 1] - (_x[next] - _x[i]) / 6;
    }
  }

  Path trace(
    Path path,
    List<double> levels, {
    required double width,
    required double baseY,
    required double maxHeight,
    required double scale,
    double floor = 2,
    double? closeAtY,
  }) {
    path.reset();
    final n = levels.length;
    if (n < 2) return path;
    _layout(n, width);
    final span = (maxHeight - floor) * scale;
    final y = _y;
    for (var i = 0; i < n; i++) {
      y[i] = baseY - (floor + span * levels[i].clamp(0.0, 1.0));
    }
    if (closeAtY == null) {
      path.moveTo(0, y[0]);
    } else {
      path
        ..moveTo(0, closeAtY)
        ..lineTo(0, y[0]);
    }
    for (var i = 0; i < n - 1; i++) {
      final a = y[i];
      final b = y[i + 1];
      final lo = a < b ? a : b;
      final hi = a < b ? b : a;
      final prev = i == 0 ? a : y[i - 1];
      final next = i + 2 < n ? y[i + 2] : b;
      path.cubicTo(
        _left[i],
        (a + (b - prev) / 6).clamp(lo, hi),
        _right[i],
        (b - (next - a) / 6).clamp(lo, hi),
        _x[i + 1],
        b,
      );
    }
    if (closeAtY != null) {
      path
        ..lineTo(_x.last, closeAtY)
        ..close();
    }
    return path;
  }

  Path fill(Path path, Path crest, double bottom) {
    path.reset();
    if (_x.length < 2) return path;
    return path
      ..moveTo(0, bottom)
      ..extendWithPath(crest, Offset.zero)
      ..lineTo(_x.last, bottom)
      ..close();
  }
}

/// Fills [path] (resetting it first) with a smooth curve through [points],
/// left to right (Catmull-Rom segments written as cubic Beziers, with the
/// vertical control points held inside each segment's range so it never
/// overshoots its own points).
///
/// With [closeAtY] the curve is closed down to that baseline, giving the
/// filled shape under it; without, it is the open crest line.
Path ribbonCurveInto(Path path, List<Offset> points, {double? closeAtY}) {
  path.reset();
  if (points.isEmpty) return path;
  if (closeAtY != null) {
    path
      ..moveTo(points.first.dx, closeAtY)
      ..lineTo(points.first.dx, points.first.dy);
  } else {
    path.moveTo(points.first.dx, points.first.dy);
  }
  for (var i = 0; i < points.length - 1; i++) {
    final p0 = i == 0 ? points[0] : points[i - 1];
    final p1 = points[i];
    final p2 = points[i + 1];
    final p3 = i + 2 < points.length ? points[i + 2] : points[i + 1];
    // Control points are held to the vertical range of their segment so the
    // curve never dips below a quiet bin or rises above a loud one: plain
    // Catmull-Rom overshoots there, which sliced the crest flat against the
    // baseline and poked above the band on transients.
    final lo = p1.dy < p2.dy ? p1.dy : p2.dy;
    final hi = p1.dy < p2.dy ? p2.dy : p1.dy;
    final c1x = p1.dx + (p2.dx - p0.dx) / 6;
    final c1y = (p1.dy + (p2.dy - p0.dy) / 6).clamp(lo, hi).toDouble();
    final c2x = p2.dx - (p3.dx - p1.dx) / 6;
    final c2y = (p2.dy - (p3.dy - p1.dy) / 6).clamp(lo, hi).toDouble();
    path.cubicTo(c1x, c1y, c2x, c2y, p2.dx, p2.dy);
  }
  if (closeAtY != null) {
    path
      ..lineTo(points.last.dx, closeAtY)
      ..close();
  }
  return path;
}

/// Reuse the exact cubic segments already built for the crest. Extending
/// from the baseline creates the same closed contour as ribbonCurveInto.
Path fillFromCrest(Path fill, Path crest, List<Offset> points, double bottom) {
  fill.reset();
  if (points.isEmpty) return fill;
  return fill
    ..moveTo(points.first.dx, bottom)
    ..extendWithPath(crest, Offset.zero)
    ..lineTo(points.last.dx, bottom)
    ..close();
}

/// A smooth curve through [points], left to right.
Path ribbonCurve(List<Offset> points, {double? closeAtY}) =>
    ribbonCurveInto(Path(), points, closeAtY: closeAtY);

/// Writes points for a ribbon across [width] into [out] (reusing its backing
/// storage when lengths match), one per level, [padding] in from each edge.
/// A level of 1.0 reaches [maxHeight] above [baseY]; every point sits at
/// least [floor] above it so the line never sinks into the baseline.
List<Offset> ribbonPointsInto(
  List<Offset> out,
  List<double> levels, {
  required double width,
  required double baseY,
  required double maxHeight,
  double padding = 16.0,
  double floor = 2.0,
  double scale = 1.0,
}) {
  final n = levels.length;
  if (n == 0) {
    out.clear();
    return out;
  }
  final step = n == 1 ? 0.0 : (width - padding * 2) / (n - 1);
  final span = (maxHeight - floor) * scale;
  if (out.length != n) {
    out
      ..clear()
      ..addAll(List<Offset>.filled(n, Offset.zero));
  }
  for (var i = 0; i < n; i++) {
    final v = levels[i];
    final clamped = v < 0.0 ? 0.0 : (v > 1.0 ? 1.0 : v);
    out[i] = Offset(padding + i * step, baseY - (floor + span * clamped));
  }
  return out;
}

/// Points for a ribbon across [width], one per level, [padding] in from each
/// edge.
List<Offset> ribbonPoints(
  List<double> levels, {
  required double width,
  required double baseY,
  required double maxHeight,
  double padding = 16.0,
  double floor = 2.0,
  double scale = 1.0,
}) {
  if (levels.isEmpty) return const [];
  return ribbonPointsInto(
    <Offset>[],
    levels,
    width: width,
    baseY: baseY,
    maxHeight: maxHeight,
    padding: padding,
    floor: floor,
    scale: scale,
  );
}
