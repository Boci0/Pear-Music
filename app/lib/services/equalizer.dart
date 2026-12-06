import 'dart:math' as math;

/// A named graphic equalizer preset.
class EqualizerPreset {
  final String id;
  final String label;

  /// Gain per band in decibels for [EqualizerProfile.bandFrequencies10Hz].
  final List<double> gains10;

  /// Optional explicit 5-band curve; when omitted, [gains10] is resampled.
  final List<double>? gains5;

  const EqualizerPreset({
    required this.id,
    required this.label,
    required this.gains10,
    this.gains5,
  });

  List<double> gainsForBandCount(int bandCount) {
    if (bandCount == EqualizerProfile.compactBandCount && gains5 != null) {
      return List<double>.unmodifiable(gains5!);
    }
    if (bandCount == EqualizerProfile.studioBandCount) {
      return List<double>.unmodifiable(gains10);
    }
    return EqualizerProfile.resampleBands(
      gains10,
      fromFrequencies: EqualizerProfile.bandFrequencies10Hz,
      toBandCount: bandCount,
    );
  }
}

/// A user-saved custom equalizer preset.
class CustomEqualizerPreset {
  final String id;
  final String name;
  final List<double> gains;
  final double preampDb;

  const CustomEqualizerPreset({
    required this.id,
    required this.name,
    required this.gains,
    this.preampDb = 0.0,
  });

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'gains': gains,
    'preampDb': preampDb,
  };

  static CustomEqualizerPreset? fromJson(dynamic raw) {
    if (raw is! Map) return null;
    final id = raw['id']?.toString().trim() ?? '';
    final name = raw['name']?.toString().trim() ?? '';
    if (id.isEmpty || name.isEmpty) return null;
    final rawGains = raw['gains'];
    if (rawGains is! List || rawGains.isEmpty) return null;
    final gains = <double>[];
    for (final v in rawGains) {
      if (v is num && v.isFinite) {
        gains.add(v.toDouble());
      } else {
        gains.add(0.0);
      }
    }
    final rawPreamp = raw['preampDb'];
    final preampDb = (rawPreamp is num && rawPreamp.isFinite)
        ? rawPreamp.toDouble().clamp(
            EqualizerProfile.minPreampDb,
            EqualizerProfile.maxPreampDb,
          )
        : 0.0;
    return CustomEqualizerPreset(
      id: id,
      name: name,
      gains: EqualizerProfile.sanitizeBands(gains, bandCount: gains.length),
      preampDb: preampDb,
    );
  }
}

/// Shared equalizer definitions, presets, and backend filter helpers.
class EqualizerProfile {
  EqualizerProfile._();

  static const double minDecibels = -12.0;
  static const double maxDecibels = 12.0;
  static const double minPreampDb = -12.0;
  static const double maxPreampDb = 6.0;

  static const int compactBandCount = 5;
  static const int studioBandCount = 10;
  static const int bandCount = compactBandCount;

  /// Classic 5-band frequencies in Hz (kept below the 15-16 kHz lossy cutoff).
  static const List<double> bandFrequenciesHz = [
    60.0,
    230.0,
    910.0,
    3600.0,
    10000.0,
  ];

  /// 10-band ISO-style frequencies in Hz (top band at 14 kHz to avoid hiss).
  static const List<double> bandFrequencies10Hz = [
    31.0,
    62.0,
    125.0,
    250.0,
    500.0,
    1000.0,
    2000.0,
    4000.0,
    8000.0,
    14000.0,
  ];

  static const String customPresetId = 'custom';
  static const String flatPresetId = 'flat';

  static List<double> frequenciesForBandCount(int count) {
    return count == studioBandCount ? bandFrequencies10Hz : bandFrequenciesHz;
  }

  static double bandwidthOctavesForBandCount(int count) {
    return count == studioBandCount ? 0.9 : 1.2;
  }

  static const List<EqualizerPreset> presets = [
    EqualizerPreset(
      id: 'flat',
      label: 'Flat',
      gains10: [0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0],
      gains5: [0.0, 0.0, 0.0, 0.0, 0.0],
    ),
    EqualizerPreset(
      id: 'bass_boost',
      label: 'Bass Boost',
      gains10: [5.5, 4.5, 3.0, 1.5, 0.0, -0.5, 0.0, 0.0, 0.5, 0.5],
      gains5: [4.5, 2.0, -0.5, 0.0, 0.5],
    ),
    EqualizerPreset(
      id: 'sub_bass',
      label: 'Sub Bass',
      gains10: [7.0, 5.0, 2.5, 0.5, -0.5, -0.5, 0.0, 0.5, 0.5, 0.0],
    ),
    EqualizerPreset(
      id: 'vocal',
      label: 'Vocal',
      gains10: [-2.0, -1.5, -0.5, 0.5, 2.0, 3.0, 3.5, 2.5, 1.0, 0.5],
      gains5: [-1.5, -0.5, 2.5, 3.0, 1.0],
    ),
    EqualizerPreset(
      id: 'warm',
      label: 'Warm',
      gains10: [3.0, 2.5, 1.5, 1.0, 0.0, -0.5, -1.0, -1.5, -2.5, -3.0],
      gains5: [2.5, 1.5, 0.0, -1.5, -2.5],
    ),
    EqualizerPreset(
      id: 'treble_boost',
      label: 'Treble',
      gains10: [0.0, 0.0, 0.0, 0.0, 0.0, 0.5, 1.5, 2.5, 3.5, 4.0],
      gains5: [0.0, 0.0, 0.5, 2.5, 3.5],
    ),
    EqualizerPreset(
      id: 'pop',
      label: 'Pop',
      gains10: [-1.5, -0.5, 1.0, 2.5, 3.0, 2.0, 1.0, 1.5, 0.5, -0.5],
      gains5: [-1.0, 2.0, 3.0, 1.5, -0.5],
    ),
    EqualizerPreset(
      id: 'rock',
      label: 'Rock',
      gains10: [4.5, 3.5, 2.0, 0.5, -1.0, -0.5, 1.5, 3.0, 3.5, 3.0],
      gains5: [3.5, 1.5, -0.5, 2.5, 3.0],
    ),
    EqualizerPreset(
      id: 'electronic',
      label: 'Electronic',
      gains10: [5.5, 4.5, 2.0, 0.0, -1.5, -0.5, 1.0, 2.0, 3.5, 4.0],
      gains5: [4.5, 2.0, -1.0, 1.5, 3.5],
    ),
    EqualizerPreset(
      id: 'jazz',
      label: 'Jazz',
      gains10: [2.5, 1.5, 0.5, 1.5, -1.0, -1.0, 0.5, 1.5, 2.5, 2.0],
    ),
    EqualizerPreset(
      id: 'classical',
      label: 'Classical',
      gains10: [3.0, 2.0, 1.0, 0.0, -0.5, -0.5, 0.0, 1.5, 2.5, 3.0],
    ),
    EqualizerPreset(
      id: 'acoustic',
      label: 'Acoustic',
      gains10: [2.5, 2.0, 1.0, 0.5, 0.5, 1.0, 1.5, 2.5, 2.5, 2.0],
      gains5: [2.0, 1.0, 0.5, 2.0, 2.5],
    ),
    EqualizerPreset(
      id: 'late_night',
      label: 'Late Night',
      gains10: [-4.0, -2.5, -1.0, 1.0, 2.5, 2.5, 1.5, 0.5, -1.5, -3.0],
    ),
  ];

  static EqualizerPreset? presetById(String id) {
    for (final p in presets) {
      if (p.id == id) return p;
    }
    return null;
  }

  static String labelForPreset(
    String id, {
    List<CustomEqualizerPreset> customPresets = const [],
  }) {
    if (id == customPresetId) return 'Custom';
    for (final c in customPresets) {
      if (c.id == id) return c.name;
    }
    return presetById(id)?.label ?? 'Custom';
  }

  /// Normalizes any persisted or caller-supplied gain list to [bandCount]
  /// finite values clamped within [minDecibels]..[maxDecibels].
  static List<double> sanitizeBands(
    List<double>? raw, {
    int bandCount = EqualizerProfile.bandCount,
  }) {
    return List<double>.generate(bandCount, (i) {
      if (raw == null || i >= raw.length) return 0.0;
      final v = raw[i];
      if (!v.isFinite) return 0.0;
      return v.clamp(minDecibels, maxDecibels).toDouble();
    });
  }

  static bool isFlat(List<double> gains) {
    for (final g in gains) {
      if (g.abs() >= 0.05) return false;
    }
    return true;
  }

  static String matchingPresetId(
    List<double> gains, {
    List<CustomEqualizerPreset> customPresets = const [],
    double preampDb = 0.0,
  }) {
    final normalized = sanitizeBands(gains, bandCount: gains.length);
    for (final custom in customPresets) {
      if ((custom.preampDb - preampDb).abs() >= 0.05) continue;
      final customGains = custom.gains.length == normalized.length
          ? custom.gains
          : resampleBands(
              custom.gains,
              fromFrequencies: frequenciesForBandCount(custom.gains.length),
              toBandCount: normalized.length,
            );
      var matches = true;
      for (var i = 0; i < normalized.length; i++) {
        if ((normalized[i] - customGains[i]).abs() >= 0.05) {
          matches = false;
          break;
        }
      }
      if (matches) return custom.id;
    }
    for (final preset in presets) {
      final presetGains = preset.gainsForBandCount(normalized.length);
      var matches = true;
      for (var i = 0; i < normalized.length; i++) {
        if ((normalized[i] - presetGains[i]).abs() >= 0.05) {
          matches = false;
          break;
        }
      }
      if (matches) return preset.id;
    }
    return customPresetId;
  }

  static String formatFrequencyLabel(double hz) {
    if (hz >= 1000) {
      final khz = hz / 1000.0;
      final whole = khz.roundToDouble();
      if ((khz - whole).abs() < 0.05) {
        return '${whole.toInt()}k';
      }
      return '${khz.toStringAsFixed(1)}k';
    }
    return '${hz.round()}';
  }

  static String formatFrequencyFull(double hz) {
    if (hz >= 1000) {
      final khz = hz / 1000.0;
      final whole = khz.roundToDouble();
      if ((khz - whole).abs() < 0.05) {
        return '${whole.toInt()} kHz';
      }
      return '${khz.toStringAsFixed(1)} kHz';
    }
    return '${hz.round()} Hz';
  }

  /// Computes the auto-headroom attenuation in positive decibels (0..9 dB)
  /// needed to protect against digital clipping when bands are boosted.
  ///
  /// Blends 50% of the peak positive boost with 35% of the average positive
  /// boost so strong single-band boosts are protected without overly dimming
  /// the rest of the mix.
  static double autoHeadroomDb(List<double> gainsDb) {
    if (gainsDb.isEmpty) return 0.0;
    final sanitized = sanitizeBands(gainsDb, bandCount: gainsDb.length);
    var positiveSum = 0.0;
    var maxPositive = 0.0;
    for (final g in sanitized) {
      if (g > 0.0) {
        positiveSum += g;
        if (g > maxPositive) maxPositive = g;
      }
    }
    if (maxPositive <= 0.0) return 0.0;
    final avgPositive = positiveSum / sanitized.length;
    return (maxPositive * 0.50 + avgPositive * 0.35).clamp(0.0, 9.0);
  }

  /// Net gain in decibels combining user [preampDb] and optional
  /// [autoHeadroom] attenuation. Returns 0.0 when disabled.
  static double netGainDb({
    required bool enabled,
    required List<double> gainsDb,
    double preampDb = 0.0,
    bool autoHeadroom = false,
  }) {
    if (!enabled) return 0.0;
    final headroomDb = autoHeadroom ? autoHeadroomDb(gainsDb) : 0.0;
    final clampedPreamp = preampDb.isFinite
        ? preampDb.clamp(minPreampDb, maxPreampDb).toDouble()
        : 0.0;
    final netDb = clampedPreamp - headroomDb;
    return netDb.abs() < 0.05 ? 0.0 : netDb;
  }

  /// Linear amplitude multiplier combining user [preampDb] and optional
  /// [autoHeadroom] clipping protection.
  static double headroomLinearGain({
    required bool enabled,
    required List<double> gainsDb,
    double preampDb = 0.0,
    bool autoHeadroom = false,
  }) {
    final netDb = netGainDb(
      enabled: enabled,
      gainsDb: gainsDb,
      preampDb: preampDb,
      autoHeadroom: autoHeadroom,
    );
    if (netDb == 0.0) return 1.0;
    return math.pow(10.0, netDb / 20.0).toDouble();
  }

  /// Formats an mpv `af` filter string using libmpv's `format` filter and
  /// FFmpeg's `equalizer` peaking biquad filters inside a single `lavfi` graph.
  static String buildMpvAudioFilter({
    required bool enabled,
    required List<double> gainsDb,
  }) {
    if (!enabled) return '';
    final count = gainsDb.length == studioBandCount
        ? studioBandCount
        : compactBandCount;
    final freqs = frequenciesForBandCount(count);
    final width = bandwidthOctavesForBandCount(count);
    final gains = sanitizeBands(gainsDb, bandCount: count);
    final filters = <String>[];
    for (var i = 0; i < count; i++) {
      final g = gains[i];
      if (g.abs() < 0.05) continue;
      final freq = freqs[i].round();
      filters.add('equalizer=f=$freq:t=o:w=$width:g=${g.toStringAsFixed(1)}');
    }
    if (filters.isEmpty) return '';
    return 'format=format=doublep:channels=stereo,lavfi=[${filters.join(',')}]';
  }

  /// Builds a persistent labeled mpv filter chain (`@eq0:lavfi=[...]`) so
  /// individual bands can be updated in-place via `af-command eq<i> g <db>`
  /// without tearing down the audio graph or stuttering playback.
  static ({
    String fullFilter,
    String signature,
    List<double> effectiveGains,
    bool bypassed,
  })
  buildMpvLabeledFilterGraph({
    required bool enabled,
    required List<double> gainsDb,
  }) {
    final count = gainsDb.length == studioBandCount
        ? studioBandCount
        : compactBandCount;
    final freqs = frequenciesForBandCount(count);
    final width = bandwidthOctavesForBandCount(count);
    final effectiveGains = enabled
        ? sanitizeBands(gainsDb, bandCount: count)
        : List<double>.filled(count, 0.0);
    final bypassed = !enabled || isFlat(effectiveGains);

    final parts = <String>[];
    for (var i = 0; i < count; i++) {
      final freq = freqs[i].round();
      final g = effectiveGains[i].toStringAsFixed(1);
      parts.add('@eq$i:lavfi=[equalizer=f=$freq:t=o:w=$width:g=$g]');
    }
    return (
      fullFilter: parts.join(','),
      signature: 'v1:$count:${freqs.map((f) => f.round()).join(",")}',
      effectiveGains: effectiveGains,
      bypassed: bypassed,
    );
  }

  /// Evaluates the smooth band curve at [freqHz] on a log-frequency axis,
  /// allowing Android devices or resampled curves to follow the shape.
  static double interpolateGainForFrequency(
    double freqHz,
    List<double> gainsDb, {
    List<double>? sourceFrequencies,
  }) {
    final freqs =
        sourceFrequencies ??
        frequenciesForBandCount(
          gainsDb.length == studioBandCount
              ? studioBandCount
              : compactBandCount,
        );
    final gains = sanitizeBands(gainsDb, bandCount: freqs.length);
    if (freqHz <= freqs.first) return gains.first;
    if (freqHz >= freqs.last) return gains.last;
    final logF = math.log(freqHz);
    for (var i = 0; i < freqs.length - 1; i++) {
      final f0 = freqs[i];
      final f1 = freqs[i + 1];
      if (freqHz <= f1) {
        final log0 = math.log(f0);
        final log1 = math.log(f1);
        final t = ((logF - log0) / (log1 - log0)).clamp(0.0, 1.0);
        return gains[i] + (gains[i + 1] - gains[i]) * t;
      }
    }
    return gains.last;
  }

  /// Resamples a band curve between 5-band and 10-band configurations.
  static List<double> resampleBands(
    List<double> gains, {
    List<double>? fromFrequencies,
    required int toBandCount,
  }) {
    final srcFreqs =
        fromFrequencies ??
        frequenciesForBandCount(
          gains.length == studioBandCount ? studioBandCount : compactBandCount,
        );
    final dstFreqs = frequenciesForBandCount(toBandCount);
    return List<double>.generate(toBandCount, (i) {
      final v = interpolateGainForFrequency(
        dstFreqs[i],
        gains,
        sourceFrequencies: srcFreqs,
      );
      return ((v * 10).round() / 10.0).clamp(minDecibels, maxDecibels);
    });
  }
}
