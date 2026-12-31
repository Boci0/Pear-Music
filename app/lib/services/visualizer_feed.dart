import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:system_audio_visualizer/system_audio_visualizer.dart';

import 'debug_log.dart';
import 'player_service.dart';
import 'window_focus.dart';

/// The one source of spectrum data for every visualizer in the app.
///
/// The native capture (WASAPI loopback on Windows, the Visualizer effect on
/// Android) is a single resource: two widgets starting and stopping it on their
/// own would cut each other off. So widgets [acquire] the feed while they are
/// on screen and [release] it when they go; the capture runs while at least one
/// holds it, the song is playing and the app is in the foreground with its
/// window active, and stops otherwise.
///
/// The feed turns the raw FFT into [barCount] band targets, 0..1, bass in
/// index 0 and treble in the last. Each widget smooths those with its own
/// [SpectrumPhysics] and draws them.
class VisualizerFeed with WidgetsBindingObserver {
  VisualizerFeed._();

  static final VisualizerFeed instance = VisualizerFeed._();

  static const int barCount = 24;

  static const _androidChannel = MethodChannel('com.peerm.peerm_app/visualizer');
  static const _androidStream =
      EventChannel('com.peerm.peerm_app/visualizer_stream');

  /// Band targets the widgets move their bars towards.
  final List<double> targetBins = List<double>.filled(barCount, 0.0);

  /// Bumped when playback or the render state changes, so widgets can park or
  /// start their tickers.
  final ValueNotifier<int> changes = ValueNotifier<int>(0);

  PlayerService? _player;
  bool _lastPlayerPlaying = false;
  String? _lastSongId;
  String? _lastSongArt;
  Float64List _androidFftBuffer = Float64List(0);
  int _clients = 0;

  bool _isAppForeground = true;
  bool _windowFocused = true;

  StreamSubscription<List<double>>? _fftSub;
  StreamSubscription<Duration>? _positionSub;
  StreamSubscription? _androidSub;
  StreamSubscription<int?>? _sessionIdSub;
  bool _hasNativeFft = false;
  bool _wasapiRunning = false;
  Timer? _handoff;
  @visibleForTesting
  bool get debugHoldingCapture => _handoff != null;
  int _wasapiGeneration = 0;
  Future<void> _wasapiOp = Future<void>.value();

  /// After a Windows capture starts, how long to wait for the first frame
  /// before saying so in the debug log. The capture can start without error
  /// and still deliver nothing (no output device, a driver that refuses
  /// loopback), and then the bars quietly fall back to a made-up pattern.
  static const Duration _firstFrameTimeout = Duration(seconds: 4);
  Timer? _frameWatchdog;
  bool _loggedFirstFrame = false;
  bool _androidRunning = false;
  int? _startingGeneration;
  int? _bindingSession;
  int _bindSerial = 0;
  int? _currentBoundSessionId;

  /// Bumped on every stop, so a start that was still in flight can tell it
  /// has been overtaken.
  int _androidGeneration = 0;

  int _basePositionMs = 0;
  int _lastPositionUpdateEpoch = DateTime.now().millisecondsSinceEpoch;
  int _lastRefreshMs = 0;

  /// True while the microphone explanation or prompt is on screen: the bars
  /// stay still instead of dancing to a made-up pattern behind it.
  bool awaitingPermission = false;

  // Slow per-band loudness average used by the auto-gain ("leveling") stage so
  // quiet bands still contribute movement.
  final List<double> _bandAvg = List<double>.filled(barCount, 0.0);

  // Precomputed FFT band edges and high-frequency compensation, rebuilt only
  // when the incoming bin count changes.
  int _mappedRawLen = -1;
  final List<int> _bandStart = List<int>.filled(barCount, 0);
  final List<int> _bandEnd = List<int>.filled(barCount, 1);
  final List<double> _bandHfComp = List<double>.filled(barCount, 1.0);

  bool get hasNativeFft => _hasNativeFft;

  // Keep capture alive so the next audible frame can wake parked waves.
  // Brief gaps stay animated and an unavailable device keeps its fallback.
  static const _quietFrames = 24;
  int _silentFrames = 0;
  bool get nativeSilent => _hasNativeFft && _silentFrames >= _quietFrames;

  /// Records whether a real spectrum is arriving, and tells the widgets when
  /// that changes: one that parked because nothing was arriving yet has to be
  /// woken when the first frames come in.
  void _setNativeFft(bool value) {
    if (_hasNativeFft == value) return;
    _hasNativeFft = value;
    _silentFrames = 0;
    _syncFallbackClock();
    changes.value++;
  }

  /// Test seam: pretends the native capture started or stopped delivering.
  @visibleForTesting
  void debugSetNativeFft(bool value) => _setNativeFft(value);

  bool get playing => _player?.playing ?? false;

  /// True when the app is in the foreground and its window is the active one,
  /// or something on screen has asked to keep going while the window is merely
  /// not the active one ([holdWhileUnfocused]). A minimized window is never
  /// active: the lifecycle reports it as not in the foreground.
  bool get renderActive =>
      _isAppForeground && (_windowFocused || _unfocusedHolds > 0);

  int _unfocusedHolds = 0;

  /// Keeps capture and drawing going while the window is visible but not the
  /// active one, for a widget meant to be watched from the side (the wave on
  /// the mini player). Pair every call with [releaseUnfocusedHold].
  void holdWhileUnfocused() {
    _unfocusedHolds++;
    if (_unfocusedHolds == 1 && !_windowFocused) {
      _syncCapture();
      changes.value++;
    }
  }

  void releaseUnfocusedHold() {
    if (_unfocusedHolds == 0) return;
    _unfocusedHolds--;
    if (_unfocusedHolds == 0 && !_windowFocused) {
      _syncCapture();
      changes.value++;
    }
  }

  int get clientCount => _clients;

  /// Call when a visualizer widget mounts.
  void acquire(PlayerService player) {
    if (_clients > 0 && !identical(_player, player)) {
      _unbind();
      _clients = 0;
    }
    if (_clients == 0) {
      _player = player;
      _bind(player);
    }
    _clients++;
    _syncCapture();
  }

  /// Call when a visualizer widget goes away.
  void release() {
    if (_clients == 0) return;
    _clients--;
    if (_clients == 0) _unbind();
  }

  static ({String? id, String? art}) _songKeyOf(PlayerService? player) {
    if (player == null) return (id: null, art: null);
    try {
      final song = player.currentSong;
      return (id: song?.id, art: song?.artwork);
    } catch (_) {
      return (id: null, art: null);
    }
  }

  void _bind(PlayerService player) {
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    _isAppForeground = lifecycle == null ||
        lifecycle == AppLifecycleState.resumed ||
        lifecycle == AppLifecycleState.inactive;
    _windowFocused = WindowFocus.focused.value;
    _lastPlayerPlaying = player.playing;
    final key = _songKeyOf(player);
    _lastSongId = key.id;
    _lastSongArt = key.art;
    WidgetsBinding.instance.addObserver(this);
    player.addListener(_onPlayerChanged);
    WindowFocus.focused.addListener(_onWindowFocusChanged);
  }

  // Native spectra already carry the motion. Only the synthetic fallback
  // needs the position stream, including seek updates while it is visible.
  void _syncFallbackClock() {
    final player = _player;
    if (_clients == 0 || player == null || _hasNativeFft ||
        !renderActive || !player.playing) {
      _positionSub?.cancel();
      _positionSub = null;
      return;
    }
    if (_positionSub != null) return;
    _recordPosition(player.position ?? Duration.zero);
    _positionSub = player.positionStream.listen(_recordPosition);
  }

  void _recordPosition(Duration position) {
    _basePositionMs = position.inMilliseconds;
    _lastPositionUpdateEpoch = DateTime.now().millisecondsSinceEpoch;
  }

  void _unbind() {
    _stopCapture();
    _positionSub?.cancel();
    _positionSub = null;
    WidgetsBinding.instance.removeObserver(this);
    _player?.removeListener(_onPlayerChanged);
    WindowFocus.focused.removeListener(_onWindowFocusChanged);
    _player = null;
    _hasNativeFft = false;
    _silentFrames = 0;
    _lastPlayerPlaying = false;
    _lastSongId = null;
    _lastSongArt = null;
    for (var i = 0; i < barCount; i++) {
      targetBins[i] = 0.0;
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // `inactive` is what a visible window that lost focus reports on desktop
    // (and a half-covered screen on a phone): still on screen, so still
    // foreground. Only hidden, paused or detached park the feed outright; an
    // unfocused window is handled by [_windowFocused] and the unfocused hold.
    final foreground = state == AppLifecycleState.resumed ||
        state == AppLifecycleState.inactive;
    if (_isAppForeground == foreground) return;
    _isAppForeground = foreground;
    _syncCapture();
    changes.value++;
  }

  void _onWindowFocusChanged() {
    final focused = WindowFocus.focused.value;
    if (_windowFocused == focused) return;
    _windowFocused = focused;
    _syncCapture();
    changes.value++;
  }

  void _onPlayerChanged() {
    final nowPlaying = playing;
    final key = _songKeyOf(_player);
    if (_handoff == null && nowPlaying == _lastPlayerPlaying &&
        key.id == _lastSongId &&
        key.art == _lastSongArt) {
      return;
    }
    _lastPlayerPlaying = nowPlaying;
    _lastSongId = key.id;
    _lastSongArt = key.art;
    if (nowPlaying && _positionSub != null) {
      _recordPosition(_player?.position ?? Duration.zero);
    }
    _syncCapture();
    changes.value++;
  }

  /// Starts or stops the native capture to match [playing] and [renderActive].
  void _syncCapture() {
    _syncFallbackClock();
    if (_clients > 0 && playing && renderActive) {
      _handoff?.cancel();
      _handoff = null;
      _startCapture();
    } else if (_wasapiRunning && renderActive && _clients > 0 &&
        _player!.switchingLocalTrack) {
      // Windows captures the output endpoint, independent of the file.
      // Avoid joining and restarting its thread between adjacent local tracks.
      // A failed or stalled open must never hold capture indefinitely.
      _handoff ??= Timer(const Duration(milliseconds: 350), _stopCapture);
    } else {
      _stopCapture();
    }
  }

  /// Restarts the capture, for after the audio permission was just granted.
  void restartCapture() {
    _stopCapture();
    _syncCapture();
  }

  void _startCapture() {
    if (kIsWeb) return;
    if (Platform.isWindows) {
      _startWasapiCapture();
    } else if (Platform.isAndroid) {
      _startAndroidCapture();
    }
  }

  void _stopCapture() {
    _handoff?.cancel();
    _handoff = null;
    _stopWasapiCapture();
    _stopAndroidCapture();
    for (var i = 0; i < barCount; i++) {
      _bandAvg[i] = 0.0;
    }
  }

  Future<void> _startAndroidCapture() async {
    if (kIsWeb || !Platform.isAndroid || _androidRunning) return;
    final generation = _androidGeneration;
    // The card, dots and mini player can all mount in the same frame.
    if (_startingGeneration == generation) return;
    _startingGeneration = generation;
    try {
      // Asked for with an explanation (see VisualizerPermission), never here:
      // the visualizer starts by itself when the player opens, and a bare
      // system prompt at that moment would come out of nowhere.
      final status = await Permission.microphone.status;
      if (generation != _androidGeneration) return;
      if (!status.isGranted) {
        _setNativeFft(false);
        return;
      }
      final player = _player;
      if (generation != _androidGeneration ||
          _clients == 0 ||
          player == null ||
          !player.playing ||
          !renderActive) {
        return;
      }

      _androidSub ??= _androidStream.receiveBroadcastStream().listen(
        (raw) {
          if (generation != _androidGeneration) return;
          if (raw is List && raw.isNotEmpty) {
            _setNativeFft(true);
            if (raw is Float64List) {
              _processFft(raw);
              return;
            }
            final len = raw.length;
            if (_androidFftBuffer.length != len) {
              _androidFftBuffer = Float64List(len);
            }
            for (var i = 0; i < len; i++) {
              _androidFftBuffer[i] = (raw[i] as num).toDouble();
            }
            _processFft(_androidFftBuffer);
          }
        },
        onError: (_) {
          if (generation == _androidGeneration) _setNativeFft(false);
        },
      );

      _sessionIdSub?.cancel();
      _sessionIdSub = player.androidAudioSessionIdStream.listen((newId) {
        if (_clients == 0 || !playing || !renderActive ||
            generation != _androidGeneration) {
          return;
        }
        final target = (newId != null && newId > 0) ? newId : 0;
        unawaited(_bindAndroidSession(target));
      });

      final currentId = player.androidAudioSessionId;
      final initialTarget = (currentId != null && currentId > 0) ? currentId : 0;
      await _bindAndroidSession(initialTarget);
    } catch (e) {
      DebugLog.write('[visualizer] native FFT start failed: $e');
      if (generation == _androidGeneration) _setNativeFft(false);
    } finally {
      if (_startingGeneration == generation) _startingGeneration = null;
    }
  }

  Future<void> _bindAndroidSession(int sessionId) async {
    if (_bindingSession == sessionId ||
        (_bindingSession == null && _currentBoundSessionId == sessionId && _androidRunning)) {
      return;
    }
    _bindingSession = sessionId;
    final serial = ++_bindSerial;
    try {
      final success = await _androidChannel
              .invokeMethod<bool>('start', {'sessionId': sessionId}) ??
          false;
      // Start and stop use the same ordered platform channel. Never issue
      // a second stop from an old reply after a newer session has started.
      if (serial != _bindSerial) return;
      _androidRunning = success;
      _currentBoundSessionId = success ? sessionId : null;
      if (!success) _setNativeFft(false);
    } catch (e) {
      DebugLog.write('[visualizer] native FFT bind failed: $e');
      if (serial == _bindSerial) {
        _androidRunning = false;
        _currentBoundSessionId = null;
        _setNativeFft(false);
      }
    } finally {
      if (serial == _bindSerial) _bindingSession = null;
    }
  }

  void _stopAndroidCapture() {
    if (kIsWeb || !Platform.isAndroid) return;
    _androidGeneration++;
    _bindSerial++;
    _bindingSession = null;
    _androidRunning = false;
    _currentBoundSessionId = null;
    _setNativeFft(false);
    _sessionIdSub?.cancel();
    _sessionIdSub = null;
    _androidSub?.cancel();
    _androidSub = null;
    try {
      _androidChannel.invokeMethod('stop').catchError((_) {});
    } catch (_) {}
  }

  void _startWasapiCapture() {
    if (kIsWeb || !Platform.isWindows || _wasapiRunning) return;
    _wasapiRunning = true;
    _loggedFirstFrame = false;
    final generation = ++_wasapiGeneration;
    try {
      _fftSub?.cancel();
      _fftSub = SystemAudioVisualizer.fftStream.listen(
        (raw) {
          if (!_wasapiRunning || generation != _wasapiGeneration ||
              _handoff != null) {
            return;
          }
          if (raw.isNotEmpty) {
            if (!_loggedFirstFrame) {
              // Once per start, not per frame: confirms the capture works.
              _loggedFirstFrame = true;
              _frameWatchdog?.cancel();
              DebugLog.write(
                '[visualizer] Windows capture is delivering a spectrum '
                '(${raw.length} bins)',
              );
            }
            _setNativeFft(true);
            _processFft(raw);
          }
        },
        onError: (Object e) {
          if (!_wasapiRunning || generation != _wasapiGeneration) return;
          DebugLog.write('[visualizer] Windows capture stream error: $e');
          _setNativeFft(false);
        },
      );
      _frameWatchdog?.cancel();
      _frameWatchdog = Timer(_firstFrameTimeout, () {
        if (_wasapiRunning && !_loggedFirstFrame && generation == _wasapiGeneration) {
          DebugLog.write(
            '[visualizer] no spectrum frames ${_firstFrameTimeout.inSeconds} s '
            'after the Windows capture started; the stand-in pattern is showing',
          );
        }
      });
      _wasapiOp = _wasapiOp.then((_) async {
        if (generation != _wasapiGeneration || !_wasapiRunning) return;
        try {
          await SystemAudioVisualizer.start(fftSize: 2048, bins: 64);
        } catch (e) {
          DebugLog.write('[visualizer] Windows capture could not start: $e');
          if (generation == _wasapiGeneration && _wasapiRunning && !_loggedFirstFrame) {
            _wasapiRunning = false;
            _frameWatchdog?.cancel();
            _frameWatchdog = null;
          }
        }
      });
    } catch (e) {
      DebugLog.write('[visualizer] Windows capture failed to start: $e');
      _wasapiRunning = false;
      _setNativeFft(false);
    }
  }

  void _stopWasapiCapture() {
    if (kIsWeb || !Platform.isWindows || !_wasapiRunning) return;
    _wasapiRunning = false;
    _wasapiGeneration++;
    if (_loggedFirstFrame) _setNativeFft(false);
    _frameWatchdog?.cancel();
    _frameWatchdog = null;
    _fftSub?.cancel();
    _fftSub = null;
    _wasapiOp = _wasapiOp.then((_) async {
      try {
        await SystemAudioVisualizer.stop();
      } catch (_) {}
    });
  }

  /// Precomputes the FFT band edges and the high-frequency compensation for
  /// the current bin count; only does work when the bin count changed.
  void _rebuildBandMap(int rawLen) {
    if (_mappedRawLen == rawLen) return;
    _mappedRawLen = rawLen;
    final int minMusicalBin = math.min(3, math.max(0, rawLen - 12)).toInt();
    final int maxMusicalBin = math.min(56, math.max(8, rawLen - 1)).toInt();
    final int span =
        math.max(1, math.min(rawLen - 1, maxMusicalBin) - minMusicalBin).toInt();
    const double warp = 1.15;
    const double tilt = 1.40;
    for (int i = 0; i < barCount; i++) {
      final fracLow = math.pow(i / barCount, warp).toDouble();
      final fracHigh = math.pow((i + 1) / barCount, warp).toDouble();
      final startIdx =
          (minMusicalBin + fracLow * span).floor().clamp(0, rawLen - 1);
      _bandStart[i] = startIdx;
      _bandEnd[i] = math.max(
        startIdx + 1,
        (minMusicalBin + fracHigh * (span + 1)).ceil().clamp(0, rawLen),
      );
      _bandHfComp[i] = 1.0 + tilt * math.pow(i / (barCount - 1), 0.85).toDouble();
    }
  }

  /// Maps a raw FFT frame to the band targets. Public for tests.
  @visibleForTesting
  void processFft(List<double> raw) => _processFft(raw);

  // What the frames since the last [takeStats] looked like, for the control
  // port: how many arrived, how many the silence gate shut off, and how loud
  // the raw spectrum was (the plugin hands over 0..1 values).
  int _statFrames = 0;
  int _statSilent = 0;
  double _statMaxRawSum = 0;
  double _statMeanRawSum = 0;
  double _statMaxRaw = 0;

  /// Returns the frame statistics since the last call and starts them again.
  Map<String, Object> takeStats() {
    final n = math.max(1, _statFrames);
    final stats = <String, Object>{
      'frames': _statFrames,
      'silentFrames': _statSilent,
      'avgMaxRaw': _statMaxRawSum / n,
      'avgMeanRaw': _statMeanRawSum / n,
      'peakRaw': _statMaxRaw,
      'bands': [for (final b in targetBins) double.parse(b.toStringAsFixed(3))],
      'hasNativeFft': _hasNativeFft,
      'renderActive': renderActive,
      'clients': _clients,
      'windowFocused': _windowFocused,
    };
    _statFrames = 0;
    _statSilent = 0;
    _statMaxRawSum = 0;
    _statMeanRawSum = 0;
    _statMaxRaw = 0;
    return stats;
  }

  void _processFft(List<double> raw) {
    final rawLen = raw.length;
    if (rawLen == 0) return;

    _rebuildBandMap(rawLen);

    // Global silence detection: WASAPI loopback still returns minute
    // quantization noise when nothing plays, so if the total energy is below
    // audible level every target is shut off at once.
    double maxRaw = 0.0;
    double sumRaw = 0.0;
    for (int k = 0; k < rawLen; k++) {
      final v = raw[k];
      sumRaw += v;
      if (v > maxRaw) maxRaw = v;
    }
    final meanRaw = sumRaw / rawLen;

    _statFrames++;
    _statMaxRawSum += maxRaw;
    _statMeanRawSum += meanRaw;
    if (maxRaw > _statMaxRaw) _statMaxRaw = maxRaw;

    if (maxRaw < 0.08 || meanRaw < 0.020) {
      _statSilent++;
      for (int i = 0; i < barCount; i++) {
        targetBins[i] = 0.0;
        _bandAvg[i] *= 0.97;
      }
      if (_hasNativeFft && _silentFrames < _quietFrames &&
          ++_silentFrames == _quietFrames) {
        changes.value++;
      }
      return;
    }

    // Band 0 = bass, band 23 = treble. Octave-warped so low and mid
    // frequencies do not dominate the lower bands, with progressive
    // high-frequency compensation for natural acoustic balance.
    const double binNoiseGate = 0.020;
    const double gain = 1.15;

    for (int i = 0; i < barCount; i++) {
      final startIdx = _bandStart[i];
      final endIdx = _bandEnd[i];

      double sum = 0.0;
      int count = 0;
      for (int j = startIdx; j < endIdx; j++) {
        sum += raw[j];
        count++;
      }
      final rawAmp = count > 0 ? (sum / count) : raw[startIdx];

      if (rawAmp < binNoiseGate) {
        targetBins[i] = 0.0;
        _bandAvg[i] *= 0.997;
        continue;
      }
      final gated = (rawAmp - binNoiseGate) / math.max(0.001, (1.0 - binNoiseGate));

      final scaled = (gated * gain * _bandHfComp[i]).clamp(0.0, 1.0);

      // Per-band auto-gain blends the absolute amplitude with the band's level
      // relative to its own slow average so quiet bands still contribute.
      const double leveling = 0.50;
      final leveled = (scaled / (_bandAvg[i] * 1.6 + 0.004)).clamp(0.0, 1.0);
      final mixed = scaled * (1.0 - leveling) + leveled * leveling;
      _bandAvg[i] = _bandAvg[i] * 0.992 + scaled * 0.008;

      // Temporal damping keeps the derived targets stable and musical.
      final prev = targetBins[i];
      targetBins[i] = mixed > prev
          ? prev + (mixed - prev) * 0.85
          : prev + (mixed - prev) * 0.58;
    }
    final wake = nativeSilent;
    _silentFrames = 0;
    if (wake) changes.value++;
  }

  /// Called by a widget on every tick. Fills the targets with the harmonic
  /// stand-in when there is no native spectrum, at most once per millisecond
  /// however many widgets are ticking.
  void refresh() {
    if (_hasNativeFft && !awaitingPermission) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now == _lastRefreshMs) return;
    _lastRefreshMs = now;
    if (awaitingPermission) {
      for (var i = 0; i < barCount; i++) {
        targetBins[i] = 0.0;
      }
      return;
    }
    if (!_hasNativeFft && playing) _generateHarmonicFallback();
  }

  double get _smoothSongMs {
    if (!playing) return _basePositionMs.toDouble();
    final now = DateTime.now().millisecondsSinceEpoch;
    final delta = math.max(0, now - _lastPositionUpdateEpoch);
    return (_basePositionMs + delta).toDouble();
  }

  void _generateHarmonicFallback() {
    final songMs = _smoothSongMs;
    final beatRad = (songMs / 480.0) * math.pi * 2.0; // ~125 BPM quarter note
    final halfBeatRad = (songMs / 240.0) * math.pi * 2.0; // eighth note groove
    final barRad = (songMs / 1920.0) * math.pi * 2.0; // 4-beat phrase
    final flutterRad = (songMs / 160.0) * math.pi * 2.0; // percussion
    final shimmerRad = (songMs / 95.0) * math.pi * 2.0; // treble shimmer

    final beatSin = 0.5 + 0.5 * math.sin(beatRad);
    final kick = math.pow(beatSin, 3.2).toDouble() * 0.72;
    for (int i = 0; i < barCount; i++) {
      final norm = i / (barCount - 1); // 0 at bass, 1 at treble

      final subBass = (0.5 + 0.5 * math.sin(barRad - norm * 2.0)) * 0.35;
      final bassWeight = math.max(0.0, 1.0 - norm * 2.0);
      final bassComponent = (kick + subBass) * bassWeight;

      final midWave1 = 0.5 + 0.5 * math.sin(halfBeatRad - norm * 4.2);
      final midWave2 = 0.5 + 0.5 * math.cos(beatRad * 0.65 + norm * 2.8);
      final midWeight = math.sin(norm * math.pi);
      final midComponent = (midWave1 * 0.58 + midWave2 * 0.40) * midWeight;

      final hiHat =
          math.pow((0.5 + 0.5 * math.sin(flutterRad + norm * 5.8)), 2.0).toDouble() *
              0.75;
      final shimmer = (0.5 + 0.5 * math.cos(shimmerRad - norm * 8.2)) * 0.38;
      final trebleWeight = math.max(0.0, (norm - 0.35) * 1.54);
      final trebleComponent = (hiHat + shimmer) * trebleWeight;

      final eqCurve = 0.16 + (0.08 * midWeight);
      final bandResonance = 0.88 + 0.12 * math.sin(i * 19.37 + (songMs / 520.0));

      final energy =
          (eqCurve + bassComponent + midComponent + trebleComponent) * bandResonance;
      targetBins[i] = energy.clamp(0.06, 0.95);
    }
  }
}

/// Smooths a feed's band targets into bar heights: a snappy rise, gravity that
/// grows with height, a soft ceiling and a ghost peak that falls slowly. All
/// motion is time-based so it looks the same at any refresh rate.
///
/// Bars are mirrored around the centre: bar i and bar (23 - i) share a band,
/// so bass bulges in the middle and treble flutters at both edges.
class SpectrumPhysics {
  SpectrumPhysics();

  static const int barCount = VisualizerFeed.barCount;

  static const double _riseRate = 0.42; // attack lerp
  static const double _fallRate = 0.16; // base release lerp
  static const double _ceilingGravity = 0.30; // extra fall with height
  static const double _wallResistance = 0.50; // deceleration near the top
  static const double _trailDecay = 0.018; // ghost bar descent per frame

  static final _bands = List<int>.generate(barCount, (i) {
    const dMin = 1.0 / barCount;
    const dMax = 1.0 - dMin;
    final d = ((i + 0.5) / barCount * 2.0 - 1.0).abs();
    final norm = ((d - dMin) / (dMax - dMin)).clamp(0.0, 1.0);
    return (norm * (barCount - 1)).round();
  }, growable: false);

  final List<double> display = List<double>.filled(barCount, 0.0);
  final List<double> trail = List<double>.filled(barCount, 0.0);

  /// 0 when idle, 1 while playing. Bars grow in from nothing as it rises, and
  /// shrink away as it falls.
  double activity = 0.0;

  int _lastTickMs = DateTime.now().millisecondsSinceEpoch;

  /// Forget the time of the last step, for when ticking resumes after a pause
  /// so one long gap does not become one huge step.
  void resetClock() => _lastTickMs = DateTime.now().millisecondsSinceEpoch;

  /// Advances one tick. Returns true once the bars have settled at nothing
  /// and nothing is playing, which is when the caller may stop its ticker.
  ///
  /// [maxFrames] caps how many "60 fps frames" of time one step may cover. A
  /// widget ticking at the display rate leaves it at 1; one that steps at a
  /// lower rate on purpose passes more so the bars keep their real speed.
  bool step({
    required bool playing,
    required List<double> targets,
    double maxFrames = 1.0,
  }) {
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final dt = ((nowMs - _lastTickMs) / 1000.0).clamp(0.0, 0.1);
    _lastTickMs = nowMs;
    // Time since the last step, in "60 fps frames".
    final double k = (dt * 60.0).clamp(0.0, maxFrames);

    final target = playing ? 1.0 : 0.0;
    if (activity != target) {
      final step = 0.04 * k;
      if (activity < target) {
        activity = math.min(target, activity + (step * 2.0));
      } else {
        activity = math.max(target, activity - step);
      }
      if (!playing && activity <= 0.001) {
        activity = 0.0;
      }
    }

    if (playing) {
      // Mirrored bins share targets, initial conditions and dynamics.
      for (int i = 0; i < barCount ~/ 2; i++) {
        final targetVal = targets[_bands[i]];

        double cur = display[i];
        if (targetVal > cur) {
          // Soft wall resistance: rising slows near the ceiling.
          double effRise = _riseRate;
          const double wallStart = 0.70;
          final proximity = ((cur - wallStart) / (1.0 - wallStart)).clamp(0.0, 1.0);
          effRise *= (1.0 - _wallResistance * proximity * proximity);
          cur += (targetVal - cur) * (effRise * k).clamp(0.0, 1.0);
        } else {
          // The higher a bar is, the faster it drops, so it does not stay
          // pinned at the top.
          final dynamicFall = (_fallRate + _ceilingGravity * cur).clamp(0.05, 0.95);
          cur += (targetVal - cur) * (dynamicFall * k).clamp(0.0, 1.0);
        }
        display[i] = cur.clamp(0.0, 1.0);

        // The ghost catches peaks at once and descends slowly.
        if (display[i] >= trail[i]) {
          trail[i] = display[i];
        } else {
          trail[i] = math.max(display[i], trail[i] - _trailDecay * k);
        }
        final mirror = barCount - 1 - i;
        display[mirror] = display[i];
        trail[mirror] = trail[i];
      }
    } else {
      final double decayMul = math.pow(0.88, k).toDouble();
      for (int i = 0; i < barCount; i++) {
        display[i] = math.max(0.0, display[i] * decayMul - 0.015 * k);
        trail[i] = math.max(0.0, trail[i] * decayMul - 0.015 * k);
      }
    }

    return !playing && activity <= 0.0;
  }
}
