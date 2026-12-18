import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../controllers/app_controller.dart';
import '../services/external_source_service.dart';
import '../services/stream_cache_manager.dart';
import '../services/video_service.dart';
import '../services/youtube_search_service.dart';
import '../theme/glass.dart';
import '../theme/tokens.dart';
import 'live_badge.dart';
import 'pear_network_artwork.dart';
import 'pear_sheet.dart';
import 'pear_popup.dart';
import 'tactile_button.dart';

/// A list tile representing a YouTube search result with instant streaming playback
/// and optional background download to library.
class YouTubeSongTile extends StatefulWidget {
  final YouTubeSearchResult result;
  final List<YouTubeSearchResult>? allResults;
  final bool isCurrent;

  /// Playing this tile starts a radio from its song instead of queueing
  /// [allResults].
  final bool radioOnPlay;

  const YouTubeSongTile({
    super.key,
    required this.result,
    this.allResults,
    this.isCurrent = false,
    this.radioOnPlay = false,
  });

  @override
  State<YouTubeSongTile> createState() => _YouTubeSongTileState();
}

class _YouTubeSongTileState extends State<YouTubeSongTile> {
  bool _isDownloading = false;
  double? _downloadProgress;

  /// How long the pointer must rest on the row before its audio link is
  /// looked up ahead of a tap. Short enough to beat a deliberate click,
  /// long enough that sweeping across a list starts nothing.
  static const Duration _hoverDwell = Duration(milliseconds: 250);
  Timer? _hoverTimer;

  void _onHover(bool hovering) {
    _hoverTimer?.cancel();
    if (!hovering) return;
    final videoId = widget.result.videoId;
    _hoverTimer = Timer(_hoverDwell, () {
      unawaited(StreamCacheManager.prefetchLink(videoId));
    });
  }

  @override
  void dispose() {
    _hoverTimer?.cancel();
    super.dispose();
  }

  Future<void> _streamAndPlay(
    BuildContext context,
    AppController controller,
  ) async {
    final song = widget.result.toSong();
    if (widget.radioOnPlay) {
      // A pick from the recommendations seeds its own radio queue, so the
      // upcoming songs follow this song and auto reroll can refresh them.
      await controller.player.startRadio(song);
      return;
    }
    final queue = widget.allResults?.map((r) => r.toSong()).toList();
    await controller.player.playSong(
      song,
      queue: queue,
      sourceId: 'search:streaming',
      sourceTitle: 'Online Stream',
    );
  }

  void _showOptions(
    BuildContext context,
    AppController controller, {
    Offset? anchor,
  }) {
    showPearPopup<void>(
      context: context,
      showDragHandle: true,
      maxWidth: 380,
      anchor: anchor,
      anchorAlignRight: true,
      builder: (ctx) => _options(ctx, context, controller),
    );
  }

  /// The stream-or-download choice as flat rows under a title.
  // shortcut: no "Remember my choice" switch, there is no stored default.
  Widget _options(
    BuildContext ctx,
    BuildContext context,
    AppController controller,
  ) {
    final song = widget.result.toSong();
    final isFav = controller.isFavorite(song.id);
    void run(VoidCallback action) {
      Navigator.of(ctx).pop();
      action();
    }

    return SafeArea(
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            PearSheetTitle(
              widget.result.title,
              leading: _artwork(Theme.of(ctx)),
              subtitle: widget.result.author,
            ),
            PearSheetRow(
              label: 'Stream now',
              detail: 'Instant streaming playback',
              icon: Icons.play_circle_outline,
              onTap: () => run(() => _streamAndPlay(context, controller)),
            ),
            PearSheetRow(
              label: 'Download audio',
              detail: 'Keeps the song on this device',
              icon: Icons.download,
              onTap: _isDownloading
                  ? null
                  : () => run(() => _downloadToLibrary(context, controller)),
            ),
            if (VideoService.canImportVideoFiles &&
                ExternalSourceService.supportsVideo(widget.result.videoId))
              PearSheetRow(
                label: 'Download video (${_videoHeight(controller)}p)',
                detail: 'A larger file that plays its own picture',
                icon: Icons.movie_outlined,
                onTap: _isDownloading
                    ? null
                    : () => run(
                          () => _downloadToLibrary(
                            context,
                            controller,
                            videoHeight: _videoHeight(controller),
                          ),
                        ),
              ),
            PearSheetRow(
              label: 'Play next',
              icon: Icons.playlist_play_rounded,
              onTap: () => run(() => controller.playNext(song)),
            ),
            PearSheetRow(
              label: 'Add to queue',
              icon: Icons.queue_music_rounded,
              onTap: () => run(() => controller.addToQueue(song)),
            ),
            PearSheetRow(
              label: isFav ? 'Remove from favorites' : 'Add to favorites',
              icon: isFav ? Icons.favorite : Icons.favorite_border,
              selected: isFav,
              onTap: () => run(
                () => controller.toggleFavorite(song.id, song: song),
              ),
            ),
            PearSheetRow(
              label: 'Copy title',
              icon: Icons.copy_rounded,
              onTap: () => run(() {
                Clipboard.setData(ClipboardData(text: widget.result.title));
              }),
            ),
            const SizedBox(height: 12),
          ],
        ),
      ),
    );
  }

  /// Right-click context menu mirroring the long-press sheet options.
  Future<void> _showContextMenu(BuildContext context, Offset position) async {
    final controller = context.read<AppController>();
    final isFav = controller.isFavorite('stream_${widget.result.videoId}');
    final selected = await showPearContextMenu(context, position, [
      const PearMenuEntry(
        'stream',
        'Stream Now',
      ),
      const PearMenuEntry('play_next', 'Play next'),
      const PearMenuEntry(
        'add_to_queue',
        'Add to queue',
      ),
      if (!_isDownloading)
        const PearMenuEntry(
          'download',
          'Download audio',
          separatorBefore: true,
        ),
      if (!_isDownloading &&
          VideoService.canImportVideoFiles &&
          ExternalSourceService.supportsVideo(widget.result.videoId))
        PearMenuEntry(
          'download_video',
          'Download video (${_videoHeight(controller)}p)',
        ),
      PearMenuEntry(
        'favorite',
        isFav ? 'Remove from favorites' : 'Add to favorites',
        color: isFav ? Theme.of(context).colorScheme.primary : null,
        separatorBefore: true,
      ),
      const PearMenuEntry('copy_title', 'Copy title'),
    ]);
    if (!context.mounted || selected == null) return;
    final song = widget.result.toSong();
    switch (selected) {
      case 'stream':
        _streamAndPlay(context, controller);
      case 'play_next':
        controller.playNext(song);
      case 'add_to_queue':
        controller.addToQueue(song);
      case 'download':
        _downloadToLibrary(context, controller);
      case 'download_video':
        _downloadToLibrary(
          context,
          controller,
          videoHeight: _videoHeight(controller),
        );
      case 'favorite':
        await controller.toggleFavorite(
          'stream_${widget.result.videoId}',
          song: song,
        );
      case 'copy_title':
        await Clipboard.setData(ClipboardData(text: widget.result.title));
        if (context.mounted) {
          ScaffoldMessenger.of(context).hideCurrentSnackBar();
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text('Copied "${widget.result.title}" to clipboard'),
              duration: const Duration(seconds: 2),
              behavior: SnackBarBehavior.floating,
            ),
          );
        }
    }
  }

  /// The picture height a video download uses: the Video quality setting.
  int _videoHeight(AppController controller) => VideoService.pickHeight(
    setting: controller.identity.videoQuality,
    metered: false,
  );

  Future<void> _downloadToLibrary(
    BuildContext context,
    AppController controller, {
    int? videoHeight,
  }) async {
    if (_isDownloading) return;

    final messenger = ScaffoldMessenger.of(context);
    final scheme = Theme.of(context).colorScheme;
    setState(() {
      _isDownloading = true;
      _downloadProgress = null;
    });

    messenger.showSnackBar(
      SnackBar(
        behavior: SnackBarBehavior.floating,
        content: Text(
          videoHeight == null
              ? 'Downloading "${widget.result.title}" to library...'
              : 'Downloading the ${videoHeight}p video of "${widget.result.title}"...',
        ),
        duration: const Duration(seconds: 3),
      ),
    );

    final res = await controller.downloadAndGetYouTubeSong(
      widget.result,
      videoHeight: videoHeight,
      onProgress: (downloaded, total) {
        if (mounted) {
          setState(() {
            _downloadProgress = total > 0 ? (downloaded / total) : null;
          });
        }
      },
    );

    if (!mounted) return;

    setState(() {
      _isDownloading = false;
      _downloadProgress = null;
    });

    if (res.error != null) {
      messenger.showSnackBar(
        SnackBar(
          behavior: SnackBarBehavior.floating,
          content: Text(res.error!, style: TextStyle(color: scheme.onError)),
          backgroundColor: scheme.error,
        ),
      );
    } else if (res.song != null) {
      messenger.showSnackBar(
        SnackBar(
          behavior: SnackBarBehavior.floating,
          content: Text(
            'Downloaded "${res.song!.title}" to library.',
            style: TextStyle(color: scheme.onPrimaryContainer),
          ),
          backgroundColor: scheme.primaryContainer,
          duration: const Duration(seconds: 2),
        ),
      );
    }
  }

  Widget _artwork(ThemeData theme) {
    final thumb = widget.result.thumbnailUrl;
    return ClipRRect(
      borderRadius: BorderRadius.circular(PearGlassTokens.r(10)),
      child: PearNetworkArtwork(
        key: ValueKey('yt_thumb_${widget.result.videoId}'),
        url: thumb,
        videoId: widget.result.videoId,
        width: PearRow.cover,
        height: PearRow.cover,
        cacheWidth: 88,
        placeholder: _placeholder(theme),
      ),
    );
  }

  Widget _placeholder(ThemeData theme) {
    return Container(
      width: PearRow.cover,
      height: PearRow.cover,
      color: theme.colorScheme.surfaceContainerHighest,
      child: Icon(Icons.music_note, color: theme.colorScheme.primary, size: 20),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final controller = context.read<AppController>();
    final isFav = context.select<AppController, bool>(
      (c) => c.isFavorite('stream_${widget.result.videoId}'),
    );

    return RepaintBoundary(
      child: PearRowRule(child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: PearRowLook.rowInset,
          vertical: PearRow.gap,
        ),
        child: Material(
          color: Colors.transparent,
          child: GestureDetector(
            onSecondaryTapDown: (details) =>
                _showContextMenu(context, details.globalPosition),
            child: InkWell(
              mouseCursor: WidgetStateMouseCursor.clickable,
              borderRadius: BorderRadius.circular(PearRowLook.radius()),
              onHover: _onHover,
              onTap: () {
                _hoverTimer?.cancel();
                TactileFeedback.click();
                _streamAndPlay(context, controller);
              },
              onLongPress: () => _showOptions(
                context,
                controller,
                anchor: popupAnchorBelowRight(context, insetX: 10, insetY: 6),
              ),
              hoverColor: Colors.white.withValues(alpha: 0.055),
              // Desktop rows: an instant press fill instead of the touch
              // ripple, which animates exactly while the song change re-seeds
              // the theme and read as laggy.
              splashFactory: NoSplash.splashFactory,
              highlightColor: Colors.white.withValues(alpha: 0.06),
              child: Ink(
                decoration: PearRowLook.body(context, current: widget.isCurrent),
                child: SizedBox(
                  height: PearRow.content,
                  child: Stack(
                    alignment: Alignment.centerLeft,
                    children: [
                      PearRowLook.accentBar(context, current: widget.isCurrent),
                      Padding(
                        padding: const EdgeInsets.only(left: PearRowLook.contentInset, right: 8),
                        child: LayoutBuilder(
                          builder: (context, constraints) {
                            // Wide rows (desktop) move the meta line into a
                            // right-aligned column so the row reads like a table.
                            final wideRow = constraints.maxWidth >= 900;
                            final sourceName = widget.result.displaySource;
                            final isExt = widget.result.isExternalSource;
                            final durationPart = widget.result.duration != null
                                ? ' · ${widget.result.durationFormatted}'
                                : '';
                            final onlineMeta =
                                '$sourceName · ${widget.result.author}$durationPart';
                            final sourceIconColor = isExt
                                ? theme.colorScheme.primary
                                : theme.colorScheme.tertiary;
                            return Row(
                              crossAxisAlignment: CrossAxisAlignment.center,
                              children: [
                                _artwork(theme),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Row(
                                        children: [
                                          if (widget.result.isLive) ...const [
                                            LiveBadge(),
                                            SizedBox(width: 8),
                                          ],
                                          Expanded(
                                            child: Text(
                                              widget.result.title,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: theme.textTheme.titleMedium
                                                  ?.copyWith(
                                                    fontSize: 15,
                                                    height: 1.25,
                                                    fontWeight: FontWeight.w600,
                                                    color: widget.isCurrent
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
                                      const SizedBox(height: 3),
                                      if (!wideRow)
                                        Row(
                                          children: [
                                            Icon(
                                              isExt
                                                  ? Icons.hub_outlined
                                                  : Icons.sensors_rounded,
                                              size: 13,
                                              color: sourceIconColor,
                                            ),
                                            const SizedBox(width: 4),
                                            Expanded(
                                              child: Text(
                                                onlineMeta,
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
                                    width: 184,
                                    child: Row(
                                      mainAxisAlignment: MainAxisAlignment.end,
                                      children: [
                                        Icon(
                                          isExt
                                              ? Icons.hub_outlined
                                              : Icons.sensors_rounded,
                                          size: 13,
                                          color: sourceIconColor,
                                        ),
                                        const SizedBox(width: 4),
                                        Flexible(
                                          child: Text(
                                            onlineMeta,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: theme.textTheme.bodySmall
                                                ?.copyWith(
                                                  fontSize: 12.5,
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
                                    child: isFav
                                        ? TactileIconButton(
                                            icon: const Icon(
                                              Icons.favorite,
                                              size: 19,
                                            ),
                                            color: theme.colorScheme.primary,
                                            tooltip: 'Favorite',
                                            onPressed: () =>
                                                controller.toggleFavorite(
                                                  'stream_${widget.result.videoId}',
                                                  song: widget.result.toSong(),
                                                ),
                                          )
                                        : null,
                                  ),
                                  SizedBox(
                                    width: 22,
                                    child: widget.isCurrent
                                        ? Icon(
                                            Icons.graphic_eq_rounded,
                                            size: 18,
                                            color: theme.colorScheme.primary,
                                          )
                                        : null,
                                  ),
                                ],
                                if (_isDownloading) ...[
                                  Padding(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 4,
                                    ),
                                    child: SizedBox(
                                      width: 16,
                                      height: 16,
                                      child: CircularProgressIndicator(
                                        value: _downloadProgress,
                                        strokeWidth: 2,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 4),
                                ],
                                if (!wideRow && isFav) ...[
                                  TactileIconButton(
                                    icon: const Icon(Icons.favorite, size: 19),
                                    color: theme.colorScheme.primary,
                                    tooltip: 'Favorite',
                                    onPressed: () => controller.toggleFavorite(
                                      'stream_${widget.result.videoId}',
                                      song: widget.result.toSong(),
                                    ),
                                  ),
                                ],
                                if (!wideRow && widget.isCurrent) ...[
                                  Icon(
                                    Icons.graphic_eq_rounded,
                                    size: 18,
                                    color: theme.colorScheme.primary,
                                  ),
                                  const SizedBox(width: 4),
                                ],
                                Builder(
                                  builder: (menuContext) => TactileIconButton(
                                    icon: const Icon(Icons.more_vert, size: 20),
                                    color: theme.colorScheme.onSurfaceVariant
                                        .withValues(alpha: 0.75),
                                    tooltip: 'Song options',
                                    onPressed: () => _showOptions(
                                      context,
                                      controller,
                                      anchor: popupAnchorBelowRight(menuContext),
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
      )),
    );
  }
}
