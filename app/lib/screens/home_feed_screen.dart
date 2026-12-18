import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../controllers/app_controller.dart';
import '../models/song.dart';
import '../theme/glass.dart';
import '../theme/tokens.dart';
import '../widgets/pear_app_bar.dart';
import '../widgets/pear_empty_state.dart';
import '../widgets/pear_page_route.dart';
import '../widgets/song_tile.dart';
import '../widgets/tactile_button.dart';
import 'home_shell.dart';
import 'playlists_screen.dart';

/// Home tab: where you left off, shortcuts to your own
/// music and what you played last. The other tabs stay where they are;
/// [onOpenTab] switches to one by its screen index, as the nav bar does.
///
/// shortcut: no "For you" mixes, Downloads or Offline tiles yet, there is no
/// data or screen behind them; add them when those exist.
class HomeFeedScreen extends StatelessWidget {
  const HomeFeedScreen({super.key, required this.onOpenTab});

  final ValueChanged<int> onOpenTab;

  @override
  Widget build(BuildContext context) {
    final controller = context.watch<AppController>();
    final history = controller.historySongs;
    final currentId = controller.player.currentSong?.id;

    final sideways = MediaQuery.sizeOf(context).height < 500;

    final resume = currentId == null ? history.firstOrNull : null;
    final featured = Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
      child: _FeaturedRecord(
        resume: resume,
        cover: resume ?? controller.songs.firstOrNull,
        songCount: controller.songs.length,
        onTap: () {
          if (resume != null) {
            controller.playSong(
              resume,
              queue: history,
              sourceId: 'history',
              sourceTitle: 'History',
            );
          } else {
            onOpenTab(controller.songs.isEmpty ? 2 : 0);
          }
        },
      ),
    );
    // Sideways the tiles stack in a narrow column of one-line rows, so the
    // recent plays get the width.
    final tiles = [
      _Shortcut(
        key: const ValueKey('home_liked'),
        icon: Icons.favorite_rounded,
        label: 'Liked',
        count: controller.favoriteSongs.length,
        row: sideways,
        onTap: () => Navigator.of(
          context,
        ).push(PearPageRoute(builder: (_) => const LikedPage())),
      ),
      _Shortcut(
        key: const ValueKey('home_playlists'),
        icon: Icons.queue_music_rounded,
        label: 'Playlists',
        count: controller.playlists.length,
        row: sideways,
        onTap: () => onOpenTab(1),
      ),
      _Shortcut(
        key: const ValueKey('home_history'),
        icon: Icons.history_rounded,
        label: 'History',
        count: history.length,
        row: sideways,
        onTap: () => onOpenTab(3),
      ),
    ];
    final shortcuts = Padding(
      padding: _gutter,
      child: sideways
          ? Column(
              children: [
                for (final t in tiles) ...[t, const SizedBox(height: 8)],
              ],
            )
          : Row(
              children: [
                for (var k = 0; k < tiles.length; k++) ...[
                  if (k > 0) const SizedBox(width: 8),
                  Expanded(child: tiles[k]),
                ],
              ],
            ),
    );
    final wide = HomeShell.usesWideShell(MediaQuery.sizeOf(context));
    final recent = <Widget>[
      _Header(
        'Recently played',
        action: history.isEmpty
            ? null
            : TextButton(
                onPressed: () => onOpenTab(3),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 2,
                  ),
                  minimumSize: Size.zero,
                  textStyle: Theme.of(context).textTheme.labelSmall?.copyWith(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    letterSpacing: 1.4,
                  ),
                ),
                child: const Text('SEE ALL'),
              ),
      ),
      if (history.isEmpty)
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 16),
          child: Text(
            'Songs you play show up here.',
            style: TextStyle(color: Colors.white.withValues(alpha: 0.68)),
          ),
        )
      else
        for (final song in history.take(6))
          SongTile(
            key: ValueKey('recent_${song.id}'),
            song: song,
            queue: history,
            sourceId: 'history',
            sourceTitle: 'History',
            isCurrent: song.id == currentId,
          ),
    ];

    return Scaffold(
      appBar: PearAppBar(
        label: 'Home',
        actions: wide
            ? const []
            : [
                TactileIconButton(
                  icon: const Icon(Icons.search_rounded),
                  tooltip: 'Search',
                  onPressed: () => onOpenTab(2),
                ),
                TactileIconButton(
                  icon: const Icon(Icons.settings_outlined),
                  tooltip: 'Settings',
                  onPressed: () => onOpenTab(4),
                ),
              ],
      ),
      body: sideways
          ? Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(
                  width: 200,
                  child: ListView(
                    padding: const EdgeInsets.only(top: 4, bottom: 12),
                    children: [shortcuts],
                  ),
                ),
                Expanded(
                  child: ListView(
                    padding: const EdgeInsets.only(top: 4, bottom: 12),
                    children: [if (resume != null) featured, ...recent],
                  ),
                ),
              ],
            )
          : ListView(
              // Song rows bring their own side padding, like the History list.
              padding: const EdgeInsets.only(top: 8, bottom: 16),
              children: [
                featured,
                shortcuts,
                const SizedBox(height: 16),
                ...recent,
              ],
            ),
    );
  }
}

const EdgeInsets _gutter = EdgeInsets.symmetric(horizontal: 16);

/// Section title in spaced capitals, with an optional action on the right.
class _Header extends StatelessWidget {
  const _Header(this.text, {this.action});

  final String text;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    return PearSectionHeader(
      label: text,
      trailing: action,
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
    );
  }
}

/// The sleeve and record are drawn at the available size. No background
/// bitmaps, blur filters or continuously running animations.
class _FeaturedRecord extends StatelessWidget {
  const _FeaturedRecord({
    required this.resume,
    required this.cover,
    required this.songCount,
    required this.onTap,
  });

  final Song? resume;
  final Song? cover;
  final int songCount;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final accent = Theme.of(context).colorScheme.primary;
    final empty = songCount == 0;
    final title =
        resume?.titleOnly ?? (empty ? 'Discover music' : 'Your collection');
    final subtitle = resume?.artist ?? '';
    final action = resume != null
        ? 'Play'
        : empty
        ? 'Explore'
        : 'Open library';

    return LayoutBuilder(
      builder: (context, box) {
        final compact = box.maxWidth < 480;
        // Leave room for the title and button when the shell is phone-sized.
        final size = compact
            ? ((box.maxWidth - 192) / 1.46).clamp(60.0, 88.0)
            : 132.0;
        final inset = compact ? 16.0 : 24.0;
        return Material(
          color: PearGlassTokens.angularPanel,
          borderRadius: BorderRadius.circular(PearGlassTokens.panelRadius),
          clipBehavior: Clip.antiAlias,
          child: Ink(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                colors: [
                  accent.withValues(alpha: 0.045),
                  accent.withValues(alpha: 0.22),
                ],
              ),
            ),
            child: InkWell(
              key: const ValueKey('home_feature'),
              onTap: onTap,
              child: Padding(
                padding: EdgeInsets.all(inset),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            resume != null
                                ? 'Continue listening'
                                : empty
                                ? 'Pear Music'
                                : '$songCount ${songCount == 1 ? 'song' : 'songs'}',
                            style: TextStyle(
                              color: accent,
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(height: 6),
                          Text(
                            title,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: compact ? 21 : 28,
                              height: 1.12,
                              letterSpacing: -0.6,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          if (subtitle.isNotEmpty) ...[
                            const SizedBox(height: 4),
                            Text(
                              subtitle,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(color: Colors.white70),
                            ),
                          ],
                          const SizedBox(height: 16),
                          DecoratedBox(
                            decoration: BoxDecoration(
                              color: accent,
                              borderRadius: PearRadius.pillAll,
                            ),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 14,
                                vertical: 8,
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    resume != null
                                        ? Icons.play_arrow_rounded
                                        : Icons.arrow_forward_rounded,
                                    size: 18,
                                    color: Colors.black,
                                  ),
                                  const SizedBox(width: 6),
                                  Flexible(
                                    child: Text(
                                      action,
                                      style: const TextStyle(
                                        fontSize: 13,
                                        fontWeight: FontWeight.w600,
                                        color: Colors.black,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (box.maxWidth >= 280) ...[
                      SizedBox(width: inset),
                      SizedBox(
                        height: size,
                        width: size * 1.46,
                        child: Stack(
                          alignment: Alignment.centerRight,
                          children: [
                            CustomPaint(
                              size: Size.square(size),
                              painter: _Vinyl(accent),
                            ),
                            if (cover != null)
                              Align(
                                alignment: Alignment.centerLeft,
                                child: PlaylistArtwork(
                                  firstSong: cover,
                                  size: size,
                                  radius: 10,
                                ),
                              ),
                          ],
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _Vinyl extends CustomPainter {
  const _Vinyl(this.accent);
  final Color accent;

  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    final radius = size.width / 2;
    final paint = Paint()..color = PearGlassTokens.canvas;
    canvas.drawCircle(center, radius, paint);
    paint
      ..color = const Color(0xFF404040)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0.8;
    for (var i = 0; i < 9; i++) {
      canvas.drawCircle(center, radius * (0.95 - 0.065 * i), paint);
    }
    paint
      ..style = PaintingStyle.fill
      ..color = accent;
    canvas.drawCircle(center, radius * 0.34, paint);
    canvas.drawCircle(
      center,
      radius * 0.06,
      paint..color = PearGlassTokens.canvas,
    );
  }

  @override
  bool shouldRepaint(_Vinyl oldDelegate) => oldDelegate.accent != accent;
}

/// Home shortcut with a compact horizontal layout on short screens.
class _Shortcut extends StatelessWidget {
  const _Shortcut({
    super.key,
    required this.icon,
    required this.label,
    required this.count,
    required this.onTap,
    this.row = false,
  });

  final IconData icon;
  final String label;
  final int count;
  final VoidCallback onTap;

  /// One line (icon, label, count) for the narrow sideways column.
  final bool row;

  @override
  Widget build(BuildContext context) {
    final accent = Theme.of(context).colorScheme.primary;
    final labelText = Text(
      label,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
        fontSize: row ? 13 : 13.5,
        fontWeight: FontWeight.w600,
        letterSpacing: -0.1,
        color: Colors.white.withValues(alpha: 0.90),
      ),
    );
    final countText = Text(
      '$count',
      style: TextStyle(
        fontSize: row ? 12 : 16,
        fontWeight: row ? FontWeight.w600 : FontWeight.w700,
        height: 1.0,
        fontFeatures: const [FontFeature.tabularFigures()],
        color: Colors.white.withValues(alpha: 0.65),
      ),
    );
    return Material(
      color: PearGlassTokens.angularPanel,
      shape: PearGlassTokens.angularShape(),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        mouseCursor: WidgetStateMouseCursor.clickable,
        onTap: () {
          TactileFeedback.selection();
          onTap();
        },
        child: row
            ? SizedBox(
                height: 46,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  child: Row(
                    children: [
                      Icon(icon, size: 17, color: accent),
                      const SizedBox(width: 10),
                      Expanded(child: labelText),
                      countText,
                    ],
                  ),
                ),
              )
            : Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        Container(
                          width: 28,
                          height: 28,
                          decoration: BoxDecoration(
                            color: accent.withValues(alpha: 0.12),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Icon(icon, size: 16, color: accent),
                        ),
                        const SizedBox(width: 4),
                        Expanded(
                          child: Align(
                            alignment: Alignment.centerRight,
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: countText,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    labelText,
                  ],
                ),
              ),
      ),
    );
  }
}

/// Every liked song in one list, opened from the Liked tile and from
/// Library's Liked songs row.
class LikedPage extends StatelessWidget {
  const LikedPage({super.key});

  @override
  Widget build(BuildContext context) {
    final controller = context.watch<AppController>();
    final List<Song> songs = controller.favoriteSongs;
    final currentId = controller.player.currentSong?.id;
    return Scaffold(
      appBar: const PearAppBar(label: 'Liked', showBackButton: true),
      body: songs.isEmpty
          ? const PearEmptyState(
              icon: Icons.favorite_border_rounded,
              title: 'No liked songs yet',
              message: 'Tap the heart on any song to keep it here.',
            )
          : ListView.builder(
              padding: const EdgeInsets.only(top: 8, bottom: 16),
              itemExtent: PearRow.extent,
              itemCount: songs.length,
              itemBuilder: (context, i) => SongTile(
                song: songs[i],
                queue: songs,
                sourceId: 'favorites',
                sourceTitle: 'Favorites',
                isCurrent: songs[i].id == currentId,
              ),
            ),
    );
  }
}
