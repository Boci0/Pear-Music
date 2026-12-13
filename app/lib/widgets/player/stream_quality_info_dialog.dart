import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';

import '../../models/song.dart';
import '../../services/external_source_service.dart';
import '../../services/player_service.dart';
import '../../theme/glass.dart';
import '../pear_popup.dart';
import '../pear_sheet.dart';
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

/// Read-only information pane displaying audio stream diagnostics, track file
/// metadata, cache details, and network policies.
class StreamQualityInfoDialog extends StatefulWidget {
  const StreamQualityInfoDialog({super.key, this.desktop = false});

  /// Desktop card look: all-corner radius and no sheet drag grip.
  final bool desktop;

  static Future<void> show(BuildContext context) {
    if (isDesktopPopupPlatform) {
      // The pane paints its own dark card, so the dialog surface stays out of
      // the way and the card gets all four corners rounded.
      return showPearPopup<void>(
        context: context,
        maxWidth: 560,
        maxHeightFactor: 0.82,
        barrierColor: Colors.black54,
        useDialogSurface: false,
        builder: (ctx) => const RepaintBoundary(
          child: StreamQualityInfoDialog(desktop: true),
        ),
      );
    }
    return showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      barrierColor: Colors.black54,
      builder: (ctx) => const RepaintBoundary(
        child: StreamQualityInfoDialog(),
      ),
    );
  }

  @override
  State<StreamQualityInfoDialog> createState() => _StreamQualityInfoDialogState();
}

class _StreamQualityInfoDialogState extends State<StreamQualityInfoDialog> {
  bool _canOpen = false;
  String? _lastCheckedPath;

  @override
  void initState() {
    super.initState();
    _initFileMetadata();
  }

  Future<void> _initFileMetadata() async {
    final player = context.read<PlayerService>();
    final file = await player.resolveCurrentLoadedFile();
    if (mounted && file != null) {
      _checkCanOpen(file.path);
      setState(() {});
    }
  }

  void _checkCanOpen(String? path) {
    if (path == _lastCheckedPath) return;
    _lastCheckedPath = path;
    if (path == null || path.isEmpty) {
      _canOpen = false;
      return;
    }
    _canOpen = (Platform.isWindows || Platform.isMacOS || Platform.isLinux) &&
        File(path).existsSync();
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
    final ext = (format ?? (path != null ? p.extension(path).replaceFirst('.', '') : '')).toLowerCase();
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

  Future<void> _copyToClipboard(BuildContext context, String text) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Path copied to clipboard'),
          duration: Duration(seconds: 2),
          behavior: SnackBarBehavior.floating,
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final player = context.read<PlayerService>();
    final currentSong = context.select<PlayerService, Song?>((p) => p.currentSong);
    final isStream = currentSong?.sourceDeviceId == 'stream';

    final loadedFile = context.select<PlayerService, File?>((p) => p.currentLoadedFile);
    final loadedSize = context.select<PlayerService, int?>((p) => p.currentLoadedFileSize);
    final loadedFormat = context.select<PlayerService, String?>((p) => p.currentLoadedFormat);

    final filePath = loadedFile?.path ??
        (currentSong != null && !isStream ? player.library.songFile(currentSong).path : null);
    final copyTarget = filePath ?? (currentSong?.id ?? '');
    _checkCanOpen(filePath);

    return RepaintBoundary(
      child: PearGlass(
        child: Material(
        type: MaterialType.transparency,
      child: SafeArea(
        top: false,
        child: Padding(
          padding: EdgeInsets.only(
            bottom: MediaQuery.viewInsetsOf(context).bottom +
                MediaQuery.paddingOf(context).bottom +
                12,
          ),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // Drag handle (phone sheet only; the desktop card has no grip)
                if (!widget.desktop)
                  Center(
                    child: Container(
                      margin: const EdgeInsets.only(top: 12, bottom: 8),
                      width: 38,
                      height: 4,
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: 0.22),
                        borderRadius: BorderRadius.circular(PearGlassTokens.r(2)),
                      ),
                    ),
                  ),

                // Header
                PearSheetTitle(
                  'Track info',
                  trailing: IconButton(
                    icon: const Icon(Icons.close_rounded, size: 20),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ),

                // Quick actions: Copy Path & Open Location
                if (copyTarget.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 4),
                    child: Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        OutlinedButton.icon(
                          style: OutlinedButton.styleFrom(
                            foregroundColor: Colors.white,
                            backgroundColor: Colors.white.withValues(alpha: 0.06),
                            side: BorderSide(
                              color: Colors.white.withValues(alpha: PearGlassTokens.edge),
                            ),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(PearGlassTokens.r(8)),
                            ),
                            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                            visualDensity: VisualDensity.compact,
                          ),
                          icon: const Icon(Icons.content_copy_rounded, size: 14, color: Colors.white70),
                          label: Text(
                            'Copy path',
                            style: Theme.of(context).textTheme.labelSmall?.copyWith(
                              fontSize: 12,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                          onPressed: () => _copyToClipboard(context, copyTarget),
                        ),
                        if (_canOpen && filePath != null)
                          OutlinedButton.icon(
                            style: OutlinedButton.styleFrom(
                              foregroundColor: Colors.white,
                              backgroundColor: Colors.white.withValues(alpha: 0.06),
                              side: BorderSide(
                                color: Colors.white.withValues(alpha: PearGlassTokens.edge),
                              ),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(PearGlassTokens.r(8)),
                              ),
                              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                              visualDensity: VisualDensity.compact,
                            ),
                            icon: const Icon(Icons.folder_open_rounded, size: 14, color: Colors.white70),
                            label: Text(
                              'Open location',
                              style: Theme.of(context).textTheme.labelSmall?.copyWith(
                                fontSize: 12,
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                            onPressed: () => _openFileLocation(filePath),
                          ),
                      ],
                    ),
                  ),

                const SizedBox(height: 8),

                // Section 1: Track & File Properties
                _buildSectionHeader('TRACK & FILE PROPERTIES'),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: Container(
                    padding: const EdgeInsets.all(14),
                    decoration: BoxDecoration(
                      color: Colors.white.withValues(alpha: 0.045),
                      borderRadius: BorderRadius.circular(PearGlassTokens.r(12)),
                    ),
                    child: currentSong == null
                        ? Text(
                            'No track currently loaded.',
                            style: Theme.of(context).textTheme.bodySmall?.copyWith(
                              color: const Color(0xFF888888),
                              fontSize: 12,
                            ),
                          )
                        : Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                currentSong.title,
                                style: Theme.of(context).textTheme.titleSmall?.copyWith(
                                  color: Colors.white,
                                  fontWeight: FontWeight.bold,
                                  fontSize: 13.5,
                                ),
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                              ),
                              const SizedBox(height: 10),
                              if (filePath != null)
                                _buildPropertyRow(
                                  'File Name',
                                  p.basename(filePath),
                                ),
                              _buildPropertyRow(
                                'Location',
                                filePath ?? 'Streaming memory buffer',
                              ),
                              if (loadedSize != null || currentSong.size > 0)
                                _buildPropertyRow(
                                  'File Size',
                                  _formatBytes(loadedSize ?? currentSong.size),
                                ),
                              _buildPropertyRow(
                                'Duration',
                                player.duration != null
                                    ? _formatDuration(player.duration!)
                                    : '--:--',
                              ),
                              if (loadedFormat != null || (filePath != null && p.extension(filePath).isNotEmpty))
                                _buildPropertyRow(
                                  'Audio Format',
                                  _formatAudioCodecAndContainer(loadedFormat, filePath),
                                ),
                            ],
                          ),
                  ),
                ),

                const SizedBox(height: 12),

                // Section 2: Stream & Resolver Diagnostics
                _buildSectionHeader('STREAM & RESOLVER DIAGNOSTICS'),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: Container(
                    padding: const EdgeInsets.all(14),
                    decoration: BoxDecoration(
                      color: Colors.white.withValues(alpha: 0.045),
                      borderRadius: BorderRadius.circular(PearGlassTokens.r(12)),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        _buildPropertyRow(
                          'Source',
                          isStream && currentSong != null
                              ? ExternalSourceService.sourceLabelForId(currentSong.id)
                              : 'Local Music Library',
                        ),
                        _buildPropertyRow(
                          'Source Route',
                          isStream
                              ? switch (player.currentRouteType) {
                                  StreamRouteType.cached =>
                                    'Local Disk / RAM Cache (0ms hit)',
                                  StreamRouteType.direct =>
                                    'Direct Fast Stream',
                                  StreamRouteType.fallback =>
                                    'Fallback Stream via yt-dlp',
                                  StreamRouteType.local =>
                                    'Local Music Library',
                                }
                              : 'Local Music Library',
                        ),
                        if (isStream) ...[
                          _buildPropertyRow(
                            'Stream Engine',
                            currentSong != null &&
                                    ExternalSourceService.isExternalId(
                                      currentSong.id,
                                    )
                                ? (player.currentRouteType ==
                                          StreamRouteType.fallback
                                      ? 'yt-dlp external resolver'
                                      : 'Fast ${ExternalSourceService.sourceLabelForId(currentSong.id)} resolver')
                                : (player.currentRouteType ==
                                          StreamRouteType.fallback
                                      ? 'yt-dlp resolver'
                                      : 'Fast stream / yt-dlp resolver'),
                          ),
                          _buildPropertyRow(
                            'Load Latency',
                            player.lastTrackLoadMs > 0
                                ? '${player.lastTrackLoadMs} ms'
                                : 'Instant (0 ms)',
                          ),
                        ],
                      ],
                    ),
                  ),
                ),

                const SizedBox(height: 12),
              ],
            ),
          ),
        ),
      ),
    ),
      ),
  );
  }

  Widget _buildSectionHeader(String title) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 4, 20, 6),
      child: Text(
        title,
        style: Theme.of(context).textTheme.labelSmall?.copyWith(
          color: const Color(0xFF888888),
          fontSize: 11,
          fontWeight: FontWeight.w700,
          letterSpacing: 1.1,
        ),
      ),
    );
  }

  Widget _buildPropertyRow(String label, String value) {
    final textTheme = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 135,
            child: Text(
              label,
              style: textTheme.bodySmall?.copyWith(
                color: const Color(0xFF9E9E9E),
                fontSize: 12,
                fontWeight: FontWeight.w400,
              ),
            ),
          ),
          Expanded(
            child: Text(
              value,
              style: textTheme.bodySmall?.copyWith(
                color: Colors.white,
                fontSize: 12,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
