import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../../services/desktop_raster_cache.dart';
import '../../services/player_service.dart';
import '../../services/visualizer_feed.dart';
import 'cover_band.dart';
import 'ribbon_paths.dart';
import 'visualizer_permission.dart';

/// An audio-reactive "butterfly" spectrum visualizer along the bottom of the
/// album artwork, drawn as one soft wave with a bright crest.
/// The wave is mirrored around the centre: the bass swells in the middle and
/// the treble flutters at both ends, so the spectrum always looks balanced.
/// Physics are time-based (frame-rate independent) with a snappy rise,
/// altitude gravity, a soft ceiling and a ghost of the recent peaks behind it.
/// Native FFT on Windows/Android, harmonic modeling fallback.
class ArtworkVisualizer extends StatefulWidget {
  final PlayerService player;
  final Color accentColor;

  /// Draws dark bars on a light wash, for bright covers where light bars
  /// disappear into the artwork (the same call the lyrics make for dark text).
  final bool onBrightArt;

  /// The cover the wave sits on, the same provider the card shows so its
  /// decode is shared. A soft band of it is baked behind the wave; without
  /// one (no cover yet) the wave sits on a plain shade of the accent.
  final ImageProvider? cover;

  /// Vertical fade factor (`0.0..1.0`, default `1.0`) applied to the wave
  /// crest and fill when lyrics sit on top, baked directly into the painter's
  /// cached shaders to avoid an offscreen `ShaderMask` `saveLayer` per frame.
  final double topFade;

  const ArtworkVisualizer({
    super.key,
    required this.player,
    required this.accentColor,
    this.onBrightArt = false,
    this.cover,
    this.topFade = 1.0,
  });

  /// The tallest crest, as a share of the card's height.
  static const double maxBarFraction = 0.24;

  /// Keep the layer origin on a device pixel. At fractional scaling a
  /// logical-pixel offset alone can change antialiasing along the crest.
  static double waveInset(double height, double pixelRatio) {
    final available = height * (1 - maxBarFraction) - bottomPadding - 4;
    final logical = available.floorToDouble().clamp(0.0, height);
    return (logical * pixelRatio).floorToDouble() / pixelRatio;
  }

  /// Gap between the wave's baseline (where its crest bottoms out) and the
  /// card's bottom edge.
  static const double bottomPadding = 12.0;

  /// Height of the band at the bottom of a [cardHeight] card the bars can
  /// reach. The lyrics keep above it while the visualizer is on.
  static double bandHeight(double cardHeight) =>
      cardHeight * maxBarFraction + bottomPadding;

  @override
  State<ArtworkVisualizer> createState() => _ArtworkVisualizerState();
}

class _ArtworkVisualizerState extends State<ArtworkVisualizer>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  final VisualizerFeed _feed = VisualizerFeed.instance;
  final SpectrumPhysics _physics = SpectrumPhysics();
  late final Ticker _ticker;

  bool get _driverRunning => _ticker.isActive;

  void _startDriver() => _ticker.start();

  void _stopDriver() => _ticker.stop();

  /// For tests: how far the bars have grown in, 0..1.
  @visibleForTesting
  double get debugActivity => _physics.activity;

  /// For tests: whether the cover band is baked and behind the wave.
  @visibleForTesting
  bool get debugHasBand => _band != null;

  /// Repaint gate: the canvas repaints on every tick, so the bars move at the
  /// display's refresh rate instead of a stepped 30 fps. On a phone each
  /// presented frame costs about half a CPU point per frame a second, the
  /// whole scene's, not the wave's; the ticker parks whenever the window is
  /// unfocused or the song is paused, so nothing runs while nothing moves.
  final ValueNotifier<int> _paintTick = ValueNotifier<int>(0);

  /// The baked band behind the wave and what it is baked from, kept so a
  /// change of polarity (bright or dark cover text) re-bakes without
  /// resolving the cover again.
  ImageStream? _coverStream;
  ImageStreamListener? _coverListener;
  ImageInfo? _coverInfo;
  ui.Image? _band;

  /// Slightly under one 60 Hz frame, so a steady 60 Hz display is never
  /// skipped by timer jitter. Repainting at most about 60 times a second is
  /// enough: on 120 or 144 Hz displays repainting every tick only doubled the
  /// GPU cost. The bar state still advances every tick, so motion speed is
  /// unchanged.
  static const int _minPaintGapMs = 15;
  int _lastPaintMs = 0;

  @override
  void initState() {
    super.initState();
    DesktopRasterCache.attach(this);
    if (defaultTargetPlatform == TargetPlatform.android) {
      WidgetsBinding.instance.addObserver(this);
      _parked = WidgetsBinding.instance.lifecycleState == AppLifecycleState.paused;
    }
    // The setting keeps the visualizer on, so it is mounted with the card
    // rather than switched on while the card is showing: the bars grow in
    // from nothing (activity starts at 0) instead of appearing at full height.
    _ticker = createTicker((_) => _onTick());
    _feed.acquire(widget.player);
    _feed.changes.addListener(_onFeedChanged);
    _syncTicker();
    VisualizerPermission.askOnce(context);
    _resolveCover();
  }

  bool _parked = false;
  // The card may keep its stream alive after the app clears live cache keys.
  // Rejoin that stream on wake instead of decoding a second full-size cover.
  ImageStream? _sharedStream;

  void _forgetSharedStream() {
    _sharedStream = null;
  }

  void _unlinkSharedStream() {
    _sharedStream?.completer?.removeOnLastListenerRemovedCallback(
      _forgetSharedStream,
    );
    _sharedStream = null;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      if (_parked) return;
      _parked = true;
      final stream = _coverStream;
      if (stream?.completer != null) {
        _sharedStream = stream;
        stream!.completer!.addOnLastListenerRemovedCallback(_forgetSharedStream);
      }
      // The already-baked strip stays valid. Do not pin a full-size codec
      // or process animated cover updates while the surface is gone.
      _disconnectCover();
      _coverInfo?.dispose();
      _coverInfo = null;
    } else if (_parked && (state == AppLifecycleState.resumed ||
        state == AppLifecycleState.inactive)) {
      _parked = false;
      final shared = _sharedStream;
      _unlinkSharedStream();
      _resolveCover(shared);
    }
  }

  void _disconnectCover() {
    final old = _coverListener;
    if (old != null) _coverStream?.removeListener(old);
    _coverStream = null;
    _coverListener = null;
  }

  void _resolveCover([ImageStream? shared]) {
    _disconnectCover();
    if (_parked) return;
    final provider = widget.cover;
    if (provider == null) {
      _setCover(null);
      return;
    }
    final listener = ImageStreamListener(
      (info, _) {
        if (mounted) {
          // The stream already transfers a dedicated handle to this listener.
          // Keep it until the next frame or disposal instead of cloning it.
          _setCover(info);
        } else {
          info.dispose();
        }
      },
      onError: (_, _) {
        if (mounted) _setCover(null);
      },
    );
    _coverListener = listener;
    _coverStream = (shared ?? provider.resolve(ImageConfiguration.empty))
      ..addListener(listener);
  }

  void _setCover(ImageInfo? info) {
    _coverInfo?.dispose();
    _coverInfo = info;
    _bake();
  }

  void _bake() {
    final info = _coverInfo;
    final band = info == null
        ? null
        : CoverBand.bake(info.image, onBrightArt: widget.onBrightArt);
    _band?.dispose();
    if (mounted) {
      setState(() => _band = band);
    } else {
      _band = band;
    }
  }

  @override
  void didUpdateWidget(covariant ArtworkVisualizer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.player != widget.player) {
      _feed.release();
      _feed.acquire(widget.player);
      _syncTicker();
    }
    if (oldWidget.cover != widget.cover) {
      _unlinkSharedStream();
      _resolveCover();
    } else if (oldWidget.onBrightArt != widget.onBrightArt &&
        _coverInfo != null) {
      _bake();
    }
  }

  void _onFeedChanged() {
    _syncTicker();
  }

  void _syncTicker() {
    final moving = widget.player.playing && !_feed.nativeSilent;
    if ((moving || _physics.activity > 0.0) && _feed.renderActive) {
      if (!_driverRunning) {
        _physics.resetClock();
        _startDriver();
      }
    } else if (_physics.activity <= 0.0 && _driverRunning) {
      _stopDriver();
      _requestPaint();
    }
  }

  void _onTick() {
    if (!mounted) return;
    final playing = widget.player.playing && _feed.renderActive && !_feed.nativeSilent;
    _feed.refresh();
    final settled = _physics.step(
      playing: playing,
      targets: _feed.targetBins,
    );
    if (settled) {
      // Stop the driver whenever rendering is inactive (paused, backgrounded
      // or unfocused), not only when playback itself stopped.
      _stopDriver();
      _requestPaint();
      return;
    }
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    if (nowMs - _lastPaintMs >= _minPaintGapMs) {
      _lastPaintMs = nowMs;
      _requestPaint();
    }
  }

  void _requestPaint() {
    _paintTick.value++;
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _unlinkSharedStream();
    _disconnectCover();
    _coverInfo?.dispose();
    _band?.dispose();
    _stopDriver();
    _feed.changes.removeListener(_onFeedChanged);
    _feed.release();
    _paintTick.dispose();
    _ticker.dispose();
    DesktopRasterCache.detach(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final backdrop = CustomPaint(
      painter: _band != null
          ? _BandPainter(_band!, topFade: widget.topFade)
          : _VignettePainter(
              widget.accentColor,
              onBrightArt: widget.onBrightArt,
              topFade: widget.topFade,
            ),
    );
    return Stack(
      fit: StackFit.expand,
      children: [
        // The wave already repaints independently. Android can record this
        // static draw into the enclosing card without a second card layer.
        defaultTargetPlatform == TargetPlatform.android
            ? backdrop
            : RepaintBoundary(child: backdrop),
        // No AnimatedBuilder here: repaints are driven by [_paintTick]
        // through the painter's repaint listenable, so the widget tree is
        // not rebuilt on every frame.
        // Limit the animated layer to the actual wave. Its Bezier controls
        // are clamped between samples. Four logical pixels also contain the
        // round 3.4 px stroke and antialiasing. Keep full-card coordinates.
        LayoutBuilder(builder: (context, constraints) {
          final height = constraints.maxHeight;
          final inset = ArtworkVisualizer.waveInset(
            height,
            MediaQuery.devicePixelRatioOf(context),
          );
          return Padding(
            padding: EdgeInsets.only(top: inset),
            child: RepaintBoundary(
              child: CustomPaint(
                size: Size.infinite,
                willChange: true,
                painter: ArtworkVisualizerPainter(
                  topInset: inset,
                  accentColor: widget.accentColor,
                  onBrightArt: widget.onBrightArt,
                  topFade: widget.topFade,
                  activity: () => _physics.activity,
                  liveBins: _physics.display,
                  trailBins: _physics.trail,
                  repaint: _paintTick,
                ),
              ),
            ),
          );
        }),
      ],
    );
  }
}

/// Static backdrop for the visualizer, kept behind its own RepaintBoundary
/// layer so it is drawn once instead of on every animation frame.
///
/// A deep shade of the song's accent rather than black: it seats the bars in
/// the artwork's own colour instead of laying a flat dark filter over it. On
/// a bright cover it is a pale wash instead, behind the dark bars.
class _VignettePainter extends CustomPainter {
  const _VignettePainter(
    this.accentColor, {
    this.onBrightArt = false,
    this.topFade = 1.0,
  });

  final Color accentColor;
  final bool onBrightArt;
  final double topFade;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height <= 0) return;

    final shade = onBrightArt
        ? Color.lerp(accentColor, Colors.white, 0.85)!
        : Color.lerp(accentColor, Colors.black, 0.72)!;
    final vignetteRect = Rect.fromLTWH(0, size.height * 0.55, size.width, size.height * 0.45);
    final vignettePaint = Paint()
      ..shader = LinearGradient(
        begin: Alignment.bottomCenter,
        end: Alignment.topCenter,
        colors: [
          shade.withValues(alpha: 0.46),
          shade.withValues(alpha: 0.14 * topFade),
          shade.withValues(alpha: 0),
        ],
        stops: const [0.0, 0.55, 1.0],
      ).createShader(vignetteRect);
    canvas.drawRect(vignetteRect, vignettePaint);
  }

  @override
  bool shouldRepaint(covariant _VignettePainter oldDelegate) =>
      oldDelegate.accentColor != accentColor ||
      oldDelegate.onBrightArt != onBrightArt ||
      oldDelegate.topFade != topFade;
}

/// Draws the baked [CoverBand] over the bottom of the card.
class _BandPainter extends CustomPainter {
  const _BandPainter(this.band, {this.topFade = 1.0});

  final ui.Image band;
  final double topFade;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height <= 0) return;
    final top = size.height * CoverBand.top;
    final alpha = (0.35 + 0.65 * topFade).clamp(0.0, 1.0);
    canvas.drawImageRect(
      band,
      Rect.fromLTWH(0, 0, band.width.toDouble(), band.height.toDouble()),
      Rect.fromLTRB(0, top, size.width, size.height),
      Paint()
        ..filterQuality = FilterQuality.low
        ..color = Color.fromRGBO(255, 255, 255, alpha),
    );
  }

  @override
  bool shouldRepaint(covariant _BandPainter oldDelegate) =>
      oldDelegate.band != band || oldDelegate.topFade != topFade;
}

@visibleForTesting
class ArtworkVisualizerPainter extends CustomPainter {
  final double topInset;
  final Color accentColor;
  final bool onBrightArt;
  final double topFade;

  /// Read at paint time because the value keeps decaying between rebuilds.
  final double Function() activity;
  final List<double> liveBins;
  final List<double> trailBins;

  final Paint _ghostPaint = Paint();
  final Paint _fillPaint = Paint();
  final Paint _edgePaint = Paint()
    ..style = PaintingStyle.stroke
    ..strokeWidth = 3.4
    ..strokeJoin = StrokeJoin.round;
  final Paint _crestPaint = Paint()
    ..style = PaintingStyle.stroke
    ..strokeWidth = 1.8
    ..strokeJoin = StrokeJoin.round;

  final _geometry = RibbonGeometry();
  final Path _ghostPath = Path();
  final Path _fillPath = Path();
  final Path _crestPath = Path();

  late final Color _baseTone =
      onBrightArt ? _deepInk(accentColor) : Color.lerp(accentColor, Colors.white, 0.6)!;
  late final Color _fillBottomTone =
      onBrightArt ? Color.lerp(accentColor, _baseTone, 0.5)! : accentColor;

  Size _cachedSize = Size.zero;
  int _cachedFadeStep = -1;
  int _cachedTopFadeStep = -1;
  ui.Shader? _fillShader;
  ui.Shader? _crestShader;

  ArtworkVisualizerPainter({
    required this.topInset,
    required this.accentColor,
    this.onBrightArt = false,
    this.topFade = 1.0,
    required this.activity,
    required this.liveBins,
    required this.trailBins,
    required Listenable repaint,
  }) : super(repaint: repaint);

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height <= 0) return;
    final act = activity();
    // Nothing playing: nothing drawn (the wave fades in and out with
    // [activity]); a flat line left over the cover read as a stray seek bar.
    if (act <= 0.003) return;

    canvas.translate(0, -topInset);
    size = Size(size.width, size.height + topInset);

    // One soft wave across the card, mirrored about the centre so the bass
    // swells in the middle and the treble flutters at both ends. A filled
    // shape with a bright crest, and behind it a slower "ghost" of the recent
    // peaks, instead of a row of separate bars.
    final baseY = size.height - ArtworkVisualizer.bottomPadding;
    final maxH = size.height * ArtworkVisualizer.maxBarFraction;
    final bandTop = baseY - maxH;
    final fade = act;

    // Edge to edge: the card's rounded corners trim it, so it never ends in
    // a vertical side.
    final crest = _geometry.trace(
      _crestPath,
      liveBins,
      width: size.width,
      baseY: baseY,
      maxHeight: maxH,
      scale: act,
    );
    final ghost = _geometry.trace(
      _ghostPath,
      trailBins,
      width: size.width,
      baseY: baseY,
      maxHeight: maxH,
      scale: act,
      closeAtY: size.height,
    );

    // Translucent at the base so the artwork shows through, brightest at the
    // crest. On a bright cover light-on-light all but vanishes, so the wave
    // turns into a deep shade of the accent with a light edge instead.
    final lyricsFactor = (0.35 + 0.65 * topFade).clamp(0.0, 1.0);
    final ghostColor = _baseTone.withValues(alpha: 0.07 * fade * lyricsFactor);
    // A thin opposite-tone edge keeps the crest readable on any cover: which
    // polarity a cover wants is guessed from its middle, but the wave sits
    // along the bottom, where it can be brighter or darker than that.
    final edgeColor = (onBrightArt ? Colors.white : Colors.black)
        .withValues(alpha: (onBrightArt ? 0.30 : 0.14) * fade * lyricsFactor);

    // Quantise fade to 64 steps so steady-state playback (act == 1.0) reuses
    // cached gradient shaders instead of allocating 120 shaders/sec.
    final fadeStep = (fade * 64).round().clamp(0, 64);
    final topFadeStep = (topFade * 64).round().clamp(0, 64);
    if (_fillShader == null ||
        _crestShader == null ||
        _cachedSize != size ||
        _cachedFadeStep != fadeStep ||
        _cachedTopFadeStep != topFadeStep) {
      _cachedSize = size;
      _cachedFadeStep = fadeStep;
      _cachedTopFadeStep = topFadeStep;
      final qFade = fadeStep / 64.0;
      final qTop = topFadeStep / 64.0;
      final fillTop = _baseTone.withValues(alpha: 0.16 * qFade * qTop);
      final fillBottom = _fillBottomTone.withValues(alpha: 0.10 * qFade);
      final crestColor = onBrightArt ? _baseTone : Colors.white;
      _fillShader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [fillTop, fillBottom],
      ).createShader(Rect.fromLTRB(0, bandTop, size.width, size.height));
      _crestShader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [
          crestColor.withValues(alpha: 0.55 * qFade * qTop),
          crestColor.withValues(alpha: 0.85 * qFade),
        ],
      ).createShader(Rect.fromLTRB(0, bandTop, size.width, baseY));
    }

    // The fill runs down to the card's bottom edge so the wave sits in the
    // cover rather than on a stripe of bare art; the crest keeps its floor.
    _ghostPaint.color = ghostColor;
    canvas.drawPath(
      ghost,
      _ghostPaint,
    );

    _fillPaint.shader = _fillShader;
    canvas.drawPath(
      _geometry.fill(_fillPath, crest, size.height),
      _fillPaint,
    );

    _edgePaint.color = edgeColor;
    canvas.drawPath(crest, _edgePaint);

    _crestPaint.shader = _crestShader;
    canvas.drawPath(crest, _crestPaint);
  }

  /// A very dark shade of [accent] when it has real colour, otherwise a
  /// near-black: a pale or grey accent only darkened a little stays close to
  /// the bright cover it sits on.
  static Color _deepInk(Color accent) {
    final hsl = HSLColor.fromColor(accent);
    if (hsl.saturation < 0.3) return const Color(0xFF141416);
    return hsl
        .withLightness(0.18)
        .withSaturation(hsl.saturation.clamp(0.0, 0.7))
        .toColor();
  }

  @override
  bool shouldRepaint(covariant ArtworkVisualizerPainter oldDelegate) {
    return oldDelegate.topInset != topInset ||
        oldDelegate.accentColor != accentColor ||
        oldDelegate.onBrightArt != onBrightArt ||
        oldDelegate.topFade != topFade;
  }
}

/// Legacy progress-bar visualizer kept for compatibility.
class VisualSynthesizerBar extends StatelessWidget {
  final PlayerService player;
  final Duration currentPosition;
  final Duration totalDuration;
  final double aura;
  final bool enableGlow;
  final ValueChanged<Duration> onSeek;
  final ValueChanged<double>? onDragUpdate;
  final VoidCallback? onDragEnd;

  const VisualSynthesizerBar({
    super.key,
    required this.player,
    required this.currentPosition,
    required this.totalDuration,
    this.aura = 0.0,
    this.enableGlow = false,
    required this.onSeek,
    this.onDragUpdate,
    this.onDragEnd,
  });

  @override
  Widget build(BuildContext context) {
    return const SizedBox.shrink();
  }
}
