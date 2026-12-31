import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../controllers/app_controller.dart';
import '../models/playlist.dart';
import '../models/song.dart';
import 'action_panel.dart';
import 'collection_header.dart';
import 'playlist_dialogs.dart';
import 'player/playback_tool.dart';
import 'player/player_preview.dart';
import 'playlist_actions.dart';
import 'playlist_artwork.dart';

enum _Choice { play, shuffle, rename, export, delete }

/// Returns true only after a confirmed deletion, so a detail route can exit.
Future<bool> openPlaylistOptions(
  BuildContext context,
  Playlist playlist, {
  Offset? anchor,
  bool atPointer = false,
}) async {
  final controller = context.read<AppController>();
  final player = controller.player;
  final active =
      player.queueSourceId == 'playlist:${playlist.id}' &&
      player.currentSong != null;
  final preview = PlayerPreview.of(context) != null;
  final action = await showActionPanel<_Choice>(
    context,
    anchor: anchor,
    atPointer: atPointer,
    anchoredWidth: 354,
    width: 390,
    builder: (desktop) => _PlaylistMenu(playlist, controller, desktop, active),
  );
  if (!context.mounted || action == null) return false;
  if (preview &&
      (action == _Choice.play ||
          action == _Choice.shuffle ||
          action == _Choice.export)) {
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('Playback and export are preview only in Pear Gallery.'),
      ),
    );
    return false;
  }
  switch (action) {
    case _Choice.play:
      if (active && player.playing) {
        await player.pause();
      } else if (active) {
        await player.resume();
      } else {
        await controller.playPlaylist(playlist);
      }
    case _Choice.shuffle:
      await controller.playPlaylist(playlist, shuffle: true);
    case _Choice.export:
      await controller.exportPlaylistToM3u(playlist);
    case _Choice.rename:
    case _Choice.delete:
      return editPlaylist(context, playlist, delete: action == _Choice.delete);
  }
  return false;
}

class _PlaylistMenu extends StatelessWidget {
  const _PlaylistMenu(
    this.playlist,
    this.controller,
    this.desktop,
    this.active,
  );
  final Playlist playlist;
  final AppController controller;
  final bool desktop;
  final bool active;

  @override
  Widget build(BuildContext context) {
    final songs = playlist.songIds
        .map(controller.findSongById)
        .whereType<Song>()
        .toList();
    final count = playlist.songIds.length;
    final summary = songs.length == count
        ? playlistSummary(songs)
        : '$count ${count == 1 ? "song" : "songs"}';
    final playing = active && controller.player.playing;
    final size = desktop ? 78.0 : 94.0;
    void pick(_Choice action) => Navigator.pop(context, action);
    Widget row(_Choice action, String label, IconData icon) {
      final danger = action == _Choice.delete;
      const coral = Color(0xffff979e);
      return InkWell(
        key: ValueKey('playlist_option_${action.name}'),
        onTap: () => pick(action),
        hoverColor: playlistLilac.withValues(alpha: .12),
        focusColor: playlistLilac.withValues(alpha: .18),
        child: Padding(
          padding: EdgeInsets.symmetric(
            horizontal: 22,
            vertical: desktop ? 11 : 16,
          ),
          child: Row(
            children: [
              Icon(
                icon,
                color: danger ? coral : playlistLilac,
                size: desktop ? 20 : 22,
              ),
              const SizedBox(width: 15),
              Expanded(
                child: Text(
                  label,
                  style: TextStyle(
                    color: danger ? coral : Colors.white,
                    fontWeight: FontWeight.w500,
                    fontSize: desktop ? 14 : 16,
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    }

    return Material(
      key: const ValueKey('playlist_options'),
      color: const Color(0xff14121e),
      elevation: desktop ? 18 : 0,
      shadowColor: Colors.black,
      clipBehavior: Clip.antiAlias,
      borderRadius: BorderRadius.vertical(
        top: Radius.circular(desktop ? 17 : 24),
        bottom: Radius.circular(desktop ? 17 : 0),
      ),
      child: SafeArea(
        top: false,
        child: CallbackShortcuts(
          bindings: {
            const SingleActivator(LogicalKeyboardKey.arrowDown): () =>
                FocusScope.of(context).nextFocus(),
            const SingleActivator(LogicalKeyboardKey.arrowUp): () =>
                FocusScope.of(context).previousFocus(),
          },
          child: SingleChildScrollView(
            primary: false,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Stack(
                  children: [
                    Positioned.fill(child: ToolDots(controller.player)),
                    Padding(
                      padding: EdgeInsets.fromLTRB(
                        22,
                        desktop ? 22 : 28,
                        20,
                        desktop ? 20 : 26,
                      ),
                      child: Row(
                        children: [
                          SizedBox(
                            width: size + 12,
                            height: size,
                            child: Stack(
                              clipBehavior: Clip.none,
                              children: [
                                for (final turn in [2, 1])
                                  Positioned(
                                    left: turn * 5,
                                    top: -turn * 2,
                                    child: Transform.rotate(
                                      angle: .07 * turn,
                                      child: Container(
                                        width: size,
                                        height: size,
                                        decoration: BoxDecoration(
                                          color: turn == 1
                                              ? const Color(0xff9578c8)
                                              : const Color(0xff684e97),
                                          borderRadius: BorderRadius.circular(
                                            12,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                PlaylistCover(songs: songs, size: size),
                              ],
                            ),
                          ),
                          const SizedBox(width: 14),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const Text(
                                  'PLAYLIST',
                                  style: TextStyle(
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w700,
                                    color: playlistLilac,
                                    letterSpacing: 1.7,
                                  ),
                                ),
                                const SizedBox(height: 5),
                                Text(
                                  playlist.name,
                                  maxLines: 3,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontWeight: FontWeight.w700,
                                    fontSize: desktop ? 21 : 24,
                                    letterSpacing: -.6,
                                    color: Colors.white,
                                    height: 1.14,
                                  ),
                                ),
                                const SizedBox(height: 6),
                                Text(
                                  summary,
                                  style: const TextStyle(
                                    color: Colors.white70,
                                    fontSize: 13,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
                  child: Row(
                    children: [
                      Expanded(
                        child: FilledButton.icon(
                          key: const ValueKey('playlist_option_play'),
                          autofocus: desktop,
                          style: FilledButton.styleFrom(
                            padding: const EdgeInsets.symmetric(
                              vertical: 12,
                              horizontal: 4,
                            ),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(12),
                            ),
                          ),
                          onPressed: () => pick(_Choice.play),
                          icon: Icon(
                            playing
                                ? Icons.pause_rounded
                                : Icons.play_arrow_rounded,
                            size: 23,
                          ),
                          label: Text(
                            playing
                                ? 'Pause'
                                : active
                                ? 'Resume'
                                : 'Play all',
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: TextButton.icon(
                          key: const ValueKey('playlist_option_shuffle'),
                          style: TextButton.styleFrom(
                            foregroundColor: Colors.white,
                            padding: const EdgeInsets.symmetric(
                              vertical: 12,
                              horizontal: 4,
                            ),
                          ),
                          onPressed: () => pick(_Choice.shuffle),
                          icon: const Icon(Icons.shuffle_rounded, size: 21),
                          label: const Text('Shuffle'),
                        ),
                      ),
                    ],
                  ),
                ),
                row(_Choice.rename, 'Rename', Icons.edit_outlined),
                row(
                  _Choice.export,
                  'Export as .m3u8',
                  Icons.file_upload_outlined,
                ),
                row(
                  _Choice.delete,
                  'Delete playlist',
                  Icons.delete_outline_rounded,
                ),
                SizedBox(height: desktop ? 10 : 16),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
