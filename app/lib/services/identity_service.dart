import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../models/song.dart';
import 'debug_log.dart';
import 'equalizer.dart';
import 'external_source_service.dart';
import 'player_service.dart';
import 'stream_cache_manager.dart';
import 'youtube_search_service.dart';

enum SortOption {
  dateAdded('Date Added'),
  title('Title'),
  size('File Size');

  final String label;
  const SortOption(this.label);
}

/// Persistent identity + preferences for this device.
class IdentityService extends ChangeNotifier {
  static const _deviceIdKey = 'peerm_device_id';
  static const _deviceNameKey = 'peerm_device_name';
  static const _favoriteIdsKey = 'peerm_favorite_song_ids';
  static const _favoriteOnlineSongsKey = 'peerm_favorite_online_songs';
  static const _knownOnlineSongsKey = 'peerm_known_online_songs';
  static const _sortOptionKey = 'peerm_sort_option';
  static const _loudnessNormKey = 'peerm_loudness_normalization';
  static const _audioOffloadKey = 'peerm_android_audio_offload';
  static const _synthesizerBarKey = 'peerm_synthesizer_bar';
  static const _visualizerGlowKey = 'peerm_visualizer_glow';
  static const _reducedEffectsKey = 'peerm_reduced_effects';
  static const _autoRerollSeedKey = 'peerm_auto_reroll_seed';
  static const _autoplayKey = 'peerm_autoplay';
  static const _crossfadeKey = 'peerm_crossfade_seconds';
  static const _popLyricsKey = 'peerm_pop_lyrics';
  static const _playbackVolumeKey = 'peerm_playback_volume';
  static const _playbackSpeedKey = 'peerm_playback_speed';
  static const _equalizerEnabledKey = 'peerm_eq_enabled';
  static const _equalizerPresetKey = 'peerm_eq_preset';
  static const _equalizerBandsKey = 'peerm_eq_bands';
  static const _equalizerBandCountKey = 'peerm_eq_band_count';
  static const _equalizerPreampKey = 'peerm_eq_preamp';
  static const _equalizerAutoHeadroomKey = 'peerm_eq_auto_headroom';
  static const _equalizerCustomPresetsKey = 'peerm_eq_custom_presets';
  static const _extendedSearchKey = 'peerm_extended_search';
  static const _sourceBilibiliKey = 'peerm_source_bilibili';
  static const _sourceSoundCloudKey = 'peerm_source_soundcloud';
  static const _sourceBandcampKey = 'peerm_source_bandcamp';
  static const _sourceDirectAudioKey = 'peerm_source_direct_audio';
  static const _sourceSpotifyBridgeKey = 'peerm_source_spotify_bridge';
  static const _recBatchSizeKey = 'peerm_rec_batch_size';
  static const _backupEngineKey = 'peerm_backup_engine';
  static const _fastEngineKey = 'peerm_fast_engine';
  static const _visualizerAudioExplainedKey = 'peerm_visualizer_audio_explained';
  static const _miniVisualizerKey = 'peerm_mini_visualizer';
  // Kept from when the hit also shook the app, so the setting carries over.
  static const _beatSparksKey = 'peerm_beat_shake';
  static const _oldSplitOnlyKey = 'peerm_beat_split_only';
  static const _colorGradeKey = 'peerm_color_grade';
  static const _softBlurKey = 'peerm_soft_blur';
  static const _resourceOverlayKey = 'peerm_resource_overlay';
  static const _oldImmersionKey = 'peerm_immersion_filter';
  static const _videoQualityKey = 'peerm_video_quality';
  /// The old Style setting (Glass, Frosted, Solid, Graphite). Graphite is now
  /// the only look; the saved choice is cleared on start.
  static const _styleKey = 'peerm_style';
  /// The old Settings > New design switch. The new design is now the only
  /// look; the saved choice is cleared on start.
  static const _newDesignKey = 'peerm_new_player';

  final SharedPreferences _prefs;
  late final String deviceId;
  late String deviceName;
  late Set<String> _favoriteSongIds;
  final Map<String, Song> _favoriteOnlineSongs = {};
  final Map<String, Song> _knownOnlineSongs = {};
  late SortOption _sortOption;
  late bool _loudnessNormalization;
  late bool _synthesizerBar;
  late bool _visualizerGlow;
  late bool _reducedEffects;
  late bool _autoRerollSeed;
  late bool _autoplay;
  late int _crossfadeSeconds;
  late bool _popLyrics;
  late double _playbackVolume;
  late double _playbackSpeed;
  late bool _equalizerEnabled;
  late String _equalizerPreset;
  late int _equalizerBandCount;
  late List<double> _equalizerBands;
  late double _equalizerPreampDb;
  late bool _equalizerAutoHeadroom;
  late List<CustomEqualizerPreset> _customEqualizerPresets;
  late bool _extendedSearch;
  late bool _sourceBilibili;
  late bool _sourceSoundCloud;
  late bool _sourceBandcamp;
  late bool _sourceDirectAudio;
  late bool _sourceSpotifyBridge;
  late int _recommendationBatchSize;
  late bool _backupEngine;
  late bool _fastEngine;
  late bool _visualizerAudioExplained;
  late bool _miniVisualizer;
  late int _colorGrade;
  late bool _beatSparks;
  late bool _softBlur;
  late bool _resourceOverlay;
  late int _videoQuality;

  IdentityService(this._prefs) {
    deviceId = _prefs.getString(_deviceIdKey) ?? _uuid();
    deviceName = _prefs.getString(_deviceNameKey) ?? _defaultName();

    _favoriteSongIds = Set<String>.from(_prefs.getStringList(_favoriteIdsKey) ?? []);
    var favoritesRepaired = false;
    final onlineJson = _prefs.getString(_favoriteOnlineSongsKey);
    if (onlineJson != null && onlineJson.isNotEmpty) {
      try {
        final decoded = jsonDecode(onlineJson);
        if (decoded is Map<String, dynamic>) {
          for (final entry in decoded.entries) {
            final raw = entry.value;
            if (raw is Map<String, dynamic>) {
              final song = Song.fromJson(raw);
              _favoriteOnlineSongs[entry.key] = song;
              // Song repairs code-page decoding mistakes; a title that came
              // back different was stored garbled by an older build.
              favoritesRepaired |= song.title != raw['title'];
            }
          }
        }
      } catch (e) {
        DebugLog.write('[identity] saved favorite songs could not be read: $e');
      }
    }
    var knownRepaired = false;
    final knownOnlineJson = _prefs.getString(_knownOnlineSongsKey);
    if (knownOnlineJson != null && knownOnlineJson.isNotEmpty) {
      try {
        final decoded = jsonDecode(knownOnlineJson);
        if (decoded is Map<String, dynamic>) {
          for (final entry in decoded.entries) {
            final raw = entry.value;
            if (raw is Map<String, dynamic>) {
              final song = Song.fromJson(raw);
              _knownOnlineSongs[entry.key] = song;
              knownRepaired |= song.title != raw['title'];
            }
          }
        }
      } catch (e) {
        DebugLog.write('[identity] known online songs could not be read: $e');
      }
    }
    // Write the repaired titles back once, so the history, favourites and
    // anything that reads them from storage shows real characters too.
    if (favoritesRepaired) unawaited(_saveFavorites());
    if (knownRepaired) unawaited(_saveKnownOnlineSongs());
    if (favoritesRepaired || knownRepaired) {
      DebugLog.write(
        '[identity] repaired garbled titles of stored online songs '
        '(favorites: $favoritesRepaired, known: $knownRepaired)',
      );
    }
    final sortStr = _prefs.getString(_sortOptionKey);
    _sortOption = SortOption.values.firstWhere(
      (e) => e.name == sortStr,
      orElse: () => SortOption.dateAdded,
    );
    _loudnessNormalization = _prefs.getBool(_loudnessNormKey) ?? true;
    // On by default everywhere. On Android the real spectrum needs the audio
    // permission, which is explained and asked for the first time the
    // visualizer is shown (see VisualizerPermission).
    _synthesizerBar = _prefs.getBool(_synthesizerBarKey) ?? true;
    _visualizerAudioExplained =
        _prefs.getBool(_visualizerAudioExplainedKey) ?? false;
    // Off by default: bars behind the mini player redraw the blurred glass
    // under them all through playback, which is the costly part.
    _miniVisualizer = _prefs.getBool(_miniVisualizerKey) ?? false;
    // Off by default. The key is the old colour split's, so its switch
    // carries over to the sparks that replaced it.
    _beatSparks = _prefs.getBool(_beatSparksKey) ?? false;
    _prefs.remove(_oldSplitOnlyKey);
    _colorGrade = (_prefs.getInt(_colorGradeKey) ?? 0).clamp(0, 5);
    _softBlur = _prefs.getBool(_softBlurKey) ?? false;
    _resourceOverlay = _prefs.getBool(_resourceOverlayKey) ?? false;
    if (_prefs.containsKey(_oldImmersionKey)) _prefs.remove(_oldImmersionKey);
    _videoQuality = _prefs.getInt(_videoQualityKey) ?? 0;
    if (_prefs.containsKey(_styleKey)) _prefs.remove(_styleKey);
    if (_prefs.containsKey(_newDesignKey)) _prefs.remove(_newDesignKey);
    _visualizerGlow = _prefs.getBool(_visualizerGlowKey) ?? true;
    _reducedEffects = _prefs.getBool(_reducedEffectsKey) ?? false;
    _autoRerollSeed = _prefs.getBool(_autoRerollSeedKey) ?? false;
    _autoplay = _prefs.getBool(_autoplayKey) ?? false;
    _crossfadeSeconds = (_prefs.getInt(_crossfadeKey) ?? 0).clamp(0, maxCrossfadeSeconds);
    _popLyrics = _prefs.getBool(_popLyricsKey) ?? false;
    _playbackVolume = _prefs.getDouble(_playbackVolumeKey) ?? 0.75;
    _playbackSpeed = _prefs.getDouble(_playbackSpeedKey) ?? 1.0;
    _equalizerEnabled = _prefs.getBool(_equalizerEnabledKey) ?? false;
    _equalizerPreset =
        _prefs.getString(_equalizerPresetKey) ?? EqualizerProfile.flatPresetId;
    final rawCount = _prefs.getInt(_equalizerBandCountKey);
    final defaultBandCount = (!kIsWeb && Platform.isAndroid)
        ? EqualizerProfile.compactBandCount
        : EqualizerProfile.studioBandCount;
    _equalizerBandCount = rawCount == null
        ? defaultBandCount
        : (rawCount == EqualizerProfile.compactBandCount
              ? EqualizerProfile.compactBandCount
              : EqualizerProfile.studioBandCount);
    _equalizerBands = _readEqualizerBands(
      _prefs.getString(_equalizerBandsKey),
      bandCount: _equalizerBandCount,
    );
    _equalizerPreampDb = (_prefs.getDouble(_equalizerPreampKey) ?? 0.0)
        .clamp(EqualizerProfile.minPreampDb, EqualizerProfile.maxPreampDb)
        .toDouble();
    _equalizerAutoHeadroom = _prefs.getBool(_equalizerAutoHeadroomKey) ?? false;
    _customEqualizerPresets = _readCustomEqualizerPresets(
      _prefs.getString(_equalizerCustomPresetsKey),
    );
    _extendedSearch = _prefs.getBool(_extendedSearchKey) ?? false;
    YouTubeSearchService.allowVideoResults = _extendedSearch;
    _sourceBilibili = _prefs.getBool(_sourceBilibiliKey) ?? false;
    ExternalSourceService.bilibiliEnabled = _sourceBilibili;
    _sourceSoundCloud = _prefs.getBool(_sourceSoundCloudKey) ?? false;
    ExternalSourceService.soundcloudEnabled = _sourceSoundCloud;
    _sourceBandcamp = _prefs.getBool(_sourceBandcampKey) ?? false;
    ExternalSourceService.bandcampEnabled = _sourceBandcamp;
    _sourceDirectAudio = _prefs.getBool(_sourceDirectAudioKey) ?? true;
    ExternalSourceService.directAudioEnabled = _sourceDirectAudio;
    _sourceSpotifyBridge = _prefs.getBool(_sourceSpotifyBridgeKey) ?? true;
    ExternalSourceService.spotifyBridgeEnabled = _sourceSpotifyBridge;
    ExternalSourceService.attachPersistence(_prefs);
    ExternalSourceService.warmUpEnabledSources();
    _recommendationBatchSize = (_prefs.getInt(_recBatchSizeKey) ??
            PlayerService.maxRecommendationsPerAppend)
        .clamp(1, PlayerService.maxRecommendationsPerAppend);
    PlayerService.recommendationBatchSize = _recommendationBatchSize;
    _backupEngine = _prefs.getBool(_backupEngineKey) ?? true;
    StreamCacheManager.backupEngineEnabled = _backupEngine;
    _fastEngine = _prefs.getBool(_fastEngineKey) ?? true;
    StreamCacheManager.fastEngineEnabled = _fastEngine;
    _prefs.remove('peerm_online_lyrics');
    _prefs.remove('peerm_streaming_quality');
    _prefs.remove('peerm_preload_upcoming');
    _prefs.remove('peerm_online_artwork');

    if (_prefs.getString(_deviceIdKey) == null) {
      _prefs.setString(_deviceIdKey, deviceId);
    }
    // Migrate the old "localhost" default (Android's hostname is literally
    // "localhost") to a friendly name so the phone never shows up as
    // "localhost" in the paired-device list.
    if (Platform.isAndroid && deviceName.toLowerCase() == 'localhost') {
      deviceName = 'My Phone';
      unawaited(_prefs.setString(_deviceNameKey, deviceName));
    }
  }

  String _uuid() => const Uuid().v4();

  String _defaultName() {
    // Try to use the OS host/device name when available. On Android this is
    // literally "localhost" (a useless name), so use a friendly default there.
    try {
      final host = Platform.localHostname;
      if (host.isNotEmpty && host.toLowerCase() != 'localhost') return host;
    } catch (_) {}
    return Platform.isAndroid ? 'My Phone' : 'My Device';
  }

  /// Set whether this device is the host (runs the embedded server).
  Future<void> setDeviceName(String name) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) return;
    deviceName = trimmed;
    await _prefs.setString(_deviceNameKey, trimmed);
    notifyListeners();
  }

  Set<String> get favoriteSongIds => Set.unmodifiable(_favoriteSongIds);

  Map<String, Song> get favoriteOnlineSongs =>
      Map.unmodifiable(_favoriteOnlineSongs);

  Map<String, Song> get knownOnlineSongs =>
      Map.unmodifiable(_knownOnlineSongs);

  Song? findFavoriteOnlineSong(String id) => _favoriteOnlineSongs[id];

  Song? findOnlineSong(String id) =>
      _knownOnlineSongs[id] ?? _favoriteOnlineSongs[id];

  Future<void> registerOnlineSong(Song song) async {
    if (song.sourceDeviceId != 'stream' && !song.id.startsWith('stream_')) return;
    if (_knownOnlineSongs[song.id]?.artwork == song.artwork &&
        _knownOnlineSongs[song.id]?.title == song.title) {
      return;
    }
    _knownOnlineSongs[song.id] = song;
    _pruneKnownOnlineSongs();
    await _saveKnownOnlineSongs();
    notifyListeners();
  }

  Future<void> registerOnlineSongs(Iterable<Song> songs) async {
    var changed = false;
    for (final song in songs) {
      if (song.sourceDeviceId == 'stream' || song.id.startsWith('stream_')) {
        if (_knownOnlineSongs[song.id]?.title != song.title ||
            _knownOnlineSongs[song.id]?.artwork != song.artwork) {
          _knownOnlineSongs[song.id] = song;
          changed = true;
        }
      }
    }
    if (changed) {
      _pruneKnownOnlineSongs();
      await _saveKnownOnlineSongs();
      notifyListeners();
    }
  }

  /// Online song ids the known-songs cache must not drop (the members of
  /// playlists): this cache holds their only copy of the title and artwork, so
  /// losing one makes it vanish from its playlist.
  Set<String> Function() protectedOnlineIds = () => const {};

  void _pruneKnownOnlineSongs() {
    if (_knownOnlineSongs.length <= 1000) return;
    final keep = protectedOnlineIds();
    final keysToRemove = _knownOnlineSongs.keys
        .where((k) => !keep.contains(k))
        .take(_knownOnlineSongs.length - 1000)
        .toList();
    for (final k in keysToRemove) {
      _knownOnlineSongs.remove(k);
    }
  }

  Future<void> _saveKnownOnlineSongs() async {
    final encoded = jsonEncode(
      _knownOnlineSongs.map((k, v) => MapEntry(k, v.toJson())),
    );
    await _prefs.setString(_knownOnlineSongsKey, encoded);
  }

  bool isFavorite(String songId) => _favoriteSongIds.contains(songId);

  Future<void> toggleFavorite(String songId, {Song? song}) async {
    if (_favoriteSongIds.contains(songId)) {
      _favoriteSongIds.remove(songId);
      _favoriteOnlineSongs.remove(songId);
    } else {
      _favoriteSongIds.add(songId);
      if (song != null &&
          (song.sourceDeviceId == 'stream' || song.id.startsWith('stream_'))) {
        _favoriteOnlineSongs[songId] = song;
      }
    }
    await _saveFavorites();
    notifyListeners();
  }

  Future<void> removeFavorite(String songId) async {
    if (_favoriteSongIds.remove(songId)) {
      _favoriteOnlineSongs.remove(songId);
      await _saveFavorites();
      notifyListeners();
    }
  }

  Future<void> removeFavorites(Iterable<String> songIds) async {
    var changed = false;
    for (final id in songIds) {
      if (_favoriteSongIds.remove(id)) {
        _favoriteOnlineSongs.remove(id);
        changed = true;
      }
    }
    if (changed) {
      await _saveFavorites();
      notifyListeners();
    }
  }

  Future<void> cacheFavoriteSongMetadata(Song song) async {
    if (_favoriteSongIds.contains(song.id) &&
        (song.sourceDeviceId == 'stream' || song.id.startsWith('stream_'))) {
      if (!_favoriteOnlineSongs.containsKey(song.id) ||
          _favoriteOnlineSongs[song.id]!.artwork != song.artwork) {
        _favoriteOnlineSongs[song.id] = song;
        await _saveFavorites();
        notifyListeners();
      }
    }
  }

  Future<void> _saveFavorites() async {
    await Future.wait([
      _prefs.setStringList(_favoriteIdsKey, _favoriteSongIds.toList()),
      _prefs.setString(
        _favoriteOnlineSongsKey,
        jsonEncode(_favoriteOnlineSongs.map((k, v) => MapEntry(k, v.toJson()))),
      ),
    ]);
  }

  SortOption get sortOption => _sortOption;

  Future<void> setSortOption(SortOption option) async {
    _sortOption = option;
    await _prefs.setString(_sortOptionKey, option.name);
    notifyListeners();
  }

  bool get loudnessNormalization => _loudnessNormalization;

  Future<void> setLoudnessNormalization(bool value) async {
    _loudnessNormalization = value;
    await _prefs.setBool(_loudnessNormKey, value);
    notifyListeners();
  }

  // Some Android devices report offload support incorrectly. Keep the
  // preference independent from the temporary requirements of each feature.
  bool get audioOffload => _prefs.getBool(_audioOffloadKey) ?? false;

  bool get audioOffloadAllowed =>
      audioOffload &&
      !synthesizerBar &&
      !equalizerEnabled &&
      crossfadeSeconds == 0 &&
      playbackSpeed == 1.0;

  Future<void> setAudioOffload(bool value) async {
    if (audioOffload == value) return;
    await _prefs.setBool(_audioOffloadKey, value);
    notifyListeners();
  }

  bool get synthesizerBar => _synthesizerBar;

  Future<void> setSynthesizerBar(bool value) async {
    if (_synthesizerBar == value) return;
    _synthesizerBar = value;
    await _prefs.setBool(_synthesizerBarKey, value);
    notifyListeners();
  }

  /// The tallest picture, in lines, a streamed video may be: 0 lets the app
  /// choose (lower on mobile data), or 360, 480, 720 or 1080.
  int get videoQuality => _videoQuality;

  Future<void> setVideoQuality(int value) async {
    if (_videoQuality == value) return;
    _videoQuality = value;
    await _prefs.setInt(_videoQualityKey, value);
    notifyListeners();
  }

  /// Whether soft bars also play behind the mini player. Needs [synthesizerBar]
  /// as well. Opt-in because it costs noticeably more processing than the
  /// visualizer on the player screen alone.
  bool get miniVisualizer => _miniVisualizer;

  Future<void> setMiniVisualizer(bool value) async {
    if (_miniVisualizer == value) return;
    _miniVisualizer = value;
    await _prefs.setBool(_miniVisualizerKey, value);
    notifyListeners();
  }

  /// Whether sparks float up on kicks and snares. Needs
  /// [synthesizerBar] as well.
  bool get beatSparks => _beatSparks;

  bool get reactiveDotsEnabled => synthesizerBar && beatSparks && !reducedEffects;

  Future<void> setBeatSparks(bool value) async {
    if (_beatSparks == value) return;
    _beatSparks = value;
    await _prefs.setBool(_beatSparksKey, value);
    notifyListeners();
  }

  /// The whole-app colour filter, an index into [ColorGrade.labels].
  int get colorGrade => _colorGrade;

  Future<void> setColorGrade(int value) async {
    if (_colorGrade == value) return;
    _colorGrade = value;
    await _prefs.setInt(_colorGradeKey, value);
    notifyListeners();
  }

  /// Whether the whole app is drawn slightly out of focus.
  bool get softBlur => _softBlur;

  Future<void> setSoftBlur(bool value) async {
    if (_softBlur == value) return;
    _softBlur = value;
    await _prefs.setBool(_softBlurKey, value);
    notifyListeners();
  }

  /// Whether the live FPS/RAM resource overlay is shown on top of the app.
  bool get resourceOverlay => _resourceOverlay;

  Future<void> setResourceOverlay(bool value) async {
    if (_resourceOverlay == value) return;
    _resourceOverlay = value;
    await _prefs.setBool(_resourceOverlayKey, value);
    notifyListeners();
  }

  /// Whether the person has been told what the visualizer's audio access is
  /// for, so the explanation is not shown again.
  bool get visualizerAudioExplained => _visualizerAudioExplained;

  Future<void> setVisualizerAudioExplained(bool value) async {
    if (_visualizerAudioExplained == value) return;
    _visualizerAudioExplained = value;
    await _prefs.setBool(_visualizerAudioExplainedKey, value);
  }

  bool get visualizerGlow => _visualizerGlow;

  Future<void> setVisualizerGlow(bool value) async {
    if (_visualizerGlow == value) return;
    _visualizerGlow = value;
    await _prefs.setBool(_visualizerGlowKey, value);
    notifyListeners();
  }

  bool get reducedEffects => _reducedEffects;

  Future<void> setReducedEffects(bool value) async {
    if (_reducedEffects == value) return;
    _reducedEffects = value;
    await _prefs.setBool(_reducedEffectsKey, value);
    notifyListeners();
  }

  bool get autoRerollSeed => _autoRerollSeed;

  Future<void> setAutoRerollSeed(bool value) async {
    if (_autoRerollSeed == value) return;
    _autoRerollSeed = value;
    await _prefs.setBool(_autoRerollSeedKey, value);
    notifyListeners();
  }

  bool get autoplay => _autoplay;

  Future<void> setAutoplay(bool value) async {
    if (_autoplay == value) return;
    _autoplay = value;
    await _prefs.setBool(_autoplayKey, value);
    notifyListeners();
  }

  /// Seconds two songs overlap when one runs into the next; 0 is off.
  static const int maxCrossfadeSeconds = 12;

  int get crossfadeSeconds => _crossfadeSeconds;

  Future<void> setCrossfadeSeconds(int value) async {
    final clamped = value.clamp(0, maxCrossfadeSeconds);
    if (_crossfadeSeconds == clamped) return;
    _crossfadeSeconds = clamped;
    await _prefs.setInt(_crossfadeKey, clamped);
    notifyListeners();
  }

  bool get popLyrics => _popLyrics;

  Future<void> setPopLyrics(bool value) async {
    if (_popLyrics == value) return;
    _popLyrics = value;
    await _prefs.setBool(_popLyricsKey, value);
    notifyListeners();
  }

  double get playbackVolume => _playbackVolume;

  Future<void> setPlaybackVolume(double value) async {
    final clamped = value.clamp(0.0, 1.0);
    _playbackVolume = clamped;
    await _prefs.setDouble(_playbackVolumeKey, clamped);
    notifyListeners();
  }

  double get playbackSpeed => _playbackSpeed;

  Future<void> setPlaybackSpeed(double value) async {
    final clamped = value.clamp(0.25, 3.0);
    if ((_playbackSpeed - clamped).abs() < 0.01) return;
    _playbackSpeed = clamped;
    await _prefs.setDouble(_playbackSpeedKey, clamped);
    notifyListeners();
  }

  static List<double> _readEqualizerBands(
    String? raw, {
    required int bandCount,
  }) {
    if (raw == null || raw.isEmpty) {
      return EqualizerProfile.sanitizeBands(null, bandCount: bandCount);
    }
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        final parsed = decoded
            .map((e) => e is num ? e.toDouble() : 0.0)
            .toList();
        if (parsed.length != bandCount && parsed.isNotEmpty) {
          return EqualizerProfile.resampleBands(parsed, toBandCount: bandCount);
        }
        return EqualizerProfile.sanitizeBands(parsed, bandCount: bandCount);
      }
    } catch (_) {}
    return EqualizerProfile.sanitizeBands(null, bandCount: bandCount);
  }

  static List<CustomEqualizerPreset> _readCustomEqualizerPresets(String? raw) {
    if (raw == null || raw.isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        final out = <CustomEqualizerPreset>[];
        for (final item in decoded) {
          final parsed = CustomEqualizerPreset.fromJson(item);
          if (parsed != null) out.add(parsed);
        }
        return out;
      }
    } catch (_) {}
    return const [];
  }

  bool get equalizerEnabled => _equalizerEnabled;
  String get equalizerPreset => _equalizerPreset;
  int get equalizerBandCount => _equalizerBandCount;
  List<double> get equalizerBands => List<double>.unmodifiable(_equalizerBands);
  double get equalizerPreampDb => _equalizerPreampDb;
  bool get equalizerAutoHeadroom => _equalizerAutoHeadroom;
  List<CustomEqualizerPreset> get customEqualizerPresets =>
      List<CustomEqualizerPreset>.unmodifiable(_customEqualizerPresets);

  static bool _customPresetsEqual(
    List<CustomEqualizerPreset> a,
    List<CustomEqualizerPreset> b,
  ) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      final pa = a[i];
      final pb = b[i];
      if (pa.id != pb.id ||
          pa.name != pb.name ||
          (pa.preampDb - pb.preampDb).abs() >= 0.01 ||
          pa.gains.length != pb.gains.length) {
        return false;
      }
      for (var j = 0; j < pa.gains.length; j++) {
        if ((pa.gains[j] - pb.gains[j]).abs() >= 0.01) return false;
      }
    }
    return true;
  }

  Future<void> setEqualizerState({
    required bool enabled,
    required String preset,
    required List<double> bands,
    int? bandCount,
    double? preampDb,
    bool? autoHeadroom,
    List<CustomEqualizerPreset>? customPresets,
  }) async {
    final targetCount = bandCount ?? _equalizerBandCount;
    final sanitized = EqualizerProfile.sanitizeBands(
      bands,
      bandCount: targetCount,
    );
    final nextPreamp = (preampDb ?? _equalizerPreampDb)
        .clamp(EqualizerProfile.minPreampDb, EqualizerProfile.maxPreampDb)
        .toDouble();
    final nextAutoHeadroom = autoHeadroom ?? _equalizerAutoHeadroom;
    final nextCustom = customPresets ?? _customEqualizerPresets;

    final enabledChanged = _equalizerEnabled != enabled;
    final presetChanged = _equalizerPreset != preset;
    final countChanged = _equalizerBandCount != targetCount;
    final preampChanged = (_equalizerPreampDb - nextPreamp).abs() >= 0.01;
    final headroomChanged = _equalizerAutoHeadroom != nextAutoHeadroom;
    final customChanged = !_customPresetsEqual(_customEqualizerPresets, nextCustom);
    var bandsChanged = _equalizerBands.length != sanitized.length;
    if (!bandsChanged) {
      for (var i = 0; i < sanitized.length; i++) {
        if ((_equalizerBands[i] - sanitized[i]).abs() >= 0.01) {
          bandsChanged = true;
          break;
        }
      }
    }
    if (!enabledChanged &&
        !presetChanged &&
        !countChanged &&
        !preampChanged &&
        !headroomChanged &&
        !customChanged &&
        !bandsChanged) {
      return;
    }
    _equalizerEnabled = enabled;
    _equalizerPreset = preset;
    _equalizerBandCount = targetCount;
    _equalizerBands = sanitized;
    _equalizerPreampDb = nextPreamp;
    _equalizerAutoHeadroom = nextAutoHeadroom;
    if (customChanged) {
      _customEqualizerPresets = List<CustomEqualizerPreset>.from(nextCustom);
    }
    final writes = <Future<bool>>[
      if (enabledChanged) _prefs.setBool(_equalizerEnabledKey, enabled),
      if (presetChanged) _prefs.setString(_equalizerPresetKey, preset),
      if (countChanged) _prefs.setInt(_equalizerBandCountKey, targetCount),
      if (bandsChanged) _prefs.setString(_equalizerBandsKey, jsonEncode(sanitized)),
      if (preampChanged) _prefs.setDouble(_equalizerPreampKey, nextPreamp),
      if (headroomChanged)
        _prefs.setBool(_equalizerAutoHeadroomKey, nextAutoHeadroom),
      if (customChanged)
        _prefs.setString(
          _equalizerCustomPresetsKey,
          jsonEncode(_customEqualizerPresets.map((e) => e.toJson()).toList()),
        ),
    ];
    if (writes.isNotEmpty) {
      await Future.wait(writes);
    }
    notifyListeners();
  }

  /// Whether a song yt-dlp could not fetch is tried with the built-in backup
  /// engine. On by default.
  bool get backupEngine => _backupEngine;

  Future<void> setBackupEngine(bool value) async {
    if (_backupEngine == value) return;
    _backupEngine = value;
    StreamCacheManager.backupEngineEnabled = value;
    await _prefs.setBool(_backupEngineKey, value);
    notifyListeners();
  }

  /// Whether songs are fetched with the built-in fast engine before yt-dlp is
  /// started. On by default; yt-dlp still handles anything it cannot.
  bool get fastEngine => _fastEngine;

  Future<void> setFastEngine(bool value) async {
    if (_fastEngine == value) return;
    _fastEngine = value;
    StreamCacheManager.fastEngineEnabled = value;
    await _prefs.setBool(_fastEngineKey, value);
    notifyListeners();
  }

  bool get extendedSearch => _extendedSearch;

  Future<void> setExtendedSearch(bool value) async {
    if (_extendedSearch == value) return;
    _extendedSearch = value;
    YouTubeSearchService.allowVideoResults = value;
    YouTubeSearchService.clearCache();
    await _prefs.setBool(_extendedSearchKey, value);
    notifyListeners();
  }

  bool get sourceBilibili => _sourceBilibili;

  Future<void> setSourceBilibili(bool value) async {
    if (_sourceBilibili == value) return;
    _sourceBilibili = value;
    ExternalSourceService.bilibiliEnabled = value;
    if (value) ExternalSourceService.warmUpEnabledSources();
    YouTubeSearchService.clearCache();
    await _prefs.setBool(_sourceBilibiliKey, value);
    notifyListeners();
  }

  bool get sourceSoundCloud => _sourceSoundCloud;

  Future<void> setSourceSoundCloud(bool value) async {
    if (_sourceSoundCloud == value) return;
    _sourceSoundCloud = value;
    ExternalSourceService.soundcloudEnabled = value;
    if (value) ExternalSourceService.warmUpEnabledSources();
    YouTubeSearchService.clearCache();
    await _prefs.setBool(_sourceSoundCloudKey, value);
    notifyListeners();
  }

  bool get sourceBandcamp => _sourceBandcamp;

  Future<void> setSourceBandcamp(bool value) async {
    if (_sourceBandcamp == value) return;
    _sourceBandcamp = value;
    ExternalSourceService.bandcampEnabled = value;
    YouTubeSearchService.clearCache();
    await _prefs.setBool(_sourceBandcampKey, value);
    notifyListeners();
  }

  bool get sourceDirectAudio => _sourceDirectAudio;

  Future<void> setSourceDirectAudio(bool value) async {
    if (_sourceDirectAudio == value) return;
    _sourceDirectAudio = value;
    ExternalSourceService.directAudioEnabled = value;
    await _prefs.setBool(_sourceDirectAudioKey, value);
    notifyListeners();
  }

  bool get sourceSpotifyBridge => _sourceSpotifyBridge;

  Future<void> setSourceSpotifyBridge(bool value) async {
    if (_sourceSpotifyBridge == value) return;
    _sourceSpotifyBridge = value;
    ExternalSourceService.spotifyBridgeEnabled = value;
    await _prefs.setBool(_sourceSpotifyBridgeKey, value);
    notifyListeners();
  }

  int get recommendationBatchSize => _recommendationBatchSize;

  Future<void> setRecommendationBatchSize(int value) async {
    final clamped = value.clamp(1, PlayerService.maxRecommendationsPerAppend);
    if (_recommendationBatchSize == clamped) return;
    _recommendationBatchSize = clamped;
    PlayerService.recommendationBatchSize = clamped;
    await _prefs.setInt(_recBatchSizeKey, clamped);
    notifyListeners();
  }
}
