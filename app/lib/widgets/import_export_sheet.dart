import 'package:flutter/material.dart';
import '../controllers/app_controller.dart';
import '../services/youtube_service.dart';
import 'action_panel.dart';
import 'player/player_preview.dart';
import 'transfer_surface.dart';

enum ImportExportAction { exportLibrary, importLibrary, importPlaylists }

Future<ImportExportAction?> showImportExportSheet(
  BuildContext context,
  AppController controller, {
  Offset? anchor,
}) {
  // Resolve the summary once, including deduplication of linked tracks.
  final summary = controller.libraryBackupSummary;
  final hearts = summary.favorites + summary.onlineFavorites;
  final empty = summary.songs == 0 && hearts == 0;
  String plural(int count, String noun) =>
      '$count $noun${count == 1 ? "" : "s"}';
  return showActionPanel<ImportExportAction>(
    context,
    anchor: anchor,
    width: 424,
    anchoredWidth: 404,
    builder: (desktop) => Builder(
      builder: (ctx) {
        Widget action(
          String key,
          ImportExportAction choice,
          IconData icon,
          Color color,
          String label,
          String detail, {
          bool enabled = true,
          String? note,
        }) => InkWell(
          key: ValueKey('import_export_$key'),
          onTap: enabled ? () => Navigator.pop(ctx, choice) : null,
          hoverColor: color.withValues(alpha: .08),
          focusColor: color.withValues(alpha: .12),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(22, 15, 20, 15),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(icon, size: 25, color: enabled ? color : Colors.white38),
                const SizedBox(width: 16),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        label,
                        style: TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.w600,
                          color: enabled ? Colors.white : Colors.white60,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        detail,
                        style: TextStyle(
                          color:
                              enabled &&
                                  choice == ImportExportAction.exportLibrary
                              ? color
                              : Colors.white70,
                          height: 1.35,
                          fontSize: 14,
                        ),
                      ),
                      if (note != null) ...[
                        const SizedBox(height: 5),
                        Text(
                          note,
                          style: const TextStyle(
                            color: Colors.white60,
                            fontSize: 13,
                            height: 1.4,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
        return TransferSurface(
          controller: controller,
          title: 'Import and export',
          sheet: !desktop,
          close: true,
          child: Padding(
            padding: const EdgeInsets.only(bottom: 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                action(
                  'export_library',
                  ImportExportAction.exportLibrary,
                  Icons.file_upload_outlined,
                  transferMint,
                  'Export backup',
                  empty
                      ? 'Nothing to back up yet. Add a song from a link or like an online track.'
                      : [
                          if (summary.songs > 0)
                            plural(summary.songs, 'linked song'),
                          if (hearts > 0) plural(hearts, 'favorite'),
                        ].join('  ·  '),
                  enabled: !empty,
                  note: summary.localOnly > 0
                      ? '${plural(summary.localOnly, "local file")} ${summary.localOnly == 1 ? "stays" : "stay"} on this device.'
                      : null,
                ),
                action(
                  'import_library',
                  ImportExportAction.importLibrary,
                  Icons.restore_rounded,
                  transferSky,
                  'Restore backup',
                  controller.isProfileImporting
                      ? 'A restore is already running'
                      : 'Download missing songs and restore favorites from a Pear Music backup.',
                  enabled: !controller.isProfileImporting,
                ),
                action(
                  'import_playlists',
                  ImportExportAction.importPlaylists,
                  Icons.playlist_add_rounded,
                  const Color(0xffc8afff),
                  'Import playlists',
                  controller.isPlaylistImporting
                      ? 'A playlist import is already running'
                      : 'Open .m3u or .m3u8 files from any player.',
                  enabled: !controller.isPlaylistImporting,
                  note: 'To export a playlist, open its menu in Playlists.',
                ),
              ],
            ),
          ),
        );
      },
    ),
  );
}

/// Gallery uses the production controls without opening a picker or downloading.
Future<void> showTransferSample(
  BuildContext context,
  AppController controller, {
  required bool playlist,
}) => showDialog<void>(
  context: context,
  useRootNavigator: false,
  barrierDismissible: false,
  builder: (ctx) => TransferProgress(
    controller: controller,
    playlist: playlist,
    status: playlist
        ? 'After dark · Night Bus'
        : 'Fetching 17 of 24: Tidal Pool',
    done: playlist ? 9 : 16,
    total: playlist ? 16 : 24,
    elapsed: playlist ? null : '1:28',
    detail: playlist ? null : '4.1 MB of 8.2 MB at 1.3 MB/s',
    fileProgress: playlist ? null : .5,
    cancel: () => Navigator.pop(ctx),
  ),
);

/// Picks playlist files and imports them behind a progress dialog with a
/// Cancel button, so matching a long list never looks frozen.
Future<void> showPlaylistImportDialog(
  BuildContext context,
  AppController controller,
) {
  if (PlayerPreview.of(context) != null) {
    return showTransferSample(context, controller, playlist: true);
  }
  if (controller.isPlaylistImporting) return Future.value();
  return showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _PlaylistImportDialog(controller: controller),
  );
}

class _PlaylistImportDialog extends StatefulWidget {
  final AppController controller;

  const _PlaylistImportDialog({required this.controller});

  @override
  State<_PlaylistImportDialog> createState() => _PlaylistImportDialogState();
}

class _PlaylistImportDialogState extends State<_PlaylistImportDialog> {
  final DownloadCancellation _cancel = DownloadCancellation();
  bool _committing = false;
  String _status = 'Choosing playlist files…';
  int _done = 0;
  int _total = 0;
  DateTime _lastUiUpdate = DateTime.fromMillisecondsSinceEpoch(0);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _run());
  }

  Future<void> _run() async {
    if (!mounted) return;
    final navigator = Navigator.of(context);
    await widget.controller.importPlaylistsFromM3u(
      cancel: _cancel,
      onCommitting: () {
        if (mounted) setState(() => _committing = true);
      },
      onStatus: (status) {
        _status = status;
        _refresh();
      },
      onProgress: (done, total) {
        _done = done;
        _total = total;
        _refresh(force: done == 0 || done == total);
      },
    );
    if (mounted) navigator.pop();
  }

  /// Local matches resolve in microseconds; cap repaints at ~12 a second.
  void _refresh({bool force = false}) {
    if (!mounted) return;
    final now = DateTime.now();
    if (!force && now.difference(_lastUiUpdate).inMilliseconds < 80) return;
    _lastUiUpdate = now;
    setState(() {});
  }

  void _requestCancel() {
    if (!_committing && !_cancel.isCancelled) setState(_cancel.cancel);
  }

  @override
  Widget build(BuildContext context) => PopScope<void>(
    canPop: false,
    onPopInvokedWithResult: (didPop, _) {
      if (!didPop) _requestCancel();
    },
    child: TransferProgress(
      controller: widget.controller,
      playlist: true,
      status: _status,
      done: _done,
      total: _total,
      committing: _committing,
      cancel: _cancel.isCancelled ? null : _requestCancel,
    ),
  );
}
