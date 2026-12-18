import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../models/song.dart';
import 'debug_log.dart';
import 'http_client_factory.dart';
import 'text_repair.dart';
import 'youtube_search_service.dart';

/// Representation of a single recommended track from YouTube Music.
class RecommendationItem {
  final String videoId;

  /// The title with any code-page decoding mistakes repaired, so player and
  /// list rows show the real characters even when a lookup comes back garbled.
  final String title;
  final String artist;
  final Duration? duration;
  final String? thumbnailUrl;

  /// Live right now (YouTube Music marks the row with a live badge).
  final bool isLive;

  RecommendationItem({
    required this.videoId,
    required String title,
    required String artist,
    this.duration,
    this.thumbnailUrl,
    this.isLive = false,
  })  : title = TextRepair.title(title),
        artist = TextRepair.title(artist);

  String get durationFormatted {
    if (duration == null) return '--:--';
    final value = duration!;
    final s = (value.inSeconds % 60).toString().padLeft(2, '0');
    final h = value.inHours;
    if (h > 0) {
      final m = (value.inMinutes % 60).toString().padLeft(2, '0');
      return '$h:$m:$s';
    }
    return '${value.inMinutes}:$s';
  }

  /// Converts this recommendation into a playable [Song] model.
  Song toSong({String sourceDeviceId = 'stream'}) {
    final cleanTitle = artist.isNotEmpty && !title.toLowerCase().contains(artist.toLowerCase())
        ? '$title - $artist'
        : title;
    return Song(
      id: 'stream_$videoId',
      title: cleanTitle,
      fileName: '$cleanTitle [$videoId].m4a',
      size: (duration?.inSeconds ?? 200) * 16000, // estimated byte size (~128kbps)
      checksum: 'stream_$videoId',
      sourceDeviceId: sourceDeviceId,
      artwork: thumbnailUrl,
      artist: artist.isEmpty ? null : artist,
      addedAt: DateTime.now(),
    );
  }

  @override
  String toString() => 'RecommendationItem($title - $artist [$videoId])';
}

/// A paged batch of recommendations with an optional continuation token.
class RecommendationBatch {
  final List<RecommendationItem> items;
  final String? continuationToken;

  const RecommendationBatch({
    required this.items,
    this.continuationToken,
  });

  bool get hasMore => continuationToken != null && continuationToken!.isNotEmpty;
}

/// Core recommendation engine that interfaces with YouTube Music's automix/radio
/// system and provides session de-duplication and offline local library fallbacks.
class RecommendationService {
  static HttpClient? _httpClient;
  static HttpClient get _client =>
      _httpClient ??= PearHttpClientFactory.create(
        connectionTimeout: const Duration(seconds: 5),
        idleTimeout: const Duration(seconds: 30),
        maxConnectionsPerHost: 6,
      );
  static const int _maxSessionHistory = 500;
  static final Set<String> _sessionPlayedVideoIds = {};
  static final Map<String, RecommendationBatch> _radioCache = {};
  static const int _maxCacheSize = 25;

  /// Closes the shared HTTP client on app shutdown.
  static void dispose() {
    _httpClient?.close(force: true);
    _httpClient = null;
  }

  // Regexes used on hot paths (radio seeds and search query generation for
  // every song). They are compiled once instead of per call.
  static final RegExp _videoIdOnly = RegExp(r'^[a-zA-Z0-9_-]{11}$');
  static final RegExp _bracketVideoId = RegExp(r'\[([a-zA-Z0-9_-]{11})\]');
  static final RegExp _urlVideoId =
      RegExp(r'(?:v=|\/)([a-zA-Z0-9_-]{11})(?:[&?]|\b)');
  static final RegExp _controlChars = RegExp(r'[\x00-\x1F\x7F]');
  static final RegExp _squareBrackets = RegExp(r'\[[^\]]*\]');
  static final RegExp _roundBrackets = RegExp(r'\([^)]*\)');
  static final RegExp _cjkTortoise = RegExp(r'【[^】]*】');
  static final RegExp _cjkCorner = RegExp(r'「[^」]*」');
  static final RegExp _cjkRound = RegExp(r'（[^）]*）');
  static final RegExp _fileExtension = RegExp(
    r'\.(mp3|m4a|flac|wav|ogg|webm|aac|opus|mp4)$',
    caseSensitive: false,
  );
  static final RegExp _leadingTrackNumber = RegExp(r'^\d+[\s\.\-_]+');
  static final RegExp _whitespaceRun = RegExp(r'\s+');
  static final RegExp _latinPrefix =
      RegExp(r"^([A-Za-z0-9\s\-_:',\.]+?)(?=\s*[^\x20-\x7E]|$)");
  static final RegExp _threeLatinLetters = RegExp(r'[A-Za-z]{3,}');
  static final RegExp _separatorPunctuation = RegExp(r'[|_/\\~]+');
  static final RegExp _nonSeedChars = RegExp(r'[^a-z0-9\s]');
  static final RegExp _anyBrackets = RegExp(r'[\[(（【「][^\])）】」]*[\])）】」]');
  static final RegExp _featuring = RegExp(r'\s(feat\.?|ft\.|featuring)\s.*$');
  static final RegExp _versionWords = RegExp(
    r'\b(remix(ed)?|slowed|reverb|sped up|speed up|nightcore|daycore|8d( audio)?|'
    r'bass boosted|lyrics?|lyric video|official|music video|video|audio|'
    r'visuali[sz]er|mv|edit|extended|version|instrumental|karaoke|remaster(ed)?)\b',
  );
  static final RegExp _nonKeyChars = RegExp(r'[^\p{L}\p{N}]+', unicode: true);

  /// The same song under any version: remix, slowed, sped up, lyric video,
  /// with or without the artist in the title. Recommendations skip a pick
  /// whose key is already in the queue.
  static String songKey(String title, String? artist) {
    var t = title.toLowerCase();
    final a = artist?.toLowerCase().trim() ?? '';
    if (a.length >= 2) t = t.replaceAll(a, ' ');
    final key = t
        .replaceAll(_anyBrackets, ' ')
        .replaceAll(_featuring, ' ')
        .replaceAll(_versionWords, ' ')
        .replaceAll(_nonKeyChars, '');
    return key.isNotEmpty ? key : title.toLowerCase().trim();
  }

  /// Normalizes any collection of song IDs or raw video IDs to 11-char video IDs.
  static Set<String> normalizeVideoIds(Iterable<String> ids) {
    final normalized = <String>{};
    for (final id in ids) {
      final clean = extractVideoId(id) ?? id;
      if (clean.isNotEmpty) {
        normalized.add(clean);
      }
    }
    return normalized;
  }

  /// Record a video ID or song ID as played in the current session so it won't be repeated.
  static void markPlayed(String id) {
    final cleanId = extractVideoId(id);
    if (cleanId != null) {
      _sessionPlayedVideoIds.remove(cleanId);
      _sessionPlayedVideoIds.add(cleanId);
      while (_sessionPlayedVideoIds.length > _maxSessionHistory) {
        _sessionPlayedVideoIds.remove(_sessionPlayedVideoIds.first);
      }
      DebugLog.write('[radio] Marked played videoId: $cleanId (session history: ${_sessionPlayedVideoIds.length})');
    }
  }

  /// Clears the session history.
  static void clearSessionHistory() {
    _sessionPlayedVideoIds.clear();
    DebugLog.write('[radio] Cleared session history');
  }

  @visibleForTesting
  static void setRadioBatchForTesting(String videoId, RecommendationBatch batch) {
    _radioCache[videoId] = batch;
  }

  @visibleForTesting
  static void setSeedVideoIdForTesting(String key, String videoId) {
    _seedVideoIdCache[key] = videoId;
  }

  @visibleForTesting
  static List<RecommendationItem> parseSongRowsForTesting(List rows) {
    final items = <RecommendationItem>[];
    _addSongRows(rows, items, <String>{}, rows.length);
    return items;
  }

  /// Tries to extract an 11-character YouTube video ID from a song ID, fileName, or title.
  static String? extractVideoId(String text) {
    final trimmed = text.trim();
    if (trimmed.length == 11 && _videoIdOnly.hasMatch(trimmed)) {
      return trimmed;
    }
    final m = _bracketVideoId.firstMatch(trimmed);
    if (m != null) return m.group(1);
    if (trimmed.startsWith('stream_')) {
      final sub = trimmed.replaceFirst('stream_', '');
      if (sub.length == 11) return sub;
    }
    final m2 = _urlVideoId.firstMatch(trimmed);
    if (m2 != null) return m2.group(1);
    return null;
  }

  /// Parses a duration string like "3:45" or "1:02:15" into a [Duration].
  static Duration? _parseDuration(String? text) {
    if (text == null || text.isEmpty) return null;
    final parts = text.trim().split(':');
    if (parts.length == 2) {
      final m = int.tryParse(parts[0]) ?? 0;
      final s = int.tryParse(parts[1]) ?? 0;
      return Duration(minutes: m, seconds: s);
    } else if (parts.length == 3) {
      final h = int.tryParse(parts[0]) ?? 0;
      final m = int.tryParse(parts[1]) ?? 0;
      final s = int.tryParse(parts[2]) ?? 0;
      return Duration(hours: h, minutes: m, seconds: s);
    }
    return null;
  }

  static final Map<String, String> _seedVideoIdCache = {};
  static const int _maxSeedCacheSize = 100;

  static void _cacheSeedVideoId(String key, String id) {
    if (_seedVideoIdCache.length >= _maxSeedCacheSize) {
      _seedVideoIdCache.remove(_seedVideoIdCache.keys.first);
    }
    _seedVideoIdCache[key] = id;
  }

  /// Generates prioritized search query candidates from a song's title and metadata.
  static List<String> generateSearchCandidates(Song song) {
    final candidates = <String>[];

    var base = song.title
        .replaceAll('\uFFFD', ' ')
        .replaceAll(_controlChars, ' ')
        .replaceAll(_squareBrackets, ' ')
        .replaceAll(_roundBrackets, ' ')
        .replaceAll(_cjkTortoise, '')
        .replaceAll(_cjkCorner, '')
        .replaceAll(_cjkRound, '')
        .replaceAll(_fileExtension, ' ')
        .replaceAll(_leadingTrackNumber, '')
        .replaceAll(_whitespaceRun, ' ')
        .trim();

    if (base.isNotEmpty) {
      // Extract clean Latin/alphanumeric prefix if followed by mojibake/corrupted unicode
      final latinPrefixMatch = _latinPrefix.firstMatch(base);
      if (latinPrefixMatch != null) {
        final latinPrefix = latinPrefixMatch.group(1)?.trim();
        if (latinPrefix != null && latinPrefix.length >= 4 && latinPrefix.contains(_threeLatinLetters)) {
          candidates.add(latinPrefix);
          if (latinPrefix.contains(' - ')) {
            final parts = latinPrefix.split(' - ').map((s) => s.trim()).where((s) => s.isNotEmpty).toList();
            if (parts.length >= 2) {
              candidates.add('${parts[1]} ${parts[0]}');
              candidates.add(parts[1]);
              candidates.add(parts[0]);
            }
          }
        }
      }

      // 1. Pipe and slash segment extraction
      final segments = <String>[];
      if (base.contains('|')) {
        segments.addAll(base.split('|').map((s) => s.trim()).where((s) => s.isNotEmpty));
      } else if (base.contains('//')) {
        segments.addAll(base.split('//').map((s) => s.trim()).where((s) => s.isNotEmpty));
      } else {
        segments.add(base);
      }

      for (final seg in segments) {
        final cleanSegMatch = _latinPrefix.firstMatch(seg);
        if (cleanSegMatch != null) {
          final p = cleanSegMatch.group(1)?.trim();
          if (p != null && p.isNotEmpty && p.length >= 4) candidates.add(p);
        }

        candidates.add(seg);
        if (seg.contains(' - ')) {
          final parts = seg.split(' - ').map((s) => s.trim()).where((s) => s.isNotEmpty).toList();
          if (parts.length >= 2) {
            candidates.add('${parts[1]} ${parts[0]}');
            candidates.add(parts[1]);
            candidates.add(parts[0]);
          }
        }
      }

      // 2. Cleaned base without special punctuation
      final cleanedBase = base.replaceAll(_separatorPunctuation, ' ').replaceAll(_whitespaceRun, ' ').trim();
      candidates.add(cleanedBase);
    }

    final seen = <String>{};
    final unique = <String>[];
    for (final c in candidates) {
      final key = c.toLowerCase().trim();
      if (key.isNotEmpty && key.length >= 2 && seen.add(key)) {
        unique.add(c);
      }
    }
    if (unique.isEmpty) unique.add(song.title.trim());
    return unique;
  }

  /// Cleans a song title or filename for accurate online searching.
  static String cleanSongQuery(Song song) {
    return generateSearchCandidates(song).first;
  }

  /// Resolves the YouTube video ID for a given [Song], querying search if necessary.
  static Future<String?> resolveSeedVideoId(Song song) async {
    final directId = extractVideoId(song.id) ?? extractVideoId(song.fileName);
    if (directId != null && directId.isNotEmpty) {
      return directId;
    }

    final candidates = generateSearchCandidates(song);
    for (final query in candidates) {
      final cacheKey = query.toLowerCase();
      if (_seedVideoIdCache.containsKey(cacheKey)) {
        return _seedVideoIdCache[cacheKey];
      }

      // Step 1: Direct Innertube Music Search
      try {
        final innertubeResults = await searchInnertubeSongs(query, limit: 1);
        if (innertubeResults.isNotEmpty) {
          final id = innertubeResults.first.videoId;
          _cacheSeedVideoId(cacheKey, id);
          return id;
        }
      } catch (e) {
        debugPrint('[RecommendationService] Innertube seed search error for "$query": $e');
      }

      // Step 2: YouTubeSearchService fallback
      try {
        final results = await YouTubeSearchService.search(query, limit: 1);
        if (results.isNotEmpty) {
          final id = results.first.videoId;
          _cacheSeedVideoId(cacheKey, id);
          return id;
        }
      } catch (e) {
        debugPrint('[RecommendationService] Search seed resolve failed for "$query": $e');
      }
    }

    return null;
  }

  /// Fetches an initial radio mix of ~25-50 contextually related songs for
  /// [song], with tracks by the same artist mixed in and other versions of
  /// one song kept to its first.
  static Future<RecommendationBatch> fetchRadio(
    Song song, {
    Set<String>? excludeVideoIds,
  }) async {
    final artist = song.artist?.trim() ?? '';
    final byArtist = artist.isEmpty ? null : _artistTracks(artist);
    final mix = await _fetchRadioMix(song, excludeVideoIds: excludeVideoIds);
    final exclude = {
      ...normalizeVideoIds(excludeVideoIds ?? const {}),
      ..._sessionPlayedVideoIds,
      ?extractVideoId(song.id),
    };
    return RecommendationBatch(
      items: mixInArtistTracks(
        song,
        mix.items,
        byArtist == null ? const [] : await byArtist,
        exclude: exclude,
      ),
      continuationToken: mix.continuationToken,
    );
  }

  static final Map<String, List<RecommendationItem>> _artistCache = {};

  static Future<List<RecommendationItem>> _artistTracks(String artist) async {
    final key = artist.toLowerCase();
    final cached = _artistCache[key];
    if (cached != null) return cached;
    final found = (await searchInnertubeSongs(artist, limit: 20))
        .where((i) => i.artist.toLowerCase() == key)
        .toList();
    if (found.isEmpty) return found; // a failed lookup is tried again next time
    if (_artistCache.length >= _maxCacheSize) {
      _artistCache.remove(_artistCache.keys.first);
    }
    _artistCache[key] = found;
    return found;
  }

  /// Puts one of [byArtist] after every two [mix] picks that are not already
  /// by the seed's artist (the radio often leans on the artist itself), and
  /// drops any item that is [seed] or an earlier pick in another version.
  @visibleForTesting
  static List<RecommendationItem> mixInArtistTracks(
    Song seed,
    List<RecommendationItem> mix,
    List<RecommendationItem> byArtist, {
    Set<String> exclude = const {},
  }) {
    final seenIds = {...exclude};
    final seenKeys = {songKey(seed.title, seed.artist)};
    bool fresh(RecommendationItem i) =>
        seenIds.add(i.videoId) && seenKeys.add(songKey(i.title, i.artist));
    final mixLeft = mix.where(fresh).toList();
    final artistLeft = byArtist.where(fresh).toList();
    final artist = seed.artist?.toLowerCase().trim() ?? '';
    final out = <RecommendationItem>[];
    var m = 0, a = 0;
    while (m < mixLeft.length || a < artistLeft.length) {
      var hadArtist = false;
      for (var k = 0; k < 2 && m < mixLeft.length; k++) {
        final pick = mixLeft[m++];
        hadArtist |= artist.isNotEmpty && pick.artist.toLowerCase() == artist;
        out.add(pick);
      }
      if (!hadArtist && a < artistLeft.length) out.add(artistLeft[a++]);
    }
    return out;
  }

  static Future<RecommendationBatch> _fetchRadioMix(
    Song song, {
    Set<String>? excludeVideoIds,
  }) async {
    final videoId = await resolveSeedVideoId(song);

    if (videoId != null && videoId.isNotEmpty) {
      if (_radioCache.containsKey(videoId)) {
        final cached = _radioCache[videoId]!;
        final freshItems = cached.items
            .where((item) =>
                !(excludeVideoIds?.contains(item.videoId) ?? false) &&
                !_sessionPlayedVideoIds.contains(item.videoId))
            .toList();
        if (freshItems.length >= 5) {
          DebugLog.write(
            '[radio] cache hit: $videoId -> ${freshItems.length} items '
            '(cached ${cached.items.length})',
          );
          return RecommendationBatch(
            items: freshItems,
            continuationToken: cached.continuationToken,
          );
        }
      }

      // Attempt 1: Multi-client Innertube next endpoint with RDAMVM automix
      final automixBatch = await _fetchInnertubeRadio(
        videoId,
        playlistPrefix: 'RDAMVM',
        excludeVideoIds: excludeVideoIds,
      );
      if (automixBatch.items.isNotEmpty) {
        _cacheRadioBatch(videoId, automixBatch);
        return automixBatch;
      }

      // Attempt 2: Innertube next endpoint with pure RD playlist
      final rdBatch = await _fetchInnertubeRadio(
        videoId,
        playlistPrefix: 'RD',
        excludeVideoIds: excludeVideoIds,
      );
      if (rdBatch.items.isNotEmpty) {
        _cacheRadioBatch(videoId, rdBatch);
        return rdBatch;
      }

      // Attempt 3: Innertube next endpoint without playlist (Up Next queue)
      final upNextBatch = await _fetchInnertubeRadio(
        videoId,
        playlistPrefix: null,
        excludeVideoIds: excludeVideoIds,
      );
      if (upNextBatch.items.isNotEmpty) {
        _cacheRadioBatch(videoId, upNextBatch);
        return upNextBatch;
      }
    }

    // Attempt 4: Fallback related tracks via Innertube song search & YouTube search automix
    final fallbackBatch = await _fetchFallbackRelated(song, videoId, excludeVideoIds: excludeVideoIds);
    if (fallbackBatch.items.isNotEmpty) {
      if (videoId != null) _cacheRadioBatch(videoId, fallbackBatch);
      return fallbackBatch;
    }

    return const RecommendationBatch(items: []);
  }

  static void _cacheRadioBatch(String videoId, RecommendationBatch batch) {
    DebugLog.write(
      '[radio] cached fresh batch: $videoId -> ${batch.items.length} items',
    );
    if (_radioCache.length >= _maxCacheSize) {
      _radioCache.remove(_radioCache.keys.first);
    }
    _radioCache[videoId] = batch;
  }

  static Future<RecommendationBatch> _fetchInnertubeRadio(
    String videoId, {
    String? playlistPrefix = 'RDAMVM',
    Set<String>? excludeVideoIds,
  }) async {
    final normalizedExclude = normalizeVideoIds(excludeVideoIds ?? const {});
    final clientConfigs = [
      {
        'endpoint': 'https://music.youtube.com/youtubei/v1/next',
        'clientName': 'WEB_REMIX',
        'clientVersion': '1.20260801.01.00',
        'userAgent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36',
        'referer': 'https://music.youtube.com/',
      },
      {
        'endpoint': 'https://music.youtube.com/youtubei/v1/next',
        'clientName': 'ANDROID_MUSIC',
        'clientVersion': '6.42.52',
        'userAgent': 'com.google.android.apps.youtube.music/6.42.52 (Linux; U; Android 14)',
        'referer': 'https://music.youtube.com/',
      },
      {
        'endpoint': 'https://www.youtube.com/youtubei/v1/next',
        'clientName': 'WEB',
        'clientVersion': '2.20260801.00.00',
        'userAgent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36',
        'referer': 'https://www.youtube.com/',
      },
    ];

    for (final cfg in clientConfigs) {
      try {
        final request = await _client
            .postUrl(Uri.parse(cfg['endpoint']!))
            .timeout(const Duration(seconds: 5));
        request.headers.set('Content-Type', 'application/json');
        request.headers.set('User-Agent', cfg['userAgent']!);
        request.headers.set('Referer', cfg['referer']!);

        final payload = <String, dynamic>{
          'context': {
            'client': {
              'clientName': cfg['clientName'],
              'clientVersion': cfg['clientVersion'],
              'hl': 'en',
              'gl': 'US',
            }
          },
          'videoId': videoId,
        };

        if (playlistPrefix != null) {
          payload['playlistId'] = '$playlistPrefix$videoId';
        }

        request.add(utf8.encode(jsonEncode(payload)));
        final response = await request.close().timeout(const Duration(seconds: 3));
        if (response.statusCode != 200) {
          await response.drain<void>();
          continue;
        }

        final respText = await response.transform(utf8.decoder).join().timeout(const Duration(seconds: 6));
        final data = jsonDecode(respText) as Map<String, dynamic>;

        final panel = data['contents']?['singleColumnMusicWatchNextResultsRenderer']
            ?['tabbedRenderer']?['watchNextTabbedResultsRenderer']?['tabs']?[0]
            ?['tabRenderer']?['content']?['musicQueueRenderer']?['content']
            ?['playlistPanelRenderer'];

        final rawItems = panel?['contents'] as List?;
        final items = <RecommendationItem>[];
        final seen = <String>{...normalizedExclude, ..._sessionPlayedVideoIds, videoId};

        if (rawItems != null && rawItems.isNotEmpty) {
          for (final item in rawItems) {
            final renderer = item['playlistPanelVideoRenderer'];
            if (renderer == null) continue;
            final vId = renderer['videoId'] as String?;
            if (vId == null || vId.isEmpty || seen.contains(vId)) continue;
            seen.add(vId);

            final titleRuns = renderer['title']?['runs'] as List?;
            final title = titleRuns != null && titleRuns.isNotEmpty
                ? titleRuns[0]['text'] as String? ?? 'Unknown Title'
                : 'Unknown Title';

            final bylineRuns = renderer['longBylineText']?['runs'] as List?;
            final artist = bylineRuns != null && bylineRuns.isNotEmpty
                ? bylineRuns[0]['text'] as String? ?? ''
                : '';

            final lengthRuns = renderer['lengthText']?['runs'] as List?;
            final lengthStr = lengthRuns != null && lengthRuns.isNotEmpty
                ? lengthRuns[0]['text'] as String?
                : null;

            final thumbs = renderer['thumbnail']?['thumbnails'] as List?;
            final thumbUrl = thumbs != null && thumbs.isNotEmpty
                ? thumbs.last['url'] as String?
                : null;

            items.add(
              RecommendationItem(
                videoId: vId,
                title: title,
                artist: artist,
                duration: _parseDuration(lengthStr),
                thumbnailUrl: thumbUrl,
              ),
            );
          }
        }

        String? continuationToken;
        final continuations = panel?['continuations'] as List?;
        if (continuations != null && continuations.isNotEmpty) {
          continuationToken = continuations[0]['nextContinuationData']?['continuation'] as String?;
        }

        if (items.isNotEmpty) {
          return RecommendationBatch(
            items: items,
            continuationToken: continuationToken,
          );
        }
      } catch (e) {
        debugPrint('[RecommendationService] Innertube client ${cfg['clientName']} failed: $e');
      }
    }
    return const RecommendationBatch(items: []);
  }

  static const int _maxSearchPages = 4;

  /// Searches Innertube Music directly for song tracks.
  ///
  /// YouTube Music returns search results 20 at a time. Pages past the first
  /// are fetched with the continuation token until [limit] songs are in, the
  /// results run out, or [_maxSearchPages] is reached. [onFirstPage] gets the
  /// first page as soon as it lands, so a caller can show it while the rest
  /// loads.
  static Future<List<RecommendationItem>> searchInnertubeSongs(
    String query, {
    int limit = 20,
    bool allowVideoResults = false,
    void Function(List<RecommendationItem> firstPage)? onFirstPage,
  }) async {
    const clientName = 'WEB_REMIX';
    const clientVersion = '1.20260801.01.00';
    const userAgent =
        'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36';

    final items = <RecommendationItem>[];
    final seen = <String>{};
    String? continuation;

    for (var page = 0; page < _maxSearchPages && items.length < limit; page++) {
      if (page > 0 && continuation == null) break;
      try {
        final request = await _client
            .postUrl(
              Uri.parse('https://music.youtube.com/youtubei/v1/search'),
            )
            .timeout(const Duration(seconds: 5));
        request.headers.set('Content-Type', 'application/json');
        request.headers.set('User-Agent', userAgent);
        request.headers.set('Referer', 'https://music.youtube.com/');

        final payload = {
          'context': {
            'client': {
              'clientName': clientName,
              'clientVersion': clientVersion,
              'hl': 'en',
              'gl': 'US',
            }
          },
          if (continuation != null)
            'continuation': continuation
          else ...{
            'query': query,
            if (!allowVideoResults)
              'params': 'EgWKAQIIAWoKEAUQCRADEAQQBQ==', // Song filter
          },
        };

        request.add(utf8.encode(jsonEncode(payload)));
        final response = await request.close().timeout(const Duration(seconds: 6));
        if (response.statusCode != 200) {
          await response.drain<void>();
          break;
        }

        final respText = await response.transform(utf8.decoder).join().timeout(const Duration(seconds: 6));
        final data = jsonDecode(respText) as Map<String, dynamic>;

        continuation = null;
        final shelves = <Map<String, dynamic>>[];
        if (page == 0) {
          final sections = data['contents']?['tabbedSearchResultsRenderer']?['tabs']?[0]
              ?['tabRenderer']?['content']?['sectionListRenderer']?['contents'] as List?;
          for (final sec in sections ?? const []) {
            // The unfiltered search (Nov 2026) puts each row in its own itemSectionRenderer.
            final shelf = sec['musicShelfRenderer'] ?? sec['itemSectionRenderer'];
            if (shelf is Map<String, dynamic>) shelves.add(shelf);
          }
        } else {
          final shelf = data['continuationContents']?['musicShelfContinuation'];
          if (shelf is Map<String, dynamic>) shelves.add(shelf);
        }

        final before = items.length;
        for (final shelf in shelves) {
          _addSongRows(shelf['contents'] as List?, items, seen, limit);
          continuation ??= (shelf['continuations'] as List?)?.firstOrNull
              ?['nextContinuationData']?['continuation'] as String?;
        }
        if (page == 0 && items.isNotEmpty) onFirstPage?.call(List.of(items));
        if (items.length == before) break;
      } catch (e) {
        debugPrint('[RecommendationService] Innertube search error (page $page): $e');
        break;
      }
    }
    return items;
  }

  static const _nonTrackKinds = {
    'Artist', 'Album', 'Single', 'EP', 'Playlist', 'Profile', 'Episode', 'Podcast',
  };

  static void _addSongRows(
    List? rows,
    List<RecommendationItem> items,
    Set<String> seen,
    int limit,
  ) {
    for (final row in rows ?? const []) {
      if (items.length >= limit) return;
      final renderer = row['musicResponsiveListItemRenderer'];
      if (renderer == null) continue;

      final flexCols = renderer['flexColumns'] as List?;
      if (flexCols == null || flexCols.isEmpty) continue;

      final titleRuns = flexCols[0]?['musicResponsiveListItemFlexColumnRenderer']
          ?['text']?['runs'] as List?;
      final title = titleRuns != null && titleRuns.isNotEmpty
          ? titleRuns[0]['text'] as String? ?? 'Unknown'
          : 'Unknown';

      String artist = '';
      String? lengthStr;
      if (flexCols.length > 1) {
        var subRuns = flexCols[1]?['musicResponsiveListItemFlexColumnRenderer']
            ?['text']?['runs'] as List?;
        // The mixed layout prefixes the type: "Song • Artist", "Album • ...".
        final kind = subRuns != null && subRuns.length >= 3
            ? subRuns[0]['text'] as String?
            : null;
        if (kind == 'Song' || kind == 'Video') {
          subRuns = subRuns!.sublist(2);
        } else if (_nonTrackKinds.contains(kind)) {
          continue;
        }
        if (subRuns != null && subRuns.isNotEmpty) {
          artist = subRuns[0]['text'] as String? ?? '';
          if (subRuns.length >= 3) {
            lengthStr = subRuns.last['text'] as String?;
          }
        }
      }

      final playNav = renderer['overlay']?['musicItemThumbnailOverlayRenderer']
          ?['content']?['musicPlayButtonRenderer']?['playNavigationEndpoint'];
      final vId = playNav?['watchEndpoint']?['videoId'] as String? ??
          renderer['playlistItemData']?['videoId'] as String?;

      if (vId == null || vId.isEmpty || !seen.add(vId)) continue;

      final thumbs = renderer['thumbnail']?['musicThumbnailRenderer']
          ?['thumbnail']?['thumbnails'] as List?;
      final thumbUrl = thumbs != null && thumbs.isNotEmpty
          ? thumbs.last['url'] as String?
          : null;

      items.add(
        RecommendationItem(
          videoId: vId,
          title: title,
          artist: artist,
          duration: _parseDuration(lengthStr),
          thumbnailUrl: thumbUrl,
          isLive: (renderer['badges'] as List?)?.any(
                (b) => b is Map && b.containsKey('liveBadgeRenderer'),
              ) ??
              false,
        ),
      );
    }
  }

  static Future<RecommendationBatch> _fetchFallbackRelated(
    Song song,
    String? videoId, {
    Set<String>? excludeVideoIds,
  }) async {
    try {
      final candidates = generateSearchCandidates(song);
      final seen = <String>{
        ...?excludeVideoIds,
        ..._sessionPlayedVideoIds,
        ?videoId,
      };
      final items = <RecommendationItem>[];

      for (final query in candidates) {
        // Strategy A: Innertube Music search for "$query"
        final innertubeMatches = await searchInnertubeSongs(query, limit: 20);
        for (final r in innertubeMatches) {
          if (seen.contains(r.videoId)) continue;
          seen.add(r.videoId);
          items.add(r);
        }

        if (items.length >= 10) break;

        // Strategy B: YouTubeSearchService for "$query mix"
        final results = await YouTubeSearchService.search('$query mix', limit: 20);
        for (final r in results) {
          if (seen.contains(r.videoId)) continue;
          seen.add(r.videoId);
          items.add(
            RecommendationItem(
              videoId: r.videoId,
              title: r.title,
              artist: r.author,
              duration: r.duration,
              thumbnailUrl: r.thumbnailUrl,
              isLive: r.isLive,
            ),
          );
        }

        if (items.length >= 5) break;
      }

      if (items.isNotEmpty) {
        return RecommendationBatch(items: items);
      }
      return const RecommendationBatch(items: []);
    } catch (e) {
      debugPrint('[RecommendationService] Fallback search error: $e');
      return const RecommendationBatch(items: []);
    }
  }

  /// Fetches the next paged batch of recommendations using a [continuationToken].
  static Future<RecommendationBatch> fetchContinuation(
    String continuationToken, {
    Set<String>? excludeVideoIds,
  }) async {
    final normalizedExclude = normalizeVideoIds(excludeVideoIds ?? const {});
    final clientConfigs = [
      {
        'clientName': 'WEB_REMIX',
        'clientVersion': '1.20260801.01.00',
        'userAgent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36',
        'referer': 'https://music.youtube.com/',
      },
    ];

    for (final cfg in clientConfigs) {
      try {
        final request = await _client
            .postUrl(
              Uri.parse('https://music.youtube.com/youtubei/v1/next'),
            )
            .timeout(const Duration(seconds: 5));
        request.headers.set('Content-Type', 'application/json');
        request.headers.set('User-Agent', cfg['userAgent']!);
        request.headers.set('Referer', cfg['referer']!);

        final body = jsonEncode({
          'context': {
            'client': {
              'clientName': cfg['clientName'],
              'clientVersion': cfg['clientVersion'],
              'hl': 'en',
              'gl': 'US',
            }
          },
          'continuation': continuationToken,
        });

        request.add(utf8.encode(body));
        final response = await request.close().timeout(const Duration(seconds: 6));
        if (response.statusCode != 200) {
          await response.drain<void>();
          continue;
        }

        final respText = await response.transform(utf8.decoder).join().timeout(const Duration(seconds: 6));
        final data = jsonDecode(respText) as Map<String, dynamic>;

        final continuations = data['continuationContents']?['playlistPanelContinuation'];
        final rawItems = continuations?['contents'] as List?;
        final items = <RecommendationItem>[];
        final seen = <String>{...normalizedExclude, ..._sessionPlayedVideoIds};

        if (rawItems != null && rawItems.isNotEmpty) {
          for (final item in rawItems) {
            final renderer = item['playlistPanelVideoRenderer'];
            if (renderer == null) continue;
            final vId = renderer['videoId'] as String?;
            if (vId == null || vId.isEmpty || seen.contains(vId)) continue;
            seen.add(vId);

            final titleRuns = renderer['title']?['runs'] as List?;
            final title = titleRuns != null && titleRuns.isNotEmpty
                ? titleRuns[0]['text'] as String? ?? 'Unknown Title'
                : 'Unknown Title';

            final bylineRuns = renderer['longBylineText']?['runs'] as List?;
            final artist = bylineRuns != null && bylineRuns.isNotEmpty
                ? bylineRuns[0]['text'] as String? ?? ''
                : '';

            final lengthRuns = renderer['lengthText']?['runs'] as List?;
            final lengthStr = lengthRuns != null && lengthRuns.isNotEmpty
                ? lengthRuns[0]['text'] as String?
                : null;

            final thumbs = renderer['thumbnail']?['thumbnails'] as List?;
            final thumbUrl = thumbs != null && thumbs.isNotEmpty
                ? thumbs.last['url'] as String?
                : null;

            items.add(
              RecommendationItem(
                videoId: vId,
                title: title,
                artist: artist,
                duration: _parseDuration(lengthStr),
                thumbnailUrl: thumbUrl,
              ),
            );
          }
        }

        String? nextToken;
        final nextContinuations = continuations?['continuations'] as List?;
        if (nextContinuations != null && nextContinuations.isNotEmpty) {
          nextToken = nextContinuations[0]['nextContinuationData']?['continuation'] as String?;
        }

        if (items.isNotEmpty) {
          return RecommendationBatch(
            items: items,
            continuationToken: nextToken,
          );
        }
      } catch (e) {
        debugPrint('[RecommendationService] fetchContinuation error: $e');
      }
    }
    return const RecommendationBatch(items: []);
  }

  /// Offline fallback: intelligently sorts existing [librarySongs] by matching
  /// artist names and keywords in [seedSong.title].
  static List<Song> getOfflineRecommendations(
    Song seedSong,
    List<Song> librarySongs, {
    Set<String>? excludeSongIds,
    int limit = 10,
  }) {
    final cap = limit.clamp(0, 10);
    if (librarySongs.isEmpty || cap == 0) return const [];

    final seedTokens = seedSong.title
        .toLowerCase()
        .replaceAll(_nonSeedChars, '')
        .split(_whitespaceRun)
        .where((t) => t.length > 2)
        .toSet();

    // Keep only the best batch, even in a library of thousands of songs.
    // Ties are resolved by title, then ID, independently of library order.
    final ranked = <({int score, String title, Song song})>[];
    for (final song in librarySongs) {
      if (song.id == seedSong.id ||
          (excludeSongIds?.contains(song.id) ?? false)) {
        continue;
      }
      final title = song.title.toLowerCase();
      var score = 0;
      for (final token in seedTokens) {
        if (title.contains(token)) score += 2;
      }
      if (ranked.length == cap && score < ranked.last.score) continue;
      final position = ranked.indexWhere((other) {
        if (score != other.score) return score > other.score;
        final byTitle = title.compareTo(other.title);
        if (byTitle != 0) return byTitle < 0;
        return song.id.compareTo(other.song.id) < 0;
      });
      if (position < 0 && ranked.length == cap) continue;
      if (ranked.length == cap) ranked.removeLast();
      ranked.insert(
        position < 0 ? ranked.length : position,
        (score: score, title: title, song: song),
      );
    }
    return [for (final entry in ranked) entry.song];
  }
}
