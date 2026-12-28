import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:just_audio_media_kit/just_audio_media_kit.dart';
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'controllers/app_controller.dart';
import 'theme/glass.dart';
import 'screens/home_shell.dart';
import 'services/debug_control.dart';
import 'services/test_control.dart';
import 'services/debug_log.dart';
import 'services/desktop_raster_cache.dart';
import 'services/history_service.dart';
import 'services/identity_service.dart';
import 'services/library_service.dart';
import 'services/song_length_reader.dart';
import 'services/lyrics_display.dart';
import 'services/media_keys.dart';
import 'services/media_session.dart';
import 'services/pear_audio_handler.dart';
import 'services/player_service.dart';
import 'services/player_theme.dart';
import 'services/self_test_service.dart';
import 'services/session_diagnostics.dart';
import 'services/video_service.dart';
import 'services/window_focus.dart';
import 'services/window_occlusion.dart';
import 'services/window_title.dart';
import 'services/youtube_service.dart';
import 'widgets/beat_sparks.dart';
import 'widgets/local_artwork.dart';
import 'widgets/immersion_filter.dart';
import 'widgets/pear_backdrop.dart';
import 'widgets/playback_shortcuts.dart';
import 'widgets/resource_overlay.dart';

Future<void> main([List<String> args = const []]) async {
  runZonedGuarded(() async {
    SessionDiagnostics.init();
    if (Platform.isAndroid) {
      AndroidArtworkBinding();
    } else {
      WidgetsFlutterBinding.ensureInitialized();
    }
    // Windows: feed WM_ACTIVATE focus changes to the visualizer widgets so
    // they can pause rendering while the window is open but not in use.
    WindowFocus.init();

    if (args.contains(SelfTestService.flag)) {
      await SelfTestService.run(args);
      return;
    }

    // Windows: park rendering while the window is minimized or entirely
    // covered, which otherwise piles up native memory.
    WindowOcclusion.start(enabled: !args.contains('--no-occlusion'));

    // Flutter's decoded images and Skia's GPU resources have separate budgets.
    // Keep room for covers and glyphs without retaining large transition
    // surfaces on Windows, where integrated graphics share system memory.
    final windows = !kIsWeb && Platform.isWindows;
    if (windows) DesktopRasterCache.initialize();
    final images = PaintingBinding.instance.imageCache;
    // Bound idle decodes independently of live artwork. Flutter still keeps
    // the full-resolution image while the card or a row is using it.
    images.maximumSizeBytes = (windows ? 2 : 4) * 1024 * 1024;
    images.maximumSize = windows ? 32 : 48;

    // Mirror every debugPrint into a rotating peerm_debug.log file so release
    // builds (no console on Windows) can still be diagnosed in the field:
    // post-transfer lag, resend loops and reconnect churn all leave traces.
    final originalDebugPrint = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null) DebugLog.write(message, echo: false);
      originalDebugPrint(message, wrapWidth: wrapWidth);
    };

    // Replace default error widget with a resilient fallback UI
    ErrorWidget.builder = (FlutterErrorDetails details) {
      return PearMusicErrorWidget(details: details);
    };

    // Enables the media_kit backend for Windows audio playback.
    // Keep demuxer buffers in RAM, with a smaller history on Windows.
    // Keep the 0.5 s WASAPI output buffer for brief CPU/UI/video spikes and
    // disable scaletempo pitch mode so speed/crossfade calls never clobber EQ.
    try {
      JustAudioMediaKit.bufferSize = (windows ? 2 : 4) * 1024 * 1024;
      JustAudioMediaKit.backBufferSize = (windows ? 512 : 1536) * 1024;
      JustAudioMediaKit.audioBufferSeconds = 0.5;
      JustAudioMediaKit.cacheOnDisk = false;
      JustAudioMediaKit.pitch = false;
      JustAudioMediaKit.ensureInitialized();
    } catch (e) {
      debugPrint('[pearmusic] JustAudioMediaKit.ensureInitialized error: $e');
    }

    // Swallow + log any unhandled async/plugin exception instead of letting it
    // take the app down.
    FlutterError.onError = (details) {
      debugPrint('[pearmusic] FlutterError: ${details.exception}');
      debugPrint('[pearmusic] ${details.toString()}');
      debugPrint('[pearmusic] ${details.stack}');
    };
    WidgetsBinding.instance.platformDispatcher.onError =
        (Object error, StackTrace stack) {
      debugPrint('[pearmusic] Unhandled platform exception: $error');
      debugPrint('[pearmusic] $stack');
      return true; // handled (keep the app alive)
    };

    try {
      await _bootstrapAndRunApp(args);
    } catch (error, stack) {
      debugPrint('[pearmusic] Bootstrap initialization error: $error');
      debugPrint('[pearmusic] $stack');
      runApp(
        PearMusicBootstrapErrorApp(
          error: error,
          stackTrace: stack,
          onRetry: () => _bootstrapAndRunApp(args),
        ),
      );
    }
  }, (error, stack) {
    debugPrint('[pearmusic] Uncaught zone exception: $error');
    debugPrint('[pearmusic] $stack');
  });
}

Future<PearAudioHandler?> _startAndroidAudio() async {
  try {
    return await AudioService.init(
      builder: () => PearAudioHandler(),
      config: const AudioServiceConfig(
        androidNotificationChannelId: 'com.peerm.peerm_app.channel.audio',
        androidNotificationChannelName: 'Audio playback',
        androidNotificationIcon: 'mipmap/ic_notification',
        androidStopForegroundOnPause: false,
        androidNotificationOngoing: false,
        // Sample large notification bitmaps during decode. The player and
        // library still use the original image and their own sizing rules.
        artDownscaleWidth: 512,
        artDownscaleHeight: 512,
      ),
    );
  } catch (e) {
    debugPrint('[pearmusic] AudioService.init error: $e');
    return null;
  }
}

Future<void> _bootstrapAndRunApp(List<String> args) async {
  final library = LibraryService();
  PearAudioHandler? audioHandler;
  final SharedPreferences prefs;
  if (Platform.isAndroid) {
    // No player or UI observes the library until all three operations finish.
    final startup = await (
      _startAndroidAudio(),
      SharedPreferences.getInstance(),
      library.init(),
    ).wait;
    audioHandler = startup.$1;
    prefs = startup.$2;
  } else {
    final preferences = SharedPreferences.getInstance();
    if (Platform.isWindows) {
      try {
        JustAudioMediaKit.prepareFirstEngine();
      } catch (error) {
        debugPrint('[player] Will initialize on demand: $error');
      }
    }
    prefs = await preferences;
  }
  final identity = IdentityService(prefs);
  await LyricsDisplay.init(prefs);
  final history = HistoryService(prefs);
  final player = PlayerService(
    library,
    identity: identity,
    audioHandler: audioHandler,
    history: history,
  );
  // Hardware media keys (Windows forwards WM_APPCOMMAND over this channel).
  MediaKeys.init(player);
  // Windows taskbar / volume-flyout media panel (System Media Transport
  // Controls).
  MediaSession.init(player);
  // Desktop window caption follows the playing song.
  WindowTitle.init(player);
  final youtube = YoutubeService();
  // Avoid competing with Windows library reads and the first frame for disk
  // access. The updater still runs once per session, even on a silent launch.
  if (Platform.isWindows) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(YoutubeService.checkDesktopYtDlpUpdate());
      unawaited(YoutubeService.cleanupOrphanedTempDirs());
    });
  } else {
    unawaited(YoutubeService.cleanupOrphanedTempDirs());
  }

  final controller = AppController(
    identity: identity,
    library: library,
    player: player,
    youtube: youtube,
    history: history,
  );
  if (Platform.isAndroid) {
    await controller.initWithLoadedLibrary();
  } else {
    await controller.init();
  }
  // Lengths for the library's length column, read in the background.
  SongLengthReader.attach(library);

  // App-wide theme that follows the currently-playing song's artwork colour.
  final playerTheme = PlayerTheme(player);
  unawaited(startDebugControl(controller));
  // Only when launched with --control-port and --control-token (automated
  // checks); a normal launch opens nothing. See test_control.dart.
  final video = VideoService(player, library, identity);
  unawaited(
    controlArgsWithFile(args).then(
      (a) => startTestControl(controller, a, video: video),
    ),
  );
  runApp(PearMusicApp(
    controller: controller,
    playerTheme: playerTheme,
    history: history,
    video: video,
  ));
}

class PearMusicApp extends StatelessWidget {
  final AppController controller;
  final PlayerTheme playerTheme;
  final HistoryService history;
  final VideoService? video;
  const PearMusicApp({
    super.key,
    required this.controller,
    required this.playerTheme,
    required this.history,
    this.video,
  });

  /// Routes pushed by a check driving the app (the control port's `/player`)
  /// go through this navigator. Null until the app is built.
  static final GlobalKey<NavigatorState> navigatorKey =
      GlobalKey<NavigatorState>();

  /// Root boundary used by the control port's `/shot` endpoint to capture a
  /// live PNG screenshot in any build mode without focusing the window.
  static final GlobalKey shotKey = GlobalKey();

  @override
  Widget build(BuildContext context) {
    return MultiProvider(
      providers: [
        ChangeNotifierProvider<AppController>.value(value: controller),
        ChangeNotifierProvider<IdentityService>.value(value: controller.identity),
        ChangeNotifierProvider<LibraryService>.value(value: controller.library),
        ChangeNotifierProvider<PlayerService>.value(value: controller.player),
        ChangeNotifierProvider<HistoryService>.value(value: history),
        ChangeNotifierProvider<PlayerTheme>.value(value: playerTheme),
        if (video != null)
          ChangeNotifierProvider<VideoService>.value(value: video!),
      ],
      // The whole app's theme is re-seeded from the current song's artwork
      // colour (dark mode preserved), so the colour follows the music app-wide
      // (not just on the player). AnimatedTheme fades between themes when the
      // song changes so the colour shift is graceful, not a hard snap.
      child: Builder(
        builder: (context) {
          final baseTheme = context.watch<PlayerTheme>().theme;
          // Notices (Removed, Undo, saved...) use the Graphite panel like the
          // dialogs.
          final theme = baseTheme.copyWith(
            snackBarTheme: baseTheme.snackBarTheme.copyWith(
              backgroundColor: PearGlassTokens.angularPanel,
              actionTextColor: baseTheme.colorScheme.primary,
              shape: PearGlassTokens.angularShape(),
            ),
          );
          // Flutter 3.44.9's Windows AccessibilityBridge can access-violate in
          // CreateRemoveReparentedNodesUpdate when overlays/dialogs/snackbars
          // reparent semantics nodes while UIA is active; keep semantics
          // excluded on Windows until the pinned engine is upgraded.
          return RepaintBoundary(
            key: PearMusicApp.shotKey,
            child: ExcludeSemantics(
              excluding: !kIsWeb && Platform.isWindows,
              child: MaterialApp(
              title: 'Pear Music',
              debugShowCheckedModeBanner: false,
              theme: theme,
              navigatorKey: PearMusicApp.navigatorKey,
            // App-wide playback keys (media keys and Ctrl+Alt combos) wrap
            // every route, so they work from any screen while a song is
            // loaded. Text fields keep priority, so typing never triggers
            // playback.
            builder: (context, child) {
              final mediaQuery = MediaQuery.of(context);
              // A phone held sideways scales its text like the same phone
              // upright, not like a 900 px wide window.
              final sideways = mediaQuery.size.height < 500;
              final width = sideways
                  ? mediaQuery.size.shortestSide
                  : mediaQuery.size.width;

              // Responsive text and layout scaling:
              // Standard mobile reference width is ~392 logical px.
              // On compact phones (width <= 360), text scales gently (~0.92) to prevent clipping.
              // On standard phones (390-412), scale is 1.0.
              // On larger viewports (430+), scale gently expands (up to 1.15) for legibility.
              final effectiveWidth = width > 520 ? 460.0 : width;
              final double dynamicScale =
                  (effectiveWidth / 392.0).clamp(0.88, 1.15);
              final clampedTextScaler = mediaQuery.textScaler.clamp(
                minScaleFactor: 0.85 * dynamicScale,
                maxScaleFactor: 1.25 * dynamicScale,
              );

              final grade = context.select<AppController, int>(
                (c) => c.identity.colorGrade,
              );
              final softBlur = context.select<AppController, bool>(
                (c) => c.identity.softBlur,
              );
              final showResourceOverlay = context.select<AppController, bool>(
                (c) => c.identity.resourceOverlay,
              );
              Widget appChild = child ?? const SizedBox.shrink();
              // The short screen gets a lower top bar.
              if (sideways) {
                final theme = Theme.of(context);
                appChild = Theme(
                  data: theme.copyWith(
                    appBarTheme: theme.appBarTheme.copyWith(toolbarHeight: 44),
                  ),
                  child: appChild,
                );
              }

              // The room behind every route: the ambient canvas plus a faint
              // pear watermark, painted once by PearBackdrop. Screens keep
              // transparent Scaffold backgrounds so it shows through, and
              // AnimatedTheme still fades the colour when the song changes.
              return MediaQuery(
                data: mediaQuery.copyWith(textScaler: clampedTextScaler),
                child: PlaybackShortcuts(
                  // The filter sits over everything.
                  child: ImmersionFilter(
                    grade: grade,
                    softBlur: softBlur,
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        const PearBackdrop(),
                        // Over the background, under every screen, bar,
                        // menu and sheet.
                        Builder(
                          builder: (context) => BeatSparks(
                            enabled: context.select<AppController, bool>(
                              (c) =>
                                  c.identity.synthesizerBar &&
                                  c.identity.beatSparks &&
                                  !c.identity.reducedEffects,
                            ),
                            player: context.read<AppController>().player,
                          ),
                        ),
                        appChild,
                        if (showResourceOverlay) const ResourceOverlay(),
                      ],
                    ),
                  ),
                ),
              );
            },
            home: const _MessagesListener(child: HomeShell()),
            ),
            ),
          );
        },
      ),
    );
  }
}

/// Resilient error widget used when widget tree rendering fails.
class PearMusicErrorWidget extends StatelessWidget {
  final FlutterErrorDetails details;
  const PearMusicErrorWidget({super.key, required this.details});

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.transparent,
      child: Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(
                Icons.warning_amber_rounded,
                color: Colors.amber,
                size: 28,
              ),
              const SizedBox(height: 6),
              Text(
                'Unable to display this item',
                style: Theme.of(context).textTheme.labelSmall?.copyWith(
                  fontSize: 12,
                  fontWeight: FontWeight.w500,
                  color: Colors.white70,
                ),
                textAlign: TextAlign.center,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Fallback recovery UI shown if application initialization fails during bootstrap.
class PearMusicBootstrapErrorApp extends StatefulWidget {
  final Object error;
  final StackTrace stackTrace;
  final Future<void> Function() onRetry;

  const PearMusicBootstrapErrorApp({
    super.key,
    required this.error,
    required this.stackTrace,
    required this.onRetry,
  });

  @override
  State<PearMusicBootstrapErrorApp> createState() => _PearMusicBootstrapErrorAppState();
}

class _PearMusicBootstrapErrorAppState extends State<PearMusicBootstrapErrorApp> {
  bool _isRetrying = false;
  String? _retryError;

  Future<void> _handleRetry() async {
    setState(() {
      _isRetrying = true;
      _retryError = null;
    });
    try {
      await widget.onRetry();
    } catch (e) {
      if (mounted) {
        setState(() {
          _isRetrying = false;
          _retryError = e.toString();
        });
      }
    }
  }

  Future<void> _handleResetAndRetry() async {
    setState(() {
      _isRetrying = true;
      _retryError = null;
    });
    try {
      final dir = await getApplicationSupportDirectory();
      final stateFile = File('${dir.path}/peerm_server_state.json');
      if (await stateFile.exists()) {
        await stateFile.delete();
      }
      final preferences = SharedPreferences.getInstance();
  if (Platform.isWindows) {
    try {
      JustAudioMediaKit.prepareFirstEngine();
    } catch (error) {
      debugPrint('[player] Will initialize on demand: $error');
    }
  }
  final prefs = await preferences;
      await prefs.clear();
      await widget.onRetry();
    } catch (e) {
      if (mounted) {
        setState(() {
          _isRetrying = false;
          _retryError = e.toString();
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Pear Music Startup Error',
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark(useMaterial3: true),
      home: Scaffold(
        body: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 480),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    const Icon(
                      Icons.error_outline_rounded,
                      size: 56,
                      color: Colors.orangeAccent,
                    ),
                    const SizedBox(height: 16),
                    Text(
                      'Unable to Start Pear Music',
                      style: Theme.of(context).textTheme.titleLarge?.copyWith(
                        fontWeight: FontWeight.bold,
                      ),
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 12),
                    Text(
                      _retryError ?? widget.error.toString(),
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        fontSize: 13,
                        color: Colors.white70,
                      ),
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 24),
                    if (_isRetrying)
                      const CircularProgressIndicator()
                    else ...[
                      FilledButton.icon(
                        onPressed: _handleRetry,
                        icon: const Icon(Icons.refresh_rounded),
                        label: const Text('Retry Startup'),
                      ),
                      const SizedBox(height: 12),
                      OutlinedButton.icon(
                        onPressed: _handleResetAndRetry,
                        icon: const Icon(Icons.cleaning_services_rounded),
                        label: const Text('Reset Cached State & Retry'),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Shows controller.messages as SnackBars.
class _MessagesListener extends StatefulWidget {
  final Widget child;
  const _MessagesListener({required this.child});

  @override
  State<_MessagesListener> createState() => _MessagesListenerState();
}

class _MessagesListenerState extends State<_MessagesListener> {
  StreamSubscription<String>? _sub;

  @override
  void initState() {
    super.initState();
    final controller = context.read<AppController>();
    _sub = controller.messages.listen((message) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(message),
          behavior: SnackBarBehavior.floating,
        ),
      );
    });
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
