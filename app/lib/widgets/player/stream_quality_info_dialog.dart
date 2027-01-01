import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';

import '../../models/song.dart';
import '../../services/external_source_service.dart';
import '../../services/player_service.dart';
import '../../services/artwork_palette.dart';
import '../../services/recommendation_service.dart';
import '../../services/stream_cache_manager.dart';
import '../playlist_artwork.dart';
import 'player_preview.dart';
import 'playback_tool.dart';
import '../tactile_button.dart';

/// Top bar button displaying a simple info icon next to the sleep timer.
class StreamQualityInfoButton extends StatelessWidget {
  const StreamQualityInfoButton({super.key, required this.player});

  final PlayerService player;

  @override
  Widget build(BuildContext context) {
    return TactileIconButton(
      tooltip: 'Track Info',
      icon: const Icon(Icons.info_outline_rounded),
      onPressed: () => StreamQualityInfoDialog.show(context),
    );
  }
}

class StreamQualityInfoDialog extends StatelessWidget {
  const StreamQualityInfoDialog({super.key});

  static Future<void> show(BuildContext context) => showPlaybackTool(
    context,
    width: 740,
    child: const StreamQualityInfoDialog(),
  );

  @override
  Widget build(BuildContext context) {
    final player = context.read<PlayerService>();
    final song = context.select<PlayerService, Song?>((p) => p.currentSong);
    if (song == null) {
      return const Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          _Heading(),
          Padding(
            padding: EdgeInsets.fromLTRB(24, 20, 24, 44),
            child: Text(
              'No track currently loaded.',
              style: TextStyle(color: Colors.white70),
            ),
          ),
        ],
      );
    }
    // The player publishes the next title before its decoder opens. Never
    // attach the previous file to that new title during the handoff.
    final opening = context.select<PlayerService, bool>(
      (p) => p.lastTrackLoadMs < 0 || p.isLoadingTrack,
    );
    final loaded = context.select<PlayerService, String?>(
      (p) => p.currentLoadedFile?.path,
    );
    final stream = song.sourceDeviceId == 'stream';
    final live =
        song.isLive ||
        (stream &&
            !opening &&
            context.select<PlayerService, bool>((p) => p.isLive));
    final path =
        (!opening && !live ? loaded : null) ??
        (stream || !player.library.hasSongFile(song)
            ? null
            : player.library.songFile(song).path);
    return _TrackDetails(
      key: ValueKey((song.id, path, opening, live)),
      song: song,
      path: path,
      opening: opening,
      live: live,
    );
  }
}

class _Heading extends StatelessWidget {
  const _Heading();
  @override
  Widget build(BuildContext context) => const Padding(
    padding: EdgeInsets.fromLTRB(22, 10, 8, 4),
    child: Row(
      children: [
        Expanded(
          child: Text(
            'Track info',
            style: TextStyle(
              color: Colors.white,
              fontSize: 21,
              letterSpacing: -.5,
              fontWeight: FontWeight.w700,
            ),
          ),
        ),
        ToolClose(),
      ],
    ),
  );
}

class _TrackDetails extends StatefulWidget {
  const _TrackDetails({
    super.key,
    required this.song,
    required this.path,
    required this.opening,
    required this.live,
  });
  final Song song;
  final String? path;
  final bool opening;
  final bool live;
  @override
  State<_TrackDetails> createState() => _TrackDetailsState();
}

class _TrackDetailsState extends State<_TrackDetails> {
  String? diskPath;
  int? diskSize;
  bool expanded = false;

  @override
  void initState() {
    super.initState();
    _inspect();
  }

  // Keep asynchronous inspection local to the open track. Switching songs
  // disposes this state, and late results cannot modify the playback engine.
  Future<void> _inspect() async {
    final path = widget.path;
    if (path != null) {
      final stat = await File(path).stat();
      if (!mounted) return;
      if (stat.type == FileSystemEntityType.file) {
        setState(() {
          diskPath = path;
          diskSize = stat.size;
        });
        return;
      }
    }
    if (widget.live ||
        widget.opening ||
        widget.song.sourceDeviceId != 'stream') {
      return;
    }
    final id = widget.song.id;
    final cached = await StreamCacheManager.inspectTrackCache(
      RecommendationService.extractVideoId(id) ??
          id.replaceFirst('stream_', ''),
    );
    if (mounted && cached.isCached) {
      setState(() {
        diskPath = cached.filePath;
        diskSize = cached.fileSize;
      });
    }
  }

  String _formatBytes(int bytes) {
    if (bytes <= 0) return '0 B';
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
  }

  String _formatDuration(Duration d) {
    final seconds = (d.inSeconds % 60).toString().padLeft(2, '0');
    final hours = d.inHours;
    if (hours > 0) {
      final minutes = (d.inMinutes % 60).toString().padLeft(2, '0');
      return '$hours:$minutes:$seconds';
    }
    return '${d.inMinutes}:$seconds';
  }

  String _formatAudioCodecAndContainer(String? format, String? path) {
    final ext =
        (format ??
                (path != null ? p.extension(path).replaceFirst('.', '') : ''))
            .toLowerCase();
    switch (ext) {
      case 'webm':
        return 'Opus (WebM container)';
      case 'm4a':
        return 'AAC (M4A container)';
      case 'opus':
        return 'Opus (Ogg container)';
      case 'mp3':
        return 'MP3';
      case 'flac':
        return 'FLAC (Lossless)';
      case 'ogg':
        return 'Ogg Vorbis / Opus';
      case 'wav':
        return 'WAV (PCM)';
      default:
        return ext.isNotEmpty ? ext.toUpperCase() : 'Unknown';
    }
  }

  Future<void> _openFileLocation(String filePath) async {
    try {
      if (Platform.isWindows) {
        await Process.run('explorer.exe', ['/select,', filePath]);
      } else if (Platform.isMacOS) {
        await Process.run('open', ['-R', filePath]);
      } else if (Platform.isLinux) {
        final dir = File(filePath).parent.path;
        await Process.run('xdg-open', [dir]);
      }
    } catch (_) {}
  }

  Future<void> _copyToClipboard(
    BuildContext context,
    String text,
    bool id,
  ) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            id ? 'Track ID copied to clipboard' : 'Path copied to clipboard',
          ),
          duration: const Duration(seconds: 2),
          behavior: SnackBarBehavior.floating,
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final player = context.read<PlayerService>();
    final song = widget.song;
    final stream = song.sourceDeviceId == 'stream';
    final preview = PlayerPreview.of(context) != null;
    final path = diskPath ?? widget.path;
    final meta = context
        .select<
          PlayerService,
          (int?, String?, Duration?, StreamRouteType, int)
        >(
          (p) => (
            p.currentLoadedFileSize,
            p.currentLoadedFormat,
            p.duration,
            p.currentRouteType,
            p.lastTrackLoadMs,
          ),
        );
    final (loadedSize, loadedFormat, trackDuration, route, latency) = meta;
    final duration = widget.opening ? null : trackDuration;
    final time = widget.live
        ? 'Live'
        : duration != null && duration > Duration.zero
        ? _formatDuration(duration)
        : song.durationLabel ?? 'Unknown';
    // Gallery files are one-byte placeholders. Use the copied library index.
    final bytes = widget.live
        ? 0
        : (preview
              ? song.size
              : (widget.opening ? null : loadedSize) ?? diskSize ?? song.size);
    final format =
        (widget.opening ? null : loadedFormat) ??
        (path == null ? '' : p.extension(path).replaceFirst('.', ''));
    final codec = _formatAudioCodecAndContainer(format, path);
    final source = stream
        ? ExternalSourceService.sourceLabelForId(song.id)
        : 'Local library';
    final external = ExternalSourceService.isExternalId(song.id);
    final accent = ArtworkPalette.readableAccent(
      ArtworkPalette.dominantSync(
        song,
        fallbackColor: Theme.of(context).colorScheme.primary,
      ),
    );
    final desktop = switch (Theme.of(context).platform) {
      TargetPlatform.windows ||
      TargetPlatform.macOS ||
      TargetPlatform.linux => true,
      _ => false,
    };
    final canOpen =
        desktop &&
        diskPath != null &&
        (Platform.isWindows || Platform.isMacOS || Platform.isLinux);
    final folder = path == null ? null : p.dirname(path);
    final routeText = widget.opening
        ? 'Connecting'
        : switch (route) {
            StreamRouteType.cached => 'Disk or memory cache',
            StreamRouteType.direct => 'Direct stream',
            StreamRouteType.fallback => 'Fallback stream',
            StreamRouteType.local => 'Local library',
          };
    final engine = route == StreamRouteType.fallback
        ? (external ? 'yt-dlp external resolver' : 'yt-dlp resolver')
        : external
        ? 'Fast $source resolver'
        : 'Fast stream / yt-dlp resolver';
    return LayoutBuilder(
      builder: (context, box) {
        final wide = box.maxWidth >= 620;
        final coverSize = wide
            ? 184.0
            : box.maxWidth < 360
            ? 84.0
            : 104.0;
        final sleeve = _Sleeve(song, coverSize, accent);
        final name = Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              song.titleOnly,
              style: TextStyle(
                fontSize: wide ? 25 : 22,
                color: Colors.white,
                fontWeight: FontWeight.bold,
                letterSpacing: -.6,
                height: 1.15,
              ),
            ),
            if (song.artist?.isNotEmpty ?? false) ...[
              const SizedBox(height: 6),
              Text(
                song.artist!,
                style: TextStyle(
                  fontSize: 16,
                  color: accent,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ],
          ],
        );
        final art = Stack(
          children: [
            Positioned.fill(child: ToolDots(player)),
            Padding(
              padding: wide
                  ? const EdgeInsets.fromLTRB(28, 32, 20, 32)
                  : const EdgeInsets.fromLTRB(22, 8, 22, 24),
              child: wide
                  ? Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [sleeve, const SizedBox(height: 22), name],
                    )
                  : Row(
                      children: [
                        sleeve,
                        const SizedBox(width: 18),
                        Expanded(child: name),
                      ],
                    ),
            ),
          ],
        );
        final facts = Padding(
          padding: const EdgeInsets.fromLTRB(22, 6, 22, 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _metric('Duration', time),
                  _metric(
                    'Format',
                    format.isEmpty ? 'Unknown' : format.toUpperCase(),
                  ),
                  if (bytes > 0)
                    _metric('File size', _formatBytes(bytes))
                  else if (stream)
                    _metric(
                      'Load time',
                      widget.opening ? 'Loading' : '$latency ms',
                    ),
                ],
              ),
              const SizedBox(height: 22),
              _row('Source', source),
              if (format.isNotEmpty && codec != format.toUpperCase())
                _row('Audio', codec),
              if (!stream)
                _row(
                  'Added',
                  MaterialLocalizations.of(
                    context,
                  ).formatShortDate(song.addedAt.toLocal()),
                ),
              if (stream) ...[
                _row('Route', routeText),
                if (!widget.opening && route != StreamRouteType.local)
                  _row('Engine', engine),
                if (bytes > 0)
                  _row('Load time', widget.opening ? 'Loading' : '$latency ms'),
              ],
              if (path != null) _row('File name', p.basename(path)),
              if (folder != null)
                _row('Location', folder, collapsible: true)
              else if (stream)
                _row(
                  'Location',
                  widget.live ? 'Live stream' : 'Streaming memory buffer',
                ),
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                children: [
                  TextButton.icon(
                    style: TextButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 4),
                    ),
                    onPressed: () => _copyToClipboard(
                      context,
                      path ?? song.id,
                      path == null,
                    ),
                    icon: const Icon(Icons.content_copy_rounded, size: 17),
                    label: Text(path == null ? 'Copy track ID' : 'Copy path'),
                  ),
                  if (canOpen)
                    TextButton.icon(
                      onPressed: () => _openFileLocation(diskPath!),
                      icon: const Icon(Icons.folder_open_rounded, size: 19),
                      label: const Text('Open location'),
                    ),
                ],
              ),
            ],
          ),
        );
        return wide
          ? Row(
              children: [
                SizedBox(width: 292, child: art),
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [const _Heading(), facts],
                  ),
                ),
              ],
            )
          : Column(
              mainAxisSize: MainAxisSize.min,
              children: [const _Heading(), art, facts],
            );
      },
    );
  }

  Widget _metric(String label, String value) => Expanded(
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(label, style: _label),
        const SizedBox(height: 4),
        FittedBox(
          fit: BoxFit.scaleDown,
          child: Text(
            value,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 20,
              fontWeight: FontWeight.w600,
              letterSpacing: -.4,
              fontFeatures: [FontFeature.tabularFigures()],
            ),
          ),
        ),
      ],
    ),
  );

  static const _label = TextStyle(color: Color(0xffa7b1bc), fontSize: 13);
  Widget _row(String label, String value, {bool collapsible = false}) {
    final text = Text(
      collapsible && !expanded ? p.basename(value) : value,
      style: const TextStyle(
        color: Color(0xffeef1f4),
        fontSize: 14,
        height: 1.4,
      ),
      maxLines: collapsible && !expanded ? 1 : null,
      overflow: collapsible && !expanded ? TextOverflow.ellipsis : null,
    );
    final row = Padding(
      padding: EdgeInsets.symmetric(vertical: collapsible ? 13 : 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(width: 88, child: Text(label, style: _label)),
          Expanded(child: text),
          if (collapsible)
            Icon(
              expanded ? Icons.expand_less_rounded : Icons.expand_more_rounded,
              size: 19,
              color: Colors.white70,
            ),
        ],
      ),
    );
    return collapsible
        ? Semantics(
            expanded: expanded,
            button: true,
            child: InkWell(
              key: const ValueKey('track_info_location'),
              onTap: () => setState(() => expanded = !expanded),
              child: row,
            ),
          )
        : row;
  }
}

class _Sleeve extends StatelessWidget {
  const _Sleeve(this.song, this.size, this.accent);
  final Song song;
  final double size;
  final Color accent;
  @override
  Widget build(BuildContext context) => RepaintBoundary(
    child: SizedBox(
      width: size * 1.32,
      height: size,
      child: Stack(
        alignment: Alignment.centerRight,
        children: [
          CustomPaint(size: Size.square(size * .96), painter: _Record(accent)),
          Align(
            alignment: Alignment.centerLeft,
            child: DecoratedBox(
              decoration: const BoxDecoration(
                boxShadow: [
                  BoxShadow(
                    color: Colors.black45,
                    offset: Offset(4, 6),
                    blurRadius: 14,
                  ),
                ],
              ),
              child: PlaylistArtwork(
                key: ValueKey(song.id),
                firstSong: song,
                size: size,
                radius: 6,
              ),
            ),
          ),
        ],
      ),
    ),
  );
}

class _Record extends CustomPainter {
  const _Record(this.accent);
  final Color accent;
  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    final radius = size.width / 2;
    final paint = Paint()
      ..shader = const SweepGradient(
        colors: [
          Color(0xff0c0d12),
          Color(0xff434750),
          Color(0xff0b0d10),
          Color(0xff0b0d10),
          Color(0xff545661),
          Color(0xff0c0d12),
        ],
        stops: [0, .12, .22, .78, .88, 1],
      ).createShader(Offset.zero & size);
    canvas.drawCircle(center, radius, paint);
    paint
      ..shader = null
      ..style = PaintingStyle.stroke
      ..strokeWidth = .65
      ..color = Colors.white12;
    for (double r = radius * .4; r < radius; r += 3) {
      canvas.drawCircle(center, r, paint);
    }
    paint
      ..style = PaintingStyle.fill
      ..color = accent;
    canvas.drawCircle(center, radius * .36, paint);
  }

  @override
  bool shouldRepaint(_Record old) => old.accent != accent;
}
