part of '../player_service.dart';

mixin _PlayerEqualizer on ChangeNotifier {
  AudioPlayer get _player;
  IdentityService? get identity;
  AndroidEqualizer? get _androidEqualizer;
  AndroidEqualizer? get _tailAndroidEqualizer;
  bool get _hasInjectedPlayer;
  bool get _androidEqActivated;
  bool get _isManuallyPaused;
  bool get _isCrossfading;
  double get _userVolume;
  double get _effectiveVolume;
  set _androidEqActivated(bool value);

  bool _eqEnabled = false;
  String _eqPreset = EqualizerProfile.flatPresetId;
  int _eqBandCount = EqualizerProfile.studioBandCount;
  List<double> _eqBands = EqualizerProfile.sanitizeBands(
    null,
    bandCount: EqualizerProfile.studioBandCount,
  );
  double _eqPreampDb = 0.0;
  bool _eqAutoHeadroom = false;
  List<CustomEqualizerPreset> _customPresets = const [];
  int? _androidHardwareBandCount;
  int? _lastAndroidEqSessionId;
  StreamSubscription<int?>? _androidSessionSub;

  Timer? _eqPersistTimer;
  bool _eqEngineApplying = false;
  bool _eqEngineDirty = false;
  bool _eqForceAndroidPending = false;
  final List<Completer<void>> _eqApplyWaiters = [];
  int _eqApplyToken = 0;

  @visibleForTesting
  Future<void> Function(String filter)? debugDesktopFilterOverride;

  bool get equalizerEnabled => _eqEnabled;
  String get equalizerPresetId => _eqPreset;
  String get equalizerPresetLabel => _eqEnabled
      ? EqualizerProfile.labelForPreset(
          _eqPreset,
          customPresets: _customPresets,
        )
      : 'Off';
  int get equalizerBandCount => _eqBandCount;
  List<double> get equalizerFrequencies =>
      EqualizerProfile.frequenciesForBandCount(_eqBandCount);
  List<double> get equalizerBands => List<double>.unmodifiable(_eqBands);
  double get equalizerPreampDb => _eqPreampDb;
  bool get equalizerAutoHeadroom => _eqAutoHeadroom;
  double get equalizerAutoHeadroomDb =>
      _eqEnabled && _eqAutoHeadroom ? EqualizerProfile.autoHeadroomDb(_eqBands) : 0.0;
  int? get androidHardwareBandCount => _androidHardwareBandCount;
  List<CustomEqualizerPreset> get customEqualizerPresets =>
      List<CustomEqualizerPreset>.unmodifiable(_customPresets);
  bool get isEqualizerFlat =>
      EqualizerProfile.isFlat(_eqBands) && _eqPreampDb.abs() < 0.05;
  double get _equalizerHeadroomGain => EqualizerProfile.headroomLinearGain(
    enabled: _eqEnabled,
    gainsDb: _eqBands,
    preampDb: _eqPreampDb,
    autoHeadroom: _eqAutoHeadroom,
  );

  /// Extra positive preamp dB that cannot be represented by ExoPlayer's
  /// `[0.0, 1.0]` volume ceiling on Android; folded into hardware EQ bands.
  double get _androidPreampOverflowDb {
    if (!_eqEnabled) return 0.0;
    final netDb = EqualizerProfile.netGainDb(
      enabled: _eqEnabled,
      gainsDb: _eqBands,
      preampDb: _eqPreampDb,
      autoHeadroom: _eqAutoHeadroom,
    );
    if (netDb <= 0.0 || _userVolume <= 0.0) return 0.0;
    final linear = _userVolume * _equalizerHeadroomGain;
    if (linear <= 1.0) return 0.0;
    return (20.0 * math.log(linear) / math.ln10).clamp(0.0, EqualizerProfile.maxPreampDb);
  }

  void _initEqualizerState() {
    if (identity != null) {
      _eqEnabled = identity!.equalizerEnabled;
      _eqPreset = identity!.equalizerPreset;
      _eqBandCount = identity!.equalizerBandCount;
      _eqBands = EqualizerProfile.sanitizeBands(
        identity!.equalizerBands,
        bandCount: _eqBandCount,
      );
      _eqPreampDb = identity!.equalizerPreampDb;
      _eqAutoHeadroom = identity!.equalizerAutoHeadroom;
      _customPresets = identity!.customEqualizerPresets;
    } else if (!kIsWeb && Platform.isAndroid) {
      _eqBandCount = EqualizerProfile.compactBandCount;
      _eqBands = EqualizerProfile.sanitizeBands(
        null,
        bandCount: _eqBandCount,
      );
    }
    if (_androidEqualizer != null) {
      _androidSessionSub = _player.androidAudioSessionIdStream.listen((sessionId) {
        if (sessionId == null || sessionId <= 0) return;
        if (sessionId == _lastAndroidEqSessionId) return;
        _lastAndroidEqSessionId = sessionId;
        _androidEqActivated = true;
        // ExoPlayer recreates native AudioEffects whenever the audio session
        // changes (e.g. route change or stop/reload), resetting native gains to
        // 0 dB; re-push unconditionally.
        unawaited(_enqueueEngineApply(forceAndroid: true));
      });
    }
    if (_isDesktopEqualizerSupported && !_hasInjectedPlayer && _eqEnabled) {
      unawaited(_enqueueEngineApply());
    }
  }

  static bool get _isDesktopEqualizerSupported =>
      !kIsWeb && (Platform.isWindows || Platform.isLinux);

  Future<void> setEqualizerEnabled(bool enabled) async {
    if (_eqEnabled == enabled) return;
    _eqEnabled = enabled;
    _eqPersistTimer?.cancel();
    _eqPersistTimer = null;
    notifyListeners();
    await Future.wait([
      _persistEqualizer(),
      _enqueueEngineApply(forceAndroid: enabled),
    ]);
  }

  Future<void> setEqualizerBandCount(int bandCount) async {
    final targetCount = bandCount == EqualizerProfile.compactBandCount
        ? EqualizerProfile.compactBandCount
        : EqualizerProfile.studioBandCount;
    if (_eqBandCount == targetCount) return;
    _eqBands = EqualizerProfile.resampleBands(
      _eqBands,
      fromFrequencies: equalizerFrequencies,
      toBandCount: targetCount,
    );
    _eqBandCount = targetCount;
    _eqPreset = EqualizerProfile.matchingPresetId(
      _eqBands,
      customPresets: _customPresets,
      preampDb: _eqPreampDb,
    );
    _eqPersistTimer?.cancel();
    _eqPersistTimer = null;
    notifyListeners();
    await Future.wait([
      _persistEqualizer(),
      _enqueueEngineApply(),
    ]);
  }

  Future<void> setEqualizerPreset(String presetId) async {
    final wasEnabled = _eqEnabled;
    CustomEqualizerPreset? custom;
    for (final c in _customPresets) {
      if (c.id == presetId) {
        custom = c;
        break;
      }
    }
    if (custom != null) {
      _eqPreset = custom.id;
      _eqBands = custom.gains.length == _eqBandCount
          ? List<double>.from(custom.gains)
          : EqualizerProfile.resampleBands(
              custom.gains,
              fromFrequencies: EqualizerProfile.frequenciesForBandCount(
                custom.gains.length,
              ),
              toBandCount: _eqBandCount,
            );
      _eqPreampDb = custom.preampDb;
      _eqEnabled = true;
    } else {
      final preset = EqualizerProfile.presetById(presetId);
      if (preset == null) return;
      _eqPreset = preset.id;
      _eqBands = EqualizerProfile.sanitizeBands(
        preset.gainsForBandCount(_eqBandCount),
        bandCount: _eqBandCount,
      );
      if (preset.id != EqualizerProfile.flatPresetId) {
        _eqEnabled = true;
      }
    }
    _eqPersistTimer?.cancel();
    _eqPersistTimer = null;
    notifyListeners();
    await Future.wait([
      _persistEqualizer(),
      _enqueueEngineApply(forceAndroid: !wasEnabled && _eqEnabled),
    ]);
  }

  Future<void> setEqualizerBand(
    int index,
    double gainDb, {
    bool commit = true,
  }) async {
    if (index < 0 || index >= _eqBandCount) return;
    final clamped = gainDb
        .clamp(EqualizerProfile.minDecibels, EqualizerProfile.maxDecibels)
        .toDouble();
    final updated = List<double>.from(_eqBands);
    updated[index] = clamped;
    await setEqualizerBands(updated, commit: commit);
  }

  Future<void> setEqualizerBands(
    List<double> gains, {
    bool commit = true,
  }) async {
    final wasEnabled = _eqEnabled;
    _eqBands = EqualizerProfile.sanitizeBands(gains, bandCount: _eqBandCount);
    _eqPreset = EqualizerProfile.matchingPresetId(
      _eqBands,
      customPresets: _customPresets,
      preampDb: _eqPreampDb,
    );
    if (!_eqEnabled && !EqualizerProfile.isFlat(_eqBands)) {
      _eqEnabled = true;
    }
    notifyListeners();
    await _scheduleOrCommitUpdate(
      commit: commit,
      forceAndroid: !wasEnabled && _eqEnabled,
    );
  }

  Future<void> setEqualizerPreamp(double db, {bool commit = true}) async {
    final wasEnabled = _eqEnabled;
    final clamped = db
        .clamp(EqualizerProfile.minPreampDb, EqualizerProfile.maxPreampDb)
        .toDouble();
    if ((_eqPreampDb - clamped).abs() < 0.01 && !commit) return;
    _eqPreampDb = clamped;
    _eqPreset = EqualizerProfile.matchingPresetId(
      _eqBands,
      customPresets: _customPresets,
      preampDb: _eqPreampDb,
    );
    if (!_eqEnabled && clamped.abs() >= 0.05) {
      _eqEnabled = true;
    }
    notifyListeners();
    await _scheduleOrCommitUpdate(
      commit: commit,
      forceAndroid: !wasEnabled && _eqEnabled,
    );
  }

  Future<void> setEqualizerAutoHeadroom(bool enabled) async {
    if (_eqAutoHeadroom == enabled) return;
    _eqAutoHeadroom = enabled;
    _eqPersistTimer?.cancel();
    _eqPersistTimer = null;
    notifyListeners();
    await Future.wait([
      _persistEqualizer(),
      _enqueueEngineApply(),
    ]);
  }

  static const int maxCustomEqualizerPresets = 24;

  Future<void> saveCustomEqualizerPreset(String name) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) return;
    final lower = trimmed.toLowerCase();
    final existingIdx = _customPresets.indexWhere(
      (p) => p.name.toLowerCase() == lower,
    );
    final String id;
    if (existingIdx >= 0) {
      id = _customPresets[existingIdx].id;
      final updated = List<CustomEqualizerPreset>.from(_customPresets);
      updated[existingIdx] = CustomEqualizerPreset(
        id: id,
        name: trimmed,
        gains: List<double>.from(_eqBands),
        preampDb: _eqPreampDb,
      );
      _customPresets = updated;
    } else {
      id = 'user_${DateTime.now().millisecondsSinceEpoch}';
      final next = CustomEqualizerPreset(
        id: id,
        name: trimmed,
        gains: List<double>.from(_eqBands),
        preampDb: _eqPreampDb,
      );
      final updated = [..._customPresets, next];
      if (updated.length > maxCustomEqualizerPresets) {
        updated.removeRange(0, updated.length - maxCustomEqualizerPresets);
      }
      _customPresets = updated;
    }
    _eqPreset = id;
    _eqEnabled = true;
    notifyListeners();
    await _persistEqualizer();
  }

  Future<void> deleteCustomEqualizerPreset(String id) async {
    final next = _customPresets.where((p) => p.id != id).toList();
    if (next.length == _customPresets.length) return;
    _customPresets = next;
    if (_eqPreset == id) {
      _eqPreset = EqualizerProfile.matchingPresetId(
        _eqBands,
        customPresets: _customPresets,
        preampDb: _eqPreampDb,
      );
    }
    notifyListeners();
    await _persistEqualizer();
  }

  Future<void> resetEqualizer() async {
    _eqPreset = EqualizerProfile.flatPresetId;
    _eqBands = EqualizerProfile.sanitizeBands(null, bandCount: _eqBandCount);
    _eqPreampDb = 0.0;
    _eqPersistTimer?.cancel();
    _eqPersistTimer = null;
    notifyListeners();
    await Future.wait([
      _persistEqualizer(),
      _enqueueEngineApply(),
    ]);
  }

  Future<void> _scheduleOrCommitUpdate({
    required bool commit,
    bool forceAndroid = false,
  }) async {
    _eqPersistTimer?.cancel();
    if (!commit) {
      _eqPersistTimer = Timer(const Duration(milliseconds: 250), () {
        unawaited(_persistEqualizer());
      });
      unawaited(_enqueueEngineApply(forceAndroid: forceAndroid));
      return;
    }
    _eqPersistTimer = null;
    await Future.wait([
      _persistEqualizer(),
      _enqueueEngineApply(forceAndroid: forceAndroid),
    ]);
  }

  /// Serializes engine applies so rapid drags and committed updates never race
  /// or interleave `af-command` / `AndroidEqualizer` IPC calls.
  Future<void> _enqueueEngineApply({bool forceAndroid = false}) {
    if (forceAndroid) _eqForceAndroidPending = true;
    final waiter = Completer<void>();
    _eqApplyWaiters.add(waiter);
    if (_eqEngineApplying) {
      _eqEngineDirty = true;
      return waiter.future;
    }
    _drainEngineApplyQueue();
    return waiter.future;
  }

  void _drainEngineApplyQueue() {
    _eqEngineApplying = true;
    final forceAndroid = _eqForceAndroidPending;
    _eqForceAndroidPending = false;
    final batchWaiters = List<Completer<void>>.from(_eqApplyWaiters);
    _eqApplyWaiters.clear();
    unawaited(
      _applyEqualizerToEngine(forceAndroid: forceAndroid).whenComplete(() {
        for (final w in batchWaiters) {
          if (!w.isCompleted) w.complete();
        }
        if (_eqEngineDirty || _eqApplyWaiters.isNotEmpty) {
          _eqEngineDirty = false;
          _drainEngineApplyQueue();
        } else {
          _eqEngineApplying = false;
        }
      }),
    );
  }

  Future<void> _persistEqualizer() async {
    await identity?.setEqualizerState(
      enabled: _eqEnabled,
      preset: _eqPreset,
      bands: _eqBands,
      bandCount: _eqBandCount,
      preampDb: _eqPreampDb,
      autoHeadroom: _eqAutoHeadroom,
      customPresets: _customPresets,
    );
  }

  Future<void> _applyEqualizerToEngine({bool forceAndroid = false}) async {
    final token = ++_eqApplyToken;
    if (debugDesktopFilterOverride != null ||
        (_isDesktopEqualizerSupported && !_hasInjectedPlayer)) {
      await _applyDesktopFilter(token: token);
    }
    final eq = _androidEqualizer;
    if (eq != null && _androidEqActivated) {
      await _syncAndroidEqualizerInstance(
        eq,
        token: token,
        force: forceAndroid,
      );
    }
    final tailEq = _tailAndroidEqualizer;
    if (tailEq != null) {
      await _syncAndroidEqualizerInstance(
        tailEq,
        token: token,
        force: forceAndroid,
      );
    }
    if (_player.playing && !_isManuallyPaused && !_isCrossfading) {
      unawaited(_player.setVolume(_effectiveVolume));
    }
  }

  Future<void> _applyDesktopFilter({int? token}) async {
    try {
      if (debugDesktopFilterOverride != null) {
        final filter = EqualizerProfile.buildMpvAudioFilter(
          enabled: _eqEnabled,
          gainsDb: _eqBands,
        );
        await debugDesktopFilterOverride!(filter);
        return;
      }
      if (token != null && token != _eqApplyToken) return;
      final graph = EqualizerProfile.buildMpvLabeledFilterGraph(
        enabled: _eqEnabled,
        gainsDb: _eqBands,
      );
      await JustAudioMediaKit.updateEqualizer(
        fullFilter: graph.fullFilter,
        signature: graph.signature,
        gains: graph.effectiveGains,
        bypassed: graph.bypassed,
      );
    } catch (e) {
      DebugLog.write('[player] setAudioFilter error: $e');
    }
  }

  Future<void> _syncAndroidEqualizerInstance(
    AndroidEqualizer eq, {
    int? token,
    bool force = false,
    Duration timeout = const Duration(seconds: 2),
  }) async {
    try {
      await eq.setEnabled(_eqEnabled);
      if (!_eqEnabled) return;
      if (token != null && token != _eqApplyToken) return;
      final params = await eq.parameters.timeout(timeout);
      if (token != null && token != _eqApplyToken) return;
      final bands = params.bands;
      if (bands.isEmpty) return;
      if (_androidHardwareBandCount != bands.length) {
        _androidHardwareBandCount = bands.length;
        notifyListeners();
      }
      final overflowDb = _androidPreampOverflowDb;
      if (bands.length == _eqBands.length) {
        for (var i = 0; i < bands.length; i++) {
          final target = (_eqBands[i] + overflowDb)
              .clamp(params.minDecibels, params.maxDecibels)
              .toDouble();
          if (force || (bands[i].gain - target).abs() >= 0.05) {
            await bands[i].setGain(target);
          }
          if (token != null && token != _eqApplyToken) return;
        }
      } else {
        final srcFreqs = equalizerFrequencies;
        for (final band in bands) {
          final interpolated = EqualizerProfile.interpolateGainForFrequency(
            band.centerFrequency,
            _eqBands,
            sourceFrequencies: srcFreqs,
          );
          final target = (interpolated + overflowDb)
              .clamp(params.minDecibels, params.maxDecibels)
              .toDouble();
          if (force || (band.gain - target).abs() >= 0.05) {
            await band.setGain(target);
          }
          if (token != null && token != _eqApplyToken) return;
        }
      }
    } catch (e) {
      DebugLog.write('[player] AndroidEqualizer sync error: $e');
    }
  }

  void _disposeEqualizer() {
    _eqPersistTimer?.cancel();
    _eqPersistTimer = null;
    _androidSessionSub?.cancel();
    _androidSessionSub = null;
    for (final w in _eqApplyWaiters) {
      if (!w.isCompleted) w.complete();
    }
    _eqApplyWaiters.clear();
  }
}
