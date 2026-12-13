import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'debug_log.dart';
import 'http_client_factory.dart';
import 'ram_audio_source.dart';
import 'recommendation_service.dart';
import 'youtube_search_service.dart';
import 'youtube_service.dart';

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
  static final LinkedHashMap<String, ExternalSourceEntry> _registry =
      LinkedHashMap<String, ExternalSourceEntry>();
  static SharedPreferences? _prefs;
  static Timer? _persistTimer;

  /// Attaches [SharedPreferences] persistence so registered external tracks
  /// (SoundCloud, Bilibili, Bandcamp, direct audio) survive app restarts and
  /// play immediately from Home, History, Favorites, and Playlists without
  /// needing to visit Explore first.
  static void attachPersistence(SharedPreferences prefs) {
    _prefs = prefs;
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
  static String? _soundCloudClientId;
  static Future<String?>? _soundCloudClientIdFuture;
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
    _soundCloudClientId = null;
    _soundCloudClientIdFuture = null;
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
    _soundCloudClientId = null;
    _soundCloudClientIdFuture = null;
    debugFetchText = null;
    debugRunYtDlpJson = null;
  }

  /// True when any external search source (SoundCloud or Bilibili) is enabled.
  static bool get hasExternalSearchSources =>
      soundcloudEnabled || bilibiliEnabled;

  /// True when [id] belongs to an external (non-YouTube) source registered here.
  static bool isExternalId(String id) => id.startsWith('ext_');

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
    _registry.remove(id);
    _registry[id] = entry;
    while (_registry.length > _maxRegistryEntries) {
      _registry.remove(_registry.keys.first);
    }
    _schedulePersistRegistry();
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
      for (var i = matches.length - 1; i >= 0 && i >= matches.length - 4; i--) {
        final jsUrl = matches[i].group(0);
        if (jsUrl == null) continue;
        final js = await _fetchText(Uri.parse(jsUrl));
        if (js == null) continue;
        final cidMatch = RegExp(
          r'client_id\s*:\s*"([a-zA-Z0-9]{20,40})"',
        ).firstMatch(js);
        if (cidMatch != null) {
          _soundCloudClientId = cidMatch.group(1);
          return _soundCloudClientId;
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
      final clientId = await _ensureSoundCloudClientId();
      if (clientId == null || clientId.isEmpty) return const [];
      final uri = Uri.https('api-v2.soundcloud.com', '/search/tracks', {
        'q': query,
        'client_id': clientId,
        'limit': '${limit.clamp(1, 20)}',
      });
      final body = await _fetchText(uri);
      if (body == null || body.isEmpty) return const [];
      return parseSoundCloudSearchJson(body, limit: limit);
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
    String? hlsFallback;
    for (final t in transcodings) {
      if (t is! Map) continue;
      final url = (t['url'] as String?)?.trim();
      if (url == null || url.isEmpty) continue;
      final proto = (t['format'] as Map?)?['protocol'] as String?;
      if (proto == 'progressive') return url;
      hlsFallback ??= url;
    }
    return hlsFallback;
  }

  /// Fast pure-Dart audio stream resolver for Bilibili and SoundCloud tracks.
  /// Returns a direct playable stream URL + headers in ~400-900ms (zero yt-dlp
  /// cold start, works on Windows and Android). Returns null on any failure so
  /// callers fall through cleanly to `yt-dlp`.
  static Future<({String url, String ext, Map<String, String> headers})?>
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

  static Future<({String url, String ext, Map<String, String> headers})?>
  _resolveBilibiliFastStream(ExternalSourceEntry entry) async {
    final bvid = _bvidPattern.firstMatch(entry.url)?.group(1);
    if (bvid == null) return null;
    try {
      final cookie = await _ensureBilibiliCookie();
      final reqHeaders = {
        'Referer': 'https://www.bilibili.com/',
        if (cookie != null && cookie.isNotEmpty) 'Cookie': cookie,
      };
      final pageText = await _fetchText(
        Uri.https('api.bilibili.com', '/x/player/pagelist', {'bvid': bvid}),
        headers: reqHeaders,
      );
      if (pageText == null) return null;
      final pageJson = jsonDecode(pageText);
      final pages = pageJson is Map ? pageJson['data'] : null;
      if (pages is! List || pages.isEmpty || pages.first is! Map) return null;
      final cid = (pages.first as Map)['cid'];
      if (cid == null) return null;

      final playText = await _fetchText(
        Uri.https('api.bilibili.com', '/x/player/playurl', {
          'bvid': bvid,
          'cid': '$cid',
          'fnval': '16',
        }),
        headers: reqHeaders,
      );
      if (playText == null) return null;
      final audioUrl = parseBilibiliPlayUrlJson(playText);
      if (audioUrl == null || audioUrl.isEmpty) return null;
      return (
        url: audioUrl,
        ext: 'm4a',
        headers: const {
          'Referer': 'https://www.bilibili.com/',
          'Origin': 'https://www.bilibili.com',
          'User-Agent':
              'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36',
        },
      );
    } catch (e) {
      DebugLog.write('[external] Bilibili fast stream failed for $bvid: $e');
      return null;
    }
  }

  /// Extracts the highest-bitrate audio `baseUrl` from Bilibili's `playurl` JSON.
  @visibleForTesting
  static String? parseBilibiliPlayUrlJson(String jsonText) {
    try {
      final decoded = jsonDecode(jsonText);
      if (decoded is! Map) return null;
      final data = decoded['data'];
      if (data is! Map) return null;
      final dash = data['dash'];
      if (dash is! Map) return null;
      final audios = dash['audio'];
      if (audios is! List || audios.isEmpty) return null;
      String? bestUrl;
      var bestBw = -1;
      for (final a in audios) {
        if (a is! Map) continue;
        final url = (a['baseUrl'] as String?) ?? (a['base_url'] as String?);
        if (url == null || url.isEmpty) continue;
        final bw = (a['bandwidth'] as num?)?.toInt() ?? 0;
        if (bw > bestBw) {
          bestBw = bw;
          bestUrl = url;
        }
      }
      return bestUrl;
    } catch (_) {
      return null;
    }
  }

  static Future<({String url, String ext, Map<String, String> headers})?>
  _resolveSoundCloudFastStream(ExternalSourceEntry entry) async {
    try {
      final clientId = await _ensureSoundCloudClientId();
      if (clientId == null || clientId.isEmpty) return null;
      var transUrl = entry.transcodingUrl;
      var trackAuth = entry.trackAuthorization;
      if (transUrl == null || transUrl.isEmpty) {
        final resolved = await _fetchText(
          Uri.https('api-v2.soundcloud.com', '/resolve', {
            'url': entry.url,
            'client_id': clientId,
          }),
        );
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
      final streamText = await _fetchText(
        transUri.replace(queryParameters: queryParams),
      );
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
      );
    } catch (e) {
      DebugLog.write('[external] SoundCloud fast stream failed: $e');
      return null;
    }
  }

  static const int _maxFastRamBytes = 24 * 1024 * 1024;
  static const int _firstRangeBytes = 512 * 1024;
  static const int _nextRangeBytes = 1024 * 1024;

  static final RegExp _contentRangeTotal = RegExp(r'bytes\s+\d+-\d+/(\d+)');

  /// Parses total byte length from an HTTP `Content-Range` header.
  @visibleForTesting
  static int? parseContentRangeTotal(String? header) {
    if (header == null || header.isEmpty) return null;
    final m = _contentRangeTotal.firstMatch(header);
    return m == null ? null : int.tryParse(m.group(1)!);
  }

  /// Downloads a header-protected DASH/direct audio stream (such as Bilibili
  /// Akamai M4A, which requires `Referer` and bounded `Range: bytes=a-b`
  /// chunks) via Dart's [HttpClient] into a [RamAudioBuffer], returning as soon
  /// as the first chunk (~512 KB) lands so playback starts immediately.
  static Future<RamAudioBuffer?> startHeaderedRamStream({
    required String videoId,
    required String url,
    required String ext,
    required Map<String, String> headers,
    required bool Function() isStale,
  }) async {
    final uri = Uri.parse(url);

    Future<({List<int> bytes, int? total, int status})?> fetchRange(
      int start,
      int end,
    ) async {
      final req = await _streamClient
          .getUrl(uri)
          .timeout(const Duration(seconds: 6));
      req.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=$start-$end');
      headers.forEach((k, v) => req.headers.set(k, v, preserveHeaderCase: true));
      final resp = await req.close().timeout(const Duration(seconds: 6));
      final status = resp.statusCode;
      if (status != 200 && status != 206) {
        await resp.drain<void>();
        return (bytes: const <int>[], total: null, status: status);
      }
      final total = status == 206
          ? parseContentRangeTotal(resp.headers.value(HttpHeaders.contentRangeHeader))
          : (resp.contentLength > 0 ? resp.contentLength : null);
      if (total != null && total > _maxFastRamBytes) {
        await resp.drain<void>();
        return null;
      }
      final builder = BytesBuilder(copy: false);
      await for (final chunk in resp.timeout(const Duration(seconds: 8))) {
        if (isStale()) return null;
        builder.add(chunk);
        if (builder.length > _maxFastRamBytes) return null;
      }
      return (bytes: builder.takeBytes(), total: total, status: status);
    }

    try {
      final first = await fetchRange(0, _firstRangeBytes - 1);
      if (first == null || first.bytes.isEmpty) {
        if (first != null && first.status != 200 && first.status != 206) {
          DebugLog.write(
            '[external] Headered RAM stream HTTP ${first.status} for $videoId',
          );
        }
        return null;
      }
      final total = first.total;
      final buffer = RamAudioBuffer(
        videoId: videoId,
        ext: ext,
        expectedLength: total,
      );
      buffer.append(first.bytes);

      // Server returned the entire file on the first request (HTTP 200 or
      // smaller than the first chunk).
      if (first.status == 200 || (total != null && buffer.length >= total)) {
        buffer.markComplete();
        return buffer;
      }

      // Pump remaining bounded 1 MiB chunks in the background while playback
      // already reads from the first 512 KB.
      unawaited(() async {
        try {
          var offset = buffer.length;
          while (!isStale()) {
            final end = total != null
                ? (offset + _nextRangeBytes - 1 < total - 1
                      ? offset + _nextRangeBytes - 1
                      : total - 1)
                : offset + _nextRangeBytes - 1;
            if (total != null && offset >= total) break;
            final next = await fetchRange(offset, end);
            if (next == null || next.bytes.isEmpty) {
              if (next != null && next.status == 416) {
                break;
              }
              buffer.markFailed('chunk_failed');
              return;
            }
            if (buffer.length + next.bytes.length > _maxFastRamBytes) {
              buffer.markFailed('too_large');
              return;
            }
            buffer.append(next.bytes);
            offset += next.bytes.length;
            if (total != null && offset >= total) break;
            if (next.bytes.length < (end - (offset - next.bytes.length) + 1)) {
              break;
            }
          }
          if (isStale()) {
            buffer.markFailed('cancelled');
          } else {
            buffer.markComplete();
          }
        } catch (e) {
          buffer.markFailed('$e');
        }
      }());

      return buffer;
    } catch (e) {
      DebugLog.write('[external] Headered RAM stream failed for $videoId: $e');
      return null;
    }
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
      final body = await _fetchText(
        uri,
        headers: {
          'Referer': 'https://search.bilibili.com/',
          if (cookie != null && cookie.isNotEmpty) 'Cookie': cookie,
        },
      );
      if (body == null || body.isEmpty) return const [];
      final parsed = parseBilibiliSearchJson(body, limit: limit);
      if (parsed.isNotEmpty) {
        _searchCache.remove(cacheKey);
        _searchCache[cacheKey] = (storedAt: DateTime.now(), items: parsed);
        while (_searchCache.length > _maxSearchCacheEntries) {
          _searchCache.remove(_searchCache.keys.first);
        }
      }
      return parsed;
    } catch (e) {
      DebugLog.write('[external] Bilibili search failed: $e');
      return const [];
    }
  }

  static Future<String?> _ensureBilibiliCookie() async {
    if (_bilibiliCookie != null) return _bilibiliCookie;
    if (debugFetchText != null) return null;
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
            _bilibiliCookie = 'buvid3=$b3';
            return _bilibiliCookie;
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
        return _bilibiliCookie;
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
    final result = await Process.run(bin, args).timeout(timeout);
    if (result.exitCode != 0) return const [];
    final out = <Map<String, dynamic>>[];
    for (final line in LineSplitter.split('${result.stdout}')) {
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

  static Future<String?> _fetchText(
    Uri uri, {
    Map<String, String> headers = const {},
  }) async {
    if (debugFetchText != null) return debugFetchText!(uri);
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
      if (resp.statusCode >= 200 && resp.statusCode < 300) {
        return await resp
            .transform(const Utf8Decoder(allowMalformed: true))
            .join()
            .timeout(const Duration(seconds: 10));
      }
      await resp.drain<void>();
    } catch (e) {
      DebugLog.write('[external] HTTP GET $uri failed: $e');
    }
    return null;
  }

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
