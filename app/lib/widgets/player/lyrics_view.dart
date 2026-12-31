import 'dart:async';
import 'dart:ui' show PointerDeviceKind;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../../models/song.dart';
import '../../services/artwork_palette.dart';
import '../../services/lyrics_display.dart';
import '../../services/loudness_service.dart';
import '../../services/lyrics_service.dart';
import '../../services/player_service.dart';
import 'lyric_sync_sheet.dart';
import 'player_preview.dart';
import 'package:flutter/rendering.dart' show ScrollDirection;

/// Synchronized lyric display: the current line, centred in the card, lights
/// up word by word as it is sung (by the lyrics' own word timing when they
/// have it, otherwise an estimate spread across the line).
class LyricsView extends StatefulWidget {
  final Song song;
  final PlayerService player;
  final Color? accent;
  final double size;
  final bool isVisible;

  /// Space kept free at the bottom of the card (the visualizer's bars); the
  /// line is centred in what is left above it.
  final double bottomInset;

  /// Every line in a list that follows the song (the new player's full-height
  /// lyrics), instead of the one line in the card. Tap a line to jump to it.
  final bool scrolling;

  const LyricsView({
    super.key,
    required this.song,
    required this.player,
    this.accent,
    required this.size,
    this.isVisible = true,
    this.bottomInset = 0,
    this.scrolling = false,
  });

  @override
  State<LyricsView> createState() => _LyricsViewState();
}

class _LyricsViewState extends State<LyricsView>
    with WidgetsBindingObserver, SingleTickerProviderStateMixin {
  List<LyricLine> _lyrics = const [];
  bool _isLoading = false;
  bool _browsing = false;
  bool _sample = false;
  bool _timed = false;
  Size? _lastViewport;
  double? _lastFontSize;
  int _activeIndex = -1;
  StreamSubscription<Duration>? _positionSub;

  /// Whether a lyrics lookup was ever started. The card is mounted (hidden)
  /// even while the artwork is showing, so nothing is fetched until the card
  /// is actually opened the first time; after that, song changes keep it
  /// current so flipping back shows the right lyrics without a reload.
  bool _lyricsRequested = false;

  /// The song position, advanced every frame between the player's position
  /// updates (4 a second) so the glow moves smoothly through the line.
  final ValueNotifier<Duration> _sweepPosition = ValueNotifier(Duration.zero);
  late final Ticker _sweepTicker;
  Duration _anchorPosition = Duration.zero;
  final Stopwatch _sinceAnchor = Stopwatch();
  int _spansIndex = -1;
  List<LyricSpan> _spans = const [];

  /// [_spans] cut into letters, each with the moment it is sung.
  List<({String text, Duration at})> _glyphs = const [];
  bool _isForeground = true;

  /// The page this view sits on is sliding away. The per-frame sweep and the
  /// line changes would compete with the close animation for frames, so they
  /// rest until the page is gone (or comes back, if the close is cancelled).
  bool _closing = false;
  Animation<double>? _routeAnimation;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final animation = ModalRoute.of(context)?.animation;
    if (animation == _routeAnimation) return;
    _routeAnimation?.removeStatusListener(_onRouteStatus);
    _routeAnimation = animation;
    animation?.addStatusListener(_onRouteStatus);
  }

  void _onRouteStatus(AnimationStatus status) {
    final closing = status == AnimationStatus.reverse;
    if (closing == _closing) return;
    _closing = closing;
    _syncSweepTicker();
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _sweepTicker = createTicker(_onSweepTick);
    widget.player.scrubbingPositionNotifier.addListener(_onScrubbingChanged);
    ArtworkPalette.paletteNotifier.addListener(_onPaletteUpdated);
    LyricsDisplay.mode.addListener(_onPaletteUpdated);
    LyricsDisplay.wordGlow.addListener(_onPaletteUpdated);
    LyricsDisplay.glowDelayMs.addListener(_onPaletteUpdated);
    LyricsDisplay.textScale.addListener(_onPaletteUpdated);
    _ensureLyricsLoaded();
  }

  void _onPaletteUpdated() {
    if (mounted) setState(() {});
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final isForeground = state == AppLifecycleState.resumed;
    if (_isForeground != isForeground) {
      _isForeground = isForeground;
      _updateSubscriptionState();
      if (_isForeground && widget.isVisible) {
        _snapToCurrentPosition();
      }
    }
  }

  @override
  void didUpdateWidget(LyricsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.player != widget.player) {
      oldWidget.player.scrubbingPositionNotifier.removeListener(
        _onScrubbingChanged,
      );
      widget.player.scrubbingPositionNotifier.addListener(_onScrubbingChanged);
      _positionSub?.cancel();
      _positionSub = null;
      _updateSubscriptionState();
    }
    if (oldWidget.song.id != widget.song.id) {
      // Reload for the new song only if lyrics were looked up before or are
      // on screen; a card that was never opened must not fetch for every
      // track that plays.
      if (_lyricsRequested || widget.isVisible) {
        _loadLyrics();
      } else {
        _updateSubscriptionState();
      }
    } else if (widget.isVisible != oldWidget.isVisible) {
      _updateSubscriptionState();
      if (widget.isVisible && _isForeground) {
        _snapToCurrentPosition();
      }
    }
  }

  /// Starts the first lyrics lookup, and only that: hidden lyrics do no work.
  void _ensureLyricsLoaded() {
    if (_lyricsRequested || !widget.isVisible) return;
    _loadLyrics();
  }

  /// Listens to the position only while lyrics are on screen. The position
  /// stream is shared (broadcast), and a paused broadcast subscription keeps
  /// every event it misses, so hidden lyrics cancel instead of pausing: hours
  /// in the background would otherwise pile up and replay as a burst.
  void _updateSubscriptionState() {
    _ensureLyricsLoaded();
    final shouldListen =
        _lyrics.isNotEmpty && _isForeground && widget.isVisible;
    if (shouldListen && _positionSub == null) {
      _positionSub = widget.player.positionStream.listen(_onPositionUpdate);
    } else if (!shouldListen && _positionSub != null) {
      _positionSub!.cancel();
      _positionSub = null;
    }
    _syncSweepTicker();
  }

  /// The length of [LyricsView.song] once the player has loaded it. Right
  /// after a song change the player still reports the previous song's
  /// length, and lyrics picked by that length get saved for good.
  Future<Duration?> _loadedDuration() async {
    final player = widget.player;
    final songId = widget.song.id;
    bool loaded() =>
        player.currentSong?.id == songId &&
        !player.isAdvancing &&
        !player.isLoadingTrack &&
        player.duration != null;
    if (!loaded() && player.currentSong?.id == songId) {
      final ready = Completer<void>();
      void check() {
        if (loaded() && !ready.isCompleted) ready.complete();
      }

      player.addListener(check);
      try {
        await ready.future.timeout(
          const Duration(seconds: 8),
          onTimeout: () {},
        );
      } finally {
        player.removeListener(check);
      }
    }
    return loaded() ? player.duration : null;
  }

  /// Whether the line on screen is lighting up word by word (set in build).
  bool _sweeping = false;

  /// Runs the per-frame clock only while a line is sweeping on screen: a
  /// running ticker makes the device draw every frame, which is wasted when
  /// the whole line is simply lit.
  void _syncSweepTicker() {
    final run =
        _sweeping &&
        !_closing &&
        _positionSub != null &&
        _isForeground &&
        widget.isVisible;
    if (run && !_sweepTicker.isActive) {
      _lastSweepEmit = Duration.zero;
      _sweepTicker.start();
    } else if (!run && _sweepTicker.isActive) {
      _sweepTicker.stop();
    }
  }

  Duration _lastSweepEmit = Duration.zero;
  String? _fitCacheText;
  double? _fitCacheStart;
  double? _fitCacheWidth;
  double? _fitCacheHeight;
  TextScaler? _fitCacheScaler;
  TextDirection? _fitCacheDir;
  double? _fitCacheResult;

  /// Takes a fresh position from the player as the point the sweep runs on
  /// from.
  void _anchorAt(Duration position) {
    _anchorPosition = position;
    _lastSweepEmit = Duration.zero;
    _sinceAnchor
      ..reset()
      ..start();
    _sweepPosition.value = position;
  }

  void _onSweepTick(Duration elapsed) {
    final scrub = widget.player.scrubbingPosition;
    if (scrub != null) {
      _sweepPosition.value = scrub;
      return;
    }
    if (!widget.player.playing) {
      // Hold still while paused, and restart the clock from here so resuming
      // does not first leap ahead by the time spent paused.
      _anchorPosition = _sweepPosition.value;
      _sinceAnchor.reset();
      return;
    }
    // Cap sweep redraws to ~60 Hz so 120-144 Hz panels do not redo text
    // layout twice per human-visible frame.
    if (elapsed != Duration.zero &&
        _lastSweepEmit != Duration.zero &&
        elapsed - _lastSweepEmit < const Duration(milliseconds: 16)) {
      return;
    }
    _lastSweepEmit = elapsed;
    // Never run more than a moment past the last real position, so a stall
    // (buffering) does not let the glow race ahead of the singer.
    final elapsedSinceAnchor = _sinceAnchor.elapsed * widget.player.speed;
    _sweepPosition.value =
        _anchorPosition +
        (elapsedSinceAnchor > const Duration(milliseconds: 600)
            ? const Duration(milliseconds: 600)
            : elapsedSinceAnchor);
  }

  /// [style] with its font made smaller (down to 60%) until [text] fits
  /// [room] when wrapped at its full width.
  TextStyle? _fitToRoom(TextStyle? style, String text, BoxConstraints room) {
    final start = style?.fontSize;
    if (style == null ||
        start == null ||
        !room.hasBoundedWidth ||
        !room.hasBoundedHeight) {
      return style;
    }
    final dir = Directionality.of(context);
    final scaler = MediaQuery.textScalerOf(context);
    if (_fitCacheResult != null &&
        _fitCacheText == text &&
        _fitCacheStart == start &&
        _fitCacheWidth == room.maxWidth &&
        _fitCacheHeight == room.maxHeight &&
        _fitCacheScaler == scaler &&
        _fitCacheDir == dir) {
      return style.copyWith(fontSize: _fitCacheResult);
    }
    final minSize = start * 0.6;
    var size = start;
    while (true) {
      final painter = TextPainter(
        text: TextSpan(
          text: text,
          style: style.copyWith(fontSize: size),
        ),
        textAlign: TextAlign.center,
        textDirection: dir,
        textScaler: scaler,
      )..layout(maxWidth: room.maxWidth);
      final fits = painter.height <= room.maxHeight;
      painter.dispose();
      if (fits || size <= minSize) {
        _fitCacheText = text;
        _fitCacheStart = start;
        _fitCacheWidth = room.maxWidth;
        _fitCacheHeight = room.maxHeight;
        _fitCacheScaler = scaler;
        _fitCacheDir = dir;
        _fitCacheResult = size;
        return style.copyWith(fontSize: size);
      }
      size = (size * 0.92).clamp(minSize, start);
    }
  }

  /// Opacity of words still to be sung: far enough back that the sung part
  /// of the line stands out on any cover.
  static const double _waitingAlpha = 0.30;

  /// How long a letter takes to go from waiting to fully lit.
  static const int _glowRampMicros = 150000;

  /// The colour sung words take in dark-text mode: a very dark shade of the
  /// song accent when it has real colour, otherwise plain [ink]. A pale or
  /// grey accent darkened only a little ends up the same grey as the words
  /// still waiting, and the sweep disappears.
  static Color _deepInk(Color accent, Color ink) {
    final hsl = HSLColor.fromColor(accent);
    if (hsl.saturation < 0.3) return ink;
    return hsl
        .withLightness(0.18)
        .withSaturation(hsl.saturation.clamp(0.0, 0.7))
        .toColor();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _routeAnimation?.removeStatusListener(_onRouteStatus);
    widget.player.scrubbingPositionNotifier.removeListener(_onScrubbingChanged);
    ArtworkPalette.paletteNotifier.removeListener(_onPaletteUpdated);
    LyricsDisplay.mode.removeListener(_onPaletteUpdated);
    LyricsDisplay.wordGlow.removeListener(_onPaletteUpdated);
    LyricsDisplay.glowDelayMs.removeListener(_onPaletteUpdated);
    LyricsDisplay.textScale.removeListener(_onPaletteUpdated);
    _positionSub?.cancel();
    _sweepTicker.dispose();
    _sweepPosition.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  Future<void> _loadLyrics() async {
    _lyricsRequested = true;
    _browsing = false;
    final preview = PlayerPreview.of(context);
    if (preview != null && preview.lines.isNotEmpty) {
      _sample = true;
      _timed = false;
      _lyrics = [
        for (final text in preview.lines)
          LyricLine(timestamp: Duration.zero, text: text, timed: false),
      ];
      _activeIndex = _lyrics.length ~/ 2;
      return;
    }
    setState(() {
      _isLoading = true;
      _lyrics = const [];
      _activeIndex = -1;
      _previousActiveIndex = -1;
      _scrolledIndex = -1;
      _spansIndex = -1;
      _sweeping = false;
    });
    _positionSub?.cancel();
    _positionSub = null;
    _syncSweepTicker();

    // Check if song has local file path
    String? localAudioPath;
    final library = widget.player.library;
    if (library.hasSongFile(widget.song)) {
      localAudioPath = library.songFile(widget.song).path;
    }

    final songId = widget.song.id;
    final lyrics = await LyricsService.getLyrics(
      widget.song,
      localAudioPath: localAudioPath,
      durationLookup: _loadedDuration,
    );

    if (!mounted || widget.song.id != songId) return;

    setState(() {
      _lyrics = lyrics;
      _timed = lyrics.any((line) => line.timed);
      _isLoading = false;
    });

    if (lyrics.isNotEmpty) {
      _updateSubscriptionState();
      if (_isForeground && widget.isVisible) {
        _snapToCurrentPosition();
      }
      // Lyrics saved before word timing was looked up get one background
      // look, and switch over in place if real timing turns up.
      if (LyricsDisplay.wordGlow.value != WordGlowMode.off) {
        unawaited(_upgradeWordTiming(songId, localAudioPath));
      }
    }
  }

  Future<void> _upgradeWordTiming(String songId, String? localAudioPath) async {
    final upgraded = await LyricsService.upgradeWordTiming(
      widget.song,
      localAudioPath: localAudioPath,
      duration: await _loadedDuration(),
    );
    if (upgraded == null || !mounted || widget.song.id != songId) return;
    setState(() {
      _lyrics = upgraded;
      _spansIndex = -1;
    });
    _snapToCurrentPosition();
  }

  void _snapToCurrentPosition() {
    if (_sample || _lyrics.isEmpty) return;
    final currentPos = widget.player.position ?? Duration.zero;
    _anchorAt(currentPos);
    final index = LyricsService.findActiveIndex(_lyrics, currentPos);
    if (index >= 0 && mounted) {
      setState(() {
        if (index != _activeIndex) {
          _previousActiveIndex = _activeIndex;
        }
        _activeIndex = index;
      });
    }
  }

  void _onScrubbingChanged() {
    final scrubPos = widget.player.scrubbingPosition;
    if (scrubPos != null) {
      _onPositionUpdate(scrubPos, isScrubbing: true);
    } else {
      final currentPos = widget.player.position ?? Duration.zero;
      _onPositionUpdate(currentPos, isScrubbing: false);
    }
  }

  void _onPositionUpdate(Duration position, {bool isScrubbing = false}) {
    if (_lyrics.isEmpty ||
        !mounted ||
        !widget.isVisible ||
        !_isForeground ||
        _closing) {
      return;
    }

    // Suppress background audio playback ticks while user is actively dragging the slider
    if (!isScrubbing && widget.player.scrubbingPosition != null) return;

    _anchorAt(position);
    final newIndex = LyricsService.findActiveIndex(_lyrics, position);
    if (newIndex != _activeIndex) {
      setState(() {
        _previousActiveIndex = _activeIndex;
        _activeIndex = newIndex;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final glowColor = widget.accent ?? scheme.primary;
    // Dark text wins earlier for lyrics readability: saturated bright covers
    // (red, pink, orange) read poorly with white text even though the
    // decorative tinting heuristic calls them dark. The heuristic is only a
    // guess, so the Lyrics Options sheet lets the user force the text colour.
    final isLight =
        !widget.scrolling &&
        LyricsDisplay.resolveDarkText(
          mode: LyricsDisplay.mode.value,
          artworkPrefersDarkText: ArtworkPalette.prefersDarkText(widget.song),
        );

    if (_isLoading) {
      return Center(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                width: 28,
                height: 28,
                child: CircularProgressIndicator(
                  strokeWidth: 2.5,
                  color: glowColor,
                ),
              ),
              const SizedBox(height: 12),
              Text(
                'Finding lyrics...',
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: isLight
                      ? const Color(0xFF141416).withValues(alpha: 0.75)
                      : Colors.white.withValues(alpha: 0.70),
                  fontSize: 13,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ],
          ),
        ),
      );
    }

    if (_lyrics.isEmpty) {
      return Center(
        child: SingleChildScrollView(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.lyrics_outlined,
                  size: 38,
                  color: isLight
                      ? const Color(0xFF141416).withValues(alpha: 0.50)
                      : Colors.white.withValues(alpha: 0.50),
                ),
                const SizedBox(height: 10),
                Text(
                  'No lyrics available',
                  textAlign: TextAlign.center,
                  style: theme.textTheme.titleSmall?.copyWith(
                    color: isLight
                        ? const Color(0xFF141416).withValues(alpha: 0.88)
                        : Colors.white.withValues(alpha: 0.85),
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  widget.song.title,
                  textAlign: TextAlign.center,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: isLight
                        ? const Color(0xFF141416).withValues(alpha: 0.55)
                        : Colors.white.withValues(alpha: 0.50),
                    fontSize: 12,
                  ),
                ),
                Wrap(
                  spacing: 8,
                  alignment: WrapAlignment.center,
                  children: [
                    TextButton.icon(
                      onPressed: _loadLyrics,
                      icon: const Icon(Icons.refresh_rounded, size: 16),
                      label: const Text('Retry'),
                      style: TextButton.styleFrom(
                        foregroundColor: isLight
                            ? const Color(0xFF141416)
                            : glowColor,
                        visualDensity: VisualDensity.compact,
                      ),
                    ),
                    TextButton.icon(
                      onPressed: () {
                        showLyricSyncSheet(
                          context,
                          song: widget.song,
                          player: widget.player,
                          initialSearchOpen: true,
                          onLyricsUpdated: _loadLyrics,
                        );
                      },
                      icon: const Icon(Icons.search_rounded, size: 16),
                      label: const Text('Search Lyrics'),
                      style: TextButton.styleFrom(
                        foregroundColor: isLight
                            ? const Color(0xFF141416)
                            : glowColor,
                        visualDensity: VisualDensity.compact,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      );
    }

    if (widget.scrolling) return _buildScrollingLyricsView(glowColor);
    return _buildPopLyricsView(glowColor, isLight: isLight);
  }

  /// White letters with a glow in the song accent; dark letters with a soft
  /// white halo (see [_buildPopLyricsView]).
  List<Shadow> _glow(
    Color glowColor,
    double strength, {
    required bool isLight,
  }) => isLight
      ? [
          Shadow(
            color: Colors.white.withValues(alpha: 0.85 * strength),
            blurRadius: 10.0,
          ),
          Shadow(
            color: Colors.white.withValues(alpha: 0.55 * strength),
            blurRadius: 4.0,
          ),
        ]
      : [
          Shadow(
            color: glowColor.withValues(alpha: 0.85 * strength),
            blurRadius: 8.0,
          ),
          Shadow(
            color: glowColor.withValues(alpha: 0.45 * strength),
            blurRadius: 4.0,
          ),
        ];

  /// The sung line's text: lit letter by letter when it has timing and Word
  /// Glow is on, otherwise lit as a whole. Also keeps the per-frame clock
  /// running only while a line is sweeping.
  Widget Function(TextStyle?) _activeLine({
    required String text,
    required LyricLine? active,
    required Color textColor,
    required Color sungColor,
    required List<Shadow> Function(double) glow,
    TextAlign align = TextAlign.center,
  }) {
    final lineIndex = _activeIndex >= 0 && _activeIndex < _lyrics.length
        ? _activeIndex
        : 0;
    // Word by word unless Word Glow is off: by the line's own word timing
    // when it has it, otherwise by an estimate (see LyricsService.spansFor).
    final canSweep =
        active != null &&
        active.timed &&
        active.text.isNotEmpty &&
        LyricsDisplay.wordGlow.value != WordGlowMode.off;
    if (canSweep && _spansIndex != lineIndex) {
      _spansIndex = lineIndex;
      _spans = LyricsService.spansFor(
        _lyrics,
        lineIndex,
        onsets: LoudnessService.onsetsFor(widget.song),
      );
      _glyphs = LyricsService.glyphTimes(_spans);
    }
    final glyphs = _glyphs;
    final glowDelay = Duration(milliseconds: LyricsDisplay.glowDelayMs.value);
    if (_sweeping != canSweep) {
      _sweeping = canSweep;
      _syncSweepTicker();
    }

    return (TextStyle? style) {
      if (!canSweep) {
        return Text(
          text,
          textAlign: align,
          style: style?.copyWith(shadows: glow(1)),
        );
      }
      // Each letter brightens smoothly over a moment once it is sung, so the
      // light travels through the line like a soft wave instead of switching
      // a whole word on at once; letters not yet sung wait dimmed.
      // Coalesce contiguous fully-lit and waiting glyphs into shared spans so
      // only the 1-3 letters currently ramping allocate per-frame styles.
      final waitingColor = textColor.withValues(alpha: _waitingAlpha);
      final litStyle = TextStyle(color: sungColor, shadows: glow(1.0));
      final waitingStyle = TextStyle(color: waitingColor);
      // Its own layer: the per-frame glow repaints only the line, not the page.
      return RepaintBoundary(
        child: ValueListenableBuilder<Duration>(
          valueListenable: _sweepPosition,
          builder: (context, position, _) {
            final spans = <TextSpan>[];
            final adjustedMicros = (position - glowDelay).inMicroseconds;
            StringBuffer? runBuf;
            int runKind = 0; // 1 = lit, -1 = waiting

            void flushRun() {
              if (runBuf == null) return;
              spans.add(
                TextSpan(
                  text: runBuf.toString(),
                  style: runKind == 1 ? litStyle : waitingStyle,
                ),
              );
              runBuf = null;
              runKind = 0;
            }

            for (final glyph in glyphs) {
              final delta = adjustedMicros - glyph.at.inMicroseconds;
              if (delta >= _glowRampMicros) {
                if (runKind != 1) {
                  flushRun();
                  runKind = 1;
                  runBuf = StringBuffer(glyph.text);
                } else {
                  runBuf!.write(glyph.text);
                }
              } else if (delta <= 0) {
                if (runKind != -1) {
                  flushRun();
                  runKind = -1;
                  runBuf = StringBuffer(glyph.text);
                } else {
                  runBuf!.write(glyph.text);
                }
              } else {
                flushRun();
                final t = delta / _glowRampMicros;
                final p = t * t * (3 - 2 * t);
                spans.add(
                  TextSpan(
                    text: glyph.text,
                    style: TextStyle(
                      color: Color.lerp(waitingColor, sungColor, p),
                      shadows: glow(p),
                    ),
                  ),
                );
              }
            }
            flushRun();

            return Text.rich(
              TextSpan(children: spans),
              textAlign: align,
              style: style,
            );
          },
        ),
      );
    };
  }

  /// The line the list last brought to the middle, and the key on the line
  /// being sung, so a new line scrolls into place once.
  int _scrolledIndex = -1;
  int _previousActiveIndex = -1;
  final ScrollController _scrollController = ScrollController();

  /// How long a new line takes to grow, light up and glide to the middle.
  static const Duration _lineEase = Duration(milliseconds: 520);

  /// Lines other than the sung one, drawn at this size of it.
  static const double _otherLineScale = 0.8;
  final GlobalKey _activeLineKey = GlobalKey();

  double _estimateOffsetForIndex(
    int targetIndex, {
    required double fontSize,
    required double viewportWidth,
  }) {
    final contentWidth = (viewportWidth - 40).clamp(100.0, double.infinity);
    final lineHeight = fontSize * 1.3;
    var offset = 0.0;
    final limit = targetIndex.clamp(0, _lyrics.length);
    for (var j = 0; j < limit; j++) {
      final wrappedLines =
          (_lyrics[j].text.length * fontSize * 0.55 / contentWidth)
              .ceil()
              .clamp(1, 5);
      offset += wrappedLines * lineHeight + 12.0;
    }
    return offset;
  }

  void _scrollToActiveLine(
    int targetIndex, {
    required double estimatedOffset,
    required bool instant,
    int pass = 0,
  }) {
    if (!mounted || _browsing || _scrolledIndex != targetIndex) return;
    final target = _activeLineKey.currentContext;
    if (target != null) {
      Scrollable.ensureVisible(
        target,
        alignment: 0.5,
        duration: instant ? Duration.zero : _lineEase,
        curve: Curves.easeInOutCubic,
      );
      return;
    }
    if (_scrollController.hasClients && pass < 3) {
      final pos = _scrollController.position;
      final clamped = estimatedOffset
          .clamp(pos.minScrollExtent, pos.maxScrollExtent)
          .toDouble();
      _scrollController.jumpTo(clamped);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _scrollToActiveLine(
          targetIndex,
          estimatedOffset: pass == 0
              ? estimatedOffset
              : estimatedOffset + pos.viewportDimension * 0.5,
          instant: instant,
          pass: pass + 1,
        );
      });
    }
  }

  Widget _buildScrollingLyricsView(Color glowColor) {
    final activeIndex = _activeIndex >= 0 && _activeIndex < _lyrics.length
        ? _activeIndex
        : 0;
    final scale = LyricsDisplay.textScale.value;
    final theme = Theme.of(context);
    // One font for every line, so a line's breaks never change when it
    // becomes the sung one: lines are drawn smaller and dimmer around it
    // instead of being laid out again in another size.
    final fontSize =
        ((widget.size < 390
                    ? 24
                    : widget.size > 540
                    ? 30
                    : 26) *
                scale)
            .roundToDouble();
    final highlight = Color.lerp(
      Colors.white,
      ArtworkPalette.controlAccent(glowColor),
      .25,
    )!;
    if (!_timed && !_sample) {
      return ListView.builder(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
        itemCount: _lyrics.length,
        itemBuilder: (_, i) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: Text(
            _lyrics[i].text,
            style: TextStyle(
              fontSize: fontSize * .82,
              height: 1.35,
              fontWeight: FontWeight.w600,
              color: Colors.white.withValues(alpha: .90),
            ),
          ),
        ),
      );
    }
    final lineStyle = (theme.textTheme.headlineMedium ?? const TextStyle())
        .copyWith(
          fontSize: fontSize,
          fontWeight: FontWeight.w700,
          height: 1.3,
          color: highlight,
        );
    final active = _lyrics[activeIndex];
    final lineText = _activeLine(
      text: active.text.isEmpty ? '···' : active.text,
      active: active,
      textColor: Colors.white,
      sungColor: highlight,
      glow: (s) => _glow(glowColor, s * .42, isLight: false),
      align: TextAlign.start,
    );

    return ScrollConfiguration(
      behavior: _LyricsScrollBehavior(ScrollConfiguration.of(context)),
      child: LayoutBuilder(
        builder: (context, constraints) {
          if (_lastViewport != constraints.biggest ||
              _lastFontSize != fontSize) {
            _lastViewport = constraints.biggest;
            _lastFontSize = fontSize;
            _scrolledIndex = -1;
          }
          if (!_browsing && _scrolledIndex != activeIndex) {
            final jump = _scrolledIndex < 0;
            _scrolledIndex = activeIndex;
            final estimatedOffset = _estimateOffsetForIndex(
              activeIndex,
              fontSize: fontSize,
              viewportWidth: constraints.maxWidth,
            );
            final instant = jump || widget.player.scrubbingPosition != null;
            WidgetsBinding.instance.addPostFrameCallback((_) {
              _scrollToActiveLine(
                activeIndex,
                estimatedOffset: estimatedOffset,
                instant: instant,
              );
            });
          }

          final lines = ListView.builder(
            controller: _scrollController,
            physics: const ClampingScrollPhysics(),
            padding: EdgeInsets.fromLTRB(
              20,
              constraints.maxHeight * 0.5,
              20,
              constraints.maxHeight * 0.5,
            ),
            itemCount: _lyrics.length,
            itemBuilder: (context, i) {
              final isActive = i == activeIndex;
              final animateLine =
                  (i - activeIndex).abs() <= 1 || i == _previousActiveIndex;
              final style = isActive
                  ? lineStyle
                  : lineStyle.copyWith(
                      color: Colors.white.withValues(
                        alpha: i < activeIndex ? 0.43 : 0.63,
                      ),
                    );
              final content = isActive
                  ? KeyedSubtree(
                      key: _activeLineKey,
                      child: lineText(const TextStyle()),
                    )
                  : Text(_lyrics[i].text.isEmpty ? '···' : _lyrics[i].text);
              return Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  // Plain lyrics have placeholder times: nothing to jump to.
                  onTap: _sample
                      ? () => setState(() {
                          _activeIndex = i;
                          _browsing = false;
                        })
                      : _lyrics[i].timed
                      ? () {
                          if (_browsing) _resumeFollow();
                          widget.player.seek(_lyrics[i].timestamp);
                        }
                      : null,
                  // Size and brightness ease from line to line instead of
                  // switching at once, while the list glides; distant rows
                  // stay static so long songs keep animation counts bounded.
                  child: animateLine
                      ? AnimatedScale(
                          scale: isActive ? 1 : _otherLineScale,
                          // From the middle, so the room a smaller line frees is
                          // shared above and below it, not all left under it.
                          alignment: Alignment.centerLeft,
                          duration: _lineEase,
                          curve: Curves.easeOutCubic,
                          child: AnimatedDefaultTextStyle(
                            duration: _lineEase,
                            curve: Curves.easeOutCubic,
                            style: style,
                            child: content,
                          ),
                        )
                      : Transform.scale(
                          scale: _otherLineScale,
                          alignment: Alignment.centerLeft,
                          child: DefaultTextStyle(style: style, child: content),
                        ),
                ),
              );
            },
          );
          return Stack(
            fit: StackFit.expand,
            children: [
              NotificationListener<UserScrollNotification>(
                onNotification: (event) {
                  if (event.depth == 0 &&
                      event.direction != ScrollDirection.idle &&
                      !_browsing) {
                    setState(() => _browsing = true);
                  }
                  return false;
                },
                child: lines,
              ),
              if (_browsing)
                Positioned(
                  right: 12,
                  bottom: 8,
                  child: FilledButton.icon(
                    onPressed: _resumeFollow,
                    icon: const Icon(Icons.my_location_rounded, size: 16),
                    label: const Text('Current line'),
                  ),
                ),
            ],
          );
        },
      ),
    );
  }

  void _resumeFollow() {
    setState(() {
      _browsing = false;
      _scrolledIndex = -1;
    });
  }

  Widget _buildPopLyricsView(Color glowColor, {required bool isLight}) {
    final active = (_activeIndex >= 0 && _activeIndex < _lyrics.length)
        ? _lyrics[_activeIndex]
        : (_lyrics.isNotEmpty ? _lyrics[0] : null);

    final text = (active == null || active.text.isEmpty) ? '···' : active.text;

    final scale = (widget.size / 280.0).clamp(0.85, 1.25);
    final double baseFontSize;
    if (text.length <= 20) {
      baseFontSize = 24.0;
    } else if (text.length <= 45) {
      baseFontSize = 21.0;
    } else if (text.length <= 70) {
      baseFontSize = 19.0;
    } else {
      baseFontSize = 16.5;
    }
    final fontSize = (baseFontSize * scale * LyricsDisplay.textScale.value)
        .roundToDouble();

    final isScrubbing = widget.player.scrubbingPosition != null;
    final textColor = isLight ? const Color(0xFF141416) : Colors.white;
    final baseStyle = Theme.of(context).textTheme.headlineMedium?.copyWith(
      fontSize: fontSize,
      fontWeight: FontWeight.w600,
      letterSpacing: 0.2,
      wordSpacing: 1.0,
      height: 1.40,
      color: textColor,
    );
    // White text glows in the song accent. A coloured glow is lost behind
    // dark letters, so dark text instead lights up in a deep shade of the
    // accent with a soft white halo, which reads on bright covers.
    final sungColor = isLight ? _deepInk(glowColor, textColor) : textColor;
    // The whole line always shows: a long one (a fast rap verse) gets a
    // smaller font until it fits the card, instead of being cut off.
    final lineText = _activeLine(
      text: text,
      active: active,
      textColor: textColor,
      sungColor: sungColor,
      glow: (s) => _glow(glowColor, s, isLight: isLight),
    );

    return Padding(
      // The line stays at the card's centre whether or not the visualizer is
      // on: the room kept free for its bars at the bottom is mirrored at the
      // top (which also clears the button row).
      padding: EdgeInsets.symmetric(
        vertical: widget.bottomInset > 48 ? widget.bottomInset : 48,
      ),
      child: Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 12),
          child: AnimatedSwitcher(
            duration: isScrubbing
                ? Duration.zero
                : const Duration(milliseconds: 140),
            switchInCurve: const Interval(0.35, 1.0, curve: Curves.easeOutQuad),
            switchOutCurve: const Interval(0.65, 1.0, curve: Curves.easeInQuad),
            layoutBuilder:
                (Widget? currentChild, List<Widget> previousChildren) {
                  return Stack(
                    alignment: Alignment.center,
                    children: <Widget>[...previousChildren, ?currentChild],
                  );
                },
            transitionBuilder: (Widget child, Animation<double> animation) {
              if (isScrubbing) return child;
              return FadeTransition(opacity: animation, child: child);
            },
            child: Container(
              key: ValueKey('pop_lyric_${widget.song.id}_$_activeIndex'),
              alignment: Alignment.center,
              // A line too tall for the room gets a smaller font, still
              // wrapping at the full width; past the smallest font it is
              // scaled down as a whole rather than running into the bars.
              child: LayoutBuilder(
                builder: (context, constraints) => FittedBox(
                  fit: BoxFit.scaleDown,
                  child: SizedBox(
                    width: constraints.maxWidth,
                    child: lineText(_fitToRoom(baseStyle, text, constraints)),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _LyricsScrollBehavior extends ScrollBehavior {
  final ScrollBehavior parent;
  const _LyricsScrollBehavior(this.parent);

  @override
  Set<PointerDeviceKind> get dragDevices => parent.dragDevices;

  @override
  Widget buildScrollbar(
    BuildContext context,
    Widget child,
    ScrollableDetails details,
  ) => child;

  @override
  Widget buildOverscrollIndicator(
    BuildContext context,
    Widget child,
    ScrollableDetails details,
  ) => parent.buildOverscrollIndicator(context, child, details);
}
