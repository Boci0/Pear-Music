import 'package:flutter/material.dart';
import '../../models/song.dart';
import '../../services/player_service.dart';
import '../tactile_button.dart';

/// Prefer the selected occurrence when a track appears more than once.
/// A replacement queue can still have a stale index during a transition.
int playingRow(List<Song> queue, int index, String? currentId) {
  if (index >= 0 &&
      index < queue.length &&
      (currentId == null || queue[index].id == currentId)) {
    return index;
  }
  return currentId == null
      ? -1
      : queue.indexWhere((song) => song.id == currentId);
}

class QueueControls extends StatelessWidget {
  final PlayerService player;
  final bool compact;
  const QueueControls({super.key, required this.player, this.compact = false});

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: player,
    builder: (context, _) {
      final accent = Theme.of(context).colorScheme.primary;
      final auto = player.autoplay;
      final reroll = player.autoRerollSeed;
      final color = auto ? accent : Colors.white60;
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Semantics(
            toggled: auto,
            child: Tooltip(
              message: auto
                  ? 'Turn off endless play'
                  : 'Keep playing when the queue ends',
              child: InkWell(
                onTap: () {
                  TactileFeedback.selection();
                  player.setAutoplay(!auto);
                },
                borderRadius: BorderRadius.circular(10),
                child: SizedBox(
                  height: 40,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      SizedBox(
                        width: 36,
                        child: Icon(
                          Icons.all_inclusive_rounded,
                          size: 21,
                          color: color,
                        ),
                      ),
                      if (!compact)
                        Text(
                          'Endless play',
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: color,
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          Semantics(
            toggled: reroll,
            child: Tooltip(
              message: reroll
                  ? 'Stop automatic refresh'
                  : 'Refresh on song change. Hold to refresh once.',
              child: InkWell(
                onTap: () {
                  TactileFeedback.click();
                  player.toggleAutoRerollSeed();
                },
                onLongPress: () {
                  TactileFeedback.selection();
                  player.rerollUpcomingQueue();
                },
                borderRadius: BorderRadius.circular(10),
                child: SizedBox.square(
                  dimension: 40,
                  child: Icon(
                    Icons.autorenew_rounded,
                    size: 20,
                    color: reroll ? accent : Colors.white60,
                  ),
                ),
              ),
            ),
          ),
        ],
      );
    },
  );
}

class QueueHeading extends StatelessWidget {
  const QueueHeading({super.key, required this.player, required this.title});
  final PlayerService player;
  final String title;
  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      final compact =
          box.maxWidth < 292 || MediaQuery.textScalerOf(context).scale(13) > 15;
      return Row(
        children: [
          Expanded(
            child: FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: Row(
                children: [
                  Text(
                    title,
                    style: const TextStyle(
                      fontSize: 17,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Text(
                    '${player.queue.length}',
                    style: const TextStyle(fontSize: 13, color: Colors.white60),
                  ),
                ],
              ),
            ),
          ),
          QueueControls(player: player, compact: compact),
        ],
      );
    },
  );
}
