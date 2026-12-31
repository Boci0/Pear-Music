import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data' show BytesBuilder;

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'debug_log.dart';
import 'http_client_factory.dart';
import 'innertube_audio_engine.dart';
import 'ram_audio_source.dart';
import 'recommendation_service.dart';
import 'youtube_search_service.dart';
import 'youtube_service.dart';

typedef _HlsManifest = ({
  String initUrl,
  List<String> segmentUrls,
  Duration? duration,
  DateTime fetchedAt,
});

/// Supported non-default audio discovery and link sources.
enum ExternalSourceKind {
  bilibili('bili', 'Bilibili'),
  soundcloud('sc', 'SoundCloud'),
  bandcamp('bc', 'Bandcamp'),
  directAudio('url', 'Direct Audio'),
  spotifyBridge('sp', 'Spotify / Apple Music');

  const ExternalSourceKind(this.prefix, this.label);
  final String prefix;
  final String label;
}

/// Metadata registered for a non-default stream ID (`ext_<prefix>_<hash12>`).
class ExternalSourceEntry {
  const ExternalSourceEntry({
    required this.id,
    required this.url,
    required this.kind,
    this.isDirectStream = false,
    this.headers = const {},
    this.transcodingUrl,
    this.trackAuthorization,
  });

  final String id;
  final String url;
  final ExternalSourceKind kind;

  /// True for direct audio/radio URLs played natively without `yt-dlp`.
  final bool isDirectStream;
  final Map<String, String> headers;

  /// Optional SoundCloud v2 transcoding endpoint captured during search so
  /// playback resolves in a single HTTP request without re-scraping.
  final String? transcodingUrl;
  final String? trackAuthorization;
}

/// Parsed track metadata from a public Spotify or Apple Music link before
/// matching it against playable audio.
class BridgedTrackMetadata {
  const BridgedTrackMetadata({
    required this.title,
    this.artist = '',
    this.duration,
    this.thumbnailUrl,
  });

  final String title;
  final String artist;
  final Duration? duration;
  final String? thumbnailUrl;
}

/// Multi-source URL parser, registry, metadata bridge (Spotify / Apple Music),
/// and external `yt-dlp` search coordinator (SoundCloud / Bilibili / Bandcamp /
/// direct audio URLs).
class ExternalSourceService {
  ExternalSourceService._();

  // Settings toggles (persisted and synchronized by IdentityService).
  static bool bilibiliEnabled = false;
  static bool soundcloudEnabled = false;
  static bool bandcampEnabled = false;
  static bool directAudioEnabled = true;
  static bool spotifyBridgeEnabled = true;

  static const int _maxRegistryEntries = 256;
  static const String _registryPrefsKey = 'peerm_external_source_registry';
  static const String _biliCookiePrefsKey = 'peerm_ext_bili_cookie';
  static const String _biliCookieTsPrefsKey = 'peerm_ext_bili_cookie_ts';
  static const String _scClientIdPrefsKey = 'peerm_ext_sc_client_id';
  static const String _scClientIdTsPrefsKey = 'peerm_ext_sc_client_id_ts';
  static const Duration _tokenTtl = Duration(hours: 24);
  static final LinkedHashMap<String, ExternalSourceEntry> _registry =
      LinkedHashMap<String, ExternalSourceEntry>();
  static SharedPreferences? _prefs;
  static Timer? _persistTimer;

  /// Attaches [SharedPreferences] persistence so registered external tracks
  /// (SoundCloud, Bilibili, Bandcamp, direct audio) and cached source tokens
  /// survive app restarts and play immediately from Home, History, Favorites,
  /// and Playlists without needing to visit Explore first.
  static void attachPersistence(SharedPreferences prefs) {
    _prefs = prefs;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final ttlMs = _tokenTtl.inMilliseconds;
    if (_bilibiliCookie == null) {
      final savedCookie = prefs.getString(_biliCookiePrefsKey);
      final savedCookieTs = prefs.getInt(_biliCookieTsPrefsKey) ?? 0;
      if (savedCookie != null &&
          savedCookie.isNotEmpty &&
          nowMs - savedCookieTs < ttlMs) {
        _bilibiliCookie = savedCookie;
      }
    }
    if (_soundCloudClientId == null) {
      final savedCid = prefs.getString(_scClientIdPrefsKey);
      final savedCidTs = prefs.getInt(_scClientIdTsPrefsKey) ?? 0;
      if (savedCid != null && savedCid.isNotEmpty && nowMs - savedCidTs < ttlMs) {
        _soundCloudClientId = savedCid;
      }
    }
    final raw = prefs.getString(_registryPrefsKey);
    if (raw == null || raw.isEmpty) return;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      for (final item in decoded.entries) {
        final id = item.key?.toString();
        final v = item.value;
        if (id == null || id.isEmpty || v is! Map) continue;
        if (_registry.containsKey(id)) continue;
        final url = (v['u'] as String?)?.trim();
        final kindName = v['k'] as String?;
        if (url == null || url.isEmpty || kindName == null) continue;
        final kind = ExternalSourceKind.values
            .where((k) => k.name == kindName)
            .firstOrNull;
        if (kind == null) continue;
        final rawHeaders = v['h'];
        final headers = <String, String>{
          if (kind == ExternalSourceKind.bilibili)
            'Referer': 'https://www.bilibili.com/',
          if (rawHeaders is Map)
            for (final h in rawHeaders.entries)
              '${h.key}': '${h.value}',
        };
        _registry[id] = ExternalSourceEntry(
          id: id,
          url: url,
          kind: kind,
          isDirectStream: v['d'] == true,
          headers: Map.unmodifiable(headers),
          transcodingUrl: v['t'] as String?,
          trackAuthorization: v['a'] as String?,
        );
      }
      while (_registry.length > _maxRegistryEntries) {
        _registry.remove(_registry.keys.first);
      }
    } catch (e) {
      DebugLog.write('[external] failed to load persisted registry: $e');
    }
  }

  static void _schedulePersistRegistry() {
    final prefs = _prefs;
    if (prefs == null) return;
    _persistTimer?.cancel();
    _persistTimer = Timer(const Duration(milliseconds: 250), () {
      _persistRegistryNow();
    });
  }

  static void _persistRegistryNow() {
    final prefs = _prefs;
    if (prefs == null) return;
    try {
      final encoded = <String, Map<String, Object?>>{};
      for (final e in _registry.values) {
        encoded[e.id] = {
          'u': e.url,
          'k': e.kind.name,
          if (e.isDirectStream) 'd': true,
          if (e.headers.isNotEmpty) 'h': e.headers,
          if (e.transcodingUrl != null) 't': e.transcodingUrl,
          if (e.trackAuthorization != null) 'a': e.trackAuthorization,
        };
      }
      unawaited(prefs.setString(_registryPrefsKey, jsonEncode(encoded)));
    } catch (_) {}
  }

  static const int _maxSearchCacheEntries = 40;
  static const Duration _searchCacheTtl = Duration(minutes: 5);
  static final LinkedHashMap<
    String,
    ({DateTime storedAt, List<YouTubeSearchResult> items})
  >
  _searchCache =
      LinkedHashMap<
        String,
        ({DateTime storedAt, List<YouTubeSearchResult> items})
      >();

  static HttpClient? _httpClient;
  static HttpClient? _binaryStreamClient;
  static String? _bilibiliCookie;
  static Future<String?>? _bilibiliCookieFuture;
  static String? _soundCloudClientId;
  static Future<String?>? _soundCloudClientIdFuture;

  static final LinkedHashMap<String, int> _biliCidCache =
      LinkedHashMap<String, int>();
  static const int _maxBiliCidEntries = 128;

  static final LinkedHashMap<
    String,
    ({
      List<String> audioUrls,
      List<InnerTubeVideoLink> videos,
      DateTime fetchedAt,
    })
  >
  _biliPlayInfoCache =
      LinkedHashMap<
        String,
        ({
          List<String> audioUrls,
          List<InnerTubeVideoLink> videos,
          DateTime fetchedAt,
        })
      >();
  static const int _maxBiliPlayInfoEntries = 32;
  static const Duration _biliPlayInfoTtl = Duration(minutes: 10);

  static final _hlsManifestCache = <String, _HlsManifest>{};
  static const int _maxHlsManifestEntries = 32;
  static const Duration _hlsManifestTtl = Duration(minutes: 5);
  static const int _maxHlsSegments = 240;

  static const Map<String, String> _bilibiliMediaHeaders = {
    'Referer': 'https://www.bilibili.com/',
    'Origin': 'https://www.bilibili.com',
    'User-Agent':
        'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36',
  };

  static HttpClient get _client =>
      _httpClient ??= PearHttpClientFactory.create(
        connectionTimeout: const Duration(seconds: 8),
        idleTimeout: const Duration(seconds: 20),
        maxConnectionsPerHost: 4,
      );

  /// Dedicated SNI-preserving HTTP client for binary audio streams (e.g.
  /// Akamai/Bilibili CDNs require TLS SNI hostname rather than raw IP connect).
  static HttpClient get _streamClient => _binaryStreamClient ??= HttpClient()
    ..connectionTimeout = const Duration(seconds: 6)
    ..idleTimeout = const Duration(seconds: 20)
    ..autoUncompress = false
    ..maxConnectionsPerHost = 4;

  /// Creates a dedicated SNI-preserving [HttpClient] for external video relay
  /// playback (Bilibili Akamai CDNs reject TLS connections made by raw IP).
  static HttpClient createVideoHttpClient() => HttpClient()
    ..connectionTimeout = const Duration(seconds: 8)
    ..idleTimeout = const Duration(seconds: 20)
    ..autoUncompress = false
    ..maxConnectionsPerHost = 4;

  /// Closes the shared HTTP clients on app shutdown.
  static void dispose() {
    _persistTimer?.cancel();
    _persistTimer = null;
    _persistRegistryNow();
    _httpClient?.close(force: true);
    _httpClient = null;
    _binaryStreamClient?.close(force: true);
    _binaryStreamClient = null;
    _bilibiliCookie = null;
    _bilibiliCookieFuture = null;
    _soundCloudClientId = null;
    _soundCloudClientIdFuture = null;
    _biliCidCache.clear();
    _biliPlayInfoCache.clear();
    _hlsManifestCache.clear();
  }

  @visibleForTesting
  static Future<String?> Function(Uri uri)? debugFetchText;

  @visibleForTesting
  static Future<List<Map<String, dynamic>>> Function(List<String> args)?
      debugRunYtDlpJson;

  @visibleForTesting
  static void resetForTesting() {
    bilibiliEnabled = false;
    soundcloudEnabled = false;
    bandcampEnabled = false;
    directAudioEnabled = true;
    spotifyBridgeEnabled = true;
    _registry.clear();
    _searchCache.clear();
    _persistTimer?.cancel();
    _persistTimer = null;
    _prefs = null;
    _bilibiliCookie = null;
    _bilibiliCookieFuture = null;
    _soundCloudClientId = null;
    _soundCloudClientIdFuture = null;
    _biliCidCache.clear();
    _biliPlayInfoCache.clear();
    _hlsManifestCache.clear();
    debugFetchText = null;
    debugRunYtDlpJson = null;
    debugMaxFastRamBytesOverride = null;
    _binaryStreamClient?.close(force: true);
    _binaryStreamClient = null;
  }

  @visibleForTesting
  static int? debugMaxFastRamBytesOverride;

  static int get _effectiveMaxFastRamBytes =>
      debugMaxFastRamBytesOverride ?? _maxFastRamBytes;

  /// Pre-warms anonymous session tokens for enabled external sources in the
  /// background so the first search or play pays zero token-fetch latency.
  static void warmUpEnabledSources() {
    if (kIsWeb ||
        debugFetchText != null ||
        Platform.environment.containsKey('FLUTTER_TEST')) {
      return;
    }
    if (bilibiliEnabled && _bilibiliCookie == null) {
      unawaited(_ensureBilibiliCookie().catchError((_) => null));
    }
    if (soundcloudEnabled && _soundCloudClientId == null) {
      unawaited(_ensureSoundCloudClientId().catchError((_) => null));
    }
  }

  /// True when any external search source (SoundCloud or Bilibili) is enabled.
  static bool get hasExternalSearchSources =>
      soundcloudEnabled || bilibiliEnabled;

  /// True when [id] belongs to an external (non-YouTube) source registered here.
  static bool isExternalId(String id) => id.startsWith('ext_');

  /// True when [url] points to an HLS playlist rather than a direct byte stream.
  static bool isHlsUrl(String url) {
    final lower = url.toLowerCase();
    return lower.contains('.m3u8') || lower.contains('/hls');
  }

  /// True when [id] belongs to a source that can provide a video stream
  /// (YouTube and Bilibili). SoundCloud, Bandcamp, Direct Audio, and bridged
  /// tracks are audio-only.
  static bool supportsVideo(String id) {
    final clean = id.startsWith('stream_') ? id.substring(7) : id;
    if (clean.startsWith('ext_bili_')) return true;
    if (clean.startsWith('ext_')) {
      final entry = lookup(clean);
      return entry?.kind == ExternalSourceKind.bilibili;
    }
    return true;
  }

  /// Human-readable source label for a stream or song [id] (e.g. "YouTube",
  /// "SoundCloud", "Bilibili", "Bandcamp", "Direct Audio").
  static String sourceLabelForId(String id) {
    final clean = id.startsWith('stream_') ? id.substring(7) : id;
    final registered = lookup(clean);
    if (registered != null) return registered.kind.label;
    if (clean.startsWith('ext_bili_')) return ExternalSourceKind.bilibili.label;
    if (clean.startsWith('ext_sc_')) return ExternalSourceKind.soundcloud.label;
    if (clean.startsWith('ext_bc_')) return ExternalSourceKind.bandcamp.label;
    if (clean.startsWith('ext_url_')) {
      return ExternalSourceKind.directAudio.label;
    }
    if (clean.startsWith('ext_sp_')) {
      return ExternalSourceKind.spotifyBridge.label;
    }
    return 'YouTube';
  }

  /// Generates a stable, filesystem-safe cache key for [kind] + [url].
  static String makeId(ExternalSourceKind kind, String url) {
    final digest = crypto.sha1.convert(utf8.encode(url)).toString();
    return 'ext_${kind.prefix}_${digest.substring(0, 12)}';
  }

  /// Registers [url] under its deterministic cache ID and returns the entry.
  static ExternalSourceEntry register({
    required ExternalSourceKind kind,
    required String url,
    bool isDirectStream = false,
    Map<String, String> headers = const {},
    String? transcodingUrl,
    String? trackAuthorization,
  }) {
    final id = makeId(kind, url);
    final effectiveHeaders = <String, String>{
      if (kind == ExternalSourceKind.bilibili)
        'Referer': 'https://www.bilibili.com/',
      ...headers,
    };
    final entry = ExternalSourceEntry(
      id: id,
      url: url,
      kind: kind,
      isDirectStream: isDirectStream,
      headers: Map.unmodifiable(effectiveHeaders),
      transcodingUrl: transcodingUrl,
      trackAuthorization: trackAuthorization,
    );
    final prev = _registry.remove(id);
    _registry[id] = entry;
    while (_registry.length > _maxRegistryEntries) {
      _registry.remove(_registry.keys.first);
    }
    final unchanged = prev != null &&
        prev.url == entry.url &&
        prev.kind == entry.kind &&
        prev.isDirectStream == entry.isDirectStream &&
        prev.transcodingUrl == entry.transcodingUrl &&
        prev.trackAuthorization == entry.trackAuthorization &&
        mapEquals(prev.headers, entry.headers);
    if (!unchanged) {
      _schedulePersistRegistry();
    }
    return entry;
  }

  /// Self-heals a legacy external track ID (saved in History/Favorites before
  /// registry persistence existed) by querying its source by title/artist and
  /// re-registering the closest matching URL under [videoId].
  static Future<ExternalSourceEntry?> recoverMissingEntry(
    String videoId, {
    required String title,
    String? artist,
  }) async {
    final cleanId = videoId.startsWith('stream_') ? videoId.substring(7) : videoId;
    final existing = lookup(cleanId);
    if (existing != null) return existing;
    final ExternalSourceKind? kind = cleanId.startsWith('ext_bili_')
        ? ExternalSourceKind.bilibili
        : cleanId.startsWith('ext_sc_')
        ? ExternalSourceKind.soundcloud
        : null;
    if (kind == null) return null;
    final query = (artist != null &&
            artist.isNotEmpty &&
            !title.toLowerCase().contains(artist.toLowerCase()))
        ? '$title $artist'
        : title;
    final trimmed = query.trim();
    if (trimmed.isEmpty) return null;
    try {
      final candidates = kind == ExternalSourceKind.bilibili
          ? await _searchBilibiliApi(trimmed, limit: 5)
          : await _searchSoundCloudFastOrYtDlp(trimmed, limit: 5);
      if (candidates.isEmpty) return null;
      // Prefer exact ID match if found, otherwise closest title/artist match.
      final exact = candidates.where((c) => c.videoId == cleanId).firstOrNull;
      final chosen = exact ??
          pickBestBridgeMatch(
            BridgedTrackMetadata(title: title, artist: artist ?? ''),
            candidates,
          ) ??
          candidates.first;
      final matched = lookup(chosen.videoId);
      if (matched == null) return null;
      final aliased = ExternalSourceEntry(
        id: cleanId,
        url: matched.url,
        kind: matched.kind,
        isDirectStream: matched.isDirectStream,
        headers: matched.headers,
        transcodingUrl: matched.transcodingUrl,
        trackAuthorization: matched.trackAuthorization,
      );
      _registry.remove(cleanId);
      _registry[cleanId] = aliased;
      _schedulePersistRegistry();
      DebugLog.write('[external] recovered missing entry $cleanId -> ${aliased.url}');
      return aliased;
    } catch (e) {
      DebugLog.write('[external] recovery failed for $cleanId: $e');
      return null;
    }
  }

  /// Downloaders name files with provider-specific IDs, while playlists use
  /// the registered ID. Only an exact URL match can link the two safely.
  static String? registeredIdForUrl(String url) {
    for (final entry in _registry.values) {
      if (entry.url == url) return entry.id;
    }
    return null;
  }

  /// Looks up a previously registered external source by its cache/song ID.
  static ExternalSourceEntry? lookup(String id) {
    final clean = id.startsWith('stream_') ? id.substring(7) : id;
    final entry = _registry.remove(clean);
    if (entry != null) {
      _registry[clean] = entry;
    }
    return entry;
  }

  /// Whether [kind] is currently enabled in Settings.
  static bool isKindEnabled(ExternalSourceKind kind) => switch (kind) {
    ExternalSourceKind.bilibili => bilibiliEnabled,
    ExternalSourceKind.soundcloud => soundcloudEnabled,
    ExternalSourceKind.bandcamp => bandcampEnabled,
    ExternalSourceKind.directAudio => directAudioEnabled,
    ExternalSourceKind.spotifyBridge => spotifyBridgeEnabled,
  };

  static const Set<String> _directAudioExts = {
    '.mp3',
    '.flac',
    '.m4a',
    '.aac',
    '.ogg',
    '.opus',
    '.wav',
    '.m3u8',
    '.pls',
    '.aacp',
  };

  static const Set<String> _liveStreamExts = {'.m3u8', '.pls', '.aacp'};

  /// Detects a supported non-default URL (Bilibili, SoundCloud, Bandcamp,
  /// Direct Audio/Radio, or Spotify/Apple Music metadata bridge).
  static ({ExternalSourceKind kind, Uri uri})? detectUrl(String input) {
    final trimmed = input.trim();
    if (trimmed.isEmpty || RegExp(r'\s').hasMatch(trimmed)) return null;
    var candidate = trimmed;
    final lower = candidate.toLowerCase();
    if (!lower.startsWith('http://') && !lower.startsWith('https://')) {
      if (lower.startsWith('bilibili.com/') ||
          lower.startsWith('www.bilibili.com/') ||
          lower.startsWith('m.bilibili.com/') ||
          lower.startsWith('b23.tv/') ||
          lower.startsWith('soundcloud.com/') ||
          lower.startsWith('www.soundcloud.com/') ||
          lower.startsWith('m.soundcloud.com/') ||
          lower.startsWith('on.soundcloud.com/') ||
          lower.startsWith('open.spotify.com/') ||
          lower.startsWith('music.apple.com/') ||
          lower.contains('.bandcamp.com/')) {
        candidate = 'https://$candidate';
      } else {
        return null;
      }
    }
    final uri = Uri.tryParse(candidate);
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty) {
      return null;
    }
    final host = uri.host.toLowerCase();

    if (host == 'bilibili.com' ||
        host.endsWith('.bilibili.com') ||
        host == 'b23.tv') {
      return (kind: ExternalSourceKind.bilibili, uri: uri);
    }
    if (host == 'soundcloud.com' || host.endsWith('.soundcloud.com')) {
      return (kind: ExternalSourceKind.soundcloud, uri: uri);
    }
    if (host == 'bandcamp.com' || host.endsWith('.bandcamp.com')) {
      return (kind: ExternalSourceKind.bandcamp, uri: uri);
    }
    if (host == 'open.spotify.com' || host == 'music.apple.com') {
      return (kind: ExternalSourceKind.spotifyBridge, uri: uri);
    }

    final lowerPath = uri.path.toLowerCase();
    for (final ext in _directAudioExts) {
      if (lowerPath.endsWith(ext)) {
        return (kind: ExternalSourceKind.directAudio, uri: uri);
      }
    }
    return null;
  }

  /// Resolves a pasted external URL into playable [YouTubeSearchResult] items.
  /// Returns `null` if [query] is not a supported external URL (or its source
  /// toggle is disabled in Settings).
  static Future<List<YouTubeSearchResult>?> resolveExternalUrl(
    String query, {
    bool throwOnError = false,
  }) async {
    final detected = detectUrl(query);
    if (detected == null || !isKindEnabled(detected.kind)) return null;

    switch (detected.kind) {
      case ExternalSourceKind.directAudio:
        return [_buildDirectAudioResult(detected.uri)];
      case ExternalSourceKind.spotifyBridge:
        return _resolveMetadataBridge(detected.uri, throwOnError: throwOnError);
      case ExternalSourceKind.bilibili:
      case ExternalSourceKind.soundcloud:
      case ExternalSourceKind.bandcamp:
        return _lookupViaYtDlp(
          detected.uri.toString(),
          detected.kind,
          throwOnError: throwOnError,
        );
    }
  }

  static YouTubeSearchResult _buildDirectAudioResult(Uri uri) {
    final url = uri.toString();
    final lowerPath = uri.path.toLowerCase();
    final isLive = _liveStreamExts.any(lowerPath.endsWith);
    final entry = register(
      kind: ExternalSourceKind.directAudio,
      url: url,
      isDirectStream: true,
    );
    var title = uri.pathSegments.isNotEmpty
        ? Uri.decodeComponent(uri.pathSegments.last)
        : uri.host;
    for (final ext in _directAudioExts) {
      if (title.toLowerCase().endsWith(ext)) {
        title = title.substring(0, title.length - ext.length);
        break;
      }
    }
    title = title.replaceAll(RegExp(r'[_-]+'), ' ').trim();
    if (title.isEmpty) title = uri.host;
    return YouTubeSearchResult(
      videoId: entry.id,
      title: title,
      author: uri.host,
      isLive: isLive,
      sourceUrl: url,
      sourceLabel: ExternalSourceKind.directAudio.label,
    );
  }

  static Future<List<YouTubeSearchResult>> _lookupViaYtDlp(
    String url,
    ExternalSourceKind kind, {
    bool throwOnError = false,
  }) async {
    try {
      final items = await _runYtDlpDumpJson([
        '--dump-json',
        '--flat-playlist',
        '--no-warnings',
        '--socket-timeout',
        '10',
        '--playlist-end',
        '25',
        url,
      ]);
      if (items.isEmpty) {
        // Fallback single direct entry (for Android or when yt-dlp metadata
        // lookup returns empty) so the pasted URL can still be played/saved.
        final entry = register(kind: kind, url: url);
        return [
          YouTubeSearchResult(
            videoId: entry.id,
            title: _fallbackTitleFromUrl(url, kind),
            author: kind.label,
            sourceUrl: url,
            sourceLabel: kind.label,
          ),
        ];
      }
      return _parseYtDlpEntries(items, kind, fallbackUrl: url);
    } catch (e) {
      DebugLog.write('[external] ${kind.label} lookup failed for $url: $e');
      if (throwOnError) rethrow;
      final entry = register(kind: kind, url: url);
      return [
        YouTubeSearchResult(
          videoId: entry.id,
          title: _fallbackTitleFromUrl(url, kind),
          author: kind.label,
          sourceUrl: url,
          sourceLabel: kind.label,
        ),
      ];
    }
  }

  /// Searches enabled external discovery sources (SoundCloud and/or Bilibili)
  /// concurrently via `yt-dlp`. Never throws; returns empty on timeout/offline.
  static Future<List<YouTubeSearchResult>> searchEnabledSources(
    String query, {
    int perSourceLimit = 5,
  }) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty || !hasExternalSearchSources) return const [];
    final futures = <Future<List<YouTubeSearchResult>>>[];
    if (soundcloudEnabled) {
      futures.add(
        _searchSoundCloudFastOrYtDlp(trimmed, limit: perSourceLimit),
      );
    }
    if (bilibiliEnabled) {
      futures.add(
        _searchBilibiliApi(trimmed, limit: perSourceLimit),
      );
    }
    final lists = await Future.wait(futures);
    final merged = <YouTubeSearchResult>[];
    final maxLen = lists.fold<int>(
      0,
      (prev, l) => l.length > prev ? l.length : prev,
    );
    for (var i = 0; i < maxLen; i++) {
      for (final list in lists) {
        if (i < list.length) merged.add(list[i]);
      }
    }
    return merged;
  }

  static Future<List<YouTubeSearchResult>> _searchSource(
    ExternalSourceKind kind,
    String searchSpec,
  ) async {
    final cacheKey = '${kind.prefix}:${searchSpec.toLowerCase()}';
    final cached = _searchCache[cacheKey];
    if (cached != null &&
        DateTime.now().difference(cached.storedAt) < _searchCacheTtl) {
      return cached.items;
    }
    try {
      final items = await _runYtDlpDumpJson([
        '--dump-json',
        '--flat-playlist',
        '--no-warnings',
        '--ignore-config',
        '--no-cache-dir',
        '--socket-timeout',
        '5',
        searchSpec,
      ], timeout: const Duration(seconds: 8));
      final parsed = _parseYtDlpEntries(items, kind);
      _searchCache.remove(cacheKey);
      _searchCache[cacheKey] = (storedAt: DateTime.now(), items: parsed);
      while (_searchCache.length > _maxSearchCacheEntries) {
        _searchCache.remove(_searchCache.keys.first);
      }
      return parsed;
    } catch (e) {
      DebugLog.write('[external] ${kind.label} search failed: $e');
      return const [];
    }
  }

  static Future<List<YouTubeSearchResult>> _searchSoundCloudFastOrYtDlp(
    String query, {
    int limit = 5,
  }) async {
    final cacheKey = 'sc:${query.toLowerCase()}:$limit';
    final cached = _searchCache[cacheKey];
    if (cached != null &&
        DateTime.now().difference(cached.storedAt) < _searchCacheTtl) {
      return cached.items;
    }
    if (debugRunYtDlpJson == null) {
      final fast = await _searchSoundCloudApi(query, limit: limit);
      if (fast.isNotEmpty) {
        _searchCache.remove(cacheKey);
        _searchCache[cacheKey] = (storedAt: DateTime.now(), items: fast);
        while (_searchCache.length > _maxSearchCacheEntries) {
          _searchCache.remove(_searchCache.keys.first);
        }
        return fast;
      }
    }
    return _searchSource(
      ExternalSourceKind.soundcloud,
      'scsearch$limit:$query',
    );
  }

  static void _persistToken(String key, String tsKey, String value) {
    final prefs = _prefs;
    if (prefs == null) return;
    unawaited(prefs.setString(key, value));
    unawaited(prefs.setInt(tsKey, DateTime.now().millisecondsSinceEpoch));
  }

  static void _invalidateSoundCloudClientId() {
    _soundCloudClientId = null;
    final prefs = _prefs;
    if (prefs != null) {
      unawaited(prefs.remove(_scClientIdPrefsKey));
      unawaited(prefs.remove(_scClientIdTsPrefsKey));
    }
  }

  static void _invalidateBilibiliCookie() {
    _bilibiliCookie = null;
    final prefs = _prefs;
    if (prefs != null) {
      unawaited(prefs.remove(_biliCookiePrefsKey));
      unawaited(prefs.remove(_biliCookieTsPrefsKey));
    }
  }

  static Future<String?> _ensureSoundCloudClientId() {
    if (_soundCloudClientId != null) {
      return Future.value(_soundCloudClientId);
    }
    if (debugFetchText != null) return Future.value(null);
    return _soundCloudClientIdFuture ??= _fetchSoundCloudClientId()
        .whenComplete(() => _soundCloudClientIdFuture = null);
  }

  static Future<String?> _fetchSoundCloudClientId() async {
    try {
      final html = await _fetchText(Uri.parse('https://soundcloud.com/'));
      if (html == null || html.isEmpty) return null;
      final matches = RegExp(
        r'https://a-v2\.sndcdn\.com/assets/[^"]+\.js',
      ).allMatches(html).toList();
      final tail = matches.length > 4
          ? matches.sublist(matches.length - 4)
          : matches;
      final jsBodies = await Future.wait([
        for (final m in tail.reversed)
          if (m.group(0) != null)
            _fetchText(Uri.parse(m.group(0)!))
                .timeout(const Duration(seconds: 5), onTimeout: () => null),
      ]);
      final cidRe = RegExp(r'client_id\s*:\s*"([a-zA-Z0-9]{20,40})"');
      for (final js in jsBodies) {
        if (js == null) continue;
        final cidMatch = cidRe.firstMatch(js);
        if (cidMatch != null) {
          final cid = cidMatch.group(1)!;
          _soundCloudClientId = cid;
          _persistToken(_scClientIdPrefsKey, _scClientIdTsPrefsKey, cid);
          return cid;
        }
      }
    } catch (e) {
      DebugLog.write('[external] SoundCloud client_id lookup failed: $e');
    }
    return null;
  }

  static Future<List<YouTubeSearchResult>> _searchSoundCloudApi(
    String query, {
    int limit = 5,
  }) async {
    try {
      for (var attempt = 0; attempt < 2; attempt++) {
        final clientId = await _ensureSoundCloudClientId();
        if (clientId == null || clientId.isEmpty) return const [];
        final uri = Uri.https('api-v2.soundcloud.com', '/search/tracks', {
          'q': query,
          'client_id': clientId,
          'limit': '${limit.clamp(1, 20)}',
        });
        final resp = await _fetchTextWithStatus(uri);
        if ((resp.status == 401 || resp.status == 403) && attempt == 0) {
          _invalidateSoundCloudClientId();
          continue;
        }
        final body = resp.body;
        if (body == null || body.isEmpty) return const [];
        return parseSoundCloudSearchJson(body, limit: limit);
      }
      return const [];
    } catch (e) {
      DebugLog.write('[external] SoundCloud API search failed: $e');
      return const [];
    }
  }

  /// Parses SoundCloud v2 `/search/tracks` JSON into registered search results,
  /// retaining each track's transcoding URL and auth token for 1-request playback.
  @visibleForTesting
  static List<YouTubeSearchResult> parseSoundCloudSearchJson(
    String jsonText, {
    int limit = 5,
  }) {
    try {
      final decoded = jsonDecode(jsonText);
      if (decoded is! Map) return const [];
      final list = decoded['collection'];
      if (list is! List) return const [];
      final out = <YouTubeSearchResult>[];
      for (final raw in list) {
        if (out.length >= limit) break;
        if (raw is! Map) continue;
        final url = (raw['permalink_url'] as String?)?.trim() ?? '';
        final title = (raw['title'] as String?)?.trim() ?? '';
        if (url.isEmpty || title.isEmpty) continue;
        final user = raw['user'];
        final author = user is Map
            ? ((user['username'] as String?)?.trim() ?? 'SoundCloud')
            : 'SoundCloud';
        final durMs = raw['duration'];
        final duration = durMs is num && durMs > 0
            ? Duration(milliseconds: durMs.round())
            : null;
        var thumb = (raw['artwork_url'] as String?)?.trim();
        if ((thumb == null || thumb.isEmpty) && user is Map) {
          thumb = (user['avatar_url'] as String?)?.trim();
        }
        if (thumb != null && thumb.contains('-large.')) {
          thumb = thumb.replaceAll('-large.', '-t500x500.');
        }
        final transcodingUrl = _pickSoundCloudTranscodingUrl(raw['media']);
        final trackAuth = (raw['track_authorization'] as String?)?.trim();
        final entry = register(
          kind: ExternalSourceKind.soundcloud,
          url: url,
          transcodingUrl: transcodingUrl,
          trackAuthorization: trackAuth,
        );
        out.add(
          YouTubeSearchResult(
            videoId: entry.id,
            title: title,
            author: author.isEmpty ? 'SoundCloud' : author,
            duration: duration,
            thumbnailUrl: thumb,
            sourceUrl: url,
            sourceLabel: ExternalSourceKind.soundcloud.label,
          ),
        );
      }
      return out;
    } catch (_) {
      return const [];
    }
  }

  static String? _pickSoundCloudTranscodingUrl(Object? media) {
    if (media is! Map) return null;
    final transcodings = media['transcodings'];
    if (transcodings is! List || transcodings.isEmpty) return null;
    String? mp4HlsUrl;
    var bestMp4Kbps = -1;
    String? otherHlsUrl;
    String? anyUrl;
    for (final t in transcodings) {
      if (t is! Map) continue;
      final url = (t['url'] as String?)?.trim();
      if (url == null || url.isEmpty) continue;
      anyUrl ??= url;
      final format = t['format'];
      final proto = format is Map ? format['protocol'] as String? : null;
      if (proto == 'progressive') return url;
      if (proto == 'hls') {
        final mime = (format is Map ? format['mime_type'] as String? : null)
                ?.toLowerCase() ??
            '';
        if (mime.contains('audio/mp4')) {
          final preset = (t['preset'] as String?)?.toLowerCase() ?? '';
          final m = RegExp(r'(\d+)k').firstMatch(preset);
          final kbps = m != null ? (int.tryParse(m.group(1)!) ?? 0) : 0;
          if (mp4HlsUrl == null || kbps > bestMp4Kbps) {
            mp4HlsUrl = url;
            bestMp4Kbps = kbps;
          }
        } else if (!mime.contains('audio/mpegurl')) {
          otherHlsUrl ??= url;
        }
      }
    }
    return mp4HlsUrl ?? otherHlsUrl ?? anyUrl;
  }

  /// Fast pure-Dart audio stream resolver for Bilibili and SoundCloud tracks.
  /// Returns a direct playable stream URL + headers + optional fallback mirrors
  /// in ~400-900ms (zero yt-dlp cold start, works on Windows and Android).
  /// Returns null on any failure so callers fall through cleanly to `yt-dlp`.
  static Future<
    ({
      String url,
      String ext,
      Map<String, String> headers,
      List<String> fallbackUrls,
    })?
  >
  resolveFastStream(String videoId) async {
    final entry = lookup(videoId);
    if (entry == null || entry.isDirectStream) return null;
    switch (entry.kind) {
      case ExternalSourceKind.bilibili:
        return _resolveBilibiliFastStream(entry);
      case ExternalSourceKind.soundcloud:
        return _resolveSoundCloudFastStream(entry);
      case ExternalSourceKind.bandcamp:
      case ExternalSourceKind.directAudio:
      case ExternalSourceKind.spotifyBridge:
        return null;
    }
  }

  static final RegExp _bvidPattern = RegExp(r'(BV[0-9A-Za-z]{10})');

  static Future<
    ({
      List<String> audioUrls,
      List<InnerTubeVideoLink> videos,
      DateTime fetchedAt,
    })?
  >
  _fetchBilibiliPlayInfo(String bvid) async {
    final cached = _biliPlayInfoCache.remove(bvid);
    if (cached != null &&
        DateTime.now().difference(cached.fetchedAt) < _biliPlayInfoTtl) {
      _biliPlayInfoCache[bvid] = cached;
      return cached;
    }

    for (var attempt = 0; attempt < 2; attempt++) {
      final cookie = await _ensureBilibiliCookie();
      final reqHeaders = {
        'Referer': 'https://www.bilibili.com/',
        if (cookie != null && cookie.isNotEmpty) 'Cookie': cookie,
      };
      var cid = _biliCidCache[bvid];
      if (cid == null) {
        final pageResp = await _fetchTextWithStatus(
          Uri.https('api.bilibili.com', '/x/player/pagelist', {'bvid': bvid}),
          headers: reqHeaders,
        );
        if (pageResp.status == 412 && attempt == 0) {
          _invalidateBilibiliCookie();
          continue;
        }
        final pageText = pageResp.body;
        if (pageText == null) return null;
        final pageJson = jsonDecode(pageText);
        if (pageJson is Map) {
          final code = pageJson['code'];
          if ((code == -412 || code == -352) && attempt == 0) {
            _invalidateBilibiliCookie();
            continue;
          }
        }
        final pages = pageJson is Map ? pageJson['data'] : null;
        if (pages is! List || pages.isEmpty || pages.first is! Map) return null;
        final rawCid = (pages.first as Map)['cid'];
        cid = rawCid is num ? rawCid.toInt() : int.tryParse('$rawCid');
        if (cid == null) return null;
        _biliCidCache.remove(bvid);
        _biliCidCache[bvid] = cid;
        while (_biliCidCache.length > _maxBiliCidEntries) {
          _biliCidCache.remove(_biliCidCache.keys.first);
        }
      }

      final playResp = await _fetchTextWithStatus(
        Uri.https('api.bilibili.com', '/x/player/playurl', {
          'bvid': bvid,
          'cid': '$cid',
          'fnval': '16',
          'qn': '80',
          'fourk': '0',
          'try_look': '1',
        }),
        headers: reqHeaders,
      );
      if (playResp.status == 412 && attempt == 0) {
        _invalidateBilibiliCookie();
        continue;
      }
      final playText = playResp.body;
      if (playText == null) return null;
      final decoded = jsonDecode(playText);
      if (decoded is Map) {
        final code = decoded['code'];
        if ((code == -412 || code == -352) && attempt == 0) {
          _invalidateBilibiliCookie();
          continue;
        }
      }
      final audioUrls = parseBilibiliAudioMirrors(playText);
      final videos = parseBilibiliPlayUrlVideoJson(playText, maxHeight: 1080);
      if (audioUrls.isEmpty && videos.isEmpty) {
        return null;
      }
      final info = (
        audioUrls: audioUrls,
        videos: videos,
        fetchedAt: DateTime.now(),
      );
      _biliPlayInfoCache.remove(bvid);
      _biliPlayInfoCache[bvid] = info;
      while (_biliPlayInfoCache.length > _maxBiliPlayInfoEntries) {
        _biliPlayInfoCache.remove(_biliPlayInfoCache.keys.first);
      }
      return info;
    }
    return null;
  }

  static Future<
    ({
      String url,
      String ext,
      Map<String, String> headers,
      List<String> fallbackUrls,
    })?
  >
  _resolveBilibiliFastStream(ExternalSourceEntry entry) async {
    final bvid = _bvidPattern.firstMatch(entry.url)?.group(1);
    if (bvid == null) return null;
    try {
      final info = await _fetchBilibiliPlayInfo(bvid);
      final audioUrls = info?.audioUrls ?? const [];
      if (audioUrls.isEmpty) return null;
      return (
        url: audioUrls.first,
        ext: 'm4a',
        headers: _bilibiliMediaHeaders,
        fallbackUrls: audioUrls.length > 1
            ? audioUrls.sublist(1)
            : const <String>[],
      );
    } catch (e) {
      DebugLog.write('[external] Bilibili fast stream failed for $bvid: $e');
      return null;
    }
  }

  /// Fast pure-Dart video ladder resolver for Bilibili tracks (reuses cached
  /// `playurl` data when audio already resolved, so toggling Video is 0 ms).
  static Future<({List<InnerTubeVideoLink> ladder, Map<String, String> headers})?>
  resolveFastVideoLinks(String videoId, {int maxHeight = 720}) async {
    final entry = lookup(videoId);
    if (entry == null || entry.kind != ExternalSourceKind.bilibili) return null;
    final bvid = _bvidPattern.firstMatch(entry.url)?.group(1);
    if (bvid == null) return null;
    try {
      final info = await _fetchBilibiliPlayInfo(bvid);
      if (info == null || info.videos.isEmpty) return null;
      var filtered = [
        for (final v in info.videos)
          if (v.height <= maxHeight) v,
      ];
      if (filtered.isEmpty) {
        // If all streams exceed maxHeight (e.g. 1080p-only source under 720p cap),
        // fall back to the lowest available rung instead of failing.
        filtered = [info.videos.last];
      }
      return (ladder: filtered, headers: _bilibiliMediaHeaders);
    } catch (e) {
      DebugLog.write('[external] Bilibili video lookup failed for $bvid: $e');
      return null;
    }
  }

  /// Orders Bilibili CDN mirrors so global Akamai nodes (`akamaized.net`,
  /// `mirrorakam`) are tried first, followed by backup mirrors without duplicates.
  static List<String> _orderBilibiliMirrors(String? baseUrl, Object? backupUrl) {
    final raw = <String>[];
    if (baseUrl != null && baseUrl.trim().isNotEmpty) {
      raw.add(baseUrl.trim());
    }
    if (backupUrl is List) {
      for (final item in backupUrl) {
        if (item is String && item.trim().isNotEmpty) {
          raw.add(item.trim());
        }
      }
    }
    final seen = <String>{};
    final akamai = <String>[];
    final others = <String>[];
    for (final url in raw) {
      if (!seen.add(url)) continue;
      final lower = url.toLowerCase();
      if (lower.contains('akamaized.net') || lower.contains('mirrorakam')) {
        akamai.add(url);
      } else {
        others.add(url);
      }
    }
    return [...akamai, ...others];
  }

  /// Extracts a tallest-first DASH video ladder from Bilibili's `playurl` JSON,
  /// preferring H.264/AVC (`codecid == 7` or `avc`) and Akamai mirrors at each
  /// height for hardware decoding and low international latency.
  @visibleForTesting
  static List<InnerTubeVideoLink> parseBilibiliPlayUrlVideoJson(
    String jsonText, {
    int maxHeight = 720,
  }) {
    try {
      final decoded = jsonDecode(jsonText);
      if (decoded is! Map) return const [];
      final data = decoded['data'];
      if (data is! Map) return const [];
      final dash = data['dash'];
      if (dash is! Map) return const [];
      final videos = dash['video'];
      if (videos is! List || videos.isEmpty) return const [];

      final byHeight = <int, InnerTubeVideoLink>{};
      final isAvcByHeight = <int, bool>{};
      final allByHeight = <int, InnerTubeVideoLink>{};
      final allIsAvc = <int, bool>{};

      for (final v in videos) {
        if (v is! Map) continue;
        final mirrors = _orderBilibiliMirrors(
          (v['baseUrl'] as String?) ?? (v['base_url'] as String?),
          v['backupUrl'] ?? v['backup_url'],
        );
        final height = (v['height'] as num?)?.toInt() ?? 0;
        if (mirrors.isEmpty || height <= 0) continue;
        final url = mirrors.first;
        final codecid = (v['codecid'] as num?)?.toInt();
        final codecs = (v['codecs'] as String?)?.toLowerCase() ?? '';
        final isAvc = codecid == 7 || codecs.startsWith('avc');

        if (!allByHeight.containsKey(height) ||
            (isAvc && allIsAvc[height] != true)) {
          allByHeight[height] = InnerTubeVideoLink(url: url, height: height);
          allIsAvc[height] = isAvc;
        }
        if (height <= maxHeight) {
          if (!byHeight.containsKey(height) ||
              (isAvc && isAvcByHeight[height] != true)) {
            byHeight[height] = InnerTubeVideoLink(url: url, height: height);
            isAvcByHeight[height] = isAvc;
          }
        }
      }
      if (byHeight.isEmpty && allByHeight.isNotEmpty) {
        final sortedAll = allByHeight.values.toList()
          ..sort((a, b) => b.height - a.height);
        return [sortedAll.last];
      }
      return byHeight.values.toList()..sort((a, b) => b.height - a.height);
    } catch (_) {
      return const [];
    }
  }

  /// Extracts ordered mirror URLs for the best compact audio stream (`<= 220`
  /// kbps preferred, avoiding oversized Hi-Res/FLAC streams on long mixes) from
  /// Bilibili's `playurl` JSON.
  @visibleForTesting
  static List<String> parseBilibiliAudioMirrors(String jsonText) {
    try {
      final decoded = jsonDecode(jsonText);
      if (decoded is! Map) return const [];
      final data = decoded['data'];
      if (data is! Map) return const [];
      final dash = data['dash'];
      if (dash is! Map) return const [];
      final audios = dash['audio'];
      if (audios is! List || audios.isEmpty) return const [];

      List<String>? bestCompact;
      var bestCompactBw = -1;
      List<String>? bestAny;
      var bestAnyBw = -1;

      for (final a in audios) {
        if (a is! Map) continue;
        final mirrors = _orderBilibiliMirrors(
          (a['baseUrl'] as String?) ?? (a['base_url'] as String?),
          a['backupUrl'] ?? a['backup_url'],
        );
        if (mirrors.isEmpty) continue;
        final bw = (a['bandwidth'] as num?)?.toInt() ?? 0;
        if (bw <= 220000 && bw > bestCompactBw) {
          bestCompactBw = bw;
          bestCompact = mirrors;
        }
        if (bw > bestAnyBw) {
          bestAnyBw = bw;
          bestAny = mirrors;
        }
      }
      return bestCompact ?? bestAny ?? const [];
    } catch (_) {
      return const [];
    }
  }

  /// Extracts the highest-bitrate compact audio `baseUrl` from Bilibili's
  /// `playurl` JSON.
  @visibleForTesting
  static String? parseBilibiliPlayUrlJson(String jsonText) {
    final mirrors = parseBilibiliAudioMirrors(jsonText);
    return mirrors.isEmpty ? null : mirrors.first;
  }

  static Future<
    ({
      String url,
      String ext,
      Map<String, String> headers,
      List<String> fallbackUrls,
    })?
  >
  _resolveSoundCloudFastStream(ExternalSourceEntry entry) async {
    try {
      for (var attempt = 0; attempt < 2; attempt++) {
        final clientId = await _ensureSoundCloudClientId();
        if (clientId == null || clientId.isEmpty) return null;
        var transUrl = entry.transcodingUrl;
        var trackAuth = entry.trackAuthorization;
        if (transUrl == null || transUrl.isEmpty) {
          final resolvedResp = await _fetchTextWithStatus(
            Uri.https('api-v2.soundcloud.com', '/resolve', {
              'url': entry.url,
              'client_id': clientId,
            }),
          );
          if ((resolvedResp.status == 401 || resolvedResp.status == 403) &&
              attempt == 0) {
            _invalidateSoundCloudClientId();
            continue;
          }
          final resolved = resolvedResp.body;
          if (resolved == null) return null;
          final map = jsonDecode(resolved);
          if (map is! Map) return null;
          transUrl = _pickSoundCloudTranscodingUrl(map['media']);
          trackAuth = (map['track_authorization'] as String?)?.trim();
        }
        if (transUrl == null || transUrl.isEmpty) return null;
        final transUri = Uri.parse(transUrl);
        final queryParams = <String, String>{
          ...transUri.queryParameters,
          'client_id': clientId,
          if (trackAuth != null && trackAuth.isNotEmpty)
            'track_authorization': trackAuth,
        };
        final streamResp = await _fetchTextWithStatus(
          transUri.replace(queryParameters: queryParams),
        );
        if ((streamResp.status == 401 || streamResp.status == 403) &&
            attempt == 0) {
          _invalidateSoundCloudClientId();
          continue;
        }
        final streamText = streamResp.body;
        if (streamText == null) return null;
        final streamJson = jsonDecode(streamText);
        final streamUrl = streamJson is Map
            ? (streamJson['url'] as String?)?.trim()
            : null;
        if (streamUrl == null || streamUrl.isEmpty) return null;
        return (
          url: streamUrl,
          ext: streamUrl.contains('.mp3') ? 'mp3' : 'm4a',
          headers: const {
            'User-Agent':
                'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36',
          },
          fallbackUrls: const <String>[],
        );
      }
      return null;
    } catch (e) {
      DebugLog.write('[external] SoundCloud fast stream failed: $e');
      return null;
    }
  }

  static const int _maxFastRamBytes = 24 * 1024 * 1024;
  static const int _readyBytes = 160 * 1024;
  static const int _firstRangeBytes = 1024 * 1024;
  static const int _nextRangeBytes = 2 * 1024 * 1024;

  static final RegExp _contentRangeTotal = RegExp(r'bytes\s+\d+-\d+/(\d+)');

  /// Parses total byte length from an HTTP `Content-Range` header.
  @visibleForTesting
  static int? parseContentRangeTotal(String? header) {
    if (header == null || header.isEmpty) return null;
    final m = _contentRangeTotal.firstMatch(header);
    return m == null ? null : int.tryParse(m.group(1)!);
  }

  /// Parses an HLS VOD fMP4 playlist (`#EXT-X-MAP:URI="..."` + segment URIs).
  @visibleForTesting
  static ({String? initUrl, List<String> segmentUrls, Duration? duration})
  parseHlsVodSegments(
    String m3u8Text,
    Uri baseUri,
  ) {
    String? initUrl;
    final segments = <String>[];
    double? segmentSeconds;
    double totalSeconds = 0;
    var allTimed = true;
    final mapRe = RegExp(r'#EXT-X-MAP:[^\r\n]*URI="([^"]+)"');
    for (final rawLine in LineSplitter.split(m3u8Text)) {
      final line = rawLine.trim();
      if (line.isEmpty) continue;
      if (line.startsWith('#')) {
        if (line.startsWith('#EXTINF:')) {
          segmentSeconds = double.tryParse(line.substring(8).split(',').first);
        }
        if (initUrl == null) {
          final m = mapRe.firstMatch(line);
          if (m != null) {
            initUrl = baseUri.resolve(m.group(1)!).toString();
          }
        }
        continue;
      }
      segments.add(baseUri.resolve(line).toString());
      if (segmentSeconds != null && segmentSeconds.isFinite && segmentSeconds > 0) {
        totalSeconds += segmentSeconds;
      } else {
        allTimed = false;
      }
      segmentSeconds = null;
    }
    // A partial sum is just as misleading as the player's buffered duration.
    final ms = totalSeconds * 1000;
    return (
      initUrl: initUrl,
      segmentUrls: segments,
      duration: allTimed && ms.isFinite && ms > 0
          ? Duration(milliseconds: ms.round())
          : null,
    );
  }

  static Future<_HlsManifest?> _fetchHlsManifest(
    String videoId,
    String m3u8Url, {
    Map<String, String> headers = const {},
  }) async {
    final cached = _hlsManifestCache.remove(videoId);
    if (cached != null &&
        DateTime.now().difference(cached.fetchedAt) < _hlsManifestTtl) {
      _hlsManifestCache[videoId] = cached;
      return cached;
    }
    final uri = Uri.parse(m3u8Url);
    final text = await _fetchText(uri, headers: headers);
    if (text == null || text.isEmpty) return null;
    final parsed = parseHlsVodSegments(text, uri);
    if (parsed.initUrl == null ||
        parsed.segmentUrls.isEmpty ||
        parsed.segmentUrls.length > _maxHlsSegments) {
      return null;
    }
    final entry = (
      initUrl: parsed.initUrl!,
      segmentUrls: parsed.segmentUrls,
      duration: parsed.duration,
      fetchedAt: DateTime.now(),
    );
    _hlsManifestCache[videoId] = entry;
    while (_hlsManifestCache.length > _maxHlsManifestEntries) {
      _hlsManifestCache.remove(_hlsManifestCache.keys.first);
    }
    return entry;
  }

  /// Pre-fetches and caches an HLS fMP4 VOD manifest (e.g. on hover) so the
  /// first segment starts downloading immediately on click.
  static Future<void> prefetchHlsManifest(
    String videoId,
    String m3u8Url, {
    Map<String, String> headers = const {},
  }) async {
    try {
      await _fetchHlsManifest(videoId, m3u8Url, headers: headers);
    } catch (_) {}
  }

  static Future<List<int>?> _fetchBinarySegment(
    String url,
    Map<String, String> headers,
    bool Function() isStale,
  ) async {
    if (isStale()) return null;
    final req = await _streamClient
        .getUrl(Uri.parse(url))
        .timeout(const Duration(seconds: 6));
    req.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
    headers.forEach((k, v) => req.headers.set(k, v, preserveHeaderCase: true));
    final resp = await req.close().timeout(const Duration(seconds: 6));
    if (resp.statusCode != 200) {
      await resp.drain<void>();
      return null;
    }
    final builder = BytesBuilder(copy: false);
    await for (final chunk in resp.timeout(const Duration(seconds: 8))) {
      if (isStale()) {
        try {
          req.abort();
        } catch (_) {}
        return null;
      }
      builder.add(chunk);
    }
    return builder.takeBytes();
  }

  /// Streams an fMP4 HLS VOD track (such as SoundCloud `aac_96k` / `aac_160k`)
  /// directly into a [RamAudioBuffer], fetching `init.mp4` and segment 0 in
  /// parallel for ~300ms startup and batching remaining segments 4-wide.
  static Future<({RamAudioBuffer buffer, Future<void> done})?>
  startHlsVodRamStream({
    required String videoId,
    required String m3u8Url,
    required String ext,
    required Map<String, String> headers,
    required bool Function() isStale,
  }) async {
    try {
      final manifest = await _fetchHlsManifest(
        videoId,
        m3u8Url,
        headers: headers,
      );
      if (manifest == null || isStale()) return null;

      final firstPair = await Future.wait([
        _fetchBinarySegment(manifest.initUrl, headers, isStale),
        _fetchBinarySegment(manifest.segmentUrls.first, headers, isStale),
      ]);
      if (isStale()) return null;
      final initBytes = firstPair[0];
      final seg0Bytes = firstPair[1];
      if (initBytes == null ||
          initBytes.isEmpty ||
          seg0Bytes == null ||
          seg0Bytes.isEmpty) {
        return null;
      }

      final buffer = RamAudioBuffer(
        videoId: videoId,
        ext: ext,
        manifestDuration: manifest.duration,
      );
      buffer.append(initBytes);
      buffer.append(seg0Bytes);

      final doneCompleter = Completer<void>();
      void finishDone() {
        if (!doneCompleter.isCompleted) doneCompleter.complete();
      }

      if (manifest.segmentUrls.length == 1) {
        buffer.markComplete();
        finishDone();
        return (buffer: buffer, done: doneCompleter.future);
      }

      unawaited(() async {
        try {
          final segs = manifest.segmentUrls;
          const concurrency = 4;
          final inFlight = <int, Future<List<int>?>>{};
          var nextToStart = 1;

          void scheduleMore() {
            while (nextToStart < segs.length &&
                inFlight.length < concurrency &&
                !isStale()) {
              final idx = nextToStart++;
              final future = _fetchBinarySegment(segs[idx], headers, isStale);
              unawaited(future.then<void>((_) {}, onError: (_) {}));
              inFlight[idx] = future;
            }
          }

          scheduleMore();
          for (var i = 1; i < segs.length; i++) {
            final future = inFlight.remove(i);
            if (future == null || isStale()) {
              buffer.markFailed('cancelled');
              return;
            }
            final bytes = await future;
            if (isStale()) {
              buffer.markFailed('cancelled');
              return;
            }
            if (bytes == null || bytes.isEmpty) {
              buffer.markFailed('segment_failed');
              return;
            }
            if (buffer.length + bytes.length > _effectiveMaxFastRamBytes) {
              buffer.markFailed('too_large');
              return;
            }
            buffer.append(bytes);
            scheduleMore();
          }
          if (isStale()) {
            buffer.markFailed('cancelled');
          } else {
            buffer.markComplete();
          }
        } catch (e) {
          DebugLog.write('[external] HLS VOD stream failed for $videoId: $e');
          buffer.markFailed('$e');
        } finally {
          finishDone();
        }
      }());

      return (buffer: buffer, done: doneCompleter.future);
    } catch (e) {
      DebugLog.write('[external] HLS VOD setup failed for $videoId: $e');
      return null;
    }
  }

  /// Downloads a header-protected or progressive audio stream into RAM (or
  /// into a temporary file on disk in [cacheDir] when larger than 24 MB),
  /// trying [fallbackUrls] automatically on initial 403/5xx errors and returning
  /// as soon as [_readyBytes] (96 KB) or EOF lands.
  static Future<
    ({
      RamAudioBuffer? ramBuffer,
      String? localPath,
      int? expectedLength,
      Future<File?> done,
    })?
  >
  startHeaderedAudioStream({
    required String videoId,
    required String url,
    required String ext,
    required Map<String, String> headers,
    required bool Function() isStale,
    List<String> fallbackUrls = const [],
    Directory? cacheDir,
  }) async {
    final mirrors = <String>[
      url,
      for (final f in fallbackUrls)
        if (f.isNotEmpty && f != url) f,
    ];
    final ready = Completer<
      ({RamAudioBuffer? ramBuffer, String? localPath, int? expectedLength})?
    >();
    final doneCompleter = Completer<File?>();

    void finishDone([File? file]) {
      if (!doneCompleter.isCompleted) doneCompleter.complete(file);
    }

    unawaited(() async {
      RamAudioBuffer? buffer;
      File? tempFile;
      RandomAccessFile? raf;
      var diskWritten = 0;
      try {
        int? total;
        var offset = 0;
        var wholeFile = false;
        var activeUri = Uri.parse(mirrors.first);

        Future<bool> streamRange(
          Uri targetUri,
          int start,
          int end, {
          required bool isFirst,
        }) async {
          if (isStale()) return false;
          final req = await _streamClient
              .getUrl(targetUri)
              .timeout(const Duration(seconds: 6));
          req.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
          req.headers.set(HttpHeaders.rangeHeader, 'bytes=$start-$end');
          headers.forEach(
            (k, v) => req.headers.set(k, v, preserveHeaderCase: true),
          );
          final resp = await req.close().timeout(const Duration(seconds: 6));
          final status = resp.statusCode;
          if (status != 200 && status != 206) {
            await resp.drain<void>();
            if (isFirst) {
              DebugLog.write(
                '[external] Headered stream HTTP $status for $videoId (${targetUri.host})',
              );
            } else if (status == 416) {
              return true;
            }
            return false;
          }
          final rangeTotal = status == 206
              ? parseContentRangeTotal(
                  resp.headers.value(HttpHeaders.contentRangeHeader),
                )
              : (resp.contentLength > 0 ? resp.contentLength : null);
          total ??= rangeTotal;
          final useDisk = total != null && total! > _effectiveMaxFastRamBytes;
          if (useDisk && cacheDir == null) {
            await resp.drain<void>();
            return false;
          }
          if (status == 200) wholeFile = true;

          if (useDisk) {
            if (tempFile == null) {
              tempFile = File(p.join(cacheDir!.path, '$videoId.tmp.$ext'));
              if (await tempFile!.exists()) await tempFile!.delete();
              raf = await tempFile!.open(mode: FileMode.write);
            }
          } else {
            buffer ??= RamAudioBuffer(
              videoId: videoId,
              ext: ext,
              expectedLength: total,
            );
          }

          var receivedInRange = 0;
          final completer = Completer<void>();
          late final StreamSubscription<List<int>> sub;
          Timer? idle;

          void failRange(Object err) {
            idle?.cancel();
            if (!completer.isCompleted) completer.completeError(err);
          }

          void armIdle() {
            idle?.cancel();
            idle = Timer(const Duration(seconds: 8), () {
              failRange(TimeoutException('stream chunk idle timeout'));
            });
          }

          sub = resp.listen(
            (chunk) {
              if (isStale()) {
                idle?.cancel();
                req.abort();
                unawaited(sub.cancel().catchError((_) {}));
                if (!completer.isCompleted) completer.complete();
                return;
              }
              armIdle();
              if (useDisk) {
                raf!.writeFromSync(chunk);
                diskWritten += chunk.length;
                receivedInRange += chunk.length;
                if (!ready.isCompleted && diskWritten >= _readyBytes) {
                  ready.complete((
                    ramBuffer: null,
                    localPath: tempFile!.path,
                    expectedLength: total,
                  ));
                }
              } else {
                if (buffer!.length + chunk.length > _effectiveMaxFastRamBytes) {
                  idle?.cancel();
                  req.abort();
                  unawaited(sub.cancel().catchError((_) {}));
                  failRange(StateError('too_large'));
                  return;
                }
                buffer!.append(chunk);
                receivedInRange += chunk.length;
                if (!ready.isCompleted && buffer!.length >= _readyBytes) {
                  ready.complete((
                    ramBuffer: buffer,
                    localPath: null,
                    expectedLength: total,
                  ));
                }
              }
            },
            onError: (Object e) => failRange(e),
            onDone: () {
              idle?.cancel();
              if (!completer.isCompleted) completer.complete();
            },
            cancelOnError: true,
          );
          armIdle();
          try {
            await completer.future;
          } catch (e) {
            try {
              req.abort();
            } catch (_) {}
            unawaited(sub.cancel().catchError((_) {}));
            rethrow;
          }
          offset += receivedInRange;
          return true;
        }

        var firstOk = false;
        for (final mirror in mirrors) {
          if (isStale()) break;
          final candidate = Uri.parse(mirror);
          try {
            firstOk = await streamRange(
              candidate,
              0,
              _firstRangeBytes - 1,
              isFirst: true,
            );
          } catch (e) {
            DebugLog.write(
              '[external] Mirror ${candidate.host} failed for $videoId: $e',
            );
            firstOk = false;
          }
          if (firstOk &&
              ((buffer != null && buffer!.length > 0) || diskWritten > 0)) {
            activeUri = candidate;
            break;
          }
          // Reset partial state before trying next mirror.
          offset = 0;
          total = null;
          wholeFile = false;
          buffer?.markFailed('mirror_failed');
          buffer = null;
          if (raf != null) {
            try {
              await raf!.close();
            } catch (_) {}
            raf = null;
          }
          if (tempFile != null) {
            try {
              if (await tempFile!.exists()) await tempFile!.delete();
            } catch (_) {}
            tempFile = null;
          }
          diskWritten = 0;
        }

        final hasData =
            (buffer != null && buffer!.length > 0) || diskWritten > 0;
        if (!firstOk || !hasData || isStale()) {
          buffer?.markFailed(isStale() ? 'cancelled' : 'first_range_failed');
          return;
        }

        Future<File?> finalizeDisk() async {
          if (raf != null) {
            await raf!.close();
            raf = null;
          }
          if (tempFile == null) return null;
          final source = tempFile!;
          final finalFile = File(p.join(cacheDir!.path, '$videoId.$ext'));
          if (await finalFile.exists()) await finalFile.delete();
          try {
            await source.rename(finalFile.path);
          } on FileSystemException {
            // On Windows, GrowingFileAudioSource may hold an open read handle
            // on the temp file; copy into place so the cache file is intact.
            final copy = File(p.join(cacheDir.path, '$videoId.tmp.copy.$ext'));
            await source.copy(copy.path);
            await copy.rename(finalFile.path);
            try {
              await source.delete();
            } catch (_) {}
          }
          tempFile = null;
          if (!ready.isCompleted) {
            ready.complete((
              ramBuffer: null,
              localPath: finalFile.path,
              expectedLength: total,
            ));
          }
          return finalFile;
        }

        bool isCompleteSize(int received, {required bool forDisk}) {
          if (total != null && total! > 0) {
            if (received < (total! * 0.98).floor()) return false;
            if (forDisk && total! >= 50000 && received < 50000) return false;
            return true;
          }
          return forDisk ? received >= 50000 : received > 0;
        }

        if (wholeFile || (total != null && offset >= total!)) {
          if (tempFile != null) {
            if (isCompleteSize(diskWritten, forDisk: true)) {
              final f = await finalizeDisk();
              finishDone(f);
            }
          } else {
            if (isCompleteSize(buffer!.length, forDisk: false)) {
              buffer!.markComplete();
              if (!ready.isCompleted) {
                ready.complete((
                  ramBuffer: buffer,
                  localPath: null,
                  expectedLength: total,
                ));
              }
            } else {
              buffer!.markFailed('incomplete');
            }
          }
          return;
        }

        if (!ready.isCompleted) {
          if (tempFile != null && diskWritten >= _readyBytes) {
            if (!ready.isCompleted) {
              ready.complete((
                ramBuffer: null,
                localPath: tempFile!.path,
                expectedLength: total,
              ));
            }
          } else if (buffer != null && buffer!.length >= _readyBytes) {
            ready.complete((
              ramBuffer: buffer,
              localPath: null,
              expectedLength: total,
            ));
          }
        }

        while (!isStale()) {
          if (total != null && offset >= total!) break;
          final end = total != null
              ? (offset + _nextRangeBytes - 1 < total! - 1
                    ? offset + _nextRangeBytes - 1
                    : total! - 1)
              : offset + _nextRangeBytes - 1;
          final before = offset;
          final ok = await streamRange(activeUri, offset, end, isFirst: false);
          if (!ok) {
            buffer?.markFailed('chunk_failed');
            return;
          }
          final got = offset - before;
          if (got == 0) break;
          if (total != null && offset >= total!) break;
          if (got < (end - before + 1)) break;
        }

        if (isStale()) {
          buffer?.markFailed('cancelled');
        } else if (tempFile != null) {
          if (isCompleteSize(diskWritten, forDisk: true)) {
            final f = await finalizeDisk();
            finishDone(f);
          }
        } else {
          if (isCompleteSize(buffer!.length, forDisk: false)) {
            buffer!.markComplete();
            if (!ready.isCompleted) {
              ready.complete((
                ramBuffer: buffer,
                localPath: null,
                expectedLength: total,
              ));
            }
          } else {
            buffer!.markFailed('incomplete');
          }
        }
      } catch (e) {
        DebugLog.write('[external] Headered audio stream failed for $videoId: $e');
        buffer?.markFailed('$e');
      } finally {
        if (raf != null) {
          try {
            await raf!.close();
          } catch (_) {}
        }
        if (tempFile != null) {
          try {
            if (await tempFile!.exists()) await tempFile!.delete();
          } catch (_) {}
        }
        if (!ready.isCompleted) ready.complete(null);
        finishDone(null);
      }
    }());

    final started = await ready.future;
    if (started == null) return null;
    return (
      ramBuffer: started.ramBuffer,
      localPath: started.localPath,
      expectedLength: started.expectedLength,
      done: doneCompleter.future,
    );
  }

  /// Fast pure-Dart Bilibili video search using the public search API with a
  /// cached anonymous `buvid3` cookie (avoids `yt-dlp bilisearch` HTTP 412 and
  /// Python cold-start latency, and works on Android too).
  static Future<List<YouTubeSearchResult>> _searchBilibiliApi(
    String query, {
    int limit = 5,
  }) async {
    final cacheKey = 'bili:${query.toLowerCase()}:$limit';
    final cached = _searchCache[cacheKey];
    if (cached != null &&
        DateTime.now().difference(cached.storedAt) < _searchCacheTtl) {
      return cached.items;
    }
    try {
      for (var attempt = 0; attempt < 2; attempt++) {
        final cookie = await _ensureBilibiliCookie();
        final uri = Uri.https(
          'api.bilibili.com',
          '/x/web-interface/search/type',
          {
            'search_type': 'video',
            'keyword': query,
            'page': '1',
            'page_size': '${limit.clamp(1, 20)}',
          },
        );
        final resp = await _fetchTextWithStatus(
          uri,
          headers: {
            'Referer': 'https://search.bilibili.com/',
            if (cookie != null && cookie.isNotEmpty) 'Cookie': cookie,
          },
        );
        if (resp.status == 412 && attempt == 0) {
          _invalidateBilibiliCookie();
          continue;
        }
        final body = resp.body;
        if (body == null || body.isEmpty) return const [];
        if (attempt == 0) {
          try {
            final map = jsonDecode(body);
            if (map is Map && (map['code'] == -412 || map['code'] == -352)) {
              _invalidateBilibiliCookie();
              continue;
            }
          } catch (_) {}
        }
        final parsed = parseBilibiliSearchJson(body, limit: limit);
        if (parsed.isNotEmpty) {
          _searchCache.remove(cacheKey);
          _searchCache[cacheKey] = (storedAt: DateTime.now(), items: parsed);
          while (_searchCache.length > _maxSearchCacheEntries) {
            _searchCache.remove(_searchCache.keys.first);
          }
        }
        return parsed;
      }
      return const [];
    } catch (e) {
      DebugLog.write('[external] Bilibili search failed: $e');
      return const [];
    }
  }

  static Future<String?> _ensureBilibiliCookie() {
    if (_bilibiliCookie != null) return Future.value(_bilibiliCookie);
    if (debugFetchText != null) return Future.value(null);
    return _bilibiliCookieFuture ??= _fetchBilibiliCookie()
        .whenComplete(() => _bilibiliCookieFuture = null);
  }

  static Future<String?> _fetchBilibiliCookie() async {
    try {
      // Lightweight fingerprint endpoint returns anonymous buvid3 in ~100 bytes.
      final spiText = await _fetchText(
        Uri.parse('https://api.bilibili.com/x/frontend/finger/spi'),
        headers: const {'Referer': 'https://www.bilibili.com/'},
      );
      if (spiText != null) {
        final decoded = jsonDecode(spiText);
        if (decoded is Map && decoded['data'] is Map) {
          final b3 = (decoded['data'] as Map)['b_3'] as String?;
          if (b3 != null && b3.isNotEmpty) {
            final cookie = 'buvid3=$b3';
            _bilibiliCookie = cookie;
            _persistToken(_biliCookiePrefsKey, _biliCookieTsPrefsKey, cookie);
            return cookie;
          }
        }
      }
    } catch (_) {}
    try {
      final req = await _client
          .getUrl(Uri.parse('https://www.bilibili.com/'))
          .timeout(const Duration(seconds: 5));
      req.headers.set(
        HttpHeaders.userAgentHeader,
        'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36',
      );
      final resp = await req.close().timeout(const Duration(seconds: 5));
      final cookies = resp.cookies
          .map((c) => '${c.name}=${c.value}')
          .where((c) => c.startsWith('buvid'))
          .join('; ');
      await resp.drain<void>();
      if (cookies.isNotEmpty) {
        _bilibiliCookie = cookies;
        _persistToken(_biliCookiePrefsKey, _biliCookieTsPrefsKey, cookies);
        return cookies;
      }
    } catch (_) {}
    return null;
  }

  /// Parses Bilibili's `/x/web-interface/search/type` JSON payload into
  /// registered [YouTubeSearchResult] entries.
  @visibleForTesting
  static List<YouTubeSearchResult> parseBilibiliSearchJson(
    String jsonText, {
    int limit = 5,
  }) {
    try {
      final decoded = jsonDecode(jsonText);
      if (decoded is! Map) return const [];
      final data = decoded['data'];
      if (data is! Map) return const [];
      final list = data['result'];
      if (list is! List) return const [];
      final out = <YouTubeSearchResult>[];
      for (final raw in list) {
        if (out.length >= limit) break;
        if (raw is! Map) continue;
        final bvid = (raw['bvid'] as String?)?.trim() ?? '';
        if (bvid.isEmpty) continue;
        final rawTitle = (raw['title'] as String?) ?? '';
        final title = _cleanHtmlText(rawTitle);
        if (title.isEmpty) continue;
        final author = _cleanHtmlText((raw['author'] as String?) ?? 'Bilibili');
        var pic = (raw['pic'] as String?)?.trim();
        if (pic != null && pic.startsWith('//')) {
          pic = 'https:$pic';
        } else if (pic != null && pic.startsWith('http://')) {
          pic = 'https://${pic.substring(7)}';
        }
        final duration = _parseClockDuration(raw['duration']?.toString());
        final url = 'https://www.bilibili.com/video/$bvid';
        final entry = register(kind: ExternalSourceKind.bilibili, url: url);
        out.add(
          YouTubeSearchResult(
            videoId: entry.id,
            title: title,
            author: author.isEmpty ? 'Bilibili' : author,
            duration: duration,
            thumbnailUrl: pic,
            sourceUrl: url,
            sourceLabel: ExternalSourceKind.bilibili.label,
          ),
        );
      }
      return out;
    } catch (_) {
      return const [];
    }
  }

  static String _cleanHtmlText(String input) {
    return input
        .replaceAll(RegExp(r'<[^>]+>'), '')
        .replaceAll('&amp;', '&')
        .replaceAll('&quot;', '"')
        .replaceAll('&#39;', "'")
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
  }

  static Duration? _parseClockDuration(String? text) {
    if (text == null || text.isEmpty) return null;
    final parts = text.trim().split(':').map(int.tryParse).toList();
    if (parts.any((p) => p == null)) return null;
    if (parts.length == 2) {
      return Duration(minutes: parts[0]!, seconds: parts[1]!);
    }
    if (parts.length == 3) {
      return Duration(hours: parts[0]!, minutes: parts[1]!, seconds: parts[2]!);
    }
    return null;
  }

  /// Blends external-source tracks into [primary] results (interleaving up to
  /// [maxExternal] deduplicated items starting at [startAt]) so enabled
  /// sources surface cleanly alongside default discovery.
  static List<YouTubeSearchResult> blendResults(
    List<YouTubeSearchResult> primary,
    List<YouTubeSearchResult> external, {
    int startAt = 3,
    int maxExternal = 6,
  }) {
    if (external.isEmpty) return primary;
    if (primary.isEmpty) return external.take(maxExternal).toList();
    final seenIds = {for (final r in primary) r.videoId};
    final seenKeys = {
      for (final r in primary) RecommendationService.songKey(r.title, r.author),
    };
    final picks = <YouTubeSearchResult>[];
    for (final item in external) {
      if (picks.length >= maxExternal) break;
      if (!seenIds.add(item.videoId)) continue;
      final key = RecommendationService.songKey(item.title, item.author);
      if (!seenKeys.add(key)) continue;
      picks.add(item);
    }
    if (picks.isEmpty) return primary;
    final out = <YouTubeSearchResult>[];
    var pIdx = 0;
    var eIdx = 0;
    while (pIdx < primary.length || eIdx < picks.length) {
      if (pIdx < primary.length) {
        out.add(primary[pIdx++]);
      }
      if (eIdx < picks.length &&
          (pIdx >= startAt && (pIdx - startAt) % 3 == 0 ||
              pIdx >= primary.length)) {
        out.add(picks[eIdx++]);
      }
    }
    return out;
  }

  static List<YouTubeSearchResult> _parseYtDlpEntries(
    List<Map<String, dynamic>> rawItems,
    ExternalSourceKind kind, {
    String? fallbackUrl,
  }) {
    final out = <YouTubeSearchResult>[];
    for (final raw in rawItems) {
      final rawUrl = (raw['webpage_url'] as String?) ??
          (raw['url'] as String?) ??
          fallbackUrl;
      if (rawUrl == null || rawUrl.isEmpty) continue;
      final resolvedUrl = rawUrl.startsWith('http')
          ? rawUrl
          : (fallbackUrl ?? rawUrl);
      if (!resolvedUrl.startsWith('http')) continue;
      final title = (raw['title'] as String?)?.trim() ?? '';
      if (title.isEmpty) continue;
      final author = (raw['uploader'] as String?)?.trim() ??
          (raw['artist'] as String?)?.trim() ??
          (raw['channel'] as String?)?.trim() ??
          kind.label;
      final durNum = raw['duration'];
      final duration = durNum is num && durNum > 0
          ? Duration(seconds: durNum.round())
          : null;
      String? thumb = raw['thumbnail'] as String?;
      if ((thumb == null || thumb.isEmpty) && raw['thumbnails'] is List) {
        final list = raw['thumbnails'] as List;
        if (list.isNotEmpty && list.last is Map) {
          thumb = (list.last as Map)['url'] as String?;
        }
      }
      if (thumb != null && thumb.startsWith('//')) {
        thumb = 'https:$thumb';
      }
      final entry = register(kind: kind, url: resolvedUrl);
      out.add(
        YouTubeSearchResult(
          videoId: entry.id,
          title: title,
          author: author,
          duration: duration,
          thumbnailUrl: thumb,
          isLive: raw['is_live'] == true,
          sourceUrl: resolvedUrl,
          sourceLabel: kind.label,
        ),
      );
    }
    return out;
  }

  static Future<List<Map<String, dynamic>>> _runYtDlpDumpJson(
    List<String> args, {
    Duration timeout = const Duration(seconds: 12),
  }) async {
    if (debugRunYtDlpJson != null) {
      return await debugRunYtDlpJson!(args);
    }
    if (kIsWeb || Platform.isAndroid) return const [];
    final bin = await YoutubeService.ytDlpPath();
    if (bin == null) return const [];
    Process? proc;
    try {
      proc = await Process.start(bin, args);
      final outLines = <String>[];
      final stdoutSub = proc.stdout
          .transform(const Utf8Decoder(allowMalformed: true))
          .transform(const LineSplitter())
          .listen(outLines.add, onError: (_) {});
      final stderrSub = proc.stderr.drain<void>().catchError((_) {});
      final exitCode = await proc.exitCode.timeout(timeout);
      await stdoutSub.cancel();
      await stderrSub;
      if (exitCode != 0) return const [];
      final out = <Map<String, dynamic>>[];
      for (final line in outLines) {
        final trimmed = line.trim();
        if (trimmed.isEmpty || !trimmed.startsWith('{')) continue;
        try {
          final decoded = jsonDecode(trimmed);
          if (decoded is Map<String, dynamic>) {
            if (decoded['entries'] is List) {
              for (final e in decoded['entries'] as List) {
                if (e is Map<String, dynamic>) out.add(e);
              }
            } else {
              out.add(decoded);
            }
          }
        } catch (_) {}
      }
      return out;
    } on TimeoutException {
      if (proc != null) {
        YoutubeService.killProcessTree(proc.pid);
      }
      rethrow;
    }
  }

  /// Resolves a public Spotify or Apple Music link into metadata and matches
  /// playable audio via [YouTubeSearchService.search].
  static Future<List<YouTubeSearchResult>> _resolveMetadataBridge(
    Uri uri, {
    bool throwOnError = false,
  }) async {
    try {
      final host = uri.host.toLowerCase();
      final tracks = host == 'open.spotify.com'
          ? await parseSpotifyMetadata(uri)
          : await parseAppleMusicMetadata(uri);
      if (tracks.isEmpty) return const [];

      final results = <YouTubeSearchResult>[];
      // Cap bridge fan-out to 15 tracks per paste so album/playlist links stay fast.
      final capped = tracks.take(15).toList();
      for (final meta in capped) {
        final query = meta.artist.isNotEmpty
            ? '${meta.title} ${meta.artist} audio'
            : '${meta.title} audio';
        final candidates = await YouTubeSearchService.search(
          query,
          limit: 5,
          allowVideoResults: false,
        );
        final best = pickBestBridgeMatch(meta, candidates);
        if (best != null) {
          results.add(
            YouTubeSearchResult(
              videoId: best.videoId,
              title: meta.title,
              author: meta.artist.isNotEmpty ? meta.artist : best.author,
              duration: meta.duration ?? best.duration,
              thumbnailUrl: meta.thumbnailUrl ?? best.thumbnailUrl,
              sourceLabel: host == 'open.spotify.com'
                  ? 'Spotify match'
                  : 'Apple Music match',
            ),
          );
        }
      }
      return results;
    } catch (e) {
      DebugLog.write('[bridge] metadata bridge failed for $uri: $e');
      if (throwOnError) rethrow;
      return const [];
    }
  }

  /// Fetches public metadata for a Spotify track, album, or playlist URL
  /// without login or API keys.
  @visibleForTesting
  static Future<List<BridgedTrackMetadata>> parseSpotifyMetadata(Uri uri) async {
    final segments = uri.pathSegments
        .where((s) => !s.startsWith('intl-'))
        .toList();
    if (segments.length < 2) return const [];
    final kind = segments[0]; // track | album | playlist
    final id = segments[1];

    // 1. Try public embed page first: carries full trackList for albums/playlists
    // and duration + artist for single tracks.
    final embedUri = Uri.parse('https://open.spotify.com/embed/$kind/$id');
    final embedHtml = await _fetchText(embedUri);
    if (embedHtml != null) {
      final parsed = extractSpotifyEmbedTracks(embedHtml);
      if (parsed.isNotEmpty) return parsed;
    }

    // 2. Fallback to public oEmbed (always works for single tracks).
    final oembedUri = Uri.https('open.spotify.com', '/oembed', {
      'url': uri.toString(),
    });
    final oembedJson = await _fetchText(oembedUri);
    if (oembedJson != null) {
      try {
        final map = jsonDecode(oembedJson);
        if (map is Map) {
          final title = (map['title'] as String?)?.trim() ?? '';
          final thumb = map['thumbnail_url'] as String?;
          if (title.isNotEmpty) {
            return [BridgedTrackMetadata(title: title, thumbnailUrl: thumb)];
          }
        }
      } catch (_) {}
    }
    return const [];
  }

  /// Extracts track metadata from Spotify's public `/embed/` HTML (`__NEXT_DATA__`).
  @visibleForTesting
  static List<BridgedTrackMetadata> extractSpotifyEmbedTracks(String html) {
    final match = RegExp(
      r'<script[^>]*id="__NEXT_DATA__"[^>]*>(.*?)</script>',
      dotAll: true,
    ).firstMatch(html);
    if (match == null) return const [];
    try {
      final root = jsonDecode(match.group(1)!);
      if (root is! Map) return const [];
      final entity =
          (((root['props'] as Map?)?['pageProps'] as Map?)?['state'] as Map?)
                  ?['data']
              is Map
          ? ((((root['props'] as Map)['pageProps'] as Map)['state']
                  as Map)['data'] as Map)['entity']
          : null;
      if (entity is! Map) return const [];

      String? coverUrl;
      final visuals = entity['visualIdentity'];
      if (visuals is Map && visuals['image'] is List) {
        final imgs = visuals['image'] as List;
        if (imgs.isNotEmpty && imgs.first is Map) {
          coverUrl = (imgs.first as Map)['url'] as String?;
        }
      }
      coverUrl ??= entity['coverArt'] is Map &&
              (entity['coverArt'] as Map)['sources'] is List &&
              ((entity['coverArt'] as Map)['sources'] as List).isNotEmpty
          ? (((entity['coverArt'] as Map)['sources'] as List).first
              as Map)['url'] as String?
          : null;

      final trackList = entity['trackList'];
      if (trackList is List && trackList.isNotEmpty) {
        final out = <BridgedTrackMetadata>[];
        for (final t in trackList) {
          if (t is! Map) continue;
          final title = (t['title'] as String?)?.trim() ?? '';
          if (title.isEmpty) continue;
          final artist = (t['subtitle'] as String?)?.trim() ?? '';
          final durMs = t['duration'];
          out.add(
            BridgedTrackMetadata(
              title: title,
              artist: artist,
              duration: durMs is num && durMs > 0
                  ? Duration(milliseconds: durMs.round())
                  : null,
              thumbnailUrl: coverUrl,
            ),
          );
        }
        return out;
      }

      // Single track entity
      final title = (entity['name'] as String?)?.trim() ??
          (entity['title'] as String?)?.trim() ??
          '';
      if (title.isEmpty) return const [];
      var artist = '';
      if (entity['artists'] is List) {
        artist = (entity['artists'] as List)
            .whereType<Map>()
            .map((a) => (a['name'] as String?)?.trim() ?? '')
            .where((n) => n.isNotEmpty)
            .join(', ');
      }
      if (artist.isEmpty && entity['subtitle'] is String) {
        artist = (entity['subtitle'] as String).trim();
      }
      final durMs = entity['duration'];
      return [
        BridgedTrackMetadata(
          title: title,
          artist: artist,
          duration: durMs is num && durMs > 0
              ? Duration(milliseconds: durMs.round())
              : null,
          thumbnailUrl: coverUrl,
        ),
      ];
    } catch (_) {
      return const [];
    }
  }

  /// Extracts public title/artist metadata from an Apple Music link.
  @visibleForTesting
  static Future<List<BridgedTrackMetadata>> parseAppleMusicMetadata(
    Uri uri,
  ) async {
    final html = await _fetchText(uri);
    if (html != null) {
      final ogTitle = _extractMetaContent(html, 'og:title');
      final ogImage = _extractMetaContent(html, 'og:image');
      if (ogTitle != null && ogTitle.isNotEmpty) {
        final clean = ogTitle
            .replaceAll(RegExp(r'\s+on\s+Apple\s+Music$', caseSensitive: false), '')
            .trim();
        final byMatch = RegExp(r'^(.+?)\s+by\s+(.+)$').firstMatch(clean);
        if (byMatch != null) {
          return [
            BridgedTrackMetadata(
              title: byMatch.group(1)!.trim(),
              artist: byMatch.group(2)!.trim(),
              thumbnailUrl: ogImage,
            ),
          ];
        }
        return [BridgedTrackMetadata(title: clean, thumbnailUrl: ogImage)];
      }
    }
    // Slug fallback (e.g. /us/album/song-name/123456)
    final segs = uri.pathSegments;
    if (segs.length >= 3) {
      final slug = segs[segs.length - 2].replaceAll('-', ' ').trim();
      if (slug.isNotEmpty) return [BridgedTrackMetadata(title: slug)];
    }
    return const [];
  }

  static String? _extractMetaContent(String html, String property) {
    final m = RegExp(
      '<meta[^>]+property=["\']${RegExp.escape(property)}["\'][^>]+content=["\']([^"\']+)["\']',
      caseSensitive: false,
    ).firstMatch(html);
    return m?.group(1)?.replaceAll('&amp;', '&').replaceAll('&#39;', "'");
  }

  /// Picks the closest playable match for [meta] using duration proximity and
  /// title/artist keyword overlap.
  @visibleForTesting
  static YouTubeSearchResult? pickBestBridgeMatch(
    BridgedTrackMetadata meta,
    List<YouTubeSearchResult> candidates,
  ) {
    if (candidates.isEmpty) return null;
    final targetKey = RecommendationService.songKey(meta.title, meta.artist);
    final artistLower = meta.artist.toLowerCase();
    YouTubeSearchResult? best;
    var bestScore = -1e9;
    for (var i = 0; i < candidates.length; i++) {
      final c = candidates[i];
      var score = (candidates.length - i).toDouble();
      final candKey = RecommendationService.songKey(c.title, c.author);
      if (candKey == targetKey) score += 20;
      if (artistLower.isNotEmpty &&
          (c.author.toLowerCase().contains(artistLower) ||
              c.title.toLowerCase().contains(artistLower))) {
        score += 10;
      }
      if (meta.duration != null && c.duration != null) {
        final diffSec = (meta.duration!.inSeconds - c.duration!.inSeconds).abs();
        if (diffSec <= 4) {
          score += 15;
        } else if (diffSec <= 12) {
          score += 6;
        } else if (diffSec > 45) {
          score -= 15;
        }
      }
      if (score > bestScore) {
        bestScore = score;
        best = c;
      }
    }
    return best;
  }

  static Future<({int status, String? body})> _fetchTextWithStatus(
    Uri uri, {
    Map<String, String> headers = const {},
  }) async {
    if (debugFetchText != null) {
      final text = await debugFetchText!(uri);
      return (status: text == null ? 0 : 200, body: text);
    }
    try {
      final req = await _client
          .getUrl(uri)
          .timeout(const Duration(seconds: 6));
      req.headers.set(
        HttpHeaders.userAgentHeader,
        'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36',
      );
      headers.forEach(req.headers.set);
      final resp = await req.close().timeout(const Duration(seconds: 6));
      final status = resp.statusCode;
      if (status >= 200 && status < 300) {
        final body = await resp
            .transform(const Utf8Decoder(allowMalformed: true))
            .join()
            .timeout(const Duration(seconds: 10));
        return (status: status, body: body);
      }
      await resp.drain<void>();
      return (status: status, body: null);
    } catch (e) {
      DebugLog.write('[external] HTTP GET $uri failed: $e');
      return (status: 0, body: null);
    }
  }

  static Future<String?> _fetchText(
    Uri uri, {
    Map<String, String> headers = const {},
  }) async => (await _fetchTextWithStatus(uri, headers: headers)).body;

  static String _fallbackTitleFromUrl(String url, ExternalSourceKind kind) {
    final uri = Uri.tryParse(url);
    if (uri != null && uri.pathSegments.isNotEmpty) {
      final last = Uri.decodeComponent(uri.pathSegments.last)
          .replaceAll(RegExp(r'[-_]+'), ' ')
          .trim();
      if (last.isNotEmpty) return last;
    }
    return '${kind.label} track';
  }
}
