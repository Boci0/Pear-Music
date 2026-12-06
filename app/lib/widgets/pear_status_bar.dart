import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../controllers/app_controller.dart';
import '../services/player_service.dart';
import '../theme/glass.dart';
import '../services/update_service.dart';

/// Thin classic status bar along the bottom of wide windows: library counts on
/// the left, current playback in the middle, app name on the right.
class PearStatusBar extends StatelessWidget {
  const PearStatusBar({super.key});

  @override
  Widget build(BuildContext context) {
    final controller = context.watch<AppController>();

    return PearGlass(
      key: const ValueKey('pear_status_bar'),
      edge: PearGlassEdge.top,
      child: Container(
        height: 28,
        padding: const EdgeInsets.symmetric(horizontal: 14),
        child: Row(
          children: [
            Text(
              '${controller.songs.length} songs · ${controller.playlists.length} playlists',
              style: TextStyle(
                fontSize: 11.5,
                fontFeatures: const [FontFeature.tabularFigures()],
                color: Colors.white.withValues(alpha: 0.52),
              ),
            ),
            const Spacer(),
            // The time ticks 4 times a second while playing: its own layer,
            // so a tick repaints this text, not the whole window chrome.
            const RepaintBoundary(child: _PlaybackStatus()),
            const SizedBox(width: 20),
            Text(
              'Pear Music v${UpdateService.displayVersion}',
              style: TextStyle(
                fontSize: 11.5,
                color: Colors.white.withValues(alpha: 0.48),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _PlaybackStatus extends StatelessWidget {
  const _PlaybackStatus();

  String _formatTime(Duration d) {
    final h = d.inHours;
    final m = d.inMinutes % 60;
    final s = d.inSeconds % 60;
    final ss = s.toString().padLeft(2, '0');
    if (h > 0) return '$h:${m.toString().padLeft(2, '0')}:$ss';
    return '$m:$ss';
  }

  @override
  Widget build(BuildContext context) {
    final player = context.watch<PlayerService>();
    final song = player.currentSong;
    final theme = Theme.of(context);

    if (song == null) {
      return Text(
        'Stopped',
        style: TextStyle(
          fontSize: 11.5,
          color: Colors.white.withValues(alpha: 0.45),
        ),
      );
    }

    return StreamBuilder<Duration>(
      stream: player.uiPositionStream,
      initialData: player.position ?? Duration.zero,
      builder: (context, snapshot) {
        final position = snapshot.data ?? Duration.zero;
        final duration = player.duration ?? Duration.zero;
        return Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 6,
              height: 6,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: player.playing
                    ? theme.colorScheme.primary
                    : Colors.white.withValues(alpha: 0.30),
              ),
            ),
            const SizedBox(width: 7),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 320),
              child: Text(
                '${player.playing ? 'Playing' : 'Paused'}: ${song.title}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w500,
                  color: Colors.white.withValues(alpha: 0.86),
                ),
              ),
            ),
            const SizedBox(width: 10),
            Text(
              '${_formatTime(position)} / ${_formatTime(duration)}',
              style: TextStyle(
                fontSize: 11.5,
                color: Colors.white.withValues(alpha: 0.48),
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ],
        );
      },
    );
  }
}
