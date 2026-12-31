import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../models/song.dart';
import '../services/artwork_palette.dart';
import '../services/player_service.dart';
import '../services/visualizer_feed.dart';

/// Turns a band into a 0..1 hit level: a hit louder than the recent average
/// jumps the level up, then it falls away smoothly, so a steady bass line
/// does not keep setting off false spikes.
class BeatEnvelope {
  BeatEnvelope({this.gain = 2.5, this.decay = 0.88});

  /// How strongly a hit above the average counts. Low enough that a soft kick
  /// gives a small boost and only a hard one reaches the top.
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

/// Fixed-grid Album-Art Breathing Halftone backdrop rendered in a single
/// GPU-instanced `Canvas.drawRawAtlas` call:
/// - Recreates the currently playing song's album cover across the dot lattice:
///   bright cover areas render as larger, vivid halftone dots in the cover's
///   actual local colors while dark areas stay tiny pinpoints, preserving crisp
///   contrast behind the app UI.
/// - Real-time bass, mid, treble, and 8-band spectrum energy make the halftone
///   artwork breathe and pulse cleanly with the music (zero wave warp).
/// - Songs without artwork fall back smoothly to an organic 3-zone theme-tinted
///   halftone field, and track changes cross-fade fluidly.
/// - All artwork decoding runs once per song in a background isolate; painting
///   performs zero per-frame allocations, zero `MaskFilter.blur`, zero trig,
///   and 1 GPU draw call capped to ~60 Hz.
class BeatSparks extends StatefulWidget {
  const BeatSparks({super.key, required this.enabled, required this.player})
      : _preview = false;

  /// A resting frame for Pear Gallery, without capture or a running ticker.
  const BeatSparks.preview({super.key, required this.player})
      : _preview = true, enabled = true;

  final bool _preview;

  final bool enabled;
  final PlayerService? player;

  @override
  State<BeatSparks> createState() => _BeatSparksState();
}

class _BeatSparksState extends State<BeatSparks>
    with SingleTickerProviderStateMixin {
  static const int _octaveBands = 8;

  final VisualizerFeed _feed = VisualizerFeed.instance;
  final BeatEnvelope _kick = BeatEnvelope(gain: 2.4, decay: 0.88);
  final BeatEnvelope _snare = BeatEnvelope(gain: 2.9, decay: 0.84);
  final BeatEnvelope _treble = BeatEnvelope(gain: 3.2, decay: 0.82);
  final BeatEnvelope _flux = BeatEnvelope(gain: 10.0, decay: 0.85);
  final List<double> _prevBins = List<double>.filled(
    VisualizerFeed.barCount,
    0,
  );
  final Float32List _octaveEnergy = Float32List(_octaveBands);
  final _HalftoneBuffers _buffers = _HalftoneBuffers();
  final ValueNotifier<int> _repaint = ValueNotifier<int>(0);

  late final Ticker _ticker = createTicker(_onFrame);
  Timer? _listen;
  bool _waitingForSignal = false;
  Duration _lastTick = Duration.zero;
  int _lastPaintUs = -_minPaintGapUs;
  double _smoothDt = 1.0 / 60.0;

  /// Cap canvas repaints to ~30 Hz for the ambient background dots so GPU
  /// compositing work is halved while beat physics stay frame-rate independent.
  static const int _minPaintGapUs = 32000;

  bool _acquired = false;
  bool _calm = false;
  bool _running = false;

  // Currently tracked song for album-art halftone sampling.
  String? _artSongId;
  String? _artSource;
  int _artToken = 0;

  // Cross-fade progress (0..1) when switching between album covers.
  double _artFade = 1.0;

  // Critically damped visual drives (0..1.2) for smooth halftone breathing.
  double _bassDrive = 0;
  double _midDrive = 0;
  double _highDrive = 0;
  double _activity = 0;

  // Active beat-hit channels (for test observability).
  int _activeHitChannels = 0;

  /// For tests: number of frequency channels currently carrying a beat boost.
  @visibleForTesting
  int get debugSparkCount => _activeHitChannels;

  /// For tests: smoothed overall visual activity (0..1).
  @visibleForTesting
  double get debugActivity => _activity;

  /// For tests: whether the backdrop is currently active and allowed to paint.
  @visibleForTesting
  bool get debugRunning => _running;

  @visibleForTesting
  bool get debugPolling => _listen != null;

  /// For tests: number of active frames painted by the custom painter.
  @visibleForTesting
  int get debugPaintCount => _buffers.paintCount;

  /// For tests: whether an album-art halftone grid is currently loaded.
  @visibleForTesting
  bool get debugHasArtwork => _buffers.hasRawArtwork;

  /// For tests: highest alpha channel byte (0..255) painted on the last frame.
  @visibleForTesting
  int get debugMaxPaintedAlpha {
    var maxA = 0;
    final cols = _buffers.colors;
    for (var i = 0; i < cols.length; i++) {
      final a = (cols[i] >> 24) & 0xFF;
      if (a > maxA) maxA = a;
    }
    return maxA;
  }

  @override
  void initState() {
    super.initState();
    _buffers.ensureSprite();
    _feed.changes.addListener(_sync);
    _sync();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _calm = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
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
    if (!_running || _ticker.isActive) return;
    // Native capture signals both silence and the next audible spectrum.
    // Allow the existing decay and artwork transition to finish first.
    if (_feed.nativeSilent) {
      _stopIdleListener();
      _waitingForSignal = true;
      return;
    }
    if (_waitingForSignal) {
      _startTicker();
      return;
    }
    if (_listen != null) return;
    _listen = Timer.periodic(
      const Duration(milliseconds: 80),
      (_) => _onListen(),
    );
  }

  void _stopIdleListener() {
    _waitingForSignal = false;
    _listen?.cancel();
    _listen = null;
  }

  void _startTicker() {
    _stopIdleListener();
    if (_ticker.isActive) return;
    _lastTick = Duration.zero;
    _lastPaintUs = -_minPaintGapUs;
    _smoothDt = 1.0 / 60.0;
    _ticker.start();
  }

  void _syncArtwork(PlayerService? player, bool active) {
    if (!active || player == null) {
      if (_artSongId != null || _artSource != null || _buffers.hasRawArtwork) {
        _artSongId = null;
        _artSource = null;
        _artToken++;
        _buffers.setRawArtwork(null);
      }
      return;
    }
    Song? song;
    try {
      song = player.currentSong;
    } catch (_) {
      song = null;
    }
    final songId = song?.id;
    final art = song?.artwork;
    if (songId == _artSongId && art == _artSource) return;

    _artSongId = songId;
    _artSource = art;
    final token = ++_artToken;

    if (song == null || art == null || art.isEmpty) {
      _applyArtGrid(null);
      return;
    }

    final syncGrid = ArtworkPalette.halftoneGridSync(song);
    if (syncGrid != null) {
      _applyArtGrid(syncGrid);
      return;
    }

    unawaited(
      ArtworkPalette.halftoneGrid(song).then((grid) {
        if (!mounted || token != _artToken) return;
        _applyArtGrid(grid);
      }),
    );
  }

  void _applyArtGrid(Uint8List? grid) {
    _buffers.setRawArtwork(grid);
    if (widget._preview) {
      _artFade = 1.0;
      _repaint.value++;
      return;
    }
    _artFade = 0.0;
    if (_running) {
      _startTicker();
      _repaint.value++;
    }
  }

  void _sync() {
    if (!mounted) return;
    final player = widget.player;
    final on = widget.enabled && player != null && !_calm;
    final capture = on && !widget._preview;
    if (capture && !_acquired) {
      _feed.acquire(player);
      _acquired = true;
    } else if (!capture && _acquired) {
      _feed.release();
      _acquired = false;
    }
    _syncArtwork(player, on);
    final run =
        capture && player.playing && _feed.hasNativeFft && _feed.renderActive;
    final stateChanged = _running != run;
    _running = run;
    if (run) {
      if (!_ticker.isActive) {
        if (_artFade < 1.0) {
          _startTicker();
        } else {
          _startIdleListener();
        }
      }
      if (stateChanged) {
        _buffers.markRestDirty();
        _repaint.value++;
      }
    } else {
      _stopIdleListener();
      if (_ticker.isActive) _ticker.stop();
      _kick.reset();
      _snare.reset();
      _treble.reset();
      _flux.reset();
      _prevBins.fillRange(0, _prevBins.length, 0);
      _octaveEnergy.fillRange(0, _octaveEnergy.length, 0);
      final hadVisualState =
          stateChanged ||
          _bassDrive > 0 ||
          _midDrive > 0 ||
          _highDrive > 0 ||
          _activity > 0 ||
          _activeHitChannels > 0;
      _bassDrive = 0;
      _midDrive = 0;
      _highDrive = 0;
      _activity = 0;
      _activeHitChannels = 0;
      _buffers.markRestDirty();
      if (hadVisualState) _repaint.value++;
    }
  }

  bool get _hasEnergy =>
      _bassDrive > 0.008 ||
      _midDrive > 0.008 ||
      _highDrive > 0.008 ||
      _activeHitChannels > 0;

  void _onListen() {
    if (!_running) {
      _stopIdleListener();
      return;
    }
    if (_ticker.isActive) {
      _stopIdleListener();
      return;
    }
    _step(1);
    if (_hasEnergy || _artFade < 1.0) {
      _startTicker();
      _repaint.value++;
    }
  }

  void _onFrame(Duration elapsed) {
    if (!_running) {
      _ticker.stop();
      return;
    }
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

    if (_artFade < 1.0) {
      _artFade = math.min(1.0, _artFade + dt * 2.4);
    }

    final activeNow = _hasEnergy;
    final targetActivity = activeNow ? 1.0 : 0.0;
    final rate = targetActivity > _activity ? 4.5 : 2.0;
    _activity += (targetActivity - _activity) * math.min(1.0, dt * rate);
    if (!activeNow && _activity < 0.006) {
      _activity = 0.0;
    }

    final settled = !activeNow && _activity <= 0.0 && _artFade >= 1.0;
    final nowUs = elapsed.inMicroseconds;
    final shouldPaint =
        elapsed == Duration.zero ||
        nowUs - _lastPaintUs >= _minPaintGapUs ||
        settled;
    if (shouldPaint) {
      _lastPaintUs = nowUs;
      _repaint.value++;
    }

    if (settled) {
      _ticker.stop();
      _startIdleListener();
    }
  }

  void _step(double frames) {
    _feed.refresh();
    final bins = _feed.targetBins;

    // Smooth 8 octave bands (3 source bins each) for subtle local variation.
    final bandAtk = (0.22 * frames).clamp(0.0, 1.0);
    final bandRel = (0.075 * frames).clamp(0.0, 1.0);
    for (var b = 0; b < _octaveBands; b++) {
      final base = b * 3;
      final target = (bins[base] + bins[base + 1] + bins[base + 2]) / 3.0;
      final cur = _octaveEnergy[b];
      final next = cur + (target - cur) * (target > cur ? bandAtk : bandRel);
      _octaveEnergy[b] = next < 0.003 ? 0.0 : next;
    }

    final rawBass = (bins[0] + bins[1] + bins[2] + bins[3]) * 0.25;
    final rawMid =
        (bins[6] + bins[7] + bins[8] + bins[9] + bins[10] + bins[11]) / 6.0;
    final rawHigh =
        (bins[14] + bins[15] + bins[16] + bins[17] + bins[18] + bins[19]) / 6.0;

    final kick = _kick.step((bins[0] + bins[1] + bins[2]) / 3.0, frames);
    final snare = _snare.step(
      (bins[7] + bins[8] + bins[9] + bins[10] + bins[11]) / 5.0,
      frames,
    );
    final treble = _treble.step(rawHigh, frames);

    var rise = 0.0;
    for (var i = 0; i < _prevBins.length; i++) {
      final delta = bins[i] - _prevBins[i];
      if (delta > 0) rise += delta;
      _prevBins[i] = bins[i];
    }
    final flux = _flux.step(rise / VisualizerFeed.barCount, frames);
    final highHit = math.max(treble, flux);

    final targetBass = (rawBass * 0.65 + kick * 0.55).clamp(0.0, 1.2);
    final targetMid = (rawMid * 0.62 + snare * 0.52).clamp(0.0, 1.2);
    final targetHigh = (rawHigh * 0.58 + highHit * 0.52).clamp(0.0, 1.2);

    final atk = (0.26 * frames).clamp(0.0, 1.0);
    final rel = (0.072 * frames).clamp(0.0, 1.0);
    _bassDrive +=
        (targetBass - _bassDrive) * (targetBass > _bassDrive ? atk : rel);
    _midDrive += (targetMid - _midDrive) * (targetMid > _midDrive ? atk : rel);
    _highDrive +=
        (targetHigh - _highDrive) * (targetHigh > _highDrive ? atk : rel);
    if (_bassDrive < 0.003) _bassDrive = 0;
    if (_midDrive < 0.003) _midDrive = 0;
    if (_highDrive < 0.003) _highDrive = 0;

    var hits = 0;
    if (kick > 0.12) hits++;
    if (snare > 0.14) hits++;
    if (highHit > 0.14) hits++;
    _activeHitChannels = hits;
  }

  @override
  void dispose() {
    _listen?.cancel();
    _ticker.dispose();
    _feed.changes.removeListener(_sync);
    if (_acquired) _feed.release();
    _buffers.dispose();
    _repaint.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final color = Theme.of(context).colorScheme.tertiary;
    return IgnorePointer(
      child: RepaintBoundary(
        child: CustomPaint(
          size: Size.infinite,
          willChange: true,
          painter: _HalftoneAtlasPainter(
            color: color,
            buffers: _buffers,
            octaveEnergy: _octaveEnergy,
            // Read live so play/resume/focus changes never stay stuck on a
            // stale constructor bool when build() does not re-run.
            isActive: () => _running || widget._preview,
            bassDrive: () => _bassDrive,
            midDrive: () => _midDrive,
            highDrive: () => _highDrive,
            activity: () => _activity,
            artFade: () => _artFade,
            repaint: _repaint,
          ),
        ),
      ),
    );
  }
}

/// Precomputed static halftone lattice, mapped album-art pixel buffers,
/// organic fallback weights, baked 24x24 sprite, and reusable `drawRawAtlas`
/// buffers (zero per-frame allocations, single GPU draw call).
class _HalftoneBuffers {
  static const int spriteSize = 24;
  static const double spriteHalf = spriteSize * 0.5;
  static const double spriteCoreRadius = 7.2;

  ui.Image? sprite;

  double _cachedW = -1;
  double _cachedH = -1;
  bool _cachedCompact = false;
  bool _restPopulated = false;
  bool _albumRest = false;

  int count = 0;
  int paintCount = 0;

  Float32List dotX = Float32List(0);
  Float32List dotY = Float32List(0);
  Float32List wBass = Float32List(0);
  Float32List wMid = Float32List(0);
  Float32List wHigh = Float32List(0);
  Float32List grain = Float32List(0);
  Uint8List binIdx = Uint8List(0);

  // Mapped per-dot album artwork (compact RGB bytes + luminance for smooth cross-fade).
  Uint8List? _rawArtwork;
  bool _artMapped = false;
  bool _prevHadArt = false;
  bool _currHasArt = false;
  Uint8List artRgb = Uint8List(0);
  Float32List artLum = Float32List(0);
  // Derived from the mapped Float32 luminance, independent of the beat.
  // Keep double precision so the response is identical after a crossfade.
  Float64List midWeights = Float64List(0);
  Float64List highWeights = Float64List(0);
  Int32List packedRgb = Int32List(0);
  final spectrum = Float64List(8);
  Uint8List prevArtRgb = Uint8List(0);
  Float32List prevArtLum = Float32List(0);

  // Reusable drawRawAtlas buffers: rects are static; rstTransforms and colors
  // are updated in place with zero heap allocation.
  Float32List rects = Float32List(0);
  Float32List rstTransforms = Float32List(0);
  Int32List colors = Int32List(0);

  int _cachedColorKey = -1;
  double bassR = 255, bassG = 255, bassB = 255;
  double midR = 255, midG = 255, midB = 255;
  double highR = 255, highG = 255, highB = 255;

  final Paint atlasPaint = Paint()..filterQuality = FilterQuality.low;

  bool get hasRawArtwork => _rawArtwork != null;

  void markRestDirty() {
    _restPopulated = false;
    _albumRest = false;
  }

  void setRawArtwork(Uint8List? grid) {
    _albumRest = false;
    if (identical(_rawArtwork, grid)) return;
    // Snapshot current artwork into prev buffers for cross-fade.
    _prevHadArt = _currHasArt;
    if (_currHasArt && count > 0) {
      prevArtRgb.setAll(0, artRgb);
      prevArtLum.setAll(0, artLum);
    }
    _rawArtwork = grid;
    _artMapped = false;
    _restPopulated = false;
  }

  /// Bakes a single 24x24 anti-aliased white dot with a tight optical halo
  /// once per lifecycle (~2.3 KB VRAM, zero per-frame blur masks).
  void ensureSprite() {
    if (sprite != null) return;
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    const center = Offset(spriteHalf, spriteHalf);

    final haloPaint = Paint()
      ..shader = ui.Gradient.radial(
        center,
        spriteHalf - 0.5,
        const [
          Color(0x2CFFFFFF),
          Color(0x10FFFFFF),
          Color(0x00FFFFFF),
        ],
        const [0.0, 0.55, 1.0],
      );
    canvas.drawCircle(center, spriteHalf - 0.5, haloPaint);

    final corePaint = Paint()
      ..color = const Color(0xFFFFFFFF)
      ..isAntiAlias = true;
    canvas.drawCircle(center, spriteCoreRadius, corePaint);

    final picture = recorder.endRecording();
    sprite = picture.toImageSync(spriteSize, spriteSize);
    picture.dispose();
  }

  void ensureLayout(double w, double h, bool compact) {
    final layoutChanged =
        (w - _cachedW).abs() >= 0.5 ||
        (h - _cachedH).abs() >= 0.5 ||
        compact != _cachedCompact ||
        count == 0;

    if (layoutChanged) {
      _albumRest = false;
      _cachedW = w;
      _cachedH = h;
      _cachedCompact = compact;
      _restPopulated = false;
      _artMapped = false;
      _prevHadArt = false;

      // Balanced screenprint halftone pitch: fine enough that album cover
      // shapes read clearly across all covers while preserving dark gutters
      // between dots for crisp text legibility.
      final targetStep = compact ? 16.0 : 20.0;
      final cols = (w / targetStep).round().clamp(
        compact ? 18 : 24,
        compact ? 28 : 50,
      );
      final step = w / math.max(1, cols - 1);
      final rows = ((h / step).ceil() + 1).clamp(
        compact ? 20 : 18,
        compact ? 48 : 38,
      );
      final n = cols * rows;

      if (n != count) {
        count = n;
        dotX = Float32List(n);
        dotY = Float32List(n);
        wBass = Float32List(n);
        wMid = Float32List(n);
        wHigh = Float32List(n);
        grain = Float32List(n);
        binIdx = Uint8List(n);
        artRgb = Uint8List(n * 3);
        artLum = Float32List(n);
        midWeights = Float64List(n);
        highWeights = Float64List(n);
        packedRgb = Int32List(n);
        prevArtRgb = Uint8List(n * 3);
        prevArtLum = Float32List(n);
        rects = Float32List(n * 4);
        rstTransforms = Float32List(n * 4);
        colors = Int32List(n);

        for (var i = 0; i < n; i++) {
          final o = i * 4;
          rects[o] = 0.0;
          rects[o + 1] = 0.0;
          rects[o + 2] = spriteSize.toDouble();
          rects[o + 3] = spriteSize.toDouble();
          rstTransforms[o + 1] = 0.0;
        }
      }

      final startX = (w - (cols - 1) * step) * 0.5;
      final startY = (h - (rows - 1) * step) * 0.5;
      final invW = 1.0 / math.max(1.0, w);
      final invH = 1.0 / math.max(1.0, h);

      double gauss(
        double x,
        double y,
        double cx,
        double cy,
        double rx,
        double ry,
      ) {
        final dx = (x - cx) / rx;
        final dy = (y - cy) / ry;
        return math.exp(-(dx * dx + dy * dy));
      }

      var idx = 0;
      for (var r = 0; r < rows; r++) {
        final y = startY + r * step;
        final ny = (y * invH).clamp(0.0, 1.0);
        for (var c = 0; c < cols; c++) {
          final x = startX + c * step;
          final nx = (x * invW).clamp(0.0, 1.0);

          dotX[idx] = x;
          dotY[idx] = y;

          final bField =
              0.84 * gauss(nx, ny, 0.24, 0.78, 0.50, 0.46) +
              0.74 * gauss(nx, ny, 0.78, 0.72, 0.48, 0.44);
          final mField =
              0.82 * gauss(nx, ny, 0.22, 0.30, 0.48, 0.44) +
              0.78 * gauss(nx, ny, 0.76, 0.44, 0.50, 0.46);
          final edgeH = ((nx - 0.5).abs() * 2.0).clamp(0.0, 1.0);
          final hField =
              0.82 * gauss(nx, ny, 0.56, 0.16, 0.54, 0.38) +
              0.46 * edgeH * (1.0 - ny * 0.42);

          wBass[idx] = bField.clamp(0.0, 1.0);
          wMid[idx] = mField.clamp(0.0, 1.0);
          wHigh[idx] = hField.clamp(0.0, 1.0);

          final g =
              0.5 +
              0.5 *
                  math.sin(nx * 9.4 + ny * 6.2) *
                  math.cos(nx * 5.1 - ny * 8.7);
          grain[idx] = 0.84 + 0.16 * g;

          final bandPos =
              (((nx * 2.0 - 1.0).abs() * 0.72) + ((1.0 - ny) * 0.28)).clamp(
                0.0,
                1.0,
              );
          binIdx[idx] = (bandPos * 7.0).round().clamp(0, 7);
          idx++;
        }
      }
    }

    if (!_artMapped) {
      _mapArtworkToGrid(w, h);
    }
  }

  /// Bilinearly maps the 48x48 RGB album grid onto every dot using adaptive
  /// framing so the full album design reads clearly on both narrow portrait
  /// windows and wide desktop screens.
  void _mapArtworkToGrid(double w, double h) {
    _artMapped = true;
    final src = _rawArtwork;
    const s = ArtworkPalette.halftoneGridSize;
    if (src == null || src.length < s * s * 3 || count == 0) {
      _currHasArt = false;
      return;
    }
    _currHasArt = true;

    // Adaptive square framing:
    // - Portrait/narrow: frame to ~1.28x width centered slightly above the
    //   bottom nav/mini-player so the whole album cover reads clearly.
    // - Landscape/wide: frame to ~1.35x height so ultrawide monitors don't
    //   crop away the top/bottom of the cover.
    final double side;
    final double cx = w * 0.5;
    final double cy;
    if (h > w) {
      side = math.min(h, w * 1.28);
      cy = h * 0.46;
    } else {
      side = math.min(w, h * 1.38);
      cy = h * 0.50;
    }
    final invSide = 1.0 / math.max(1.0, side);
    const maxIdx = s - 1;

    // Per-cover auto-exposure: compute the 90th-percentile visual strength
    // (luminance or chroma) so dark/moody covers lift into clear, rich dots
    // while bright white covers stay naturally capped for text readability.
    final hist = Int32List(64);
    const totalPixels = s * s;
    for (var p = 0; p < totalPixels; p++) {
      final po = p * 3;
      final pr = src[po];
      final pg = src[po + 1];
      final pb = src[po + 2];
      final pLum = (0.2126 * pr + 0.7152 * pg + 0.0722 * pb) / 255.0;
      final maxC = math.max(pr, math.max(pg, pb));
      final minC = math.min(pr, math.min(pg, pb));
      final chroma = (maxC - minC) / 255.0;
      final strength = math.max(pLum, chroma * 0.75);
      hist[(strength * 63.0).round().clamp(0, 63)]++;
    }
    var acc = 0;
    var p90Bin = 63;
    final targetCount = (totalPixels * 0.90).round();
    for (var b = 0; b < 64; b++) {
      acc += hist[b];
      if (acc >= targetCount) {
        p90Bin = b;
        break;
      }
    }
    final coverP90 = (p90Bin / 63.0).clamp(0.24, 0.96);
    final invCoverSpan = 1.0 / math.max(0.20, coverP90 - 0.025);
    // Lift dark-cover dot colors so moody blues/reds stay legible on obsidian,
    // while leaving bright covers untouched.
    final colorLift = (0.72 / coverP90).clamp(1.0, 2.05);

    for (var i = 0; i < count; i++) {
      final rawU = (dotX[i] - cx) * invSide + 0.5;
      final rawV = (dotY[i] - cy) * invSide + 0.5;

      // Softly fade luminance past the framed cover square while extending
      // edge colors naturally so there is never a hard rectangular cutoff.
      final overU = rawU < 0.0
          ? -rawU
          : (rawU > 1.0 ? rawU - 1.0 : 0.0);
      final overV = rawV < 0.0
          ? -rawV
          : (rawV > 1.0 ? rawV - 1.0 : 0.0);
      final over = math.max(overU, overV);
      final frameFade = over <= 0.0
          ? 1.0
          : (1.0 - (over * 1.85).clamp(0.0, 0.72));

      final u = rawU.clamp(0.0, 1.0) * maxIdx;
      final v = rawV.clamp(0.0, 1.0) * maxIdx;
      final x0 = u.floor();
      final y0 = v.floor();
      final x1 = x0 < maxIdx ? x0 + 1 : maxIdx;
      final y1 = y0 < maxIdx ? y0 + 1 : maxIdx;
      final fx = u - x0;
      final fy = v - y0;
      final ix = 1.0 - fx;
      final iy = 1.0 - fy;

      final i00 = (y0 * s + x0) * 3;
      final i10 = (y0 * s + x1) * 3;
      final i01 = (y1 * s + x0) * 3;
      final i11 = (y1 * s + x1) * 3;

      final w00 = ix * iy;
      final w10 = fx * iy;
      final w01 = ix * fy;
      final w11 = fx * fy;

      var r = src[i00] * w00 + src[i10] * w10 + src[i01] * w01 + src[i11] * w11;
      var g =
          src[i00 + 1] * w00 +
          src[i10 + 1] * w10 +
          src[i01 + 1] * w01 +
          src[i11 + 1] * w11;
      var b =
          src[i00 + 2] * w00 +
          src[i10 + 2] * w10 +
          src[i01 + 2] * w01 +
          src[i11 + 2] * w11;

      final rawLum = (0.2126 * r + 0.7152 * g + 0.0722 * b) / 255.0;
      final maxC = math.max(r, math.max(g, b));
      final minC = math.min(r, math.min(g, b));
      final chroma = (maxC - minC) / 255.0;
      final visualStrength = math.max(rawLum, chroma * 0.75);

      // Boost saturation and apply dark-cover lift while capping near-white
      // glare so bright covers stay rich without washing out UI text.
      final gray = rawLum * 255.0;
      const satBoost = 1.24;
      final rgbCap = rawLum > 0.78 && chroma < 0.22 ? 205.0 : 232.0;
      r = ((gray + (r - gray) * satBoost) * colorLift).clamp(0.0, rgbCap);
      g = ((gray + (g - gray) * satBoost) * colorLift).clamp(0.0, rgbCap);
      b = ((gray + (b - gray) * satBoost) * colorLift).clamp(0.0, rgbCap);

      // Auto-exposed halftone curve: silhouettes stay dark while midtones and
      // rich colors pop consistently across both dark and bright album art.
      final normLum = ((visualStrength - 0.025) * invCoverSpan).clamp(0.0, 1.0);
      final shapedLum =
          (normLum > 0.0 ? math.pow(normLum, 0.78).toDouble() : 0.0) *
          frameFade;

      final rgbOff = i * 3;
      artRgb[rgbOff] = r.round();
      artRgb[rgbOff + 1] = g.round();
      artRgb[rgbOff + 2] = b.round();
      packedRgb[i] = (artRgb[rgbOff] << 16) |
          (artRgb[rgbOff + 1] << 8) | artRgb[rgbOff + 2];
      artLum[i] = shapedLum;
      final lum = artLum[i];
      midWeights[i] = lum * (1.0 - lum) * 3.4;
      highWeights[i] = lum * lum;
    }
  }

  void ensurePalette(Color color) {
    final key = color.toARGB32();
    if (key == _cachedColorKey) return;
    _cachedColorKey = key;
    final hsl = HSLColor.fromColor(color);

    final bass = hsl
        .withLightness((hsl.lightness + 0.14).clamp(0.56, 0.82))
        .withSaturation((hsl.saturation * 1.15).clamp(0.52, 0.96))
        .toColor();
    final mid = hsl
        .withHue((hsl.hue + 28.0) % 360.0)
        .withLightness((hsl.lightness + 0.20).clamp(0.62, 0.86))
        .withSaturation((hsl.saturation * 1.08).clamp(0.48, 0.92))
        .toColor();
    final high = Color.lerp(
      hsl
          .withHue((hsl.hue - 30.0 + 360.0) % 360.0)
          .withLightness((hsl.lightness + 0.24).clamp(0.66, 0.90))
          .withSaturation((hsl.saturation * 1.04).clamp(0.42, 0.88))
          .toColor(),
      Colors.white,
      0.24,
    )!;

    bassR = bass.r * 255.0;
    bassG = bass.g * 255.0;
    bassB = bass.b * 255.0;
    midR = mid.r * 255.0;
    midG = mid.g * 255.0;
    midB = mid.b * 255.0;
    highR = high.r * 255.0;
    highG = high.g * 255.0;
    highB = high.b * 255.0;
  }

  void dispose() {
    sprite?.dispose();
    sprite = null;
  }
}

class _HalftoneAtlasPainter extends CustomPainter {
  _HalftoneAtlasPainter({
    required this.color,
    required this.buffers,
    required this.octaveEnergy,
    required this.isActive,
    required this.bassDrive,
    required this.midDrive,
    required this.highDrive,
    required this.activity,
    required this.artFade,
    required Listenable repaint,
  }) : super(repaint: repaint);

  final Color color;
  final _HalftoneBuffers buffers;
  final Float32List octaveEnergy;
  final bool Function() isActive;
  final double Function() bassDrive;
  final double Function() midDrive;
  final double Function() highDrive;
  final double Function() activity;
  final double Function() artFade;

  @override
  void paint(Canvas canvas, Size size) {
    if (!isActive() || size.isEmpty) return;

    buffers.ensureSprite();
    final sprite = buffers.sprite;
    if (sprite == null) return;

    final w = size.width;
    final h = size.height;
    final compact = w < 600 || size.shortestSide < 500;
    buffers.ensureLayout(w, h, compact);
    buffers.ensurePalette(color);
    buffers.paintCount++;

    final n = buffers.count;
    final dotX = buffers.dotX;
    final dotY = buffers.dotY;
    final rst = buffers.rstTransforms;
    final cols = buffers.colors;

    final act = activity();
    final fade = artFade();
    final hasCurrArt = buffers._currHasArt;
    final hasPrevArt = buffers._prevHadArt && fade < 1.0;

    if (hasCurrArt || hasPrevArt) {
      _paintAlbumHalftone(
        canvas,
        sprite,
        compact: compact,
        n: n,
        dotX: dotX,
        dotY: dotY,
        rst: rst,
        cols: cols,
        act: act,
        fade: fade,
        hasCurrArt: hasCurrArt,
        hasPrevArt: hasPrevArt,
      );
      return;
    }

    buffers._albumRest = false;
    _paintThemeHalftone(
      canvas,
      sprite,
      compact: compact,
      n: n,
      dotX: dotX,
      dotY: dotY,
      rst: rst,
      cols: cols,
      act: act,
    );
  }

  void _paintAlbumHalftone(
    Canvas canvas,
    ui.Image sprite, {
    required bool compact,
    required int n,
    required Float32List dotX,
    required Float32List dotY,
    required Float32List rst,
    required Int32List cols,
    required double act,
    required double fade,
    required bool hasCurrArt,
    required bool hasPrevArt,
  }) {
    buffers._restPopulated = false;
    // A parent repaint can reuse every dot once both motion and the
    // cover transition have settled. Keep the full atlas and resolution.
    final resting = act == 0 && fade >= 1;
    if (resting && buffers._albumRest) {
      canvas.drawRawAtlas(sprite, rst, buffers.rects, cols,
          BlendMode.modulate, null, buffers.atlasPaint);
      return;
    }
    buffers._albumRest = resting;

    final minScale =
        (compact ? 0.75 : 0.85) / _HalftoneBuffers.spriteCoreRadius;
    final maxScale =
        (compact ? 3.85 : 4.55) / _HalftoneBuffers.spriteCoreRadius;
    final scaleSpan = maxScale - minScale;
    final shadowAlpha = compact ? 0.06 : 0.07;
    final peakAlpha = compact ? 0.48 : 0.52;
    final alphaSpan = peakAlpha - shadowAlpha;

    final bLvl = bassDrive() * act;
    final mLvl = midDrive() * act;
    final hLvl = highDrive() * act;
    final specScale = 0.16 * act;

    final artRgb = buffers.artRgb;
    final artLum = buffers.artLum;
    final prevRgb = buffers.prevArtRgb;
    final prevLum = buffers.prevArtLum;
    final binIdx = buffers.binIdx;

    // Smooth ease-out curve for cover transitions (including first cover entry).
    final t = fade * fade * (3.0 - 2.0 * fade);
    final invT = 1.0 - t;
    final blending = fade < 1.0;

    // Clear resting halftone presence (~0.52) so album artwork reads clearly
    // on every cover while staying well below text-washout opacity.
    final basePresence = 0.52 + bLvl * 0.36;
    final midPresence = mLvl * 0.24;
    final highPresence = hLvl * 0.26;
    final floorLift = bLvl * 0.045;
    final spectrum = buffers.spectrum;
    for (var i = 0; i < spectrum.length; i++) {
      spectrum[i] = octaveEnergy[i] * specScale;
    }

    for (var i = 0; i < n; i++) {
      final rgbOff = i * 3;
      final double r;
      final double g;
      final double b;
      final double lum;

      if (!blending) {
        r = artRgb[rgbOff].toDouble();
        g = artRgb[rgbOff + 1].toDouble();
        b = artRgb[rgbOff + 2].toDouble();
        lum = artLum[i];
      } else if (hasCurrArt && hasPrevArt) {
        r = prevRgb[rgbOff] * invT + artRgb[rgbOff] * t;
        g = prevRgb[rgbOff + 1] * invT + artRgb[rgbOff + 1] * t;
        b = prevRgb[rgbOff + 2] * invT + artRgb[rgbOff + 2] * t;
        lum = prevLum[i] * invT + artLum[i] * t;
      } else if (hasCurrArt) {
        r = artRgb[rgbOff].toDouble();
        g = artRgb[rgbOff + 1].toDouble();
        b = artRgb[rgbOff + 2].toDouble();
        lum = artLum[i] * t;
      } else {
        r = prevRgb[rgbOff].toDouble();
        g = prevRgb[rgbOff + 1].toDouble();
        b = prevRgb[rgbOff + 2].toDouble();
        lum = prevLum[i] * invT;
      }

      // Mid-tones swell with vocals/snares; bright highlights sparkle gently
      // with treble; bass lifts the whole cover smoothly.
      final midBell = blending ? lum * (1.0 - lum) * 3.4 : buffers.midWeights[i];
      final highSpark = blending ? lum * lum : buffers.highWeights[i];
      final localSpec = spectrum[binIdx[i]] * lum;
      final raw =
          lum * basePresence +
          midBell * midPresence +
          highSpark * highPresence +
          localSpec +
          floorLift;
      final v = raw > 1.0 ? 1.0 : (raw < 0.0 ? 0.0 : raw);

      final sc = minScale + scaleSpan * v;
      final offset = _HalftoneBuffers.spriteHalf * sc;
      final o = i * 4;
      rst[o] = sc;
      rst[o + 2] = dotX[i] - offset;
      rst[o + 3] = dotY[i] - offset;

      final a = ((shadowAlpha + alphaSpan * v) * 255.0).round().clamp(0, 255);
      // Gentle treble highlight lift capped below blinding white.
      final hiLift = highSpark * hLvl * 18.0;
      // Mapped RGB is integral and capped at 232. A lift comfortably
      // below half a channel step rounds to those same three bytes.
      if (!blending && hiLift < 0.49) {
        cols[i] = (a << 24) | buffers.packedRgb[i];
        continue;
      }
      final ri = (r + hiLift).round().clamp(0, 236);
      final gi = (g + hiLift).round().clamp(0, 236);
      final bi = (b + hiLift).round().clamp(0, 236);
      cols[i] = (a << 24) | (ri << 16) | (gi << 8) | bi;
    }

    canvas.drawRawAtlas(
      sprite,
      rst,
      buffers.rects,
      cols,
      BlendMode.modulate,
      null,
      buffers.atlasPaint,
    );
  }

  void _paintThemeHalftone(
    Canvas canvas,
    ui.Image sprite, {
    required bool compact,
    required int n,
    required Float32List dotX,
    required Float32List dotY,
    required Float32List rst,
    required Int32List cols,
    required double act,
  }) {
    final minScale =
        (compact ? 0.80 : 0.95) / _HalftoneBuffers.spriteCoreRadius;
    final maxScale =
        (compact ? 3.25 : 3.90) / _HalftoneBuffers.spriteCoreRadius;
    final scaleSpan = maxScale - minScale;
    final restAlpha = compact ? 0.07 : 0.08;
    final peakAlpha = compact ? 0.42 : 0.46;
    final alphaSpan = peakAlpha - restAlpha;

    if (act <= 0.002) {
      if (!buffers._restPopulated) {
        final offset = _HalftoneBuffers.spriteHalf * minScale;
        final aByte = (restAlpha * 255.0).round().clamp(0, 255);
        final restArgb = (aByte << 24) | 0x00FFFFFF;
        for (var i = 0; i < n; i++) {
          final o = i * 4;
          rst[o] = minScale;
          rst[o + 2] = dotX[i] - offset;
          rst[o + 3] = dotY[i] - offset;
          cols[i] = restArgb;
        }
        buffers._restPopulated = true;
      }
      canvas.drawRawAtlas(
        sprite,
        rst,
        buffers.rects,
        cols,
        BlendMode.modulate,
        null,
        buffers.atlasPaint,
      );
      return;
    }

    buffers._restPopulated = false;

    final bScale = bassDrive() * act * 1.10;
    final mScale = midDrive() * act * 1.04;
    final hScale = highDrive() * act * 0.98;
    final specScale = 0.34 * act;

    final wBass = buffers.wBass;
    final wMid = buffers.wMid;
    final wHigh = buffers.wHigh;
    final grain = buffers.grain;
    final binIdx = buffers.binIdx;

    final bassR = buffers.bassR;
    final bassG = buffers.bassG;
    final bassB = buffers.bassB;
    final midR = buffers.midR;
    final midG = buffers.midG;
    final midB = buffers.midB;
    final highR = buffers.highR;
    final highG = buffers.highG;
    final highB = buffers.highB;

    for (var i = 0; i < n; i++) {
      final b = bScale * wBass[i];
      final m = mScale * wMid[i];
      final hi = hScale * wHigh[i];
      final zoneSum = b + m + hi;
      final spec = octaveEnergy[binIdx[i]] * specScale;
      final raw = (zoneSum + spec) * grain[i];
      final e = raw / (1.0 + raw * 0.60);

      final sc = minScale + scaleSpan * e;
      final offset = _HalftoneBuffers.spriteHalf * sc;
      final o = i * 4;
      rst[o] = sc;
      rst[o + 2] = dotX[i] - offset;
      rst[o + 3] = dotY[i] - offset;

      final a = ((restAlpha + alphaSpan * e) * 255.0).round().clamp(0, 255);
      if (zoneSum <= 0.001 || e <= 0.002) {
        cols[i] = (a << 24) | 0x00FFFFFF;
      } else {
        final invW = 1.0 / zoneSum;
        final wb = b * invW;
        final wm = m * invW;
        final wh = hi * invW;
        final zR = bassR * wb + midR * wm + highR * wh;
        final zG = bassG * wb + midG * wm + highG * wh;
        final zB = bassB * wb + midB * wm + highB * wh;

        final tint = e * 1.85;
        final t = tint > 1.0 ? 1.0 : tint;
        final invT = 1.0 - t;
        final r = (255.0 * invT + zR * t).round().clamp(0, 255);
        final g = (255.0 * invT + zG * t).round().clamp(0, 255);
        final bl = (255.0 * invT + zB * t).round().clamp(0, 255);
        cols[i] = (a << 24) | (r << 16) | (g << 8) | bl;
      }
    }

    canvas.drawRawAtlas(
      sprite,
      rst,
      buffers.rects,
      cols,
      BlendMode.modulate,
      null,
      buffers.atlasPaint,
    );
  }

  @override
  bool shouldRepaint(covariant _HalftoneAtlasPainter old) =>
      old.color != color || !identical(old.buffers, buffers);
}
