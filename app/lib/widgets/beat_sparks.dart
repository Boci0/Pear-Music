import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../services/player_service.dart';
import '../services/visualizer_feed.dart';

/// Turns a band into a 0..1 hit level: a hit louder than the recent average
/// jumps the level up, then it falls away smoothly, so a steady bass line
/// does not keep setting off waves.
class BeatEnvelope {
  BeatEnvelope({this.gain = 2.5, this.decay = 0.88});

  /// How strongly a hit above the average counts. Low enough that a soft kick
  /// gives a small wave and only a hard one reaches the top.
  final double gain;

  /// What is left of the level after one 60 Hz frame.
  final double decay;

  double _avg = 0;
  bool _primed = false;
  double level = 0;

  /// True when the last [step] started a new hit rather than decaying one.
  bool hit = false;

  /// [bass] is 0..1; [frames] is how many 60 Hz frames passed since the last step.
  double step(double bass, double frames) {
    final f = frames.clamp(0.0, 4.0);
    if (!_primed) {
      // Seeded from the first sample, or resuming would look like a huge hit.
      _primed = true;
      _avg = bass;
    }
    _avg += (bass - _avg) * (1 - math.pow(0.94, f));
    final onset = ((bass - _avg - 0.04) * gain).clamp(0.0, 1.0);
    final decayed = level * math.pow(decay, f);
    hit = onset > decayed + 0.15;
    level = math.max(onset, decayed);
    if (level < 0.01) level = 0;
    return level;
  }

  void reset() {
    _avg = 0;
    _primed = false;
    level = 0;
    hit = false;
  }
}

enum _WaveKind {
  /// Deep, wide circular bass swell that physically lifts dots in 3D in the
  /// song's saturated primary accent color.
  bassRipple,

  /// Fast, crisp, narrow radial snare/clap ring in a warm harmonic accent
  /// shift that cuts cleanly across slower bass swells.
  snarePulse,

  /// Snappy, compact pinpoint dot sparkle on hi-hats/vocals/treble in a cool
  /// harmonic shift with fast decay so rapid rhythms read individually.
  treblePop,
}

class _WavePulse {
  _WavePulse({
    required this.kind,
    required this.cx,
    required this.cy,
    required this.speed,
    required this.bandWidth,
    required this.life,
    required this.strength,
  });

  final _WaveKind kind;

  /// Origin in normalized viewport coordinates (0..1).
  final double cx;
  final double cy;

  /// Propagation speed in isotropic shortest-side units per second.
  final double speed;

  /// Width of the Gaussian wave envelope.
  final double bandWidth;

  /// Total lifetime in seconds.
  final double life;

  /// Amplitude 0..1.
  double strength;

  double age = 0;

  double get progress => (age / life).clamp(0.0, 1.0);
}

/// An architectural Reactive Topo / Dot Grid with separated frequency channels
/// so busy mixes remain readable instead of overriding into white soup:
/// - **Bass / kicks:** wide, deep circular 3D elevation ripples in the song's
///   primary accent color that heave the horizontal contour lines.
/// - **Snares / claps:** razor-thin, fast diagonal scan-waves in a warm
///   harmonic hue shift that slice cleanly across the mesh with crisp edge
///   highlights.
/// - **Treble / hi-hats / vocals:** rapid, compact pinpoint pops in a cool
///   harmonic hue shift with surgical `+` reticles and short decay so fast
///   rhythms stay distinct.
///
/// Built with preallocated `Float32List` channel buffers, 1 base mesh path,
/// and batched `Canvas.drawRawPoints` dot passes (zero `MaskFilter.blur`, zero
/// per-frame shaders, zero large overlapping additive quads), staying smooth
/// on both Windows Intel iGPUs and Android Impeller.
class BeatSparks extends StatefulWidget {
  const BeatSparks({super.key, required this.enabled, required this.player});

  final bool enabled;
  final PlayerService? player;

  @override
  State<BeatSparks> createState() => _BeatSparksState();
}

class _BeatSparksState extends State<BeatSparks>
    with SingleTickerProviderStateMixin {
  final VisualizerFeed _feed = VisualizerFeed.instance;
  final BeatEnvelope _kick = BeatEnvelope(gain: 2.6, decay: 0.88);
  // Snares and claps sit in the low-to-upper mids.
  final BeatEnvelope _snare = BeatEnvelope(gain: 3.1, decay: 0.83);
  // Crisp hi-hats, cymbals, and bright vocal transients.
  final BeatEnvelope _treble = BeatEnvelope(gain: 3.4, decay: 0.80);
  // Whole-spectrum flux fallback for outputs with light bass.
  final BeatEnvelope _flux = BeatEnvelope(gain: 11.0, decay: 0.85);
  final List<double> _prevBins = List<double>.filled(
    VisualizerFeed.barCount,
    0,
  );
  final Float32List _smoothBins = Float32List(VisualizerFeed.barCount);
  final ValueNotifier<int> _repaint = ValueNotifier<int>(0);
  final math.Random _rng = math.Random();
  final List<_WavePulse> _pulses = [];

  late final Ticker _ticker = createTicker(_onFrame);
  Timer? _listen;
  Duration _lastTick = Duration.zero;
  double _smoothDt = 1.0 / 60.0;
  bool _acquired = false;
  bool _calm = false;
  bool _compact = false;
  bool _running = false;

  // Independent per-channel cooldowns so kicks, snares, and treble never
  // starve or override each other during dense choruses.
  static const double _kickGapFrames = 17; // ~280 ms
  static const double _snareGapFrames = 15; // ~250 ms
  static const double _trebleGapFrames = 7; // ~115 ms (tracks fast hi-hats)
  double _framesSinceKick = _kickGapFrames;
  double _framesSinceSnare = _snareGapFrames;
  double _framesSinceTreble = _trebleGapFrames;

  int get _maxKicks => 2;
  int get _maxSnares => _compact ? 2 : 3;
  int get _maxTreble => _compact ? 3 : 5;

  int _quadrantCursor = 0;
  double _surge = 0;
  double _shownSurge = 0;
  double _activity = 0;
  double _phaseTime = 0;

  /// For tests: number of active wave pulses across all channels.
  @visibleForTesting
  int get debugSparkCount => _pulses.length;

  @override
  void initState() {
    super.initState();
    _feed.changes.addListener(_sync);
    _sync();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _calm = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    final size = MediaQuery.maybeSizeOf(context);
    _compact = size != null && (size.width < 600 || size.shortestSide < 500);
    _sync();
  }

  @override
  void didUpdateWidget(covariant BeatSparks oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.player != widget.player && _acquired) {
      _feed.release();
      _acquired = false;
    }
    _sync();
  }

  void _startIdleListener() {
    if (!_running || _ticker.isActive || _listen != null) return;
    _listen = Timer.periodic(
      const Duration(milliseconds: 16),
      (_) => _onListen(),
    );
  }

  void _stopIdleListener() {
    _listen?.cancel();
    _listen = null;
  }

  void _sync() {
    if (!mounted) return;
    final player = widget.player;
    final on = widget.enabled && player != null && !_calm;
    if (on && !_acquired) {
      _feed.acquire(player);
      _acquired = true;
    } else if (!on && _acquired) {
      _feed.release();
      _acquired = false;
    }
    final run =
        on && player.playing && _feed.hasNativeFft && _feed.renderActive;
    final stateChanged = _running != run;
    _running = run;
    if (run) {
      _startIdleListener();
      if (stateChanged) _repaint.value++;
    } else {
      _stopIdleListener();
      if (_ticker.isActive) _ticker.stop();
      _kick.reset();
      _snare.reset();
      _treble.reset();
      _flux.reset();
      _prevBins.fillRange(0, _prevBins.length, 0);
      _smoothBins.fillRange(0, _smoothBins.length, 0);
      final hadVisualState =
          stateChanged ||
          _pulses.isNotEmpty ||
          _surge != 0 ||
          _shownSurge != 0 ||
          _activity != 0;
      _pulses.clear();
      _surge = 0;
      _shownSurge = 0;
      _activity = 0;
      if (hadVisualState) _repaint.value++;
    }
  }

  void _onListen() {
    if (_ticker.isActive) {
      _stopIdleListener();
      return;
    }
    _step(1);
    if (_pulses.isNotEmpty) {
      _stopIdleListener();
      _lastTick = Duration.zero;
      _smoothDt = 1.0 / 60.0;
      _ticker.start();
      _repaint.value++;
    }
  }

  void _onFrame(Duration elapsed) {
    final double rawDt;
    if (elapsed == Duration.zero) {
      rawDt = 1.0 / 60.0;
      _smoothDt = rawDt;
    } else {
      rawDt = ((elapsed - _lastTick).inMicroseconds / 1000000.0).clamp(
        0.004,
        0.034,
      );
      _smoothDt = _smoothDt * 0.72 + rawDt * 0.28;
    }
    _lastTick = elapsed;
    final dt = _smoothDt;
    final frames = dt * 60.0;

    _step(frames);
    _phaseTime += dt * (1.0 + 0.38 * _shownSurge);

    for (var i = _pulses.length - 1; i >= 0; i--) {
      final p = _pulses[i];
      p.age += dt;
      if (p.age >= p.life) {
        _pulses.removeAt(i);
      }
    }

    final targetActivity = _pulses.isNotEmpty ? 1.0 : 0.0;
    final rate = targetActivity > _activity ? 4.5 : 1.9;
    _activity += (targetActivity - _activity) * math.min(1.0, dt * rate);
    if (_pulses.isEmpty && _activity < 0.008) {
      _activity = 0.0;
    }

    _repaint.value++;
    if (_pulses.isEmpty && _activity <= 0.0) {
      _ticker.stop();
      _startIdleListener();
    }
  }

  void _step(double frames) {
    _feed.refresh();
    final bins = _feed.targetBins;

    final attack = (0.34 * frames).clamp(0.0, 1.0);
    final release = (0.11 * frames).clamp(0.0, 1.0);
    for (var i = 0; i < _smoothBins.length; i++) {
      final target = bins[i];
      final cur = _smoothBins[i];
      _smoothBins[i] = target > cur
          ? cur + (target - cur) * attack
          : cur + (target - cur) * release;
    }

    final kick = _kick.step((bins[0] + bins[1] + bins[2]) / 3, frames);
    final snare = _snare.step(
      (bins[7] + bins[8] + bins[9] + bins[10] + bins[11]) / 5,
      frames,
    );
    final treble = _treble.step(
      (bins[14] + bins[15] + bins[16] + bins[17] + bins[18] + bins[19]) / 6,
      frames,
    );
    var rise = 0.0;
    for (var i = 0; i < _prevBins.length; i++) {
      rise += math.max(0.0, bins[i] - _prevBins[i]);
      _prevBins[i] = bins[i];
    }
    final flux = _flux.step(rise / VisualizerFeed.barCount, frames);

    _framesSinceKick += frames;
    _framesSinceSnare += frames;
    _framesSinceTreble += frames;

    final strength = math.min(
      1.0,
      math.max(math.max(kick, snare), math.max(treble, flux)),
    );
    _surge = math.max(_surge * math.pow(0.92, frames), strength);
    _shownSurge += (_surge - _shownSurge) * (1 - math.pow(0.76, frames));

    // Each frequency channel triggers independently so dense sections show
    // bass, snares, and treble simultaneously without one muting the others.
    if (_kick.hit && kick > 0.16 && _framesSinceKick >= _kickGapFrames) {
      _framesSinceKick = 0;
      _spawnBassRipple(kick);
    }

    if (_snare.hit && snare > 0.18 && _framesSinceSnare >= _snareGapFrames) {
      _framesSinceSnare = 0;
      _spawnSnarePulse(snare);
    }

    final highHit =
        (_treble.hit && treble > 0.16) ||
        (_flux.hit && flux > 0.20 && !_kick.hit && !_snare.hit);
    if (highHit && _framesSinceTreble >= _trebleGapFrames) {
      _framesSinceTreble = 0;
      _spawnTreblePop(math.max(treble, flux));
    }
  }

  /// Keeps each channel strictly bounded and gently dims older pulses of the
  /// same kind so rapid beats stay crisp and layered instead of smearing.
  void _enqueueChannelPulse(_WavePulse pulse, int channelCap) {
    var count = 0;
    var oldestIdx = -1;
    for (var i = 0; i < _pulses.length; i++) {
      final p = _pulses[i];
      if (p.kind != pulse.kind) continue;
      count++;
      if (oldestIdx == -1) oldestIdx = i;
      p.strength *= 0.72;
    }
    if (count >= channelCap && oldestIdx >= 0) {
      _pulses.removeAt(oldestIdx);
    }
    _pulses.add(pulse);
  }

  void _spawnBassRipple(double strength) {
    final q = _quadrantCursor++ % 4;
    final qx = (q == 0 || q == 3) ? 0.22 : 0.54;
    final qy = (q == 0 || q == 1) ? 0.22 : 0.50;
    final cx = qx + _rng.nextDouble() * 0.24;
    final cy = qy + _rng.nextDouble() * 0.24;
    _enqueueChannelPulse(
      _WavePulse(
        kind: _WaveKind.bassRipple,
        cx: cx,
        cy: cy,
        speed: 0.44 + strength * 0.15,
        bandWidth: 0.125 + strength * 0.035,
        life: 1.40 + strength * 0.40,
        strength: 0.65 + 0.35 * strength,
      ),
      _maxKicks,
    );
  }

  void _spawnSnarePulse(double strength) {
    // Crisp, faster radial ring in a warm harmonic shift (replaces straight swipe).
    final cx = 0.18 + _rng.nextDouble() * 0.64;
    final cy = 0.18 + _rng.nextDouble() * 0.58;
    _enqueueChannelPulse(
      _WavePulse(
        kind: _WaveKind.snarePulse,
        cx: cx,
        cy: cy,
        speed: 0.78 + strength * 0.26,
        bandWidth: 0.062 + strength * 0.016,
        life: 0.68 + strength * 0.22,
        strength: 0.68 + 0.32 * strength,
      ),
      _maxSnares,
    );
  }

  void _spawnTreblePop(double strength) {
    _enqueueChannelPulse(
      _WavePulse(
        kind: _WaveKind.treblePop,
        cx: 0.14 + _rng.nextDouble() * 0.72,
        cy: 0.16 + _rng.nextDouble() * 0.64,
        speed: 0.20 + strength * 0.09,
        bandWidth: 0.055,
        life: 0.38 + strength * 0.18,
        strength: 0.65 + 0.35 * strength,
      ),
      _maxTreble,
    );
  }

  @override
  void dispose() {
    _listen?.cancel();
    _ticker.dispose();
    _feed.changes.removeListener(_sync);
    if (_acquired) _feed.release();
    _repaint.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final color = Theme.of(context).colorScheme.primary;
    final showGrid =
        widget.enabled && widget.player != null && !_calm && _running;
    return IgnorePointer(
      child: RepaintBoundary(
        child: CustomPaint(
          size: Size.infinite,
          painter: _TopoGridPainter(
            color: color,
            active: showGrid,
            pulses: _pulses,
            smoothBins: _smoothBins,
            surge: () => _shownSurge,
            activity: () => _activity,
            phaseTime: () => _phaseTime,
            repaint: _repaint,
          ),
        ),
      ),
    );
  }
}

/// Reusable typed buffers for a pure 3D dotted plane with separated bass,
/// snare, and treble intensity tiers (zero per-frame list/Paint allocations).
class _GridBuffers {
  static const int maxCachedPulses = 16;

  int cols = 0;
  int rows = 0;
  Float32List px = Float32List(0);
  Float32List py = Float32List(0);
  Float32List trebleE = Float32List(0);
  Float32List colFft = Float32List(0);
  Float32List baseDots = Float32List(0);
  Float32List bassLowDots = Float32List(0);
  Float32List bassHighDots = Float32List(0);
  Float32List snareLowDots = Float32List(0);
  Float32List snareHighDots = Float32List(0);
  Float32List trebleDots = Float32List(0);

  // Hoisted per-pulse invariants computed once per frame before the dot loop.
  final Float32List pOx = Float32List(maxCachedPulses);
  final Float32List pOy = Float32List(maxCachedPulses);
  final Float32List pFront = Float32List(maxCachedPulses);
  final Float32List pInvBw = Float32List(maxCachedPulses);
  final Float32List pMaxR2 = Float32List(maxCachedPulses);
  final Float32List pMinR2 = Float32List(maxCachedPulses);
  final Float32List pAmp = Float32List(maxCachedPulses);
  final Uint8List pKind = Uint8List(maxCachedPulses);

  // Cached 3-tone palette keyed by theme accent color.
  int cachedColorKey = -1;
  Color bassColor = Colors.white;
  Color snareColor = Colors.white;
  Color trebleColor = Colors.white;

  final Paint basePaint = Paint()..strokeCap = StrokeCap.round;
  final Paint plusPaint = Paint()
    ..blendMode = BlendMode.plus
    ..strokeCap = StrokeCap.round;
  final Paint markerPaint = Paint()
    ..blendMode = BlendMode.plus
    ..strokeCap = StrokeCap.square;

  void ensure(int c, int r) {
    if (cols == c && rows == r) return;
    cols = c;
    rows = r;
    final count = c * r;
    px = Float32List(count);
    py = Float32List(count);
    trebleE = Float32List(count);
    colFft = Float32List(c);
    baseDots = Float32List(count * 2);
    bassLowDots = Float32List(count * 2);
    bassHighDots = Float32List(count * 2);
    snareLowDots = Float32List(count * 2);
    snareHighDots = Float32List(count * 2);
    trebleDots = Float32List(count * 2);
  }

  void ensurePalette(Color color) {
    final key = color.toARGB32();
    if (key == cachedColorKey) return;
    cachedColorKey = key;
    final hsl = HSLColor.fromColor(color);
    bassColor = hsl
        .withLightness((hsl.lightness + 0.12).clamp(0.50, 0.80))
        .withSaturation((hsl.saturation * 1.18).clamp(0.45, 1.0))
        .toColor();
    snareColor = hsl
        .withHue((hsl.hue + 42.0) % 360.0)
        .withLightness((hsl.lightness + 0.22).clamp(0.62, 0.88))
        .withSaturation((hsl.saturation * 1.12).clamp(0.45, 1.0))
        .toColor();
    trebleColor = hsl
        .withHue((hsl.hue - 44.0 + 360.0) % 360.0)
        .withLightness((hsl.lightness + 0.26).clamp(0.66, 0.92))
        .withSaturation((hsl.saturation * 1.10).clamp(0.42, 1.0))
        .toColor();
  }
}

/// Paints a pure architectural 3D Dotted Plane (no wireframe lines) using
/// batched `Canvas.drawRawPoints` passes with separated frequency registers:
/// - **Bass / kicks:** wide isotropic circular waves that physically lift dots
///   upward and scale them up in the song's saturated primary accent.
/// - **Snares / claps:** fast, crisp radial light rings in a warm harmonic
///   shift pulsing cleanly across slower bass swells.
/// - **Treble / hi-hats / vocals:** snappy cool-harmonic pinpoint dot pops and
///   tiny `+` reticles that sparkle cleanly over the plane.
class _TopoGridPainter extends CustomPainter {
  _TopoGridPainter({
    required this.color,
    required this.active,
    required this.pulses,
    required this.smoothBins,
    required this.surge,
    required this.activity,
    required this.phaseTime,
    required Listenable repaint,
  }) : super(repaint: repaint);

  final Color color;
  final bool active;
  final List<_WavePulse> pulses;
  final Float32List smoothBins;
  final double Function() surge;
  final double Function() activity;
  final double Function() phaseTime;

  static final _GridBuffers _buf = _GridBuffers();

  /// Soft knee compression so overlapping waves keep clear contrast.
  static double _compress(double x) =>
      x <= 0.0 ? 0.0 : (1.0 - math.exp(-x * 1.35));

  @override
  void paint(Canvas canvas, Size size) {
    if (!active || size.isEmpty) return;

    final w = size.width;
    final h = size.height;
    final compact = w < 600 || size.shortestSide < 500;
    // Exact 1:1 square physical dot pitch on both desktop and portrait phones
    // so ripples stay perfectly round and spacing feels crisp and architectural.
    final targetStep = compact ? 20.0 : 28.0;
    final cols = (w / targetStep).round().clamp(
      compact ? 16 : 22,
      compact ? 24 : 42,
    );
    final step = w / math.max(1, cols - 1);
    final rows = ((h / step).ceil() + 2).clamp(10, 46);
    _buf.ensure(cols, rows);
    _buf.ensurePalette(color);

    final isoScale = math.max(1.0, size.shortestSide);
    final spanIsoX = w / isoScale;
    final spanIsoY = h / isoScale;
    final bwScale = compact ? 1.15 : 1.0;

    final currentSurge = surge();
    final act = activity();
    final time = phaseTime();
    // Keep vertical lift safely below half a dot pitch so rows never collide.
    final liftMax = compact ? 8.5 : 19.0;
    final spreadMax = compact ? 3.5 : 8.5;
    final alphaScale = compact ? 0.90 : 1.0;

    final bassColor = _buf.bassColor;
    final snareColor = _buf.snareColor;
    final trebleColor = _buf.trebleColor;

    // Center the exact square dot lattice seamlessly across the viewport.
    final startX = (w - (cols - 1) * step) * 0.5;
    final startY = (h - (rows - 1) * step) * 0.5;
    final invW = 1.0 / math.max(1.0, w);
    final invH = 1.0 / math.max(1.0, h);
    final binCount = smoothBins.length;

    final pxBuf = _buf.px;
    final pyBuf = _buf.py;
    final trebleBuf = _buf.trebleE;
    final colFft = _buf.colFft;

    var baseDotCount = 0;
    var bassLowCount = 0;
    var bassHighCount = 0;
    var snareLowCount = 0;
    var snareHighCount = 0;
    var trebleDotCount = 0;
    final baseDots = _buf.baseDots;
    final bassLowDots = _buf.bassLowDots;
    final bassHighDots = _buf.bassHighDots;
    final snareLowDots = _buf.snareLowDots;
    final snareHighDots = _buf.snareHighDots;
    final trebleDots = _buf.trebleDots;

    // Gentle mirrored FFT contour across columns (zero allocation).
    if (act > 0.005) {
      for (var c = 0; c < cols; c++) {
        final nx = ((startX + c * step) * invW).clamp(0.0, 1.0);
        final distFromCenter = (nx * 2.0 - 1.0).abs();
        final binIdx = (distFromCenter * (binCount - 1)).round().clamp(
          0,
          binCount - 1,
        );
        colFft[c] = smoothBins[binIdx] * act;
      }
    } else {
      colFft.fillRange(0, cols, 0.0);
    }

    // Hoist per-pulse wave invariants once per frame before the dot loop.
    var activePulses = 0;
    final pOx = _buf.pOx;
    final pOy = _buf.pOy;
    final pFront = _buf.pFront;
    final pInvBw = _buf.pInvBw;
    final pMaxR2 = _buf.pMaxR2;
    final pMinR2 = _buf.pMinR2;
    final pAmp = _buf.pAmp;
    final pKind = _buf.pKind;
    for (
      var pi = 0;
      pi < pulses.length && activePulses < _GridBuffers.maxCachedPulses;
      pi++
    ) {
      final p = pulses[pi];
      final prog = p.progress;
      final fade = (1.0 - prog) * (1.0 - prog * 0.65);
      if (fade <= 0.01) continue;
      final bw = p.bandWidth * bwScale;
      final front = p.age * p.speed;
      final reach = bw * 2.5;
      final maxR = front + reach;
      final minR = front - reach;
      pOx[activePulses] = p.cx * spanIsoX;
      pOy[activePulses] = p.cy * spanIsoY;
      pFront[activePulses] = front;
      pInvBw[activePulses] = 1.0 / bw;
      pMaxR2[activePulses] = maxR * maxR;
      pMinR2[activePulses] = minR > 0.0 ? minR * minR : 0.0;
      pAmp[activePulses] = p.strength * fade;
      pKind[activePulses] = p.kind.index;
      activePulses++;
    }

    // 1. Evaluate 3D dot displacement and separated frequency channels.
    for (var r = 0; r < rows; r++) {
      final baseY = startY + r * step;
      final ny = baseY * invH;
      final uy = ny * spanIsoY;
      final rowOffset = r * cols;
      final rowWave = math.sin(ny * math.pi * 2.2 - time * 1.25) * 0.5 + 0.5;

      for (var c = 0; c < cols; c++) {
        final baseX = startX + c * step;
        final nx = baseX * invW;
        final ux = nx * spanIsoX;
        final idx = rowOffset + c;

        final fftC = colFft[c];
        var elevation = fftC * (0.14 + 0.14 * rowWave);
        var bEnergy = fftC * 0.18 * rowWave;
        var sEnergy = 0.0;
        var tEnergy = 0.0;

        for (var pi = 0; pi < activePulses; pi++) {
          final dx = ux - pOx[pi];
          final dy = uy - pOy[pi];
          final d2 = dx * dx + dy * dy;
          if (d2 > pMaxR2[pi] || d2 < pMinR2[pi]) continue;
          final dist = math.sqrt(d2);
          final norm = (dist - pFront[pi]) * pInvBw[pi];
          final env = math.exp(-norm * norm);
          final amp = pAmp[pi];
          final kind = pKind[pi];

          if (kind == 0) {
            elevation += math.cos(norm * 2.1) * env * amp * 1.15;
            bEnergy += env * amp;
          } else if (kind == 1) {
            elevation += env * amp * 0.42;
            sEnergy += env * amp * 1.30;
          } else {
            elevation += env * amp * 0.14;
            tEnergy += env * amp * 1.35;
          }
        }

        final compB = _compress(bEnergy);
        final compS = _compress(sEnergy);
        final compT = _compress(tEnergy);
        final clampedElev = elevation.clamp(-0.50, 1.25);

        final nodeX = baseX + (nx - 0.5) * clampedElev * spreadMax;
        final nodeY = baseY - clampedElev * liftMax;
        pxBuf[idx] = nodeX;
        pyBuf[idx] = nodeY;
        trebleBuf[idx] = compT;

        if (compT > 0.24 && compT >= compS * 0.85) {
          final ti = trebleDotCount * 2;
          trebleDots[ti] = nodeX;
          trebleDots[ti + 1] = nodeY;
          trebleDotCount++;
        } else if (compS > 0.42) {
          final si = snareHighCount * 2;
          snareHighDots[si] = nodeX;
          snareHighDots[si + 1] = nodeY;
          snareHighCount++;
        } else if (compS > 0.15) {
          final si = snareLowCount * 2;
          snareLowDots[si] = nodeX;
          snareLowDots[si + 1] = nodeY;
          snareLowCount++;
        } else if (compB > 0.42) {
          final bi = bassHighCount * 2;
          bassHighDots[bi] = nodeX;
          bassHighDots[bi + 1] = nodeY;
          bassHighCount++;
        } else if (compB > 0.14) {
          final bi = bassLowCount * 2;
          bassLowDots[bi] = nodeX;
          bassLowDots[bi + 1] = nodeY;
          bassLowCount++;
        } else {
          final di = baseDotCount * 2;
          baseDots[di] = nodeX;
          baseDots[di + 1] = nodeY;
          baseDotCount++;
        }
      }
    }

    // 2. Pure batched dot plane (6 drawRawPoints calls, reused Paints).
    final basePaint = _buf.basePaint;
    final plusPaint = _buf.plusPaint;
    if (baseDotCount > 0) {
      basePaint
        ..strokeWidth = compact ? 1.50 : 1.75
        ..color = Colors.white.withValues(
          alpha: (compact ? 0.10 : 0.12) + 0.02 * currentSurge,
        );
      canvas.drawRawPoints(
        ui.PointMode.points,
        Float32List.sublistView(baseDots, 0, baseDotCount * 2),
        basePaint,
      );
    }
    if (bassLowCount > 0) {
      plusPaint
        ..strokeWidth = compact ? 2.3 : 2.8
        ..color = bassColor.withValues(alpha: 0.48 * alphaScale);
      canvas.drawRawPoints(
        ui.PointMode.points,
        Float32List.sublistView(bassLowDots, 0, bassLowCount * 2),
        plusPaint,
      );
    }
    if (bassHighCount > 0) {
      plusPaint
        ..strokeWidth = compact ? 3.4 : 4.2
        ..color = Color.lerp(bassColor, Colors.white, 0.30)!
            .withValues(alpha: 0.88 * alphaScale);
      canvas.drawRawPoints(
        ui.PointMode.points,
        Float32List.sublistView(bassHighDots, 0, bassHighCount * 2),
        plusPaint,
      );
    }
    if (snareLowCount > 0) {
      plusPaint
        ..strokeWidth = compact ? 2.4 : 3.0
        ..color = snareColor.withValues(alpha: 0.56 * alphaScale);
      canvas.drawRawPoints(
        ui.PointMode.points,
        Float32List.sublistView(snareLowDots, 0, snareLowCount * 2),
        plusPaint,
      );
    }
    if (snareHighCount > 0) {
      plusPaint
        ..strokeWidth = compact ? 3.5 : 4.4
        ..color = Color.lerp(snareColor, Colors.white, 0.52)!
            .withValues(alpha: 0.94 * alphaScale);
      canvas.drawRawPoints(
        ui.PointMode.points,
        Float32List.sublistView(snareHighDots, 0, snareHighCount * 2),
        plusPaint,
      );
    }
    if (trebleDotCount > 0) {
      plusPaint
        ..strokeWidth = compact ? 2.9 : 3.6
        ..color = Color.lerp(trebleColor, Colors.white, 0.62)!
            .withValues(alpha: 0.94 * alphaScale);
      canvas.drawRawPoints(
        ui.PointMode.points,
        Float32List.sublistView(trebleDots, 0, trebleDotCount * 2),
        plusPaint,
      );
    }

    // 3. Delicate `+` sparkles only on the sharpest treble peaks.
    if (trebleDotCount > 0) {
      final totalNodes = cols * rows;
      final maxReticles = compact ? 10 : 18;
      var reticles = 0;
      final markerPaint = _buf.markerPaint
        ..strokeWidth = compact ? 0.9 : 1.05;
      final arm = compact ? 3.0 : 4.2;
      final sparkleColor = Color.lerp(trebleColor, Colors.white, 0.68)!;

      for (var i = 0; i < totalNodes && reticles < maxReticles; i++) {
        final t = trebleBuf[i];
        if (t <= 0.54) continue;
        final a = ((t - 0.54) / 0.46).clamp(0.0, 1.0) * 0.82 * alphaScale;
        markerPaint.color = sparkleColor.withValues(alpha: a);
        final x = pxBuf[i];
        final y = pyBuf[i];
        canvas.drawLine(Offset(x - arm, y), Offset(x + arm, y), markerPaint);
        canvas.drawLine(Offset(x, y - arm), Offset(x, y + arm), markerPaint);
        reticles++;
      }
    }
  }

  @override
  bool shouldRepaint(covariant _TopoGridPainter old) =>
      old.color != color || old.active != active;
}
