import 'dart:math' as math;
import 'package:flutter/material.dart';

import '../../theme/glass.dart';
import '../../services/player_service.dart';
import '../tactile_button.dart';
import 'playback_tool.dart';

Future<void> showPlaybackSpeedDialog(
  BuildContext context,
  PlayerService player,
) => showPlaybackTool(context, width: 560, child: _SpeedEditor(player));

class _SpeedEditor extends StatefulWidget {
  const _SpeedEditor(this.player);
  final PlayerService player;
  @override
  State<_SpeedEditor> createState() => _SpeedEditorState();
}

class _SpeedEditorState extends State<_SpeedEditor> {
  double? draft;
  static const stops = [.5, .75, 1.0, 1.25, 1.5, 1.75, 2.0];

  void apply(double speed, {bool close = false}) {
    TactileFeedback.selection();
    widget.player.setSpeed(speed);
    setState(() => draft = null);
    if (close) Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.player,
    builder: (context, _) => LayoutBuilder(
      builder: (context, box) {
        final wide = box.maxWidth >= 480;
        final accent = Theme.of(context).colorScheme.primary;
        final speed = draft ?? widget.player.speed;
        final pos = ((speed - .5) / 1.5).clamp(0.0, 1.0);
        final pad = wide ? 28.0 : 16.0;
        Widget step(int direction) => IconButton(
          tooltip: direction < 0 ? 'Slower' : 'Faster',
          icon: Icon(
            direction < 0 ? Icons.remove_rounded : Icons.add_rounded,
            size: 28,
          ),
          color: Colors.white,
          onPressed: (direction < 0 ? speed <= .5 : speed >= 2)
              ? null
              : () => apply(((speed * 20).round() + direction) / 20),
        );
        return Stack(
          children: [
            Positioned.fill(child: ToolDots(widget.player)),
            Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Padding(
                  padding: EdgeInsets.fromLTRB(pad, 12, pad - 8, 0),
                  child: Row(
                    children: [
                      const Expanded(
                        child: Text(
                          'Playback speed',
                          style: TextStyle(
                            color: Colors.white,
                            fontSize: 21,
                            fontWeight: FontWeight.w700,
                            letterSpacing: -.5,
                          ),
                        ),
                      ),
                      if (speed != 1)
                        IconButton(
                          tooltip: 'Reset',
                          onPressed: () => apply(1, close: true),
                          icon: const Icon(
                            Icons.restart_alt_rounded,
                            color: Colors.white70,
                          ),
                        ),
                      const ToolClose(),
                    ],
                  ),
                ),
                SizedBox(
                  height: wide ? 148 : 128,
                  child: Stack(
                    alignment: Alignment.center,
                    children: [
                      Positioned.fill(
                        child: RepaintBoundary(
                          child: CustomPaint(painter: _Pulse(speed, accent)),
                        ),
                      ),
                      Padding(
                        padding: EdgeInsets.symmetric(horizontal: pad - 6),
                        child: Row(
                          children: [
                            step(-1),
                            Expanded(
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  FittedBox(
                                    fit: BoxFit.scaleDown,
                                    child: Text(
                                      '${speed.toStringAsFixed(2)}×',
                                      style: TextStyle(
                                        fontSize: wide ? 64 : 54,
                                        fontWeight: FontWeight.w700,
                                        letterSpacing: -2.5,
                                        height: 1.12,
                                        color: Colors.white,
                                        fontFeatures: const [
                                          FontFeature.tabularFigures(),
                                        ],
                                      ),
                                    ),
                                  ),
                                  Text(
                                    speed == 1
                                        ? 'Normal speed'
                                        : '${((speed - 1).abs() * 100).round()}% ${speed < 1 ? "slower" : "faster"}',
                                    style: TextStyle(
                                      color: accent,
                                      fontSize: 14,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            step(1),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                Padding(
                  padding: EdgeInsets.symmetric(
                    horizontal:
                        pad - 20 + (box.maxWidth - 2 * (pad - 10)) / 14,
                  ),
                  child: Stack(
                    alignment: Alignment.center,
                    children: [
                      Positioned.fill(
                        left: 10,
                        right: 10,
                        child: CustomPaint(painter: _Ruler(pos, accent)),
                      ),
                      SliderTheme(
                        data: SliderTheme.of(context).copyWith(
                          trackHeight: 0,
                          overlayColor: accent.withValues(alpha: .15),
                          thumbShape: const RoundSliderThumbShape(
                            enabledThumbRadius: 8,
                          ),
                          activeTickMarkColor: Colors.transparent,
                          inactiveTickMarkColor: Colors.transparent,
                          showValueIndicator: ShowValueIndicator.never,
                        ),
                        child: Slider(
                          key: const ValueKey('speed_ruler'),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 16,
                          ),
                          min: .5,
                          max: 2,
                          divisions: 30,
                          value: speed.clamp(.5, 2.0),
                          activeColor: accent,
                          semanticFormatterCallback: (v) =>
                              '${v.toStringAsFixed(2)} times',
                          onChanged: (v) =>
                              setState(() => draft = (v * 20).round() / 20),
                          onChangeEnd: (v) => apply((v * 20).round() / 20),
                        ),
                      ),
                    ],
                  ),
                ),
                Padding(
                  padding: EdgeInsets.fromLTRB(pad - 10, 0, pad - 10, 16),
                  child: Row(
                    children: [
                      for (final s in stops)
                        Expanded(
                          child: Semantics(
                            selected: (speed - s).abs() < .01,
                            child: TextButton(
                              style: TextButton.styleFrom(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 2,
                                ),
                                foregroundColor: (speed - s).abs() < .01
                                    ? accent
                                    : const Color(0xffc2ccd0),
                              ),
                              onPressed: () => apply(s, close: true),
                              child: FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Text(
                                  '${s}x',
                                  style: TextStyle(
                                    fontSize: wide ? 15 : 13,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ],
        );
      },
    ),
  );
}

/// A decorative waveform whose density follows the selected rate.
class _Pulse extends CustomPainter {
  const _Pulse(this.rate, this.color);
  final double rate;
  final Color color;
  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..strokeWidth = 2.6
      ..strokeCap = StrokeCap.round;
    final mid = size.center(Offset.zero);
    for (double x = 0; x < mid.dx - (size.width >= 480 ? 85 : 72); x += 6) {
      final t = x / (mid.dx - (size.width >= 480 ? 85 : 72));
      final amplitude = math.sin(t * math.pi);
      final h =
          1 + amplitude * (7 + 31 * math.pow(math.sin(t * 6 * rate + .3), 2));
      paint.color = color.withValues(
        alpha:
            (.09 + .38 * amplitude) *
            (.25 +
                .75 *
                    ((x - (size.width >= 480 ? 42 : 34)).abs() / 20).clamp(
                      0.0,
                      1.0,
                    )),
      );
      for (final dx in [x, size.width - x]) {
        canvas.drawLine(Offset(dx, mid.dy - h), Offset(dx, mid.dy + h), paint);
      }
    }
  }

  @override
  bool shouldRepaint(_Pulse old) => old.rate != rate || old.color != color;
}

class _Ruler extends CustomPainter {
  const _Ruler(this.position, this.accent);
  final double position;
  final Color accent;
  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..strokeCap = StrokeCap.round;
    for (var i = 0; i <= 30; i++) {
      final major = i % 5 == 0;
      final x = size.width * i / 30;
      final y = size.height / 2;
      final h = major ? 14.0 : 6.0;
      paint
        ..color = i / 30 <= position ? accent : Colors.white38
        ..strokeWidth = major ? 2.5 : 1.5;
      canvas.drawLine(Offset(x, y - h), Offset(x, y + h), paint);
    }
  }

  @override
  bool shouldRepaint(_Ruler old) =>
      old.position != position || old.accent != accent;
}

/// Compact button for the player top bar displaying current speed.
class PlaybackSpeedButton extends StatelessWidget {
  final PlayerService player;

  const PlaybackSpeedButton({super.key, required this.player});

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: player,
      builder: (context, _) {
        final speed = player.speed;
        final isCustomSpeed = (speed - 1.0).abs() > 0.01;
        final scheme = Theme.of(context).colorScheme;

        return TactileIconButton(
          tooltip: isCustomSpeed
              ? 'Playback speed: ${speed}x'
              : 'Playback speed',
          icon: isCustomSpeed
              ? Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 5,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: scheme.primaryContainer,
                    borderRadius: BorderRadius.circular(PearGlassTokens.r(8)),
                  ),
                  child: Text(
                    '${speed}x',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.bold,
                      color: scheme.onPrimaryContainer,
                    ),
                  ),
                )
              : const Icon(Icons.speed_rounded),
          onPressed: () => showPlaybackSpeedDialog(context, player),
        );
      },
    );
  }
}
