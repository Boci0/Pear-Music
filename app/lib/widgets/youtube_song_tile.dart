import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../controllers/app_controller.dart';
import '../controllers/music_downloads.dart';
import '../services/youtube_service.dart';
import 'download_progress.dart';
import 'player/player_preview.dart';
import '../services/stream_cache_manager.dart';
import '../services/video_service.dart';
import '../services/youtube_search_service.dart';
import '../theme/glass.dart';
import '../theme/tokens.dart';
import 'live_badge.dart';
import 'pear_network_artwork.dart';
import 'record_print.dart';
import 'song_options.dart';
import 'pear_popup.dart';
import 'tactile_button.dart';

/// A list tile representing a YouTube search result with instant streaming playback
/// and optional background download to library.
class YouTubeSongTile extends StatefulWidget {
  final YouTubeSearchResult result;
  final List<YouTubeSearchResult>? allResults;
  final bool isCurrent;
  final bool featured;

  /// Playing this tile starts a radio from its song instead of queueing
  /// [allResults].
  final bool radioOnPlay;

  const YouTubeSongTile({
    super.key,
    required this.result,
    this.allResults,
    this.isCurrent = false,
    this.featured = false,
    this.radioOnPlay = false,
  });

  @override
  State<YouTubeSongTile> createState() => _YouTubeSongTileState();
}

class _YouTubeSongTileState extends State<YouTubeSongTile> {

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

  Future<void> _showContextMenu(BuildContext context, Offset position) =>
      _showOptions(
        context,
        context.read<AppController>(),
        anchor: position,
        atPointer: true,
      );

  Future<void> _showOptions(
    BuildContext context,
    AppController controller, {
    Offset? anchor,
    bool atPointer = false,
  }) async {
    _hoverTimer?.cancel();
    final result = widget.result;
    final song = result.toSong();
    final selected = await showSongOptions(
      context,
      song,
      result: result,
      downloading: controller.downloads.forSong(song.id) != null,
      anchor: anchor,
      atPointer: atPointer,
    );
    if (!mounted ||
        !context.mounted ||
        widget.result.videoId != result.videoId ||
        selected == null) {
      return;
    }
    switch (selected) {
      case SongOption.info ||
          SongOption.radio ||
          SongOption.save ||
          SongOption.playlist ||
          SongOption.remove:
        return;
      case SongOption.stream:
        _streamAndPlay(context, controller);
      case SongOption.next:
        controller.playNext(song);
      case SongOption.queue:
        controller.addToQueue(song);
      case SongOption.audio:
        _downloadToLibrary(context, controller);
      case SongOption.video:
        _downloadToLibrary(
          context,
          controller,
          videoHeight: _videoHeight(controller),
        );
      case SongOption.favorite:
        await controller.toggleFavorite(song.id, song: song);
      case SongOption.copy:
        await Clipboard.setData(ClipboardData(text: result.title));
        if (context.mounted) {
          ScaffoldMessenger.of(context).hideCurrentSnackBar();
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text('Copied "${result.title}" to clipboard'),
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
    final result = widget.result;
    final song = result.toSong();
    if (PlayerPreview.of(context) != null) {
      await showDownloadProgress(context, controller,
          sampleDownload(song, videoHeight: videoHeight, title: result.title));
      return;
    }
    if (controller.downloads.forSong(song.id) != null) return;
    final messenger = ScaffoldMessenger.of(context);
    final scheme = Theme.of(context).colorScheme;
    final host = Navigator.of(context).context;
    final job = MusicDownload(song, title: result.title,
        videoHeight: videoHeight, cancelToken: DownloadCancellation());
    controller.downloads.start(job);
    messenger.showSnackBar(
      SnackBar(
        behavior: SnackBarBehavior.floating,
        content: Text('Downloading "${result.title}"', maxLines: 2,
            overflow: TextOverflow.ellipsis),
        action: SnackBarAction(label: 'View', onPressed: () {
          if (host.mounted) showDownloadProgress(host, controller, job);
        }),
        duration: const Duration(seconds: 3),
      ),
    );

    final res = await controller.downloadAndGetYouTubeSong(
      result,
      videoHeight: videoHeight,
      cancel: job.cancelToken,
      onProgress: job.update,
    ).onError((Object error, StackTrace _) =>
        (song: null, error: 'Could not download this track.'));
    controller.downloads.finish(job, error: res.error);
    if (!messenger.mounted || job.cancelling) return;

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

  double get _cover => widget.featured ? 72 : PearRow.cover;

  Widget _artwork() {
    final thumb = widget.result.thumbnailUrl;
    return ClipRRect(
      borderRadius: BorderRadius.circular(PearGlassTokens.r(10)),
      child: PearNetworkArtwork(
        key: ValueKey('yt_thumb_${widget.result.videoId}'),
        url: thumb,
        videoId: widget.result.videoId,
        width: _cover,
        height: _cover,
        cacheWidth: widget.featured ? 144 : 88,
        placeholder: _placeholder(),
      ),
    );
  }

  Widget _placeholder() => RecordPrint(
    'stream_${widget.result.videoId}', size: _cover, radius: 0,
  );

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
                decoration: widget.featured
                    ? BoxDecoration(
                        borderRadius: BorderRadius.circular(PearRowLook.radius()),
                        gradient: LinearGradient(colors: [
                          widget.isCurrent ? theme.colorScheme.primary.withValues(alpha: .18) : PearSection.explore.highlight,
                          PearSection.explore.panel,
                        ]),
                      )
                    : PearRowLook.body(context, current: widget.isCurrent),
                child: SizedBox(
                  height: widget.featured ? 100 : PearRow.content,
                  child: Stack(
                    alignment: Alignment.centerLeft,
                    children: [
                      if (!widget.featured) PearRowLook.accentBar(context, current: widget.isCurrent),
                      Padding(
                        padding: const EdgeInsets.only(left: PearRowLook.contentInset, right: 8),
                        child: LayoutBuilder(
                          builder: (context, constraints) {
                            // Wide rows (desktop) move the meta line into a
                            // right-aligned column so the row reads like a table.
                            final wideRow = !widget.featured && constraints.maxWidth >= 900;
                            final separateTime = !wideRow && constraints.maxWidth >= 400 && widget.result.duration != null && !widget.result.isLive;
                            final sourceName = widget.result.displaySource;
                            final isExt = widget.result.isExternalSource;
                            final onlineMeta = [
                              if (widget.result.author.isNotEmpty) widget.result.author,
                              if (widget.result.duration != null && !separateTime && !widget.result.isLive) widget.result.durationFormatted,
                              sourceName,
                            ].join(' · ');
                            final sourceIconColor = isExt
                                ? theme.colorScheme.primary
                                : theme.colorScheme.tertiary;
                            return Row(
                              crossAxisAlignment: CrossAxisAlignment.center,
                              children: [
                                _artwork(),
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
                                              maxLines: widget.featured ? 2 : 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: theme.textTheme.titleMedium
                                                  ?.copyWith(
                                                    fontSize: widget.featured ? 18 : 15,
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
                                if (separateTime)
                                  Padding(
                                    padding: const EdgeInsets.only(right: 8),
                                    child: Text(widget.result.durationFormatted,
                                      style: const TextStyle(color: Colors.white70, fontSize: 13, fontFeatures: [FontFeature.tabularFigures()])),
                                  ),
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
                                DownloadIndicator(controller, 'stream_${widget.result.videoId}'),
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
