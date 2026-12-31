import 'package:flutter/material.dart';

import '../controllers/app_controller.dart';
import '../controllers/music_downloads.dart';
import '../models/song.dart';
import '../services/youtube_service.dart';
import 'player/playback_tool.dart';
import 'player/player_preview.dart';
import 'playlist_artwork.dart';

const downloadMint = Color(0xff6af2c5);

MusicDownload sampleDownload(Song song, {int? videoHeight, String? title}) =>
    MusicDownload(
        song,
        title: title,
        videoHeight: videoHeight,
        cancelToken: DownloadCancellation(),
      )
      ..update(5242880, 8388608)
      ..speed = 1572864;

String _size(num n) {
  if (n < 1024) return '${n.round()} B';
  if (n < 1048576) return '${(n / 1024).round()} KB';
  return '${(n / 1048576).toStringAsFixed(1)} MB';
}

String _label(MusicDownload job) {
  if (job.finished) {
    return job.error == null
        ? 'Saved to library'
        : job.cancelling
        ? 'Cancelled'
        : 'Download failed';
  }
  if (job.cancelling) return 'Cancelling…';
  if (job.fraction == 1) return 'Finishing…';
  if (job.fraction == null) {
    return job.received > 0 ? 'Downloading' : 'Preparing…';
  }
  return '${(job.fraction! * 100).floor()}%';
}

Future<void> showDownloadProgress(
  BuildContext context,
  AppController controller,
  MusicDownload job,
) {
  final preview = PlayerPreview.of(context) != null;
  return showPlaybackTool(
    context,
    width: 456,
    child: Builder(
      builder: (ctx) => Stack(
        children: [
          Positioned.fill(
            child: ColoredBox(
              color: const Color(0xff10141b),
              child: ToolDots(controller.player),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(22, 14, 22, 22),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        job.videoHeight == null
                            ? 'Audio download'
                            : 'Video download · ${job.videoHeight}p',
                        style: const TextStyle(
                          color: Colors.white,
                          fontWeight: FontWeight.w600,
                          fontSize: 18,
                        ),
                      ),
                    ),
                    const ToolClose(),
                  ],
                ),
                const SizedBox(height: 16),
                ListenableBuilder(
                  listenable: job,
                  child: ClipOval(
                    child: PlaylistArtwork(
                      firstSong: job.song,
                      size: 92,
                      radius: 0,
                    ),
                  ),
                  builder: (context, cover) {
                    final value = job.finished && job.error == null
                        ? 1.0
                        : job.fraction;
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Row(
                          children: [
                            SizedBox.square(
                              dimension: 112,
                              child: Stack(
                                alignment: Alignment.center,
                                children: [
                                  Positioned.fill(
                                    child: CircularProgressIndicator(
                                      strokeWidth: 5,
                                      strokeCap: StrokeCap.round,
                                      value: job.finished ? value ?? 0 : value,
                                      color: downloadMint,
                                      backgroundColor: Colors.white12,
                                      semanticsLabel: 'Download progress',
                                    ),
                                  ),
                                  cover!,
                                ],
                              ),
                            ),
                            const SizedBox(width: 22),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    _label(job),
                                    style: TextStyle(
                                      fontSize:
                                          !job.finished &&
                                              !job.cancelling &&
                                              value != null &&
                                              value < 1
                                          ? 44
                                          : 20,
                                      height: 1.1,
                                      letterSpacing: -.8,
                                      color: downloadMint,
                                      fontWeight: FontWeight.w700,
                                      fontFeatures: const [
                                        FontFeature.tabularFigures(),
                                      ],
                                    ),
                                  ),
                                  if (job.received > 0) ...[
                                    const SizedBox(height: 7),
                                    Text(
                                      [
                                        _size(job.received),
                                        if (job.total > 0) _size(job.total),
                                      ].join(' of '),
                                      style: const TextStyle(
                                        color: Colors.white,
                                        fontSize: 14,
                                      ),
                                    ),
                                    if (job.speed > 0 &&
                                        !job.finished &&
                                        !job.cancelling &&
                                        value != 1)
                                      Text(
                                        '${_size(job.speed)}/s',
                                        style: const TextStyle(
                                          color: Colors.white70,
                                          fontSize: 14,
                                        ),
                                      ),
                                  ],
                                ],
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 24),
                        Text(
                          job.title,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 22,
                            fontWeight: FontWeight.w700,
                            color: Colors.white,
                            letterSpacing: -.5,
                          ),
                        ),
                        if (job.song.artist?.isNotEmpty == true)
                          Text(
                            job.song.artist!,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Colors.white70,
                              fontSize: 15,
                            ),
                          ),
                        if (job.error != null && !job.cancelling)
                          Padding(
                            padding: const EdgeInsets.only(top: 10),
                            child: Text(
                              job.error!,
                              style: const TextStyle(color: Color(0xffffaea8)),
                            ),
                          ),
                        const SizedBox(height: 24),
                        OverflowBar(
                          alignment: MainAxisAlignment.spaceBetween,
                          overflowSpacing: 8,
                          children: [
                            if (!job.finished && job.cancelToken != null)
                              TextButton(
                                onPressed: job.cancelling
                                    ? null
                                    : preview
                                    ? () => Navigator.pop(ctx)
                                    : job.cancel,
                                style: TextButton.styleFrom(
                                  foregroundColor: const Color(0xffffafa5),
                                ),
                                child: const Text('Cancel'),
                              ),
                            FilledButton(
                              onPressed: () => Navigator.pop(ctx),
                              style: FilledButton.styleFrom(
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(12),
                                ),
                                minimumSize: const Size(116, 48),
                                backgroundColor: downloadMint,
                                foregroundColor: const Color(0xff0c2825),
                              ),
                              child: Text(
                                job.finished ? 'Done' : 'Keep browsing',
                              ),
                            ),
                          ],
                        ),
                      ],
                    );
                  },
                ),
              ],
            ),
          ),
        ],
      ),
    ),
  );
}

/// This is the only part of a search row that listens to live byte counts.
class DownloadIndicator extends StatelessWidget {
  const DownloadIndicator(this.controller, this.songId, {super.key});
  final AppController controller;
  final String songId;
  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: controller.downloads,
    builder: (context, _) {
      final job = controller.downloads.forSong(songId);
      if (job == null) return const SizedBox.shrink();
      return ListenableBuilder(
        listenable: job,
        builder: (context, _) => IconButton(
          tooltip: 'Download progress',
          onPressed: () => showDownloadProgress(context, controller, job),
          icon: SizedBox.square(
            dimension: 28,
            child: Stack(
              alignment: Alignment.center,
              children: [
                Positioned.fill(
                  child: CircularProgressIndicator(
                    strokeWidth: 2.5,
                    value: job.fraction,
                    color: downloadMint,
                    backgroundColor: Colors.white12,
                  ),
                ),
                const Icon(
                  Icons.arrow_downward_rounded,
                  color: downloadMint,
                  size: 16,
                ),
              ],
            ),
          ),
        ),
      );
    },
  );
}

class ActiveDownload extends StatelessWidget {
  const ActiveDownload(this.controller, this.job, {super.key});
  final AppController controller;
  final MusicDownload job;
  @override
  Widget build(BuildContext context) => InkWell(
    onTap: () => showDownloadProgress(context, controller, job),
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 10),
      child: Row(
        children: [
          PlaylistArtwork(firstSong: job.song, size: 42),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  job.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                    color: Colors.white,
                  ),
                ),
                const SizedBox(height: 6),
                ListenableBuilder(
                  listenable: job,
                  builder: (context, _) => Row(
                    children: [
                      Expanded(
                        child: LinearProgressIndicator(
                          value: job.fraction,
                          color: downloadMint,
                          backgroundColor: Colors.white12,
                        ),
                      ),
                      const SizedBox(width: 12),
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 102),
                        child: Text(
                          _label(job),
                          style: const TextStyle(
                            color: downloadMint,
                            fontSize: 13,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 10),
          const Icon(Icons.chevron_right_rounded, color: Colors.white54),
        ],
      ),
    ),
  );
}
