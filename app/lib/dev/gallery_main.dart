// Design gallery: every visible part of the app on a few sheets, drawn by the
// app's own widgets so it renders exactly like the app.
//
// Run:   flutter run -d windows -t lib/dev/gallery_main.dart
// Build: flutter build windows --release --no-pub -t lib/dev/gallery_main.dart
// Args:  --sheet=review|parts|rows|panes|phone|desktop|players|screens
//        --tab=N (HomeShell tab to show)
//        --song=<part of a title> (the song shown as playing)
//        --index=<path> (use this index.json, e.g. a made-up demo library,
//          instead of a copy of the app's own)
//        --bare=home|player|phone-home|phone-player (no sheet: that screen alone, filling the window,
//          for README screenshots)
//
// It reads a copy of the library index (real titles and covers) from a temp
// folder and uses in-memory settings, so it never writes the app's own data.
// Nothing plays: the "playing" song is set directly on the player.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../controllers/app_controller.dart';
import '../models/song.dart';
import '../screens/home_shell.dart';
import '../screens/explore_screen.dart';
import '../widgets/player/stream_quality_info_dialog.dart';
import '../widgets/player/playback_speed_dialog.dart';
import '../widgets/player/lyric_sync_sheet.dart';
import '../widgets/player/sleep_timer_dialog.dart';
import '../screens/history_screen.dart';
import '../screens/playlists_screen.dart';
import '../screens/player_screen.dart';
import '../screens/settings_screen.dart';
import '../services/artwork_palette.dart';
import '../services/history_service.dart';
import '../services/identity_service.dart';
import '../services/library_service.dart';
import '../services/player_service.dart';
import '../services/player_theme.dart';
import '../services/youtube_search_service.dart';
import '../services/youtube_service.dart';
import '../theme/glass.dart';
import '../widgets/beat_sparks.dart';
import '../widgets/now_playing_panel.dart';
import '../widgets/wide_rail.dart';
import '../widgets/pear_backdrop.dart';
import '../widgets/pear_status_bar.dart';
import '../widgets/player/player_artwork.dart';
import '../widgets/player/player_preview.dart';
import '../widgets/player/equalizer_dialog.dart';
import '../widgets/player/player_controls.dart';
import '../widgets/player_bar.dart';
import '../widgets/song_tile.dart';
import '../widgets/song_options.dart';
import '../widgets/playlist_actions.dart';
import '../widgets/playlist_options.dart';
import '../widgets/playlist_dialogs.dart';
import '../widgets/import_export_sheet.dart';
import '../widgets/transfer_surface.dart';
import '../widgets/add_music.dart';
import '../widgets/download_progress.dart';
import '../screens/home_screen.dart' show EmptyLibrary, openImportExport, showLibrarySortSheet;
import '../main.dart' show StartupRecovery;
import '../widgets/pear_sheet.dart';
import '../widgets/about_dialog.dart';
import '../screens/playlist_detail_screen.dart' show showPlaylistSongMenu;
import '../widgets/explore_discovery.dart';
import '../widgets/resource_overlay.dart';
import '../widgets/player/player_stage_body.dart' show showPlayerMore;
import '../widgets/player/player_fullscreen.dart';
import '../widgets/player/visualizer_permission.dart';
import '../services/update_service.dart';
import 'transition_preview.dart';
import '../widgets/player/queue_bottom_sheet.dart' show PlayerQueuePanel;
import '../widgets/youtube_song_tile.dart';

const _sheets = [
  'review',
  'parts',
  'rows',
  'panes',
  'phone',
  'desktop',
  'players',
  'screens',
  'sideways',
];

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  String arg(String name, String fallback) => args
      .firstWhere((a) => a.startsWith('--$name='), orElse: () => '=$fallback')
      .split('=')
      .last;

  // In-memory settings: the gallery must never touch the app's own prefs.
  // ignore: invalid_use_of_visible_for_testing_member
  SharedPreferences.setMockInitialValues({'peerm_beat_shake': true});
  final prefs = await SharedPreferences.getInstance();
  final tmp = await Directory.systemTemp.createTemp('pear_gallery');
  final appData = Platform.environment['APPDATA'];
  final indexArg = arg('index', '');
  if (appData != null) {
    final index = indexArg.isNotEmpty
        ? File(indexArg)
        : File(p.join(appData, 'com.peerm', 'peerm_app', 'index.json'));
    if (await index.exists()) {
      await index.copy(p.join(tmp.path, 'index.json'));
      // The library drops songs whose audio file is missing, so give each one
      // a 1-byte stand-in in the temp folder (nothing here ever plays).
      final dir = Directory(p.join(tmp.path, 'library'))..createSync();
      final entries = jsonDecode(await index.readAsString()) as List;
      for (final e in entries.whereType<Map<String, dynamic>>()) {
        final name = e['fileName'];
        if (name is String && p.basename(name) == name && !p.isAbsolute(name)) {
          File(p.join(dir.path, name)).writeAsBytesSync([0]);
        }
      }
    }
  }
  // ignore: invalid_use_of_visible_for_testing_member
  final library = LibraryService()..debugBaseDirectory = tmp;
  await library.init();
  final identity = IdentityService(prefs);
  final history = HistoryService(prefs);
  final player = PlayerService(library, identity: identity, history: history);
  if (arg('sheet', '') == 'review') await player.setEqualizerPreset('electronic');
  final controller = AppController(
    identity: identity,
    library: library,
    player: player,
    youtube: YoutubeService(),
    history: history,
  );

  // Gallery skips AppController.init and its playback warm-up. Forward
  // in-memory preference changes so the preview switches stay in sync.
  identity.addListener(controller.notifyListeners);
  library.addListener(controller.notifyListeners);
  final songs = library.songs;
  if (songs.isNotEmpty) {
    // Populate only the gallery's temporary library and in-memory preferences.
    final now = DateTime.now();
    final recent = songs.take(16).toList();
    for (final song in recent.take(10)) {
      if (!controller.isFavorite(song.id)) {
        await controller.toggleFavorite(song.id, song: song);
      }
    }
    for (var i = recent.length - 1; i >= 0; i--) {
      history.record(
        recent[i],
        at: now.subtract(Duration(days: i ~/ 4, minutes: (i % 4) * 8)),
      );
    }
    for (final (offset, title) in [
      (0, 'Late nights'),
      (3, 'On repeat'),
      (6, 'Sunday morning'),
    ]) {
      if (offset >= songs.length) break;
      final playlist = await library.createPlaylist(title);
      for (final song in songs.skip(offset).take(6)) {
        await library.addSongToPlaylist(playlist.id, song.id);
      }
    }
    // ignore: invalid_use_of_visible_for_testing_member
    YouTubeSearchService.debugSearchOverride =
        (query, {required limit, required enableVideos}) async => [
          for (final (i, song) in songs.take(limit).indexed)
            YouTubeSearchResult(
              videoId: 'gallery$i',
              title: song.titleOnly,
              author: song.artist ?? 'Pear Gallery',
              duration: Duration(milliseconds: song.durationMs ?? 0),
            ),
        ];
    final pick = arg('song', 'Arsonist').toLowerCase();
    final current = songs.firstWhere(
      (s) => s.title.toLowerCase().contains(pick),
      orElse: () => songs.first,
    );
    player.updateQueue(songs, sourceId: 'gallery', sourceTitle: 'Library');
    player.currentSong = current;
    for (final s in songs) {
      ArtworkPalette.bytes(s);
    }
    await ArtworkPalette.dominant(current);
  }
  // Phone frames should lay out the player as a phone does, not as a narrow
  // Windows window.
  PlayerScreen.debugPhoneLayout = true;
  final theme = PlayerTheme(player);
  final tab = int.tryParse(arg('tab', ''));
  if (tab != null) {
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      await Future<void>.delayed(const Duration(seconds: 2));
      HomeShell.requestTab(tab);
    });
  }

  runApp(
    MultiProvider(
      providers: [
        ChangeNotifierProvider<AppController>.value(value: controller),
        ChangeNotifierProvider<IdentityService>.value(value: identity),
        ChangeNotifierProvider<LibraryService>.value(value: library),
        ChangeNotifierProvider<PlayerService>.value(value: player),
        ChangeNotifierProvider<HistoryService>.value(value: history),
        ChangeNotifierProvider<PlayerTheme>.value(value: theme),
      ],
      child: _GalleryApp(
        initialSheet: arg('sheet', 'review'),
        open: arg('open', ''),
        bare: arg('bare', ''),
      ),
    ),
  );
}

class _GalleryApp extends StatefulWidget {
  const _GalleryApp({
    required this.initialSheet,
    this.open = '',
    this.bare = '',
  });
  final String initialSheet;

  /// Show one screen alone instead of a sheet (see the header).
  final String bare;

  /// A dialog to open once the window is up: sleep, speed or info.
  final String open;

  @override
  State<_GalleryApp> createState() => _GalleryAppState();
}

class _GalleryAppState extends State<_GalleryApp> {
  late String _sheet = _sheets.contains(widget.initialSheet)
      ? widget.initialSheet
      : 'parts';
  final _navKey = GlobalKey<NavigatorState>();

  @override
  void initState() {
    super.initState();
    if (widget.open.isNotEmpty) {
      Future.delayed(const Duration(milliseconds: 1500), () {
        final ctx = _navKey.currentContext;
        if (ctx != null && ctx.mounted) _openDialog(ctx, widget.open);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'Pear Gallery',
      navigatorKey: _navKey,
      theme: context.watch<PlayerTheme>().theme,
      builder: (context, child) => Stack(
        fit: StackFit.expand,
        children: [const PearBackdrop(), child ?? const SizedBox()],
      ),
      home: widget.bare.isNotEmpty
          ? _bareScreen(widget.bare)
          : Scaffold(
              backgroundColor: Colors.transparent,
              body: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _TopBar(
                    sheet: _sheet,
                    onSheet: (s) => setState(() => _sheet = s),
                  ),
                  Expanded(child: _sheetBody(_sheet)),
                ],
              ),
            ),
    );
  }

  /// One screen alone. 'phone-home' and 'phone-player' draw a 390 x 844 phone
  /// scaled to fill the window, like a sheet frame but sharp.
  Widget _bareScreen(String name) => switch (name) {
    'phone-home' => _phoneFill(const HomeShell()),
    'phone-player' => _phoneFill(const PlayerScreen()),
    'player' => const _FrameNavigator(PlayerScreen()),
    _ => const HomeShell(),
  };

  Widget _phoneFill(Widget child) {
    const size = Size(390, 844);
    return Builder(
      builder: (context) => FittedBox(
        child: SizedBox.fromSize(
          size: size,
          child: MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(size: size, padding: EdgeInsets.zero),
            child: Stack(
              fit: StackFit.expand,
              children: [const PearBackdrop(), _FrameNavigator(child)],
            ),
          ),
        ),
      ),
    );
  }

  Widget _sheetBody(String sheet) => switch (sheet) {
    'review' => const GalleryReview(),
    'rows' => const _RowsSheet(),
    'panes' => const _PanesSheet(),
    'phone' => const _PhoneSheet(),
    'desktop' => const _DesktopSheet(),
    'players' => const _PlayersSheet(),
    'screens' => const _ScreensSheet(),
    'sideways' => const _SidewaysSheet(),
    _ => const _PartsSheet(),
  };
}

class _TopBar extends StatelessWidget {
  const _TopBar({required this.sheet, required this.onSheet});
  final String sheet;
  final ValueChanged<String> onSheet;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 6),
      child: Wrap(
        children: [
          for (final s in _sheets)
            Padding(
              padding: const EdgeInsets.only(right: 6),
              child: ChoiceChip(
                label: Text(s),
                selected: s == sheet,
                onSelected: (_) => onSheet(s),
              ),
            ),
        ],
      ),
    );
  }
}

/// One labelled specimen on a sheet.
class _Spec extends StatelessWidget {
  const _Spec(this.label, this.child, {this.width, this.height});
  final String label;
  final Widget child;
  final double? width;
  final double? height;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          label,
          style: const TextStyle(fontSize: 11, color: Colors.white54),
        ),
        const SizedBox(height: 4),
        SizedBox(width: width, height: height, child: child),
      ],
    );
  }
}

class _Section extends StatelessWidget {
  const _Section(this.title, this.children);
  final String title;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 22),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title.toUpperCase(),
            style: const TextStyle(
              fontSize: 12,
              letterSpacing: 1.2,
              color: Colors.white70,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 10),
          Wrap(spacing: 22, runSpacing: 16, children: children),
        ],
      ),
    );
  }
}

class _Sheet extends StatelessWidget {
  const _Sheet(this.sections);
  final List<Widget> sections;

  @override
  Widget build(BuildContext context) => SingleChildScrollView(
    padding: const EdgeInsets.fromLTRB(20, 8, 20, 20),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: sections,
    ),
  );
}

Song? _current(BuildContext context) =>
    context.watch<PlayerService>().currentSong;

List<Song> _songs(BuildContext context) =>
    context.watch<LibraryService>().songs;

class _PartsSheet extends StatelessWidget {
  const _PartsSheet();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final player = context.watch<PlayerService>();
    final controller = context.read<AppController>();
    final song = _current(context);
    final accent = song == null
        ? scheme.primary
        : ArtworkPalette.dominantSync(song);
    Widget swatch(String name, Color c) => _Spec(
      name,
      DecoratedBox(
        decoration: BoxDecoration(
          color: c,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: Colors.white24),
        ),
      ),
      width: 96,
      height: 56,
    );
    Widget type(String name, TextStyle? s) =>
        _Spec(name, Text('Arsonist · Local Library', style: s), width: 300);
    return _Sheet([
      _Section('Colour', [
        swatch('song accent', accent),
        swatch('primary', scheme.primary),
        swatch('surface', scheme.surface),
        swatch('surface high', scheme.surfaceContainerHighest),
        swatch('card fill opaque', PlayerTheme.cardFillOpaque(scheme)),
        swatch('on surface', scheme.onSurface),
      ]),
      _Section('Type', [
        type('headlineSmall', theme.textTheme.headlineSmall),
        type('titleLarge', theme.textTheme.titleLarge),
        type('titleMedium', theme.textTheme.titleMedium),
        type('titleSmall', theme.textTheme.titleSmall),
        type('bodyMedium', theme.textTheme.bodyMedium),
        type('bodySmall', theme.textTheme.bodySmall),
        type('labelSmall', theme.textTheme.labelSmall),
      ]),
      if (song != null)
        _Section('Player parts', [
          _Spec(
            'cover (300)',
            PlayerArtworkHero(
              song: song,
              size: 300,
              artwork: ArtworkPalette.cachedBytes(song),
              accent: accent,
              videoEnabled: true,
            ),
            width: 340,
          ),
          _Spec(
            'song info / compact',
            Column(
              children: [
                PlayerSongInfo(song: song),
                const SizedBox(height: 16),
                PlayerSongInfo(song: song, compact: true),
              ],
            ),
            width: 420,
          ),
          _Spec(
            'transport',
            PlayerTransport(
              player: player,
              controller: controller,
              accent: accent,
            ),
            width: 420,
          ),
          _Spec(
            'seek bar',
            PlayerSeekBar(
              player: player,
              duration: const Duration(minutes: 4),
              accent: accent,
            ),
            width: 420,
          ),
          _Spec('volume', PlayerVolumeRow(accent: accent), width: 420),
        ]),
      _Section('Chrome', [
        _Spec('status bar', const PearStatusBar(), width: 900),
      ]),
    ]);
  }
}

class _RowsSheet extends StatelessWidget {
  const _RowsSheet();

  @override
  Widget build(BuildContext context) {
    final songs = _songs(context);
    final current = _current(context);
    final others = songs.where((s) => s != current).take(3).toList();
    final yt = YouTubeSearchResult(
      videoId: 'gallery1',
      title: 'Broken Sun',
      author: 'Monster Siren Records',
      duration: Duration(minutes: 1, seconds: 45),
    );
    final ytLong = YouTubeSearchResult(
      videoId: 'gallery2',
      title: 'Arknights EP - Revealing (Original Soundtrack, Extended Version)',
      author: 'Arknights Official - Yostar',
      duration: Duration(minutes: 4, seconds: 49),
    );
    List<Widget> rowsAt(double w) => [
      for (final s in others)
        SizedBox(
          width: w,
          child: SongTile(song: s),
        ),
      if (current != null)
        SizedBox(
          width: w,
          child: SongTile(song: current, isCurrent: true),
        ),
      SizedBox(
        width: w,
        child: YouTubeSongTile(result: yt),
      ),
      SizedBox(
        width: w,
        child: YouTubeSongTile(result: ytLong),
      ),
    ];
    Widget pair(double w) => Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _Spec(
          'plain',
          PearRowLook(child: Column(children: rowsAt(w))),
          width: w + 20,
        ),
        const SizedBox(width: 30),
        _Spec(
          'with dividers (now)',
          PearRowLook(divided: true, child: Column(children: rowsAt(w))),
          width: w + 20,
        ),
      ],
    );
    return _Sheet([
      _Section('Rows, phone width', [pair(370)]),
      _Section('Rows, 780 window', [pair(400)]),
    ]);
  }
}

class _PanesSheet extends StatelessWidget {
  const _PanesSheet();

  @override
  Widget build(BuildContext context) {
    return _Sheet([
      _Section('Mini player', [
        const _Spec('phone (390)', PlayerBar(), width: 390),
        const _Spec('780 window', PlayerBar(), width: 740),
      ]),
      _Section('Now Playing pane', [
        _Spec(
          'panel (500 x 740)',
          NowPlayingPanel(onCollapse: () {}, onOpenTheater: () {}),
          width: 500,
          height: 740,
        ),
      ]),
    ]);
  }
}

/// A screen rendered at a device size, scaled to fit the sheet.
class _Frame extends StatelessWidget {
  const _Frame(this.label, this.size, this.child, {this.scale = 1});
  final String label;
  final Size size;
  final double scale;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final mq = MediaQuery.of(context);
    return _Spec(
      label,
      Container(
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: Colors.white30),
        ),
        child: FittedBox(
          child: SizedBox.fromSize(
            size: size,
            child: MediaQuery(
              data: mq.copyWith(size: size, padding: EdgeInsets.zero),
              child: Stack(
                fit: StackFit.expand,
                children: [const PearBackdrop(), _FrameNavigator(child)],
              ),
            ),
          ),
        ),
      ),
      width: size.width * scale,
      height: size.height * scale,
    );
  }
}

/// Each frame runs its own navigator: a back arrow (or a song opening the
/// player) stays inside the frame, and popping the frame's own screen puts it
/// straight back instead of emptying the gallery window.
class _FrameNavigator extends StatefulWidget {
  const _FrameNavigator(this.child);
  final Widget child;

  @override
  State<_FrameNavigator> createState() => _FrameNavigatorState();
}

class _FrameNavigatorState extends State<_FrameNavigator> {
  var _generation = 0;

  @override
  Widget build(BuildContext context) => ScaffoldMessenger(child:Navigator(
    pages: [
      MaterialPage<void>(key: ValueKey(_generation), child: widget.child),
    ],
    onDidRemovePage: (_) => setState(() => _generation++),
  ));
}

class _PhoneSheet extends StatelessWidget {
  const _PhoneSheet();

  @override
  Widget build(BuildContext context) => const _Sheet([
    _Section('Phone (390 x 844)', [
      _Frame('Home', Size(390, 844), HomeShell(), scale: 0.9),
      _Frame('player', Size(390, 844), PlayerScreen(), scale: 0.9),
      _Frame(
        'player sideways (844 x 390)',
        Size(844, 390),
        PlayerScreen(),
        scale: 0.9,
      ),
      _Frame('settings', Size(390, 844), SettingsScreen(), scale: 0.9),
      _Frame('sideways (844 x 390)', Size(844, 390), HomeShell(), scale: 0.9),
    ]),
  ]);
}

class _SidewaysSheet extends StatelessWidget {
  const _SidewaysSheet();

  @override
  Widget build(BuildContext context) => const _Sheet([
    _Section('Phone held sideways (844 x 390)', [
      _Frame('shell', Size(844, 390), HomeShell()),
      _Frame('player', Size(844, 390), PlayerScreen()),
    ]),
  ]);
}

class _DesktopSheet extends StatelessWidget {
  const _DesktopSheet();

  @override
  Widget build(BuildContext context) => const _Sheet([
    _Section('Desktop', [
      _Frame('1440 x 860, now', Size(1440, 860), HomeShell(), scale: 0.48),
      _Frame('780 x 900', Size(780, 900), HomeShell(), scale: 0.62),
    ]),
  ]);
}

/// The Windows player: on a desktop the Now Playing pane is the only
/// player (always expanded, Console look under Graphite), shown here beside
/// the library at a small, a normal and a maximized window.
class _PlayersSheet extends StatelessWidget {
  const _PlayersSheet();

  @override
  Widget build(BuildContext context) => const _Sheet([
    _Section('Windows player (Now Playing pane)', [
      _Frame('1100 x 760', Size(1100, 760), HomeShell(), scale: 0.6),
      _Frame('1500 x 900', Size(1500, 900), HomeShell(), scale: 0.5),
      _Frame(
        'maximized 1920 x 1040',
        Size(1920, 1040),
        HomeShell(),
        scale: 0.4,
      ),
    ]),
  ]);
}

/// Opens one of the app's real dialogs by name.
void _openDialog(BuildContext context, String name) {
  final player = context.read<PlayerService>();
  switch (name) {
    case 'sleep':
      showSleepTimerDialog(context, player);
    case 'speed':
      showPlaybackSpeedDialog(context, player);
    case 'info':
      StreamQualityInfoDialog.show(context);
    case 'lyrics':
      final song = player.currentSong;
      if (song != null) {
        showLyricSyncSheet(context, song: song, player: player);
      }
  }
}

class _ScreensSheet extends StatelessWidget {
  const _ScreensSheet();

  @override
  Widget build(BuildContext context) => _Sheet([
    _Section('Dialogs (open the real ones)', [
      for (final d in const ['sleep', 'speed', 'info', 'lyrics'])
        OutlinedButton(
          onPressed: () => _openDialog(context, d),
          child: Text(d),
        ),
    ]),
    const _Section('Screens (390 x 844)', [
      _Frame('playlists', Size(390, 844), PlaylistsScreen(), scale: 0.9),
      _Frame('history', Size(390, 844), HistoryScreen(), scale: 0.9),
      _Frame('settings', Size(390, 844), SettingsScreen(), scale: 0.9),
    ]),
  ]);
}

/// One complete screen at a time, independent of the other specimen sheets.
class GalleryReview extends StatefulWidget {
  const GalleryReview({super.key});
  @override
  State<GalleryReview> createState() => _GalleryReviewState();
}

class _GalleryReviewState extends State<GalleryReview> {
  static const destinations = {
    5: 'Home',
    0: 'Library',
    2: 'Explore',
    9: 'Search',
    3: 'History',
    1: 'Playlists',
    10: 'Playlist detail',
    11: 'Liked songs',
    4: 'Settings',
    6: 'Now Playing',
    7: 'Queue',
    8: 'Lyrics',
    12: 'Equalizer',
    13: 'Playback speed',
    14: 'Sleep timer',
    15: 'Track info',
    16: 'Song options',
    17: 'Streaming options',
    18: 'Add to playlist',
    19: 'Playlist options',
    20: 'Create playlist',
    21: 'Rename playlist',
    22: 'Delete playlist',
    23: 'Import and export',
    24: 'Restore backup',
    25: 'Import playlists',
    26: 'Import complete',
    27: 'Add music',
    28: 'Download progress',
    29: 'Lyric timing',
    30: 'Sort library',
    31: 'Player More',
    32: 'Remove song',
    33: 'Remove selection',
    34: 'Clear history',
    35: 'Save EQ preset',
    36: 'Playlist row menu',
    37: 'External sources',
    38: 'Clear cache',
    39: 'About Pear Music',
    40: 'Licenses',
    41: 'Update available',
    42: 'Update progress',
    43: 'Ready to install',
    44: 'Update retry',
    45: 'Verification warning',
    46: 'Install access',
    47: 'Visualizer access',
    48: 'Blocked access',
    49: 'Startup recovery',
    50: 'Empty library',
    51: 'No results',
    52: 'Search loading',
    53: 'Search error',
    54: 'Resource overlay',
    55: 'Fullscreen video',
    56: 'Landscape player',
    57: 'Landscape queue',
    58: 'Compact window',
    59: 'Library selection',
    60: 'Engine tools',
    61: 'Empty playlists',
    62: 'Notice',
    63: 'Settings sections',
    64: 'File menu',
    65: 'Playback menu',
    66: 'Help menu',
    67: 'Buffering',
    68: 'Playback error',
    69: 'Mini player',
  };
  static final _tracks = [
    for (final (i, track) in const [
      ('Night Ferry', 'North Pier'),
      ('Glass Harbour', 'April West'),
      ('Night Swim', 'Lake District'),
      ('Coast Road', 'The Low Lights'),
      ('Night Bus', 'Kota'),
      ('Half Past Midnight', 'North Pier'),
      ('Night Shift', 'Paper Planes'),
      ('High Water', 'Fern Bay'),
      ('Late Night Radio', 'FM Coast'),
      ('Night Bloom', 'April West'),
      ('Low Tide', 'North Pier'),
      ('Quiet Nights', 'The Low Lights'),
      ('Nightfall', 'Fern Bay'),
      ('Daybreak', 'Kota'),
      ('First Light', 'North Pier'),
      ('Midnight Signal', 'Paper Planes'),
      ('Morning Ferry', 'Lake District'),
    ].indexed)
      YouTubeSearchResult(
        videoId: 'preview-$i',
        title: track.$1,
        author: track.$2,
        isLive: i == 8,
        duration: i == 8 ? null : Duration(seconds: 178 + (i * 27) % 128),
      ),
  ];
  bool phone = true;
  int tab = 5;

  bool available(int id) => phone
      ? !const {36, 58, 60, 64, 65, 66}.contains(id)
      : !const {46, 47, 48, 56, 57}.contains(id);

  int toolGeneration = 0;
  int sampleIndex = 0;
  int playlistIndex = 0;

  void nextCover() {
    if (tab >= 19 && tab <= 26) {
      setState(() {
        playlistIndex++;
        toolGeneration++;
      });
      return;
    }
    if (tab == 17) {
      setState(() {
        sampleIndex = (sampleIndex + 1) % _tracks.length;
        toolGeneration++;
      });
      return;
    }
    final player = context.read<PlayerService>();
    final songs = context.read<LibraryService>().songs;
    if (songs.isEmpty) return;
    final index = songs.indexWhere((s) => s.id == player.currentSong?.id);
    player.currentSong = songs[(index + 1) % songs.length];
    player.updateQueue(songs, sourceId: 'gallery', sourceTitle: 'Library');
    context.read<PlayerTheme>().reapply();
    setState(() {
      if (tab == 16 || tab == 18 || tab >= 27) toolGeneration++;
    });
  }

  @override
  Widget build(BuildContext context) {
    final dots = context.watch<IdentityService>().reactiveDotsEnabled;
    final size = phone
        ? (tab >= 55 && tab <= 57 ? const Size(844, 390) : const Size(390, 844))
        : tab == 63
        ? const Size(592, 760)
        : tab == 58 || tab == 69
        ? const Size(810, 720)
        : const Size(1440, 900);
    return Column(
      children: [
        Wrap(
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 14,
          children: [
            SegmentedButton<bool>(
              segments: const [
                ButtonSegment(value: true, label: Text('Android')),
                ButtonSegment(value: false, label: Text('Windows')),
              ],
              selected: {phone},
              onSelectionChanged: (value) => setState(() {
                phone = value.single;
                if (!available(tab)) tab = 5;
              }),
            ),
            DropdownButton<int>(
              value: tab,
              menuMaxHeight: 540,
              items: [
                for (final d in destinations.entries.where(
                  (d) => available(d.key),
                ))
                  DropdownMenuItem(value: d.key, child: Text(d.value)),
              ],
              onChanged: (i) {
                if (i != null) setState(() => tab = i);
              },
            ),
            IconButton(
              tooltip: 'Previous preview',
              onPressed: () => setState(() {
                final items = destinations.keys.where(available).toList();
                tab = items[(items.indexOf(tab) - 1) % items.length];
              }),
              icon: const Icon(Icons.chevron_left_rounded),
            ),
            IconButton(
              tooltip: 'Next preview',
              onPressed: () => setState(() {
                final items = destinations.keys.where(available).toList();
                tab = items[(items.indexOf(tab) + 1) % items.length];
              }),
              icon: const Icon(Icons.chevron_right_rounded),
            ),
            FilterChip(
              label: const Text('Dots'),
              selected: dots,
              onSelected: (on) =>
                  context.read<IdentityService>().setBeatSparks(on),
            ),
            TextButton.icon(
              onPressed: nextCover,
              icon: const Icon(Icons.skip_next_rounded),
              label: const Text('Next cover'),
            ),
            TextButton.icon(
              icon: const Icon(Icons.animation_rounded),
              label: const Text('Animations'),
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => TransitionPreview(phone: phone),
                ),
              ),
            ),
            if (tab >= 12)
              IconButton(
                tooltip: 'Reopen tool',
                icon: const Icon(Icons.replay_rounded),
                onPressed: () => setState(() => toolGeneration++),
              ),
            if (tab >= 24 && tab <= 26) const Text('Sample import'),
            if (tab == 27 || tab == 28) const Text('Sample download'),
            if (tab >= 41 && tab <= 48) const Text('Preview only'),
            if (tab == 55) const Text('Sample frame'),
            if (tab == 8) const Text('Sample lyrics'),
            if (tab == 2 || tab == 9 || tab == 17) const Text('Sample tracks'),
          ],
        ),
        Expanded(
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: FittedBox(
              fit: BoxFit.contain,
              child: SizedBox.fromSize(
                size: size,
                child: Theme(
                  data: Theme.of(context).copyWith(
                    platform: phone
                        ? TargetPlatform.android
                        : TargetPlatform.windows,
                  ),
                  child: MediaQuery(
                    data: MediaQuery.of(
                      context,
                    ).copyWith(size: size, padding: EdgeInsets.zero),
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        const PearBackdrop(),
                        if (dots)
                          BeatSparks.preview(
                            player: context.watch<PlayerService>(),
                          ),
                        KeyedSubtree(
                          key: ValueKey((phone, tab, toolGeneration)),
                          child: PlayerPreview(
                            selection: tab == 59,
                            menu: tab >= 64 && tab <= 66
                                ? destinations[tab]!.split(' ').first
                                : null,
                            menuController: tab >= 64 && tab <= 66
                                ? MenuController()
                                : null,
                            jumpKey: tab == 63
                                ? GlobalKey<PopupMenuButtonState<String>>()
                                : null,
                            buffering: tab == 67,
                            error: tab == 68 ? 'Playback interrupted' : null,
                            lyrics: tab == 8 || tab == 29,
                            queue: tab == 7,
                            lines: const [
                              'I left my coat on the train',
                              'And my ticket in the sleeve',
                              'By the time I reached the stairs',
                              'It was halfway to the sea',
                              'Somewhere past the harbour',
                              'On a seat beside the door',
                              'My pockets full of loose change',
                              'Are travelling once more',
                            ],
                            child: _FrameNavigator(
                              tab >= 12
                                  ? _ReviewTool(
                                      tab,
                                      tab >= 19 ? playlistIndex : sampleIndex,
                                    )
                                  : tab < 6 || tab >= 9
                                  ? Provider<ExplorePreview>.value(
                                      value: ExplorePreview(
                                        _tracks,
                                        query: tab == 9 ? 'Night' : '',
                                      ),
                                      child: HomeShell(
                                        initialTab: switch (tab) {
                                          9 => 2,
                                          10 || 11 => 1,
                                          _ => tab,
                                        },
                                        initialCollection: switch (tab) {
                                          10 =>
                                            context
                                                .read<AppController>()
                                                .playlists
                                                .firstOrNull
                                                ?.id,
                                          11 => WideRail.liked,
                                          _ => null,
                                        },
                                      ),
                                    )
                                  : phone
                                  ? const PlayerScreen()
                                  : tab == 6
                                  ? const _ReviewTheater()
                                  : const HomeShell(),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _ReviewTool extends StatefulWidget {
  const _ReviewTool(this.tab, this.sampleIndex);
  final int sampleIndex;
  final int tab;
  @override
  State<_ReviewTool> createState() => _ReviewToolState();
}

class _ReviewToolState extends State<_ReviewTool> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final player = context.read<PlayerService>();
      final controller = context.read<AppController>();
      final song =
          player.currentSong ?? _GalleryReviewState._tracks.first.toSong();
      final frame = context.findRenderObject()! as RenderBox;
      Offset at(double fraction, double y) =>
          frame.localToGlobal(Offset(frame.size.width * fraction, y));
      void dialog(Widget child) => showDialog<void>(
        context: context,
        useRootNavigator: false,
        builder: (_) => child,
      );
      switch (widget.tab) {
        case 29:
          showLyricSyncSheet(context, song: song, player: player);
        case 30:
          showLibrarySortSheet(context, controller, anchor: at(.62, 332));
        case 31:
          showPlayerMore(context, song, anchor: at(.96, 98));
        case 32:
          confirmLibraryChange(context, Notice.remove, song: song.title);
        case 33:
          confirmLibraryChange(context, Notice.remove, count: 3);
        case 34:
          confirmLibraryChange(context, Notice.history);
        case 35:
          showDialog<String>(
            context: context,
            useRootNavigator: false,
            builder: (_) => const SavePresetDialog(),
          );
        case 36:
          showPlaylistSongMenu(context, at(.39, 340));
        case 37:
          showExternalSourcesDialog(context, controller.identity);
        case 38:
          confirmLibraryChange(context, Notice.cache);
        case 39:
          showPearMusicAboutDialog(context);
        case 40:
          openPearLicenses(context);
        case 41 || 42 || 43 || 44 || 45:
          void close() => Navigator.pop(context);
          dialog(
            UpdatePanel(
              info: UpdateInfo(
                hasUpdate: true,
                currentVersion: '6.5.0',
                latestVersion: UpdateService.currentVersion,
                htmlUrl: '',
                zipUrl: '',
                apkUrl: '',
                verified: widget.tab != 45,
                releaseNotes:
                    'Preview of the new player controls, library tools and lyrics editor.',
              ),
              platform: Theme.of(context).platform,
              downloading: widget.tab == 42,
              ready: widget.tab == 43,
              error: widget.tab == 44
                  ? 'Connection interrupted. Check your network and try again.'
                  : null,
              total: 32 * 1048576,
              received: 18 * 1048576,
              onCancel: close,
              onRelease: close,
              onUpdate: close,
            ),
          );
        case 46:
          dialog(InstallPermissionDialog(onSettings: () {}));
        case 47 || 48:
          showDialog<bool>(
            context: context,
            useRootNavigator: false,
            builder: (_) => widget.tab == 47
                ? const VisualizerExplainDialog()
                : const VisualizerBlockedDialog(),
          );
        case 57:
          showModalBottomSheet<void>(
            context: context,
            backgroundColor: Colors.transparent,
            isScrollControlled: true,
            constraints: const BoxConstraints(maxWidth: 600),
            builder: (_) => SizedBox(
              height: frame.size.height * .9,
              child: PlayerQueuePanel(
                player: player,
                accent: Theme.of(context).colorScheme.primary,
              ),
            ),
          );
        case 63:
          PlayerPreview.of(context)?.jumpKey?.currentState?.showButtonMenu();
        case 64 || 65 || 66:
          if (Theme.of(context).platform == TargetPlatform.windows) {
            PlayerPreview.of(context)?.menuController?.open();
          }
        case 62:
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Row(
                children: [
                  const Icon(
                    Icons.music_note_rounded,
                    color: Color(0xff78e9c4),
                  ),
                  const SizedBox(width: 12),
                  Text(
                    'Added to playlist',
                    style: TextStyle(
                      fontFamily:
                          Theme.of(context).platform == TargetPlatform.android
                          ? 'Roboto'
                          : 'Segoe UI',
                    ),
                  ),
                ],
              ),
              behavior: SnackBarBehavior.floating,
            ),
          );

        case 12:
          showEqualizerDialog(context, player);
        case 13:
          showPlaybackSpeedDialog(context, player);
        case 14:
          showSleepTimerDialog(context, player);
        case 15:
          StreamQualityInfoDialog.show(context);
        case 16 || 17:
          _openOptions(player);
        case 18:
          final song = player.currentSong;
          if (song != null) {
            showAddToPlaylistSheet(
              context,
              context.read<AppController>(),
              song,
            );
          }
        case 27 || 28:
          final controller = context.read<AppController>();
          final song =
              player.currentSong ?? _GalleryReviewState._tracks.first.toSong();
          final job = sampleDownload(song);
          if (widget.tab == 27) {
            final box = context.findRenderObject()! as RenderBox;
            openAddMusic(
              context,
              controller,
              sample: job,
              anchor: box.localToGlobal(Offset(box.size.width * .59, 78)),
            );
          } else {
            showDownloadProgress(context, controller, job);
          }
        case 23:
          final box = context.findRenderObject()! as RenderBox;
          openImportExport(
            context,
            context.read<AppController>(),
            anchor: box.localToGlobal(Offset(box.size.width * .63, 94)),
          );
        case 24 || 25:
          showTransferSample(
            context,
            context.read<AppController>(),
            playlist: widget.tab == 25,
          );
        case 26:
          showImportComplete(context, context.read<AppController>(), 24);
        case 20:
          PlaylistsScreen.createPlaylist(
            context,
            context.read<AppController>(),
          );
        case 21 || 22:
          final items = context.read<AppController>().playlists;
          if (items.isNotEmpty) {
            editPlaylist(
              context,
              items[widget.sampleIndex % items.length],
              delete: widget.tab == 22,
            );
          }
        case 19:
          final lists = context.read<AppController>().playlists;
          if (lists.isNotEmpty) {
            final frame = context.findRenderObject()! as RenderBox;
            openPlaylistOptions(
              context,
              lists[widget.sampleIndex % lists.length],
              anchor: widget.sampleIndex % lists.length == 0
                  ? frame.localToGlobal(const Offset(448, 298))
                  : null,
            );
          }
      }
    });
  }

  Future<void> _openOptions(PlayerService player) async {
    final controller = context.read<AppController>();
    final tracks = _GalleryReviewState._tracks;
    final online = widget.tab == 17;
    final result = online ? tracks[widget.sampleIndex] : null;
    final song =
        result?.toSong() ??
        player.currentSong ??
        Song(
          id: 'gallery-local',
          title: 'Night Ferry',
          artist: 'North Pier',
          fileName: 'Night Ferry.mp3',
          durationMs: 178000,
          size: 0,
          checksum: '',
          addedAt: DateTime(2026),
        );
    final frame = context.findRenderObject()! as RenderBox;
    final action = await showSongOptions(
      context,
      song,
      result: result,
      anchor: frame.localToGlobal(
        online ? const Offset(896, 264) : Offset(frame.size.width - 58, 96),
      ),
    );
    if (!mounted || action == null) return;
    // Gallery has only placeholder files and sample search IDs.
    switch (action) {
      case SongOption.audio || SongOption.video:
        await showDownloadProgress(
          context,
          controller,
          sampleDownload(
            song,
            title: result?.title,
            videoHeight: action == SongOption.video ? 720 : null,
          ),
        );
      case SongOption.favorite:
        await controller.toggleFavorite(song.id, song: song);
      case SongOption.copy:
        await Clipboard.setData(
          ClipboardData(text: result?.title ?? song.title),
        );
      case SongOption.playlist:
        await showAddToPlaylistSheet(context, controller, song);
      case SongOption.next:
        controller.playNext(song);
      case SongOption.queue:
        controller.addToQueue(song);
      default:
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('${action.label} is preview only in Pear Gallery'),
          ),
        );
    }
  }

  @override
  Widget build(BuildContext context) {
    final phone = Theme.of(context).platform == TargetPlatform.android;
    switch (widget.tab) {
      case 29 || 31 || 35 || 56 || 57:
        return phone ? const PlayerScreen() : const HomeShell();
      case 34:
        return const HomeShell(initialTab: 3);
      case 36:
        return const HomeShell(initialTab: 1);
      case 49:
        return StartupRecovery(
          error:
              'The library could not be opened. Check that the storage location is available.',
          busy: false,
          retry: () {},
          reset: () {},
        );
      case 50 || 61:
        return Scaffold(
          body: widget.tab == 50
              ? EmptyLibrary(onAdd: () {})
              : EmptyPlaylists(onCreate: () {}),
        );
      case 51 || 52 || 53:
        return Scaffold(
          body: Center(
            child: switch (widget.tab) {
              51 => const ExploreStatePanel.noResults('Night sky'),
              52 => const ExploreStatePanel.searching(),
              _ => ExploreStatePanel.searchError(
                'Check your connection and try again.',
                () {},
              ),
            },
          ),
        );
      case 54:
        return const Stack(children: [HomeShell(), ResourceOverlay()]);
      case 55:
        return const PlayerFullscreenPage(preview: true);
      case 63:
        return const SettingsScreen();
      case 67 || 68:
        return phone ? const PlayerScreen() : const HomeShell();
      case 60:
        return const SettingsScreen(initialSection: 'Engine tools');
    }
    if (widget.tab >= 37 && widget.tab <= 48) {
      return const HomeShell(initialTab: 4);
    }
    if (widget.tab >= 27) {
      return Provider<ExplorePreview>.value(
        value: ExplorePreview(_GalleryReviewState._tracks),
        child: const HomeShell(initialTab: 0),
      );
    }
    if (widget.tab >= 23) return const HomeShell(initialTab: 0);
    if (widget.tab >= 19) return const HomeShell(initialTab: 1);
    if (widget.tab == 17) {
      return Provider<ExplorePreview>.value(
        value: ExplorePreview(
          _GalleryReviewState._tracks,
          query: _GalleryReviewState._tracks[widget.sampleIndex].title
              .split(' ')
              .first,
        ),
        child: const HomeShell(initialTab: 2),
      );
    }
    return Theme.of(context).platform == TargetPlatform.android
        ? const PlayerScreen()
        : const HomeShell();
  }
}

class _ReviewTheater extends StatefulWidget {
  const _ReviewTheater();
  @override
  State<_ReviewTheater> createState() => _ReviewTheaterState();
}

class _ReviewTheaterState extends State<_ReviewTheater> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) HomeShell.requestPanel(theater: true);
    });
  }

  @override
  Widget build(BuildContext context) => const HomeShell();
}
