export '../widgets/collection_header.dart' show playlistSummary;
import '../widgets/collection_header.dart';
import '../widgets/playlist_artwork.dart';
import '../widgets/pear_empty_state.dart';
import '../widgets/pear_sheet.dart';
import '../widgets/playlist_options.dart';
import '../widgets/pear_popup.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../controllers/app_controller.dart';
import '../models/playlist.dart';
import '../models/song.dart';
import '../theme/glass.dart';
import '../theme/tokens.dart';
import '../widgets/pear_app_bar.dart';
import '../widgets/tactile_button.dart';

Future<String?> showPlaylistSongMenu(BuildContext context, Offset position) =>
    showPearContextMenu(context, position, [
      const PearMenuEntry('play', 'Play'),
      const PearMenuEntry('play_next', 'Play next'),
      const PearMenuEntry('add_to_queue', 'Add to queue'),
      PearMenuEntry(
        'remove',
        'Remove from playlist',
        color: const Color(0xffffa59b),
        separatorBefore: true,
      ),
    ]);

/// Shows the songs in one playlist: play all, play a specific song in the
/// playlist order, remove a song from the playlist, rename or delete it.
class PlaylistDetailScreen extends StatefulWidget {
  final String playlistId;

  const PlaylistDetailScreen({super.key, required this.playlistId});

  @override
  State<PlaylistDetailScreen> createState() => _PlaylistDetailScreenState();
}

class _PlaylistDetailScreenState extends State<PlaylistDetailScreen> {
  List<String>? _optimisticIds;

  // The in-playlist filter (always shown on wide windows, behind
  // the Filter button on phones).
  final _filterController = TextEditingController();
  bool _showFilter = false;

  @override
  void dispose() {
    _filterController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final controller = context.watch<AppController>();
    final playlist = controller.playlists
        .where((p) => p.id == widget.playlistId)
        .firstOrNull;

    // The playlist was deleted (e.g. from another flow) — leave.
    if (playlist == null) {
      return Scaffold(
        appBar: PearAppBar(title: const Text('Playlist'), showBackButton: true),
        body: PearEmptyState(
          icon: Icons.link_off_rounded,
          title: 'This playlist no longer exists',
          message: 'It may have been deleted on this device.',
          actionLabel: 'Back to library',
          onAction: () => Navigator.of(context).maybePop(),
        ),
      );
    }

    if (_optimisticIds != null) {
      final currentSet = playlist.songIds.toSet();
      final optSet = _optimisticIds!.toSet();
      if (currentSet.length != optSet.length ||
          !currentSet.containsAll(optSet)) {
        _optimisticIds = null;
      } else if (listEquals(_optimisticIds, playlist.songIds)) {
        _optimisticIds = null;
      }
    }

    final effectiveIds = _optimisticIds ?? playlist.songIds;

    final songs = <Song>[];
    for (final id in effectiveIds) {
      final s = controller.findSongById(id);
      if (s != null) songs.add(s);
    }

    return _buildPage(context, controller, playlist, songs);
  }

  Widget _row(
    AppController controller,
    Playlist playlist,
    List<Song> songs,
    int i, {
    required List<Song> queue,
    bool table = false,
  }) {
    final player = controller.player;
    final song = songs[i];
    final isCurrent = song.id == player.currentSong?.id;
    final isPlaying = isCurrent && player.playing;
    return _SongRow(
      key: ValueKey(song.id),
      song: song,
      isCurrent: isCurrent,
      isPlaying: isPlaying,
      index: i,
      table: table,
      onPlay: isPlaying
          ? () => controller.togglePlayback()
          : () => controller.player.playSong(
              song,
              queue: queue,
              sourceId: 'playlist:${playlist.id}',
              sourceTitle: playlist.name,
            ),
      onRemove: () => controller.removeSongFromPlaylist(playlist.id, song.id),
    );
  }

  /// A cover header with Play, Shuffle and a more menu, a filter inside the
  /// playlist, then the rows.
  Widget _buildPage(
    BuildContext context,
    AppController controller,
    Playlist playlist,
    List<Song> songs,
  ) {
    final theme = Theme.of(context);
    final q = _filterController.text.trim().toLowerCase();
    final shown = q.isEmpty
        ? songs
        : [
            for (final s in songs)
              if (s.lowerTitle.contains(q) || s.lowerArtist.contains(q)) s,
          ];

    void play() => controller.playPlaylist(playlist);
    void shuffle() => controller.playPlaylist(playlist, shuffle: true);

    final menu = Builder(
      builder: (buttonContext) => TactileIconButton(
        tooltip: 'More',
        icon: const Icon(Icons.more_vert_rounded),
        onPressed: () async {
          final deleted = await openPlaylistOptions(
            context, playlist, anchor: popupAnchorBelowRight(buttonContext),
          );
          if (deleted && context.mounted) Navigator.of(context).maybePop();
        },
      ),
    );

    return Scaffold(
      appBar: PearAppBar(title: const SizedBox.shrink(), showBackButton: true),
      body: LayoutBuilder(
        builder: (context, constraints) {
          final wide = constraints.maxWidth >= 900;
          final horizontal = constraints.maxWidth >= 570;
          final inset = wide ? 24.0 : 16.0;
          final header = Padding(
            padding: EdgeInsets.fromLTRB(inset, 4, inset, 10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                CollectionHeader(
                  title: playlist.name,
                  songs: songs,
                  horizontal: horizontal,
                  onPlay: songs.isEmpty ? null : play,
                  onShuffle: songs.isEmpty ? null : shuffle,
                  menu: menu,
                  filter: _filterController,
                  showFilter: _showFilter,
                  onFilterChanged: () => setState(() {}),
                  onToggleFilter: () => setState(() {
                    _showFilter = !_showFilter;
                    if (!_showFilter) _filterController.clear();
                  }),
                ),
                if (wide && shown.isNotEmpty) ...[
                  const SizedBox(height: 14),
                  const _TableHeader(),
                ],
              ],
            ),
          );

          final Widget? emptyFooter = shown.isEmpty
              ? (songs.isEmpty
                    ? const _EmptyPlaylist()
                    : Padding(
                        padding: const EdgeInsets.all(32),
                        child: Text(
                          'No songs in this playlist match "$q"',
                          textAlign: TextAlign.center,
                          style: theme.textTheme.bodyMedium?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ))
              : null;

          // Keep one persistent ReorderableListView so filterField stays
          // mounted and keeps keyboard focus across 0-match transitions.
          return ReorderableListView.builder(
            header: header,
            footer: emptyFooter,
            padding: EdgeInsets.fromLTRB(wide ? 14 : 0, 0, wide ? 14 : 0, 16),
            itemExtent: PearRow.extent,
            buildDefaultDragHandles: false,
            itemCount: shown.length,
            // A drag while filtered moves only the shown songs; _reorder
            // keeps the hidden ones where they are.
            onReorderItem: (oldIndex, newIndex) =>
                _reorder(controller, playlist, shown, oldIndex, newIndex),
            proxyDecorator: (child, index, animation) => Material(
              color: PearSection.playlists.panel,
              elevation: 8,
              child: child,
            ),
            itemBuilder: (context, i) =>
                _row(controller, playlist, shown, i, queue: songs, table: wide),
          );
        },
      ),
    );
  }

  void _reorder(
    AppController controller,
    Playlist playlist,
    List<Song> songs,
    int oldIndex,
    int newIndex,
  ) {
    if (oldIndex < 0 ||
        oldIndex >= songs.length ||
        newIndex < 0 ||
        newIndex >= songs.length) {
      return;
    }
    final mutableSongs = List<Song>.from(songs);
    final moved = mutableSongs.removeAt(oldIndex);
    mutableSongs.insert(newIndex, moved);
    // Entries that cannot be resolved right now are not listed; they keep
    // their place instead of being dropped from the playlist by the reorder.
    final shown = songs.map((s) => s.id).toSet();
    final reordered = mutableSongs.map((s) => s.id).iterator;
    final ids = [
      for (final id in _optimisticIds ?? playlist.songIds)
        if (shown.contains(id) && reordered.moveNext())
          reordered.current
        else
          id,
    ];
    setState(() {
      _optimisticIds = ids;
    });
    controller.reorderPlaylist(playlist.id, ids);
  }

}

class _SongRow extends StatelessWidget {
  final Song song;
  final bool isCurrent;
  final bool isPlaying;
  final int index;
  final VoidCallback onPlay;
  final VoidCallback onRemove;

  /// A wide window: Artist and Offline columns, like a table.
  final bool table;

  const _SongRow({
    super.key,
    required this.song,
    required this.isCurrent,
    required this.isPlaying,
    required this.index,
    required this.onPlay,
    required this.onRemove,
    this.table = false,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final artworkWidget = PlaylistArtwork(firstSong: song, size: PearRow.cover);
    final details = [
      if (song.artist?.isNotEmpty ?? false) song.artist!,
      if (song.durationLabel != null) song.durationLabel!,
    ].join(' · ');

    return RepaintBoundary(
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: 10,
          vertical: PearRow.gap,
        ),
        child: Material(
          color: Colors.transparent,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(PearGlassTokens.r(14)),
          ),
          clipBehavior: Clip.antiAlias,
          child: GestureDetector(
            onSecondaryTapDown: (details) =>
                _showContextMenu(context, details.globalPosition),
            child: InkWell(
              mouseCursor: WidgetStateMouseCursor.clickable,
              onTap: () {
                TactileFeedback.click();
                onPlay();
              },
              hoverColor: Colors.white.withValues(alpha: 0.055),
              // Desktop rows: an instant press fill instead of the touch
              // ripple, which animates exactly while the song change re-seeds
              // the theme and read as laggy.
              splashFactory: NoSplash.splashFactory,
              highlightColor: Colors.white.withValues(alpha: 0.06),
              child: Ink(
                // The song lists' row body, in whatever look is in use.
                decoration: PearRowLook.body(context, current: isCurrent),
                child: SizedBox(
                  height: PearRow.content,
                  child: Stack(
                    alignment: Alignment.centerLeft,
                    children: [
                      Padding(
                        padding: const EdgeInsets.only(left: 14, right: 6),
                        child: LayoutBuilder(
                          builder: (context, constraints) {
                            // Wide rows move the size into a right-aligned column
                            // so the row reads like a table on desktop.
                            final wideRow = constraints.maxWidth >= 620;
                            final tableRow = table && wideRow;
                            final muted = theme.textTheme.bodySmall?.copyWith(
                              color: theme.colorScheme.onSurfaceVariant,
                              fontSize: 12.5,
                            );
                            return Row(
                              children: [
                                artworkWidget,
                                const SizedBox(width: 12),
                                Expanded(
                                  flex: tableRow ? 2 : 1,
                                  child: Column(
                                    mainAxisAlignment: MainAxisAlignment.center,
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        song.titleOnly,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: theme.textTheme.titleMedium
                                            ?.copyWith(
                                              fontSize: 15,
                                              fontWeight: FontWeight.w600,
                                              color: isCurrent
                                                  ? theme.colorScheme.primary
                                                  : null,
                                            ),
                                      ),
                                      const SizedBox(height: 3),
                                      if (!tableRow)
                                        Text(
                                          wideRow && song.durationLabel != null
                                              ? (song.artist?.isNotEmpty ??
                                                        false)
                                                    ? song.artist!
                                                    : song.sizeLabel
                                              : details.isEmpty
                                              ? song.sizeLabel
                                              : details,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: theme.textTheme.bodySmall
                                              ?.copyWith(
                                                color: theme
                                                    .colorScheme
                                                    .onSurfaceVariant,
                                                fontSize: 12.5,
                                              ),
                                        ),
                                    ],
                                  ),
                                ),
                                if (tableRow) ...[
                                  Expanded(
                                    child: Text(
                                      song.artist ?? '',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: muted,
                                    ),
                                  ),
                                  SizedBox(
                                    width: _TableHeader.offlineWidth,
                                    child: _OfflineMark(song: song),
                                  ),
                                  SizedBox(
                                    width: _TableHeader.sizeWidth,
                                    child: Text(
                                      song.sizeLabel,
                                      maxLines: 1,
                                      textAlign: TextAlign.right,
                                      style: muted,
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                ] else if (wideRow &&
                                    song.durationLabel != null)
                                  Padding(
                                    padding: const EdgeInsets.only(right: 18),
                                    child: Text(
                                      song.durationLabel!,
                                      maxLines: 1,
                                      style: theme.textTheme.bodySmall
                                          ?.copyWith(
                                            color: theme
                                                .colorScheme
                                                .onSurfaceVariant,
                                            fontSize: 12.5,
                                          ),
                                    ),
                                  ),
                                TactileIconButton(
                                  tooltip: 'Remove from playlist',
                                  icon: Icon(
                                    Icons.remove_circle_outline_rounded,
                                    size: 19,
                                    color: theme.colorScheme.onSurfaceVariant
                                        .withValues(alpha: 0.6),
                                  ),
                                  visualDensity: VisualDensity.compact,
                                  padding: EdgeInsets.zero,
                                  constraints: const BoxConstraints(
                                    minWidth: 32,
                                    minHeight: 32,
                                  ),
                                  onPressed: onRemove,
                                ),
                                ReorderableDragStartListener(
                                  index: index,
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 6,
                                      vertical: 8,
                                    ),
                                    child: Icon(
                                      Icons.drag_handle_rounded,
                                      size: 20,
                                      color: theme.colorScheme.onSurfaceVariant
                                          .withValues(alpha: 0.5),
                                    ),
                                  ),
                                ),
                              ],
                            );
                          },
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// Right-click context menu for a playlist row.
  Future<void> _showContextMenu(BuildContext context, Offset position) async {
    final controller = context.read<AppController>();
    final selected = await showPlaylistSongMenu(context, position);
    if (!context.mounted || selected == null) return;
    switch (selected) {
      case 'play':
        onPlay();
      case 'play_next':
        controller.playNext(song);
      case 'add_to_queue':
        controller.addToQueue(song);
      case 'remove':
        onRemove();
    }
  }
}

/// Column labels over the wide table rows, lined up with [_SongRow]'s
/// columns.
class _TableHeader extends StatelessWidget {
  const _TableHeader();

  static const double offlineWidth = 96;
  static const double sizeWidth = 72;

  @override
  Widget build(BuildContext context) {
    final style = TextStyle(
      fontSize: 10.5,
      letterSpacing: 2,
      fontWeight: FontWeight.w600,
      color: Theme.of(context).colorScheme.onSurfaceVariant,
    );
    // The rows sit 14 further in than this header on the left (list and
    // row padding) and 6 on the right; the 64 is the remove and drag
    // buttons.
    return Container(
      padding: EdgeInsets.fromLTRB(14 + PearRow.cover + 12, 0, 6 + 64 + 8, 8),
      decoration: BoxDecoration(
        border: Border(
          bottom: BorderSide(color: Colors.white.withValues(alpha: 0.14)),
        ),
      ),
      child: Row(
        children: [
          Expanded(flex: 2, child: Text('TITLE', style: style)),
          Expanded(child: Text('ARTIST', style: style)),
          SizedBox(
            width: offlineWidth,
            child: Text('OFFLINE', style: style),
          ),
          SizedBox(
            width: sizeWidth,
            child: Text('SIZE', textAlign: TextAlign.right, style: style),
          ),
        ],
      ),
    );
  }
}

/// SAVED for a song that is a file on this device, ONLINE for one that
/// plays from the internet.
///
/// shortcut: an online song whose downloaded copy is also in the library
/// still reads ONLINE; look the copy up by video id if that confuses.
class _OfflineMark extends StatelessWidget {
  const _OfflineMark({required this.song});

  final Song song;

  @override
  Widget build(BuildContext context) {
    final online = song.sourceDeviceId == 'stream';
    final color = online
        ? Theme.of(context).colorScheme.onSurfaceVariant
        : Theme.of(context).colorScheme.primary;
    return Row(
      children: [
        Icon(
          online ? Icons.cloud_outlined : Icons.download_done_rounded,
          size: 15,
          color: color,
        ),
        const SizedBox(width: 6),
        Flexible(
          child: Text(
            online ? 'ONLINE' : 'SAVED',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 10.5, letterSpacing: 1.4, color: color),
          ),
        ),
      ],
    );
  }
}

class _EmptyPlaylist extends StatelessWidget {
  const _EmptyPlaylist();

  @override
  Widget build(BuildContext context) {
    // shortcut: no Add songs button, songs come in from the library's menu.
    return const PearEmptyState(
      icon: Icons.music_off_rounded,
      title: 'This playlist is empty',
      message: 'Open a song’s menu in Library and choose Add to playlist.',
    );
  }
}
