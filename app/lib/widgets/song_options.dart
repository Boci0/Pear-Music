import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../controllers/app_controller.dart';
import '../models/song.dart';
import '../services/artwork_palette.dart';
import '../services/external_source_service.dart';
import '../services/video_service.dart';
import '../services/youtube_search_service.dart';
import 'action_panel.dart';
import 'player/playback_tool.dart';
import 'playlist_artwork.dart';

enum SongOption {
  next('Play next', Icons.playlist_play_rounded),
  queue('Add to queue', Icons.queue_music_rounded),
  radio('Start Radio', Icons.sensors_rounded),
  stream('Stream now', Icons.play_arrow_rounded),
  favorite('Add to favorites', Icons.favorite_border_rounded),
  playlist('Add to playlist', Icons.playlist_add_rounded),
  save('Save to library', Icons.download_rounded),
  audio('Download audio', Icons.file_download_outlined),
  video('Download video', Icons.movie_outlined),
  info('Track info', Icons.info_outline_rounded),
  copy('Copy title', Icons.content_copy_rounded),
  remove('Remove from library', Icons.delete_outline_rounded);

  const SongOption(this.label, this.icon);
  final String label;
  final IconData icon;
}

/// Search results offer direct playback and downloads. A stream already in
/// the library or queue uses the song actions, including Save to library.
Future<SongOption?> showSongOptions(
  BuildContext context,
  Song song, {
  YouTubeSearchResult? result,
  bool downloading = false,
  Offset? anchor,
  bool atPointer = false,
  bool includeTrackInfo = false,
}) {
  final controller = context.read<AppController>();
  return showActionPanel<SongOption>(
    context,
    anchor: anchor,
    atPointer: atPointer,
    builder: (desktop) => _Options(
      controller: controller,
      song: song,
      result: result,
      desktop: desktop,
      downloading: downloading,
      includeTrackInfo: includeTrackInfo,
    ),
  );
}

class _Options extends StatelessWidget {
  const _Options({
    required this.controller,
    required this.song,
    required this.result,
    required this.desktop,
    required this.downloading,
    required this.includeTrackInfo,
  });
  final AppController controller;
  final Song song;
  final YouTubeSearchResult? result;
  final bool desktop;
  final bool downloading;
  final bool includeTrackInfo;

  @override
  Widget build(BuildContext context) {
    final search = result != null;
    final online = song.sourceDeviceId == 'stream';
    final liked = controller.isFavorite(song.id);
    final tint = search
        ? const Color(0xff83bbff)
        : ArtworkPalette.readableAccent(
            ArtworkPalette.dominantSync(
              song,
              fallbackColor: Theme.of(context).colorScheme.primary,
            ),
          );
    final accent = Theme.of(context).colorScheme.primary;
    final duration = result?.duration == null
        ? song.durationLabel
        : result!.durationFormatted;
    final origin = search
        ? result!.displaySource
        : online
        ? ExternalSourceService.sourceLabelForId(song.id)
        : song.extension.toUpperCase();
    final quick = [
      if (search) SongOption.stream,
      SongOption.next,
      SongOption.queue,
      if (!search) SongOption.radio,
    ];
    final videoHeight =
        search &&
            Theme.of(context).platform == TargetPlatform.windows &&
            VideoService.canImportVideoFiles &&
            ExternalSourceService.supportsVideo(result!.videoId)
        ? VideoService.pickHeight(
            setting: controller.identity.videoQuality,
            metered: false,
          )
        : null;
    final actions = [
      if (search) ...[
        SongOption.audio,
        if (videoHeight != null) SongOption.video,
      ] else ...[
        SongOption.playlist,
        if (online) SongOption.save,
      ],
      if (includeTrackInfo) SongOption.info,
      SongOption.copy,
      if (!online && !search) SongOption.remove,
    ];
    void pick(SongOption action) => Navigator.pop(context, action);
    Widget row(SongOption action) {
      final disabled =
          downloading &&
          (action == SongOption.audio || action == SongOption.video);
      final destructive = action == SongOption.remove;
      final primary = action == SongOption.stream;
      final ink = disabled
          ? Colors.white38
          : destructive
          ? const Color(0xffff969d)
          : primary
          ? accent
          : const Color(0xffedf0f4);
      return InkWell(
        key: ValueKey('option_${action.name}'),
        autofocus: desktop && action == quick.first,
        onTap: disabled ? null : () => pick(action),
        hoverColor: tint.withValues(alpha: .12),
        focusColor: tint.withValues(alpha: .18),
        child: Padding(
          padding: EdgeInsets.symmetric(
            horizontal: desktop ? 18 : 22,
            vertical: desktop ? 10 : 15,
          ),
          child: Row(
            children: [
              Icon(
                action.icon,
                size: desktop ? 20 : 23,
                color: destructive || primary || disabled
                    ? ink
                    : action == SongOption.audio || action == SongOption.video
                    ? tint
                    : const Color(0xffb5bfc8),
              ),
              SizedBox(width: desktop ? 13 : 16),
              Expanded(
                child: Text(
                  action.label,
                  style: TextStyle(
                    fontWeight: primary ? FontWeight.w700 : FontWeight.w500,
                    fontSize: desktop ? 14 : 16,
                    color: ink,
                  ),
                ),
              ),
              if (action == SongOption.video && videoHeight != null)
                Text(
                  '${videoHeight}p',
                  style: TextStyle(
                    color: disabled ? Colors.white38 : tint,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              if (action == SongOption.playlist)
                const Icon(
                  Icons.chevron_right_rounded,
                  color: Colors.white54,
                  size: 20,
                ),
            ],
          ),
        ),
      );
    }

    final size = desktop ? 60.0 : 76.0;
    final header = Stack(
      children: [
        Positioned.fill(child: ToolDots(controller.player)),
        Positioned.fill(
          child: IgnorePointer(
            child: CustomPaint(painter: _CoverLines(tint, search, size)),
          ),
        ),
        Padding(
          padding: EdgeInsets.fromLTRB(
            desktop ? 18 : 22,
            desktop ? 18 : 24,
            desktop ? 8 : 12,
            desktop ? 16 : 22,
          ),
          child: Row(
            children: [
              PlaylistArtwork(firstSong: song, size: size, radius: 9),
              const SizedBox(width: 16),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      result?.title ?? song.titleOnly,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: desktop ? 17 : 20,
                        fontWeight: FontWeight.w700,
                        letterSpacing: -.35,
                        height: 1.16,
                        color: Colors.white,
                      ),
                    ),
                    if (song.artist?.isNotEmpty ?? false)
                      Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: Text(
                          song.artist!,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: desktop ? 13 : 14,
                            color: const Color(0xffd3d9e3),
                          ),
                        ),
                      ),
                    const SizedBox(height: 5),
                    Text(
                      [
                        origin,
                        if (song.isLive) 'Live' else ?duration,
                      ].join('  ·  '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        color: tint,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ),
              IconButton(
                key: const ValueKey('option_favorite'),
                tooltip: liked ? 'Remove from favorites' : 'Add to favorites',
                icon: Icon(
                  liked
                      ? Icons.favorite_rounded
                      : Icons.favorite_border_rounded,
                  color: liked ? const Color(0xffff819a) : Colors.white70,
                ),
                onPressed: () => pick(SongOption.favorite),
              ),
            ],
          ),
        ),
      ],
    );
    return Material(
      key: const ValueKey('song_options_panel'),
      clipBehavior: Clip.antiAlias,
      elevation: desktop ? 16 : 0,
      shadowColor: Colors.black,
      color: const Color(0xff10151b),
      borderRadius: BorderRadius.vertical(
        top: Radius.circular(desktop ? 16 : 24),
        bottom: Radius.circular(desktop ? 16 : 0),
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
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                header,
                if (desktop)
                  for (final action in quick) row(action)
                else
                  Padding(
                    padding: const EdgeInsets.fromLTRB(8, 0, 8, 14),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        for (final action in quick)
                          Expanded(
                            child: InkWell(
                              key: ValueKey('option_${action.name}'),
                              onTap: () => pick(action),
                              borderRadius: BorderRadius.circular(12),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  vertical: 10,
                                ),
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(
                                      action.icon,
                                      size: 30,
                                      color: action == SongOption.stream
                                          ? accent
                                          : tint,
                                    ),
                                    const SizedBox(height: 6),
                                    Text(
                                      action.label,
                                      textAlign: TextAlign.center,
                                      style: TextStyle(
                                        fontSize: 13,
                                        fontWeight: FontWeight.w600,
                                        color: action == SongOption.stream
                                            ? accent
                                            : Colors.white,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                if (desktop) const SizedBox(height: 8),
                for (final action in actions) row(action),
                SizedBox(height: desktop ? 10 : 14),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Closely spaced record grooves for the library, wider ripples for streams.
class _CoverLines extends CustomPainter {
  const _CoverLines(this.tint, this.online, this.size);
  final Color tint;
  final bool online;
  final double size;
  @override
  void paint(Canvas canvas, Size bounds) {
    final center = Offset(size * .5 + 20, bounds.height * .5);
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = online ? 1.5 : .8;
    for (var i = 0; i < (online ? 4 : 10); i++) {
      paint.color = tint.withValues(alpha: .16 * (1 - i / (online ? 4 : 10)));
      canvas.drawCircle(center, size * .64 + i * (online ? 16.0 : 5.5), paint);
    }
  }

  @override
  bool shouldRepaint(_CoverLines old) =>
      old.tint != tint || old.online != online || old.size != size;
}
