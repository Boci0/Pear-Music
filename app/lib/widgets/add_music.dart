import 'package:flutter/material.dart';

import '../controllers/app_controller.dart';
import '../controllers/music_downloads.dart';
import '../screens/home_shell.dart';
import '../services/video_service.dart';
import 'action_panel.dart';
import 'download_progress.dart';
import 'import_export_sheet.dart';
import 'player/playback_tool.dart';
import 'player/player_preview.dart';

enum _Source { files, search, playlist }

Future<void> openAddMusic(
  BuildContext context,
  AppController controller, {
  Offset? anchor,
  MusicDownload? sample,
}) async {
  final preview = PlayerPreview.of(context) != null;
  final video =
      VideoService.canImportVideoFiles &&
      Theme.of(context).platform == TargetPlatform.windows;
  final source = await showActionPanel<_Source>(
    context,
    anchor: anchor,
    width: 430,
    anchoredWidth: 400,
    builder: (desktop) => _AddMusic(controller, desktop, video, sample),
  );
  if (!context.mounted || source == null) return;
  switch (source) {
    case _Source.files:
      if (preview) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('File selection is disabled in Pear Gallery.'),
          ),
        );
      } else {
        await controller.addFilesFromPicker();
      }
    case _Source.search:
      HomeShell.requestTab(2);
    case _Source.playlist:
      await showPlaylistImportDialog(context, controller);
  }
}

class _AddMusic extends StatelessWidget {
  const _AddMusic(this.controller, this.desktop, this.video, this.sample);
  final AppController controller;
  final bool desktop, video;
  final MusicDownload? sample;
  @override
  Widget build(BuildContext context) {
    Widget option(
      _Source source,
      IconData icon,
      Color color,
      String title,
      String detail,
    ) => InkWell(
      key: ValueKey('add_source_${source.name}'),
      onTap: () => Navigator.pop(context, source),
      hoverColor: color.withValues(alpha: .09),
      focusColor: color.withValues(alpha: .14),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 14),
        child: Row(
          children: [
            Icon(icon, size: 26, color: color),
            const SizedBox(width: 16),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 17,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    detail,
                    style: const TextStyle(
                      color: Colors.white70,
                      fontSize: 14,
                      height: 1.3,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
    return Material(
      color: const Color(0xff19151d),
      clipBehavior: Clip.antiAlias,
      borderRadius: BorderRadius.vertical(
        top: Radius.circular(desktop ? 18 : 26),
        bottom: Radius.circular(desktop ? 18 : 0),
      ),
      child: SafeArea(
        top: false,
        child: SingleChildScrollView(
          primary: false,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Stack(
                alignment: Alignment.centerLeft,
                children: [
                  Positioned.fill(
                    child: ColoredBox(
                      color: const Color(0xff19151d),
                      child: ToolDots(controller.player),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 24, 12, 15),
                    child: Row(
                      children: [
                        const _Folder(),
                        const SizedBox(width: 16),
                        const Expanded(
                          child: Text(
                            'Add music',
                            style: TextStyle(
                              fontSize: 25,
                              fontWeight: FontWeight.w700,
                              color: Colors.white,
                              letterSpacing: -.9,
                            ),
                          ),
                        ),
                        const ToolClose(),
                      ],
                    ),
                  ),
                ],
              ),
              option(
                _Source.files,
                Icons.folder_open_rounded,
                const Color(0xffffc282),
                'Choose files',
                video
                    ? 'Audio or video from your PC'
                    : 'Audio from this device',
              ),
              option(
                _Source.search,
                Icons.travel_explore_rounded,
                const Color(0xff90ceff),
                'Find online',
                'Search by song, artist or link',
              ),
              option(
                _Source.playlist,
                Icons.playlist_add_rounded,
                const Color(0xffcebaff),
                'Import playlists',
                'Open .m3u or .m3u8 files',
              ),
              ListenableBuilder(
                listenable: controller.downloads,
                builder: (context, _) {
                  final active = sample == null
                      ? controller.downloads.active
                      : [sample!];
                  if (active.isEmpty) return const SizedBox.shrink();
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Padding(
                        padding: EdgeInsets.fromLTRB(22, 20, 22, 2),
                        child: Text(
                          'DOWNLOADING',
                          style: TextStyle(
                            color: downloadMint,
                            fontSize: 11,
                            letterSpacing: 1.7,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                      for (final job in active) ActiveDownload(controller, job),
                    ],
                  );
                },
              ),
              const SizedBox(height: 16),
            ],
          ),
        ),
      ),
    );
  }
}

class _Folder extends StatelessWidget {
  const _Folder();
  @override
  Widget build(BuildContext context) => ExcludeSemantics(
    child: SizedBox(
      width: 90,
      height: 82,
      child: Stack(
        children: [
          Positioned(
            top: 20,
            left: 3,
            child: Container(
              width: 82,
              height: 59,
              decoration: BoxDecoration(
                color: const Color(0xffb85036),
                borderRadius: BorderRadius.circular(10),
              ),
            ),
          ),
          Positioned(
            left: 18,
            top: 4,
            child: Container(
              width: 66,
              height: 66,
              decoration: const BoxDecoration(
                shape: BoxShape.circle,
                gradient: SweepGradient(
                  colors: [
                    Color(0xff151023),
                    Color(0xff6d5278),
                    Color(0xff151023),
                    Color(0xff37293f),
                    Color(0xff151023),
                  ],
                ),
              ),
              child: Center(
                child: Container(
                  width: 22,
                  height: 22,
                  decoration: const BoxDecoration(
                    shape: BoxShape.circle,
                    color: Color(0xffffba77),
                  ),
                ),
              ),
            ),
          ),
          Positioned(
            bottom: 0,
            child: Container(
              width: 90,
              height: 48,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(10),
                gradient: const LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [Color(0xffffdc8e), Color(0xffff875b)],
                ),
              ),
              child: const Icon(
                Icons.library_music_rounded,
                size: 29,
                color: Color(0xff78352b),
              ),
            ),
          ),
        ],
      ),
    ),
  );
}
