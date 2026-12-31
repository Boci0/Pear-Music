import 'package:flutter/material.dart';
import '../controllers/app_controller.dart';
import 'player/playback_tool.dart';

const transferMint = Color(0xff69ead4);
const transferSky = Color(0xff8ccfff);

/// A folded plane and its flight path, drawn once independently of the dots.
class _Flight extends CustomPainter {
  const _Flight();
  @override
  void paint(Canvas canvas, Size size) {
    canvas.scale(size.width / 140, size.height / 92);
    final path = Path()
      ..moveTo(1, 71)
      ..cubicTo(47, 91, 64, 45, 39, 53)
      ..cubicTo(16, 62, 46, 101, 92, 53);
    final brush = Paint()
      ..color = const Color(0xff82baea)
      ..strokeWidth = 1.7
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round;
    final metric = path.computeMetrics().first;
    for (double d = 0; d < metric.length; d += 8) {
      canvas.drawPath(metric.extractPath(d, d + 3), brush);
    }
    brush.style = PaintingStyle.fill;
    const tip = Offset(135, 5);
    void fold(Offset a, Offset b, Color color) {
      canvas.drawPath(
        Path()..addPolygon([a, b, tip], true),
        brush..color = color,
      );
    }

    fold(const Offset(83, 45), const Offset(88, 70), const Color(0xff5284cd));
    fold(const Offset(88, 70), const Offset(101, 54), const Color(0xff3761ae));
    fold(const Offset(57, 33), const Offset(83, 45), const Color(0xffc6fff2));
    fold(const Offset(90, 50), const Offset(113, 68), transferMint);
  }

  @override
  bool shouldRepaint(_Flight oldDelegate) => false;
}

class TransferSurface extends StatelessWidget {
  const TransferSurface({
    super.key,
    required this.controller,
    required this.title,
    required this.child,
    this.sheet = false,
    this.close = false,
  });
  final AppController controller;
  final String title;
  final Widget child;
  final bool sheet, close;
  @override
  Widget build(BuildContext context) => Material(
    color: const Color(0xff0e1723),
    elevation: sheet ? 0 : 16,
    shadowColor: Colors.black,
    borderRadius: BorderRadius.vertical(
      top: Radius.circular(sheet ? 26 : 19),
      bottom: Radius.circular(sheet ? 0 : 19),
    ),
    clipBehavior: Clip.antiAlias,
    child: SafeArea(
      top: false,
      child: SingleChildScrollView(
        primary: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Stack(
              alignment: Alignment.centerLeft,
              children: [
                Positioned.fill(
                  child: ColoredBox(
                    color: const Color(0xff0e1723),
                    child: ToolDots(controller.player),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(22, 24, 16, 18),
                  child: Row(
                    children: [
                      Expanded(
                        child: Semantics(
                          header: true,
                          child: Text(
                            title,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 26,
                              height: 1.11,
                              letterSpacing: -.8,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      const RepaintBoundary(
                        child: CustomPaint(
                          size: Size(106, 70),
                          painter: _Flight(),
                        ),
                      ),
                      if (close) const ToolClose(),
                    ],
                  ),
                ),
              ],
            ),
            child,
          ],
        ),
      ),
    ),
  );
}

/// One mark per track on short lists. Group longer lists to cap paint work.
class _Tracks extends CustomPainter {
  const _Tracks(this.progress, this.total);
  final double progress;
  final int total;
  @override
  void paint(Canvas canvas, Size size) {
    final count = total.clamp(1, (size.width / 6).floor().clamp(1, 64));
    final step = size.width / count;
    final paint = Paint()..color = Colors.white24;
    void drawMarks() {
      for (var i = 0; i < count; i++) {
        final inset = step > 8 ? 2.0 : 1.0;
        final height = size.height * (i % 5 == 0 ? 1 : .65);
        final rect = Rect.fromCenter(
          center: Offset(step * (i + .5), size.height / 2),
          width: step - inset * 2,
          height: height,
        );
        canvas.drawRRect(
          RRect.fromRectAndRadius(rect, const Radius.circular(2)),
          paint,
        );
      }
    }

    drawMarks();
    paint.color = transferMint;
    canvas.save();
    canvas.clipRect(Rect.fromLTWH(0, 0, size.width * progress, size.height));
    drawMarks();
    canvas.restore();
  }

  @override
  bool shouldRepaint(_Tracks oldDelegate) =>
      progress != oldDelegate.progress || total != oldDelegate.total;
}

class TransferProgress extends StatelessWidget {
  const TransferProgress({
    super.key,
    required this.controller,
    required this.playlist,
    required this.status,
    required this.done,
    required this.total,
    required this.cancel,
    this.committing = false,
    this.elapsed,
    this.detail,
    this.fileProgress,
  });
  final AppController controller;
  final bool playlist;
  final String status;
  final int done, total;
  final VoidCallback? cancel;
  final bool committing;
  final String? elapsed, detail;
  final double? fileProgress;

  @override
  Widget build(BuildContext context) {
    final progress = total > 0 ? (done / total).clamp(0.0, 1.0) : null;
    return _Window(
      child: TransferSurface(
        controller: controller,
        title: playlist ? 'Importing playlists' : 'Restoring library backup',
        child: Padding(
          padding: const EdgeInsets.fromLTRB(22, 0, 22, 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                status,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w500,
                  color: Colors.white,
                ),
              ),
              const SizedBox(height: 20),
              if (progress == null)
                const LinearProgressIndicator(
                  minHeight: 5,
                  color: transferMint,
                  backgroundColor: Colors.white12,
                )
              else
                Semantics(
                  label: 'Overall progress',
                  value: '${(100 * progress).round()}%',
                  child: CustomPaint(
                    size: const Size(double.infinity, 28),
                    painter: _Tracks(progress, total),
                  ),
                ),
              const SizedBox(height: 8),
              Wrap(
                alignment: WrapAlignment.spaceBetween,
                spacing: 10,
                children: [
                  Text(
                    total > 0
                        ? '$done of $total ${playlist ? "songs" : "tracks"}'
                        : playlist
                        ? 'Reading files…'
                        : 'Reading backup…',
                    style: const TextStyle(
                      color: transferMint,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  if (elapsed != null)
                    Text(
                      'Elapsed $elapsed',
                      style: const TextStyle(color: Colors.white70),
                    ),
                ],
              ),
              if (detail != null) ...[
                const SizedBox(height: 20),
                Text(detail!, style: const TextStyle(color: Colors.white70)),
                const SizedBox(height: 8),
                LinearProgressIndicator(
                  value: fileProgress,
                  minHeight: 3,
                  backgroundColor: Colors.white12,
                  color: transferSky,
                ),
              ],
              const SizedBox(height: 14),
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  style: TextButton.styleFrom(
                    foregroundColor: Colors.white,
                    disabledForegroundColor: Colors.white54,
                  ),
                  onPressed: committing ? null : cancel,
                  child: Text(committing ? 'Finishing…' : cancel == null ? 'Cancelling…' : 'Cancel'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Window extends StatelessWidget {
  const _Window({required this.child});
  final Widget child;
  @override
  Widget build(BuildContext context) => Dialog(
    elevation: 0,
    backgroundColor: Colors.transparent,
    surfaceTintColor: Colors.transparent,
    insetPadding: const EdgeInsets.all(16),
    constraints: const BoxConstraints(maxWidth: 440),
    child: child,
  );
}

Future<bool?> showImportComplete(
  BuildContext context,
  AppController controller,
  int added,
) => showDialog<bool>(
  context: context,
  useRootNavigator: false,
  builder: (ctx) => _Window(
    child: TransferSurface(
      controller: controller,
      title: 'Import complete',
      child: Padding(
        padding: const EdgeInsets.fromLTRB(22, 0, 22, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Added $added ${added == 1 ? "song" : "songs"}',
              style: const TextStyle(
                color: transferMint,
                fontSize: 18,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 8),
            const Text(
              'Restart Pear Music to free up memory used during the import.',
              style: TextStyle(
                color: Colors.white70,
                fontSize: 15,
                height: 1.4,
              ),
            ),
            const SizedBox(height: 22),
            OverflowBar(
              alignment: MainAxisAlignment.end,
              spacing: 14,
              children: [
                TextButton(
                  style: TextButton.styleFrom(foregroundColor: Colors.white70),
                  onPressed: () => Navigator.pop(ctx, false),
                  child: const Text('Later'),
                ),
                FilledButton(
                  style: FilledButton.styleFrom(
                    backgroundColor: transferMint,
                    foregroundColor: const Color(0xff0e1723),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                    minimumSize: const Size(128, 48),
                  ),
                  onPressed: () => Navigator.pop(ctx, true),
                  child: const Text('Restart now'),
                ),
              ],
            ),
          ],
        ),
      ),
    ),
  ),
);
