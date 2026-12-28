import 'local_artwork.dart';
import 'pear_sheet.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../controllers/app_controller.dart';
import '../models/song.dart';
import '../services/artwork_palette.dart';
import '../services/external_source_service.dart';
import '../theme/glass.dart';
import '../theme/tokens.dart';
import 'live_badge.dart';
import 'pear_network_artwork.dart';
import 'pear_popup.dart';
import 'playlist_actions.dart';
import 'tactile_button.dart';

/// One row in the library: artwork, title, meta, play button + a menu with
/// "Add to playlist" and "Remove song".
class SongTile extends StatelessWidget {
  final Song song;
  final List<Song>? queue;
  final String? sourceId;
  final String? sourceTitle;
  final bool isCurrent;
  final bool isSelecting;
  final bool isSelected;
  final ValueChanged<bool?>? onSelectionChanged;
  final VoidCallback? onLongPress;
  final VoidCallback? onCtrlTap;
  final VoidCallback? onShiftTap;

  /// Extra text appended to the meta line, e.g. "2 h ago" on the History tab.
  /// Null keeps the plain source/size label.
  final String? metaSuffix;

  /// Position in its list, from 1, shown as "01" before the cover; null draws
  /// no column.
  final int? number;


  const SongTile({
    this.number,
    super.key,
    required this.song,
    this.queue,
    this.sourceId,
    this.sourceTitle,
    this.isCurrent = false,
    this.isSelecting = false,
    this.isSelected = false,
    this.onSelectionChanged,
    this.onLongPress,
    this.onCtrlTap,
    this.onShiftTap,
    this.metaSuffix,
  });

  /// Opens the options sheet for [song] (the control port's /sheet check).
  static Future<void> showMenuFor(BuildContext context, Song song) =>
      SongTile(song: song)._showMenu(context);

  /// The right-click menu at [position]; the control port opens it this way.
  static Future<void> showContextMenuFor(
    BuildContext context,
    Song song,
    Offset position,
  ) => SongTile(song: song)._showContextMenu(context, position);

  Future<void> _showMenu(BuildContext context, {Offset? anchor}) async {
    final controller = context.read<AppController>();
    final isFav = controller.isFavorite(song.id);
    final action = await showPearPopup<String>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      maxWidth: 376,
      anchor: anchor,
      anchorAlignRight: true,
      builder: (ctx) => _menu(ctx, isFav),
    );
    if (!context.mounted) return;
    if (action != null) {
      await _applyAction(context, controller, action);
    }
  }

  /// The options sheet: the song, three quick actions, then flat rows.
  // shortcut: no Download audio / video, Track info or Remove from playlist
  // rows here, the song menu has no such actions; online songs get those on
  // their own tile.
  Widget _menu(BuildContext ctx, bool isFav) {
    final scheme = Theme.of(ctx).colorScheme;
    void pick(String a) => Navigator.pop(ctx, a);
    PearSheetButton quick(String label, IconData icon, String id) =>
        PearSheetButton(label: label, icon: icon, stacked: true, onTap: () => pick(id));
    return SafeArea(
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            PearSheetTitle(
              song.titleOnly,
              leading: _Artwork(song: song, isCurrent: false),
              subtitle: [
                if (song.artist?.isNotEmpty ?? false) song.artist!,
                ?song.durationLabel,
              ].join(' · '),
              trailing: IconButton(
                tooltip: isFav ? 'Remove from favorites' : 'Add to favorites',
                icon: Icon(
                  isFav ? Icons.favorite : Icons.favorite_border,
                  color: isFav ? scheme.primary : null,
                ),
                onPressed: () => pick('favorite'),
              ),
            ),
            PearSheetActions(
              children: [
                quick('Next', Icons.playlist_play_rounded, 'play_next'),
                quick('Queue', Icons.queue_music_rounded, 'add_to_queue'),
                quick('Radio', Icons.sensors_rounded, 'radio'),
              ],
            ),
            PearSheetRow(
              label: 'Add to playlist',
              icon: Icons.playlist_add_rounded,
              chevron: true,
              onTap: () => pick('playlist'),
            ),
            if (song.sourceDeviceId == 'stream')
              PearSheetRow(
                label: 'Save to library',
                icon: Icons.download_rounded,
                onTap: () => pick('save_stream'),
              ),
            PearSheetRow(
              label: 'Copy title',
              icon: Icons.copy_rounded,
              onTap: () => pick('copy_title'),
            ),
            if (song.sourceDeviceId != 'stream')
              PearSheetRow(
                label: 'Remove from library',
                icon: Icons.delete_outline_rounded,
                danger: true,
                onTap: () => pick('remove'),
              ),
            const SizedBox(height: 12),
          ],
        ),
      ),
    );
  }

  /// Right-click context menu: the desktop native equivalent of the long-press
  /// sheet, anchored at the pointer with the same actions.
  Future<void> _showContextMenu(BuildContext context, Offset position) async {
    final controller = context.read<AppController>();
    final isFav = controller.isFavorite(song.id);
    final scheme = Theme.of(context).colorScheme;
    final selected = await showPearContextMenu(context, position, [
      const PearMenuEntry('radio', 'Start Radio'),
      const PearMenuEntry('play_next', 'Play next'),
      const PearMenuEntry(
        'add_to_queue',
        'Add to queue',
      ),
      if (song.sourceDeviceId == 'stream')
        const PearMenuEntry(
          'save_stream',
          'Save to library',
        ),
      PearMenuEntry(
        'favorite',
        isFav ? 'Remove from favorites' : 'Add to favorites',
        color: isFav ? scheme.primary : null,
        separatorBefore: true,
      ),
      const PearMenuEntry('playlist', 'Add to playlist'),
      const PearMenuEntry('copy_title', 'Copy title'),
      if (song.sourceDeviceId != 'stream')
        PearMenuEntry(
          'remove',
          'Remove from library',
          color: scheme.error,
          separatorBefore: true,
        ),
    ]);
    if (!context.mounted) return;
    if (selected != null) {
      await _applyAction(context, controller, selected);
    }
  }

  /// Runs a menu choice. Shared by the long-press sheet and the right-click
  /// context menu so both stay in sync.
  Future<void> _applyAction(
    BuildContext context,
    AppController controller,
    String action,
  ) async {
    if (!context.mounted) return;
    if (action == 'play_next') {
      controller.playNext(song);
    } else if (action == 'add_to_queue') {
      controller.addToQueue(song);
    } else if (action == 'radio') {
      await controller.startRadio(song);
    } else if (action == 'save_stream') {
      await controller.saveStreamToLibrary(song);
    } else if (action == 'favorite') {
      await controller.toggleFavorite(song.id, song: song);
    } else if (action == 'playlist') {
      await showAddToPlaylistSheet(context, controller, song);
    } else if (action == 'copy_title') {
      await Clipboard.setData(ClipboardData(text: song.title));
      if (context.mounted) {
        ScaffoldMessenger.of(context).hideCurrentSnackBar();
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Copied "${song.title}" to clipboard'),
            duration: const Duration(seconds: 2),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    } else if (action == 'remove') {
      await _confirmRemove(context, controller);
    }
  }

  Future<void> _confirmRemove(
    BuildContext context,
    AppController controller,
  ) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => PearAlertDialog(
        title: Text('Remove "${song.title}"?'),
        content: const Text(
          'This permanently deletes the song from this device and removes it from '
          'your library and playlists.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(ctx).colorScheme.error,
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Remove'),
          ),
        ],
      ),
    );
    if (ok == true) {
      await controller.removeSong(song);
    }
  }

  @override
  Widget build(BuildContext context) {
    final isFav = context.select<AppController, bool>(
      (c) => c.isFavorite(song.id),
    );
    final controller = context.read<AppController>();
    final theme = Theme.of(context);
    final fromPeer = song.sourceDeviceId != null;
    final amount = song.durationLabel ?? song.sizeLabel;
    final baseMeta = song.sourceDeviceId == 'stream'
        ? ExternalSourceService.sourceLabelForId(song.id)
        : fromPeer
        ? 'Shared · $amount'
        : 'Local · $amount';
    final effectiveSuffix =
        metaSuffix == null ||
            (song.durationLabel == null && metaSuffix == song.sizeLabel)
        ? null
        : metaSuffix;
    final metaLabel = effectiveSuffix == null
        ? baseMeta
        : '$baseMeta · $effectiveSuffix';
    // The wide column shows the length, which says more than the file size.
    final artist = song.artist?.trim() ?? '';
    final length = song.durationLabel;
    final wideMeta = length == null
        ? metaLabel
        : effectiveSuffix == null
        ? length
        : '$length · $effectiveSuffix';

    return RepaintBoundary(
      child: PearRowRule(
        numbered: number != null,
        child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: PearRowLook.rowInset,
          vertical: PearRow.gap,
        ),
        child: Material(
          color: Colors.transparent,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(PearRowLook.radius()),
          ),
          clipBehavior: Clip.antiAlias,
          child: GestureDetector(
            onSecondaryTapDown: (details) =>
                _showContextMenu(context, details.globalPosition),
            child: InkWell(
              mouseCursor: WidgetStateMouseCursor.clickable,
              onTap: () {
                TactileFeedback.click();
                if (isSelecting) {
                  if (onShiftTap != null &&
                      HardwareKeyboard.instance.isShiftPressed) {
                    // Shift+click extends the selection, like a file list.
                    onShiftTap!.call();
                  } else {
                    onSelectionChanged?.call(!isSelected);
                  }
                } else if (onCtrlTap != null &&
                    HardwareKeyboard.instance.isControlPressed) {
                  // Ctrl+click starts a selection, like a desktop file list.
                  onCtrlTap!.call();
                } else {
                  controller.playSong(
                    song,
                    queue: queue,
                    sourceId: sourceId,
                    sourceTitle: sourceTitle,
                  );
                }
              },
              onLongPress: isSelecting
                  ? null
                  : (onLongPress ??
                      () => _showMenu(
                            context,
                            anchor: popupAnchorBelowRight(
                              context,
                              insetX: 10,
                              insetY: 6,
                            ),
                          )),
              hoverColor: Colors.white.withValues(alpha: 0.055),
              // Desktop rows: an instant press fill instead of the touch
              // ripple, which animates exactly while the song change re-seeds
              // the theme and read as laggy.
              splashFactory: NoSplash.splashFactory,
              highlightColor: Colors.white.withValues(alpha: 0.06),
              child: Ink(
                decoration: PearRowLook.body(
                  context,
                  current: isCurrent,
                  selected: isSelected,
                ),
                child: SizedBox(
                  height: PearRow.content,
                  child: Stack(
                    alignment: Alignment.centerLeft,
                    children: [
                      PearRowLook.accentBar(context, current: isCurrent),
                      Padding(
                        padding: const EdgeInsets.only(left: PearRowLook.contentInset, right: 12),
                        child: LayoutBuilder(
                          builder: (context, constraints) {
                            // Wide rows (desktop) move the meta line into a
                            // right-aligned column so the row reads like a table
                            // instead of a title stranded next to the menu dots.
                            // Library meta ("Local · 4.2 MB") is short, so it
                            // fits that column from 620 up; Explore rows carry
                            // the artist and switch later (youtube_song_tile).
                            final wideRow = constraints.maxWidth >= 620;
                            return Row(
                              crossAxisAlignment: CrossAxisAlignment.center,
                              children: [
                                if (isSelecting) ...[
                                  Checkbox(
                                    value: isSelected,
                                    onChanged: onSelectionChanged,
                                  ),
                                  const SizedBox(width: 6),
                                ],
                                if (number != null)
                                  SizedBox(
                                    width: PearRowLook.numberWidth,
                                    child: Text(
                                      number!.toString().padLeft(2, '0'),
                                      style: TextStyle(
                                        fontSize: 11,
                                        fontWeight: FontWeight.w600,
                                        letterSpacing: 0.5,
                                        fontFeatures: const [
                                          FontFeature.tabularFigures(),
                                        ],
                                        color: isCurrent
                                            ? theme.colorScheme.primary
                                            : Colors.white.withValues(
                                                alpha: 0.55,
                                              ),
                                      ),
                                    ),
                                  ),
                                _Artwork(song: song, isCurrent: isCurrent),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Row(
                                        children: [
                                          if (isLiveSong(song)) ...const [
                                            LiveBadge(),
                                            SizedBox(width: 8),
                                          ],
                                          Expanded(
                                            child: Text(
                                              artist.isEmpty ? song.title : song.titleOnly,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: theme.textTheme.titleMedium
                                                  ?.copyWith(
                                                    fontSize: 15,
                                                    height: 1.25,
                                                    fontWeight: FontWeight.w600,
                                                    color: isCurrent
                                                        ? theme
                                                            .colorScheme
                                                            .primary
                                                        : null,
                                                    letterSpacing: -0.2,
                                                  ),
                                            ),
                                          ),
                                        ],
                                      ),
                                      if (!wideRow || artist.isNotEmpty)
                                        const SizedBox(height: 2),
                                      if (wideRow && artist.isNotEmpty)
                                        Text(
                                          artist,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: PearText.of(context).meta.copyWith(
                                            color: theme.colorScheme.onSurfaceVariant,
                                          ),
                                        ),
                                      if (!wideRow)
                                        Row(
                                          children: [
                                            if (song.sourceDeviceId ==
                                                'stream') ...[
                                              Icon(
                                                Icons.sensors_rounded,
                                                size: 13,
                                                color:
                                                    theme.colorScheme.primary,
                                              ),
                                              const SizedBox(width: 4),
                                            ] else if (fromPeer) ...[
                                              Icon(
                                                Icons.cloud_done_outlined,
                                                size: 13,
                                                color:
                                                    theme.colorScheme.primary,
                                              ),
                                              const SizedBox(width: 4),
                                            ],
                                            Expanded(
                                              child: Text(
                                                artist.isEmpty
                                                    ? metaLabel
                                                    : '$artist · $wideMeta',
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: theme.textTheme.bodySmall
                                                    ?.copyWith(
                                                      fontSize: 12.5,
                                                      height: 1.25,
                                                      color: theme
                                                          .colorScheme
                                                          .onSurfaceVariant,
                                                    ),
                                              ),
                                            ),
                                          ],
                                        ),
                                    ],
                                  ),
                                ),
                                const SizedBox(width: 8),
                                if (wideRow) ...[
                                  SizedBox(
                                    width: length == null || effectiveSuffix != null ? 196 : 72,
                                    child: Row(
                                      mainAxisAlignment: MainAxisAlignment.end,
                                      children: [
                                        if (song.sourceDeviceId ==
                                            'stream') ...[
                                          Icon(
                                            Icons.sensors_rounded,
                                            size: 13,
                                            color: theme.colorScheme.primary,
                                          ),
                                          const SizedBox(width: 4),
                                        ] else if (fromPeer) ...[
                                          Icon(
                                            Icons.cloud_done_outlined,
                                            size: 13,
                                            color: theme.colorScheme.primary,
                                          ),
                                          const SizedBox(width: 4),
                                        ],
                                        Flexible(
                                          child: Text(
                                            wideMeta,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: theme.textTheme.bodySmall
                                                ?.copyWith(
                                                  fontSize: 12.5,
                                                  fontFeatures: const [
                                                    FontFeature.tabularFigures(),
                                                  ],
                                                  color: theme
                                                      .colorScheme
                                                      .onSurfaceVariant,
                                                ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  const SizedBox(width: 10),
                                  SizedBox(
                                    width: 44,
                                    child: isFav && !isSelecting
                                        ? _ActionButton(
                                            icon: Icons.favorite,
                                            color: theme.colorScheme.primary,
                                            tooltip: 'Favorite',
                                            onPressed: () =>
                                                controller.toggleFavorite(
                                                  song.id,
                                                  song: song,
                                                ),
                                          )
                                        : null,
                                  ),
                                  SizedBox(
                                    width: 22,
                                    child: isCurrent && !isSelecting
                                        ? Icon(
                                            Icons.graphic_eq_rounded,
                                            size: 18,
                                            color: theme.colorScheme.primary,
                                          )
                                        : null,
                                  ),
                                ] else ...[
                                  if (!isSelecting && isFav) ...[
                                    _ActionButton(
                                      icon: Icons.favorite,
                                      color: theme.colorScheme.primary,
                                      tooltip: 'Favorite',
                                      onPressed: () => controller
                                          .toggleFavorite(song.id, song: song),
                                    ),
                                    const SizedBox(width: 4),
                                  ],
                                  if (!isSelecting && isCurrent) ...[
                                    Icon(
                                      Icons.graphic_eq_rounded,
                                      size: 18,
                                      color: theme.colorScheme.primary,
                                    ),
                                    const SizedBox(width: 4),
                                  ],
                                ],
                                if (!isSelecting) ...[
                                  Builder(
                                    builder: (menuContext) => _ActionButton(
                                      icon: Icons.more_vert,
                                      color: theme.colorScheme.onSurfaceVariant
                                          .withValues(alpha: 0.8),
                                      tooltip: 'More options',
                                      onPressed: () => _showMenu(
                                        context,
                                        anchor: popupAnchorBelowRight(
                                          menuContext,
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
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
      )),
    );
  }
}

class _Artwork extends StatelessWidget {
  final Song song;
  final bool isCurrent;

  const _Artwork({required this.song, required this.isCurrent});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final initialBytes = ArtworkPalette.cachedBytes(song);
    final decodeWidth = PearRow.dense && MediaQuery.devicePixelRatioOf(context) <= 1.5
        ? 64
        : 96;
    // Async decode: base64-decoding artwork on the UI thread for every tile
    // that scrolls into view janks scrolling on large libraries. The result
    // is cached per song, so this future resolves instantly after first load.
    final isNetwork = song.artwork != null && song.artwork!.startsWith('http');
    final Widget image;
    if (isNetwork) {
      image = ClipRRect(
        borderRadius: BorderRadius.circular(PearGlassTokens.r(10)),
        child: PearNetworkArtwork(
          key: ValueKey('tile_net_${song.id}'),
          url: song.artwork,
          videoId: song.id,
          width: PearRow.cover,
          height: PearRow.cover,
          cacheWidth: decodeWidth,
          placeholder: _placeholder(scheme),
        ),
      );
    } else if (initialBytes != null && initialBytes.isNotEmpty) {
      image = ClipRRect(
        borderRadius: BorderRadius.circular(PearGlassTokens.r(10)),
        child: LocalArtwork.memory(
          initialBytes,
          key: ValueKey('tile_mem_${song.id}'),
          width: PearRow.cover,
          height: PearRow.cover,
          cacheWidth: decodeWidth,
          fit: BoxFit.cover,
          gaplessPlayback: true,
          errorBuilder: (_, _, _) => _placeholder(scheme),
        ),
      );
    } else {
      image = FutureBuilder<Uint8List?>(
        key: ValueKey('tile_async_${song.id}'),
        initialData: initialBytes,
        future: ArtworkPalette.bytesAsync(song),
        builder: (context, snapshot) {
          final bytes = snapshot.data ?? initialBytes;
          if (bytes == null || bytes.isEmpty) return _placeholder(scheme);
          return ClipRRect(
            borderRadius: BorderRadius.circular(PearGlassTokens.r(10)),
            child: LocalArtwork.memory(
              bytes,
              key: ValueKey('tile_mem_${song.id}'),
              width: PearRow.cover,
              height: PearRow.cover,
              cacheWidth: decodeWidth,
              fit: BoxFit.cover,
              gaplessPlayback: true,
              errorBuilder: (_, _, _) => _placeholder(scheme),
            ),
          );
        },
      );
    }
    return image;
  }

  Widget _placeholder(ColorScheme scheme) {
    return Container(
      width: PearRow.cover,
      height: PearRow.cover,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(PearGlassTokens.r(10)),
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            scheme.primaryContainer,
            scheme.primary.withValues(alpha: 0.55),
          ],
        ),
      ),
      child: Icon(
        isCurrent ? Icons.music_note : Icons.audiotrack,
        color: scheme.onPrimaryContainer,
        size: 22,
      ),
    );
  }
}

class _ActionButton extends StatelessWidget {
  final IconData icon;
  final Color color;
  final String tooltip;
  final VoidCallback onPressed;

  const _ActionButton({
    required this.icon,
    required this.color,
    required this.tooltip,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    return TactileBounce(
      onTap: onPressed,
      tooltip: tooltip,
      scaleDown: 0.86,
      child: SizedBox(
        width: 32,
        height: 32,
        child: Center(child: Icon(icon, size: 19, color: color)),
      ),
    );
  }
}
