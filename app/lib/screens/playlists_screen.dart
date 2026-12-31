export '../widgets/playlist_artwork.dart' show PlaylistArtwork;
import '../widgets/playlist_artwork.dart';
import '../widgets/pear_empty_state.dart';
import '../widgets/playlist_dialogs.dart';
import '../widgets/playlist_options.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../controllers/app_controller.dart';
import '../models/playlist.dart';
import '../models/song.dart';
import '../theme/glass.dart';
import '../widgets/import_export_sheet.dart';
import '../widgets/pear_app_bar.dart';
import '../widgets/pear_popup.dart';
import 'home_shell.dart';
import '../widgets/player_bar.dart';
import '../widgets/tactile_button.dart';

/// Lists the user's playlists with create / play / rename / delete.
class PlaylistsScreen extends StatelessWidget {
  final bool showPlayerBar;
  const PlaylistsScreen({super.key, this.showPlayerBar = false});

  @override
  Widget build(BuildContext context) {
    final controller = context.watch<AppController>();
    final playlists = controller.playlists;

    return Scaffold(
      appBar: PearAppBar(
        label: 'Playlists',
        actions: [
          TactileIconButton(
            tooltip: 'Import playlists',
            icon: const Icon(Icons.playlist_add_rounded),
            onPressed: () => showPlaylistImportDialog(context, controller),
          ),
          if (playlists.isNotEmpty)
            TextButton.icon(
              onPressed: () => createPlaylist(context, controller),
              icon: const Icon(Icons.add_rounded),
              label: const Text('New playlist'),
            ),
        ],
      ),
      // If pushed as a separate route, show the mini player bar. When embedded
      // inside HomeShell, HomeShell's own PlayerBar handles playback controls.
      bottomNavigationBar: showPlayerBar ? const PlayerBar() : null,
      body: playlists.isEmpty
          ? EmptyPlaylists(onCreate: () => createPlaylist(context, controller))
          : LayoutBuilder(
              builder: (context, constraints) {
                const gap = 16.0;
                final width = constraints.maxWidth;
                final inset = width >= 900 ? 28.0 : 16.0;
                final available = width - 2 * inset;
                final columns = width < 310
                    ? 1
                    : width < 560
                    ? 2
                    : ((available + gap) / 184).floor().clamp(3, 6);
                final side = (available - gap * (columns - 1)) / columns;
                return GridView.builder(
                  padding: EdgeInsets.fromLTRB(inset, 10, inset, 24),
                  gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: columns,
                    crossAxisSpacing: gap,
                    mainAxisSpacing: 16,
                    mainAxisExtent:
                        side + 26 + MediaQuery.textScalerOf(context).scale(36),
                  ),
                  itemCount: playlists.length,
                  itemBuilder: (context, i) => playlistTile(
                    context,
                    controller,
                    playlists[i],
                    coverSize: side,
                  ),
                );
              },
            ),
    );
  }

  /// One playlist row with play, rename and delete, as this tab lists it.
  /// The Library shows the same rows.
  static Widget playlistTile(
    BuildContext context,
    AppController controller,
    Playlist pl, {
    double? coverSize,
  }) {
    final isCurrentPlaylist =
        controller.player.queueSourceId == 'playlist:${pl.id}';
    final isPlayingThisPlaylist =
        isCurrentPlaylist && controller.player.playing;

    return _PlaylistTile(
      key: ValueKey(pl.id),
      playlist: pl,
      coverSize: coverSize,
      isActive: isCurrentPlaylist,
      isPlaying: isPlayingThisPlaylist,
      onPlay: () {
        if (isPlayingThisPlaylist) {
          controller.player.pause();
        } else if (isCurrentPlaylist && controller.player.currentSong != null) {
          controller.player.resume();
        } else {
          controller.playPlaylist(pl);
        }
      },
    );
  }

  static Future<void> createPlaylist(
    BuildContext context,
    AppController controller,
  ) async {
    final name = await askPlaylistName(context);
    if (name == null || name.trim().isEmpty) return;
    await controller.createPlaylist(name);
  }

}

/// Used by the Gallery and the test control port.
Future<void> showPlaylistOptionsFor(BuildContext context, Playlist playlist) async {
  await openPlaylistOptions(context, playlist);
}

class _PlaylistTile extends StatelessWidget {
  final Playlist playlist;
  final double? coverSize;
  final bool isActive;
  final bool isPlaying;
  final VoidCallback onPlay;

  const _PlaylistTile({
    super.key,
    required this.playlist,
    this.coverSize,
    required this.isActive,
    this.isPlaying = false,
    required this.onPlay,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final controller = context.read<AppController>();

    final covers = playlist.songIds
        .map(controller.findSongById)
        .whereType<Song>()
        .take(4)
        .toList();
    final count = playlist.songIds.length;

    void open() {
      TactileFeedback.click();
      HomeShell.openCollection(context, playlistId: playlist.id);
    }

    final play = TactileIconButton(
      tooltip: isPlaying ? 'Pause' : (isActive ? 'Resume' : 'Play all'),
      icon: Icon(
        coverSize != null
            ? (isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded)
            : isPlaying
            ? Icons.pause_circle_filled_rounded
            : Icons.play_circle_fill_rounded,
        color: coverSize != null
            ? theme.colorScheme.onPrimary
            : theme.colorScheme.primary,
        size: 28,
      ),
      onPressed: onPlay,
    );
    final options = Builder(
      builder: (menuContext) => TactileIconButton(
        icon: Icon(
          Icons.more_vert_rounded,
          size: 20,
          color: theme.colorScheme.onSurfaceVariant,
        ),
        tooltip: 'Playlist options',
        onPressed: () =>
            _showMenu(context, anchor: popupAnchorBelowRight(menuContext)),
      ),
    );
    final side = coverSize;
    if (side != null) {
      return RepaintBoundary(
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            onTap: open,
            onLongPress: () => _showMenu(context),
            onSecondaryTapDown: (details) =>
                _showMenu(context, anchor: details.globalPosition, atPointer: true),
            borderRadius: BorderRadius.circular(16),
            child: Column(
              children: [
                Stack(
                  children: [
                    PlaylistCover(songs: covers, size: side),
                    if (count > 0)
                      Positioned(
                        right: 8,
                        bottom: 8,
                        child: Material(
                          shape: const CircleBorder(),
                          color: theme.colorScheme.primary,
                          child: play,
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 8),
                Expanded(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              playlist.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 16,
                                height: 1.2,
                                fontWeight: FontWeight.w700,
                                color: isActive
                                    ? theme.colorScheme.primary
                                    : null,
                              ),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              '$count ${count == 1 ? "song" : "songs"}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 13,
                                height: 1.2,
                                color: Colors.white60,
                              ),
                            ),
                          ],
                        ),
                      ),
                      options,
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return RepaintBoundary(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4.0),
        child: Material(
          color: Colors.transparent,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(PearGlassTokens.r(14)),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            mouseCursor: WidgetStateMouseCursor.clickable,
            onTap: open,
            onLongPress: () => _showMenu(context),
            onSecondaryTapDown: (details) =>
                _showMenu(context, anchor: details.globalPosition, atPointer: true),
            hoverColor: Colors.white.withValues(alpha: 0.055),
            child: Ink(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(PearGlassTokens.r(14)),
                color: isActive
                    ? PearSection.playlists.highlight
                    : PearSection.playlists.panel.withValues(alpha: .75),
              ),
              child: SizedBox(
                height: 80,
                child: Stack(
                  alignment: Alignment.centerLeft,
                  children: [
                    Padding(
                      padding: const EdgeInsets.only(left: 8, right: 4),
                      child: Row(
                        children: [
                          PlaylistCover(songs: covers, size: 56),
                          const SizedBox(width: 14),
                          Expanded(
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  playlist.name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.textTheme.titleMedium?.copyWith(
                                    fontSize: 15,
                                    fontWeight: FontWeight.w600,
                                    letterSpacing: -0.1,
                                  ),
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  '$count ${count == 1 ? "song" : "songs"}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.textTheme.bodySmall?.copyWith(
                                    color: isActive
                                        ? theme.colorScheme.primary
                                        : theme.colorScheme.onSurfaceVariant,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          play,
                          options,
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  void _showMenu(BuildContext context, {Offset? anchor, bool atPointer = false}) {
    openPlaylistOptions(context, playlist, anchor: anchor, atPointer: atPointer);
  }
}

class EmptyPlaylists extends StatelessWidget {
  final VoidCallback onCreate;
  const EmptyPlaylists({super.key, required this.onCreate});

  @override
  Widget build(BuildContext context) {
    // shortcut: only New playlist here, Import lives in the Import and export
    // sheet; PearEmptyState takes one action.
    return PearEmptyState(
      icon: Icons.queue_music_rounded,
      title: 'No playlists yet',
      message: 'Create a playlist to gather songs in one place.',
      actionLabel: 'New playlist',
      onAction: onCreate,
    );
  }
}
