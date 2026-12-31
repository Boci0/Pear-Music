import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../controllers/app_controller.dart';
import '../models/song.dart';
import '../screens/explore_screen.dart';
import '../screens/history_screen.dart';
import '../screens/home_feed_screen.dart';
import '../screens/home_screen.dart';
import '../screens/home_shell.dart';
import '../screens/player_screen.dart';
import '../screens/playlists_screen.dart';
import '../screens/settings_screen.dart';
import '../services/youtube_search_service.dart';
import '../widgets/about_dialog.dart';
import '../widgets/add_music.dart';
import '../widgets/download_progress.dart';
import '../widgets/import_export_sheet.dart';
import '../widgets/pear_backdrop.dart';
import '../widgets/pear_page_route.dart';
import '../widgets/pear_sheet.dart';
import '../widgets/player/equalizer_dialog.dart';
import '../widgets/player/lyric_sync_sheet.dart';
import '../widgets/player/playback_speed_dialog.dart';
import '../widgets/player/player_preview.dart';
import '../widgets/player/player_stage_body.dart';
import '../widgets/player/sleep_timer_dialog.dart';
import '../widgets/player/stream_quality_info_dialog.dart';
import '../widgets/player/visualizer_permission.dart';
import '../widgets/playlist_actions.dart';
import '../widgets/song_options.dart';
import '../widgets/transfer_surface.dart';

/// A nested navigator keeps every demo below the controls. Only the controls
/// accept input, including while a confirmation or permission dialog is open.
class TransitionPreview extends StatefulWidget {
  const TransitionPreview({super.key, this.phone = true});
  final bool phone;

  @override
  State<TransitionPreview> createState() => _TransitionPreviewState();
}

class _TransitionPreviewState extends State<TransitionPreview> {
  static const _pages = <String, Widget>{
    'Library': HomeScreen(),
    'Playlists': PlaylistsScreen(),
    'Explore': ExploreScreen(),
    'History': HistoryScreen(),
    'Settings': SettingsScreen(),
  };
  static final _sample = Song(
    id: 'transition-sample',
    title: 'Night Ferry',
    artist: 'North Pier',
    addedAt: DateTime(2026),
    fileName: 'Night Ferry.mp3',
    size: 0,
    checksum: '',
  );
  static final _track = YouTubeSearchResult(
    videoId: 'preview-song',
    title: 'Night Ferry',
    author: 'North Pier',
    duration: const Duration(minutes: 3),
  );

  final _navigator = GlobalKey<NavigatorState>();
  Timer? _timer;
  bool _loop = false;
  bool _running = false;
  int _index = 0;

  Map<String, VoidCallback> _choices(BuildContext c) {
    final app = c.read<AppController>();
    final player = app.player;
    final song = player.currentSong ?? _sample;
    final nav = Navigator.of(c);
    void dialog(Widget body) => showDialog<void>(
      context: c,
      useRootNavigator: false,
      builder: (_) => body,
    );
    return {
      if (widget.phone)
        for (final page in _pages.entries)
          page.key: () => nav.push(
            PageRouteBuilder<void>(
              transitionDuration: HomeShell.tabDuration,
              reverseTransitionDuration: HomeShell.tabDuration,
              pageBuilder: (_, _, _) => page.value,
              transitionsBuilder: (context, progress, _, child) => Stack(
                fit: StackFit.expand,
                children: [
                  const PearBackdrop(),
                  FadeTransition(
                    opacity: progress.drive(
                      CurveTween(curve: HomeShell.tabCurve),
                    ),
                    child: child,
                  ),
                ],
              ),
            ),
          ),
      'Liked songs': () =>
          nav.push(PearPageRoute<void>(builder: (_) => const LikedPage())),
      if (widget.phone)
        'Now Playing': () =>
            nav.push(PearPageRoute<void>(builder: (_) => const PlayerScreen())),
      'Player More': () => showPlayerMore(c, song),
      'Song options': () => showSongOptions(c, song),
      'Streaming options': () =>
          showSongOptions(c, _track.toSong(), result: _track),
      'Track info': () => StreamQualityInfoDialog.show(c),
      'Equalizer': () => showEqualizerDialog(c, player),
      'Save EQ preset': () => dialog(const SavePresetDialog()),
      'Playback speed': () => showPlaybackSpeedDialog(c, player),
      'Sleep timer': () => showSleepTimerDialog(c, player),
      'Lyric timing': () => showLyricSyncSheet(c, song: song, player: player),
      'Sort library': () => showLibrarySortSheet(c, app),
      'Add music': () => openAddMusic(c, app, sample: sampleDownload(_sample)),
      'Download progress': () =>
          showDownloadProgress(c, app, sampleDownload(_sample)),
      'Add to playlist': () => showAddToPlaylistSheet(c, app, _sample),
      'New playlist': () => PlaylistsScreen.createPlaylist(c, app),
      'Import and export': () => showImportExportSheet(c, app),
      'Restore backup': () => showTransferSample(c, app, playlist: false),
      'Import playlists': () => showTransferSample(c, app, playlist: true),
      'Import complete': () => showImportComplete(c, app, 24),
      'Remove song': () =>
          confirmLibraryChange(c, Notice.remove, song: _sample.title),
      'Remove selection': () =>
          confirmLibraryChange(c, Notice.remove, count: 3),
      'Clear history': () => confirmLibraryChange(c, Notice.history),
      'Clear cache': () => confirmLibraryChange(c, Notice.cache),
      'External sources': () => showExternalSourcesDialog(c, app.identity),
      if (widget.phone) ...{
        'Visualizer access': () => dialog(const VisualizerExplainDialog()),
        'Blocked access': () => dialog(const VisualizerBlockedDialog()),
      },
      'About Pear Music': () => showPearMusicAboutDialog(c),
    };
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  void _play(int index) {
    final nav = _navigator.currentState;
    if (nav == null) return;
    _timer?.cancel();
    if (nav.canPop()) nav.pop();
    final choices = _choices(nav.overlay!.context);
    final selected = index % choices.length;
    setState(() {
      _index = selected;
      _running = true;
    });
    choices.values.elementAt(selected)();
    _timer = Timer(const Duration(milliseconds: 1450), _close);
  }

  void _close() {
    _timer?.cancel();
    final nav = _navigator.currentState;
    if (nav != null && nav.canPop()) nav.pop();
    setState(() => _running = false);
    if (_loop) {
      _timer = Timer(const Duration(milliseconds: 720), () => _play(_index));
    }
  }

  Widget _stage(BuildContext context) {
    final stage = PlayerPreview(
      lyrics: false,
      queue: false,
      lines: const ['Night ferry', 'Across the silver water'],
      child: Provider<ExplorePreview>.value(
        value: ExplorePreview([_track]),
        child: ExcludeSemantics(
          child: ExcludeFocus(
            child: IgnorePointer(
              child: Navigator(
                key: _navigator,
                requestFocus: false,
                onGenerateRoute: (_) => PageRouteBuilder<void>(
                  pageBuilder: (_, _, _) => HomeFeedScreen(onOpenTab: (_) {}),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    return Center(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: widget.phone ? 440 : 1440),
        child: LayoutBuilder(
          builder: (context, box) {
            final theme = Theme.of(context);
            return MediaQuery(
              data: MediaQuery.of(context)
                  .removePadding(removeTop: true, removeBottom: true)
                  .copyWith(size: box.biggest),
              child: Theme(
                data: theme.copyWith(
                  platform: widget.phone
                      ? TargetPlatform.android
                      : TargetPlatform.windows,
                ),
                child: ClipRect(child: stage),
              ),
            );
          },
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final names = _choices(context).keys.toList();
    return Scaffold(
      appBar: AppBar(
        title: const Text('Animations'),
        actions: [
          IconButton(
            tooltip: _loop ? 'Stop looping' : 'Loop animation',
            isSelected: _loop,
            icon: const Icon(Icons.repeat_rounded),
            selectedIcon: Icon(
              Icons.repeat_on_rounded,
              color: Theme.of(context).colorScheme.primary,
            ),
            onPressed: () {
              setState(() => _loop = !_loop);
              if (!_running) {
                _timer?.cancel();
                if (_loop) _play(_index);
              }
            },
          ),
        ],
      ),
      body: SafeArea(
        top: false,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
              child: Row(
                children: [
                  IconButton(
                    tooltip: 'Previous animation',
                    onPressed: () => _play(_index - 1),
                    icon: const Icon(Icons.chevron_left_rounded),
                  ),
                  Expanded(
                    child: DropdownButtonHideUnderline(
                      child: DropdownButton<int>(
                        isExpanded: true,
                        value: _index,
                        menuMaxHeight: 480,
                        items: [
                          for (final (i, name) in names.indexed)
                            DropdownMenuItem(
                              value: i,
                              child: Text(
                                name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                        ],
                        onChanged: (i) {
                          if (i != null) _play(i);
                        },
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: 'Next animation',
                    onPressed: () => _play(_index + 1),
                    icon: const Icon(Icons.chevron_right_rounded),
                  ),
                  FilledButton.tonalIcon(
                    onPressed: _running ? _close : () => _play(_index),
                    icon: Icon(
                      _running ? Icons.close_rounded : Icons.replay_rounded,
                      size: 18,
                    ),
                    label: Text(_running ? 'Close' : 'Replay'),
                    style: FilledButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                    ),
                  ),
                  const SizedBox(width: 8),
                ],
              ),
            ),
            const Divider(height: 1),
            Expanded(child: _stage(context)),
          ],
        ),
      ),
    );
  }
}
