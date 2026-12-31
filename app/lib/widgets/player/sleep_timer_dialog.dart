import 'dart:async';
import 'dart:math' as math;
import 'package:flutter/material.dart';

import '../../theme/glass.dart';
import '../../services/player_service.dart';
import '../tactile_button.dart';
import 'playback_tool.dart';

Future<void> showSleepTimerDialog(BuildContext context, PlayerService player) =>
    showPlaybackTool(context, width: 660, child: _SleepEditor(player));

class _SleepEditor extends StatelessWidget {
  const _SleepEditor(this.player);
  final PlayerService player;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: player,
    builder: (context, _) => LayoutBuilder(
      builder: (context, box) {
        final wide = box.maxWidth >= 580;
        final accent = Theme.of(context).colorScheme.primary;
        final active = player.isSleepTimerActive;
        void pick(VoidCallback action) {
          TactileFeedback.selection();
          action();
          Navigator.pop(context);
        }

        Widget duration(int minutes) {
          final label = minutes == 60 ? '1 hour' : '$minutes min';
          return Expanded(
            child: TextButton(
              style: TextButton.styleFrom(
                foregroundColor: const Color(0xffcfbfff),
                padding: const EdgeInsets.symmetric(horizontal: 3),
                minimumSize: Size(0, wide ? 56 : 54),
              ),
              onPressed: () =>
                  pick(() => player.setSleepTimer(Duration(minutes: minutes))),
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  label,
                  style: TextStyle(
                    fontSize: wide ? 19 : 16,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
          );
        }

        Widget ending(bool song) {
          final selected = song
              ? player.sleepTimerEndOfSong
              : player.sleepTimerEndOfQueue;
          final color = selected ? accent : Colors.white;
          return Semantics(
            selected: selected,
            child: InkWell(
              onTap: () => pick(
                () => player.setSleepTimer(
                  null,
                  endOfSong: song,
                  endOfQueue: !song,
                ),
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 15,
                ),
                child: Row(
                  children: [
                    Icon(
                      song
                          ? Icons.music_note_rounded
                          : Icons.queue_music_rounded,
                      color: selected ? accent : const Color(0xffb5aacd),
                      size: 22,
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Text(
                        song ? 'End of song' : 'End of queue',
                        style: TextStyle(
                          color: color,
                          fontSize: 16,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );
        }

        final scene = Stack(
          children: [
            const Positioned.fill(
              child: RepaintBoundary(child: CustomPaint(painter: _NightLake())),
            ),
            Positioned.fill(child: ToolDots(player)),
            Padding(
              padding: EdgeInsets.fromLTRB(
                24,
                wide ? 28 : 20,
                20,
                wide ? 148 : 106,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    'Sleep timer',
                    style: TextStyle(
                      fontSize: wide ? 26 : 24,
                      letterSpacing: -.7,
                      color: Colors.white,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 12),
                  if (player.sleepTimerRemaining != null)
                    _Countdown(player)
                  else
                    FractionallySizedBox(
                      widthFactor: .69,
                      alignment: Alignment.centerLeft,
                      child: Text(
                        !active
                            ? 'Choose when music stops'
                            : player.sleepTimerEndOfSong
                            ? 'Stopping after this song'
                            : 'Stopping after the queue',
                        style: const TextStyle(
                          color: Color(0xffe2dafc),
                          fontSize: 15,
                          height: 1.4,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ],
        );
        final controls = Padding(
          padding: EdgeInsets.fromLTRB(12, wide ? 34 : 4, 12, 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (wide) ...[
                Row(children: [duration(15), duration(30)]),
                Row(children: [duration(45), duration(60)]),
              ] else
                Row(
                  children: [
                    for (final m in [15, 30, 45, 60]) duration(m),
                  ],
                ),
              const SizedBox(height: 6),
              ending(true),
              ending(false),
              if (active)
                TextButton.icon(
                  onPressed: () => pick(player.cancelSleepTimer),
                  icon: const Icon(Icons.timer_off_outlined, size: 18),
                  label: const Text('Cancel timer'),
                ),
            ],
          ),
        );
        return Stack(
          children: [
            if (wide)
              IntrinsicHeight(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Expanded(child: scene),
                    Expanded(child: Center(child: controls)),
                  ],
                ),
              )
            else
              Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [scene, controls],
              ),
            const Positioned(top: 6, right: 6, child: ToolClose()),
          ],
        );
      },
    ),
  );
}

class _Countdown extends StatefulWidget {
  const _Countdown(this.player);
  final PlayerService player;
  @override
  State<_Countdown> createState() => _CountdownState();
}

class _CountdownState extends State<_Countdown> {
  late final Timer ticker;
  @override
  void initState() {
    super.initState();
    ticker = Timer.periodic(const Duration(seconds: 1), (_) => setState(() {}));
  }

  @override
  void dispose() {
    ticker.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final remaining = widget.player.sleepTimerRemaining ?? Duration.zero;
    final seconds = math.max(0, remaining.inSeconds);
    final end = TimeOfDay.fromDateTime(
      DateTime.now().add(remaining),
    ).format(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '${(seconds ~/ 60).toString().padLeft(2, "0")}:${(seconds % 60).toString().padLeft(2, "0")}',
          style: const TextStyle(
            fontSize: 40,
            height: 1.1,
            fontFeatures: [FontFeature.tabularFigures()],
            fontWeight: FontWeight.w600,
            color: Colors.white,
          ),
        ),
        const SizedBox(height: 6),
        Text(
          'Stops at $end',
          style: const TextStyle(color: Color(0xffe2dafc), fontSize: 15),
        ),
      ],
    );
  }
}

/// Fixed seed keeps the sky still when the timer ticks or a window resizes.
class _NightLake extends CustomPainter {
  const _NightLake();
  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width, h = size.height;
    final rect = Offset.zero & size;
    final paint = Paint()
      ..shader = const LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [
          Color(0xff171935),
          Color(0xff493675),
          Color(0xffb278a4),
          Color(0xff393467),
          Color(0xff10141b),
        ],
        stops: [0, .48, .72, .74, 1],
      ).createShader(rect);
    canvas.drawRect(rect, paint);
    paint.shader = null;
    final random = math.Random(38);
    for (var i = 0; i < 62; i++) {
      final p = Offset(random.nextDouble() * w, random.nextDouble() * h * .66);
      if (p.dx < w * .56 && p.dy < h * .53) continue;
      paint.color = Colors.white.withValues(
        alpha: .22 + random.nextDouble() * .6,
      );
      canvas.drawCircle(p, random.nextDouble() * .9 + .35, paint);
    }
    final moon = Offset(w * .80, h * .42);
    final r = math.min(w * .086, h * .15);
    paint.color = const Color(0xffffe8b3);
    canvas.drawPath(
      Path.combine(
        PathOperation.difference,
        Path()..addOval(Rect.fromCircle(center: moon, radius: r)),
        Path()..addOval(
          Rect.fromCircle(
            center: moon + Offset(r * .42, -r * .32),
            radius: r * .9,
          ),
        ),
      ),
      paint,
    );
    for (var i = 0; i < 3; i++) {
      final path = Path()..moveTo(0, h * .74);
      for (var j = 0; j <= 90; j++) {
        final t = j / 90;
        final y =
            .63 +
            i * .055 +
            .05 * math.sin(t * 10 + i * 2) +
            .022 * math.sin(t * 24 + i) +
            random.nextDouble() * .013;
        path.lineTo(w * t, h * y);
      }
      path
        ..lineTo(w, h * .74)
        ..close();
      paint.color = const [
        Color(0xff674780),
        Color(0xff3c3166),
        Color(0xff222342),
      ][i];
      canvas.drawPath(path, paint);
    }
    for (var i = 0; i < 26; i++) {
      final t = random.nextDouble();
      final p = Offset(
        moon.dx + (random.nextDouble() - .5) * r * (1 + t),
        h * (.75 + t * .18),
      );
      paint.color = const Color(0xffffdba1).withValues(alpha: (1 - t) * .55);
      canvas.drawLine(p, p + Offset(random.nextDouble() * r * .7, 0), paint);
    }
    paint.color = const Color(0xff10141b);
    canvas.drawPath(
      Path()
        ..moveTo(0, h * .63)
        ..quadraticBezierTo(w * .18, h * .86, w * .66, h)
        ..lineTo(0, h)
        ..close(),
      paint,
    );
    for (var i = 0; i < 21; i++) {
      final x = w * .25 * random.nextDouble();
      final bottom = h * (.65 + x / w * .98);
      final height = h * (.11 + random.nextDouble() * .13) * (1 - x / w * 2.5);
      for (var k = 0; k < 3; k++) {
        final y = bottom - k * height * .23;
        final a = height * (.18 - k * .035);
        canvas.drawPath(
          Path()
            ..moveTo(x - a, y)
            ..lineTo(x, y - height * .57)
            ..lineTo(x + a, y)
            ..close(),
          paint,
        );
      }
    }
  }

  @override
  bool shouldRepaint(_NightLake old) => false;
}

/// A compact button/chip that shows timer status and remaining countdown.
class SleepTimerButton extends StatefulWidget {
  final PlayerService player;
  const SleepTimerButton({super.key, required this.player});

  @override
  State<SleepTimerButton> createState() => _SleepTimerButtonState();
}

class _SleepTimerButtonState extends State<SleepTimerButton> {
  Timer? _ticker;

  @override
  void initState() {
    super.initState();
    widget.player.addListener(_onPlayerChanged);
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (widget.player.isSleepTimerActive && mounted) {
        setState(() {});
      }
    });
  }

  void _onPlayerChanged() {
    if (mounted) setState(() {});
  }

  @override
  void didUpdateWidget(covariant SleepTimerButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.player != widget.player) {
      oldWidget.player.removeListener(_onPlayerChanged);
      widget.player.addListener(_onPlayerChanged);
    }
  }

  @override
  void dispose() {
    _ticker?.cancel();
    widget.player.removeListener(_onPlayerChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final player = widget.player;
    final scheme = Theme.of(context).colorScheme;
    final isActive = player.isSleepTimerActive;
    final remaining = player.sleepTimerRemaining;

    String label = 'Sleep Timer';
    if (isActive) {
      if (player.sleepTimerEndOfSong) {
        label = 'End of song';
      } else if (player.sleepTimerEndOfQueue) {
        label = 'End of queue';
      } else if (remaining != null) {
        final m = remaining.inMinutes;
        final s = remaining.inSeconds % 60;
        label =
            '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
      }
    }

    return TactileIconButton(
      tooltip: isActive ? 'Sleep timer: $label' : 'Set sleep timer',
      icon: isActive
          ? Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              decoration: BoxDecoration(
                color: scheme.primaryContainer,
                borderRadius: BorderRadius.circular(PearGlassTokens.r(12)),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.bedtime_rounded, size: 16, color: scheme.primary),
                  const SizedBox(width: 4),
                  Text(
                    label,
                    style: Theme.of(context).textTheme.labelSmall?.copyWith(
                      fontSize: 11,
                      fontWeight: FontWeight.bold,
                      color: scheme.primary,
                    ),
                  ),
                ],
              ),
            )
          : const Icon(Icons.bedtime_outlined),
      onPressed: () => showSleepTimerDialog(context, player),
    );
  }
}
