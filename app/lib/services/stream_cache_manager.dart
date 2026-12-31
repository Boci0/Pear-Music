import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/song.dart';
import 'backup_audio_engine.dart';
import 'debug_log.dart';
import 'external_source_service.dart';
import 'innertube_audio_engine.dart';
import 'library_service.dart';
import 'ram_audio_source.dart';
import 'recommendation_service.dart';
import 'resolved_link_cache.dart';
import 'youtube_service.dart';
import 'ytdlp_prewarmer.dart';

/// Why a stream fetch failed. Drives the playback error handling: only
/// [unavailable] tracks are skipped automatically; everything else stays on
/// the failed track with an explanation and a retry.
enum StreamFetchFailureKind {
  /// YouTube refused the request (HTTP 403 / bot check). Usually temporary.
  blocked,

  /// The video itself cannot be served (deleted, private, members-only).
  unavailable,

  /// Network trouble: timeouts, resets, no connection.
  network,

  /// yt-dlp is missing or broken on this device.
  engine,

  /// yt-dlp ran but could not read YouTube's pages, the signature of an
  /// out-of-date extractor. Fixed by updating yt-dlp, not by retrying.
  outdated,

  /// yt-dlp needs a JavaScript runtime (Deno) for this video and none is
  /// installed. Fixed by installing one, not by retrying.
  runtime,

  /// Anything not covered above.
  unknown,
}

/// A failed stream fetch with enough context to explain it to the user.
class StreamFetchFailure {
  final String videoId;
  final StreamFetchFailureKind kind;

  /// Raw technical detail (yt-dlp stderr, plugin error), kept for diagnostics.
  final String detail;

  const StreamFetchFailure({
    required this.videoId,
    required this.kind,
    required this.detail,
  });
}

/// High-speed ephemeral radio cache manager.
/// Streams audio directly into local disk files using optimized audio-only extractors.
/// A direct audio link yt-dlp resolved for a video, printed by the fetch
/// process just before it starts downloading. Playback streams from it right
/// away instead of waiting for the whole file to reach the cache.
class ResolvedStream {
  final String url;

  /// Request headers yt-dlp would use for this link (user agent and so on).
  final Map<String, String> headers;

  /// Container extension of the chosen format (webm, m4a).
  final String? ext;

  /// Exact size of the audio file in bytes, when YouTube reports it.
  final int? filesize;

  /// The cache file the fetch is writing, when playback should read that
  /// instead of requesting [url] itself (Android: YouTube blocks the phone's
  /// player from fetching the link directly, but not yt-dlp).
  final String? localPath;

  /// In-memory audio buffer being filled by the fast engine, allowing
  /// zero-disk-write early playback via [RamAudioSource].
  final RamAudioBuffer? ramBuffer;

  /// Optional ordered backup mirror URLs (e.g. Bilibili CDN fallbacks).
  final List<String> fallbackUrls;

  const ResolvedStream({
    required this.url,
    this.headers = const {},
    this.ext,
    this.filesize,
    this.localPath,
    this.ramBuffer,
    this.fallbackUrls = const [],
  });

  ResolvedStream withLocalPath(String path) => ResolvedStream(
    url: url,
    headers: headers,
    ext: ext,
    filesize: filesize,
    localPath: path,
    ramBuffer: ramBuffer,
    fallbackUrls: fallbackUrls,
  );
}

class StreamCacheManager {
  static const int maxCacheBytes = 500 * 1024 * 1024; // 500 MB cap
  static const int targetEvictionBytes = 400 * 1024 * 1024; // prune to 400 MB
  static const int maxTrackCount = 100;

  /// High-efficiency Opus-optimized audio format selector for desktop (~96-128 kbps Opus).
  /// Prioritizes Opus streams within 96-130 kbps, falling back to any Opus,
  /// then standard best audio.
  static const String desktopAudioFormatArg =
      'ba[acodec=opus][abr<=130]/ba[acodec=opus]/ba[ext=opus]/ba[abr<=128]/ba/bestaudio/b/best';

  /// Hardware-accelerated DSP audio format selector for Android (Format 140, AAC-LC 128 kbps .m4a).
  /// Enables native zero-CPU DSP offloading and minimizes background battery drain.
  static const String androidAudioFormatArg =
      '140/bestaudio[ext=m4a]/bestaudio[abr<=128]/bestaudio/ba';

  /// Platform-adaptive audio format selector:
  /// Uses hardware-accelerated AAC on Android, and high-efficiency Opus on desktop.
  static String get audioFormatArg => getAudioFormatArg();

  static String getAudioFormatArg() {
    if (!kIsWeb && Platform.isAndroid) {
      return androidAudioFormatArg;
    }
    return desktopAudioFormatArg;
  }

  static Set<String> _activeQueueVideoIds = {};
  /// Protects all tracks currently in the active queue from being evicted.
  static void setActiveQueueVideoIds(Iterable<String> ids) {
    _activeQueueVideoIds = ids.toSet();
  }

  /// Why a stream fetch failed. Playback uses this to decide between stopping
  /// on the track with a retry and skipping a track that can never play.
  /// YouTube's HTTP 403 / bot-check answers are usually temporary, so they
  /// must never be treated as "this song is gone".
  static final Map<String, StreamFetchFailure> _lastFetchFailures = {};

  /// Test seam: when set, replaces the real yt-dlp download step. Tests use it
  /// to simulate a failure (recording a failure via [recordFetchFailure]) or
  /// a cache hit without touching the network.
  @visibleForTesting
  static Future<File?> Function(String videoId, {required bool isPreload})?
      debugEnsureStreamCachedOverride;

  /// Maps a raw yt-dlp / plugin error into something playback can act on.
  static StreamFetchFailureKind classifyFetchFailure(String raw) {
    final s = raw.toLowerCase();
    // Check "gone for good" answers first: "Private video. Sign in if you have
    // been granted access" also contains "sign in", which must not win. These
    // are skipped: no amount of retrying makes them playable here.
    if (s.contains('private video') ||
        s.contains('video unavailable') ||
        s.contains('this video is unavailable') ||
        s.contains('no longer available') ||
        s.contains('has been removed') ||
        s.contains('members-only') ||
        s.contains('available to this channel') ||
        s.contains('removed by the uploader') ||
        s.contains('account associated with this video has been terminated') ||
        s.contains('not available in your country') ||
        s.contains('not made this video available') ||
        s.contains('confirm your age') ||
        s.contains('inappropriate for some users')) {
      return StreamFetchFailureKind.unavailable;
    }
    if (s.contains('403') ||
        s.contains('forbidden') ||
        s.contains('sign in to confirm') ||
        s.contains('not a bot') ||
        s.contains('botcheck') ||
        s.contains('bot check')) {
      return StreamFetchFailureKind.blocked;
    }
    if (s.contains('not installed') ||
        s.contains('no such file') ||
        s.contains('cannot find') ||
        s.contains('yt-dlp is missing')) {
      return StreamFetchFailureKind.engine;
    }
    if (s.contains('javascript runtime') ||
        s.contains('challenge solving failed') ||
        s.contains('signature solving failed')) {
      return StreamFetchFailureKind.runtime;
    }
    if (s.contains('unable to extract') ||
        s.contains('please report this issue') ||
        s.contains('nsig extraction failed') ||
        s.contains('signature extraction failed') ||
        s.contains('latest version using yt-dlp')) {
      return StreamFetchFailureKind.outdated;
    }
    if (s.contains('timed out') ||
        s.contains('timeout') ||
        s.contains('socket') ||
        s.contains('connection') ||
        s.contains('network') ||
        s.contains('unable to download video data') ||
        s.contains('read error') ||
        s.contains('getaddrinfo')) {
      return StreamFetchFailureKind.network;
    }
    return StreamFetchFailureKind.unknown;
  }

  /// Records why the last fetch of [videoId] failed, so the playback layer can
  /// explain it instead of silently moving on.
  static void recordFetchFailure(String videoId, String raw) {
    final kind = classifyFetchFailure(raw);
    _lastFetchFailures[videoId] = StreamFetchFailure(
      videoId: videoId,
      kind: kind,
      detail: raw.trim(),
    );
    // An out-of-date yt-dlp is fixed by a signed update, so start one now
    // (rate limited inside) instead of waiting for the next app launch.
    if (kind == StreamFetchFailureKind.outdated) {
      YoutubeService.noteResolverMayBeOutdated();
    }
    // The map only exists to carry one explanation to the caller; keep it tiny
    // so a long session of preload failures cannot grow it without bound.
    while (_lastFetchFailures.length > 40) {
      _lastFetchFailures.remove(_lastFetchFailures.keys.first);
    }
  }

  /// Removes and returns the failure recorded for [videoId], if any.
  static StreamFetchFailure? takeFetchFailure(String videoId) {
    return _lastFetchFailures.remove(videoId);
  }

  /// Drops yt-dlp's persistent player/session cache. A stale cached player is
  /// a common cause of HTTP 403 responses, so an explicit retry rebuilds it.
  static Future<void> refreshYtDlpCache() async {
    // Links resolved before a block are as suspect as the player cache.
    linkCache.clear();
    try {
      final dir = await getYtDlpCacheDirectory();
      if (await dir.exists()) {
        await dir.delete(recursive: true);
      }
      _ytdlpCacheDir = null;
      DebugLog.write('[cache] yt-dlp player cache refreshed for a clean retry');
    } catch (e) {
      DebugLog.write('[cache] could not refresh yt-dlp cache: $e');
    }
  }

  static Directory? _cacheDir;

  static const String _cacheDirName = 'peerm_radio_cache';

  static Future<Directory>? _cacheDirResolving;

  /// Gets or creates the radio stream cache directory.
  ///
  /// On desktop it lives in the app's own cache folder (local, not roaming),
  /// not in the system temp folder: Windows and cleanup tools treat temp as
  /// disposable, which quietly emptied the cache between sessions and turned
  /// preloaded tracks into cold plays. On Android the temporary directory is
  /// already the app's own cache, so it stays there.
  static Future<Directory> getCacheDirectory() async {
    final cached = _cacheDir;
    if (cached != null && await cached.exists()) return cached;
    return _cacheDirResolving ??= _resolveCacheDirectory().whenComplete(
      () => _cacheDirResolving = null,
    );
  }

  static bool get _cacheBelongsInAppCache =>
      !kIsWeb && (Platform.isWindows || Platform.isMacOS || Platform.isLinux);

  static Future<Directory> _resolveCacheDirectory() async {
    final Directory base;
    if (_cacheBelongsInAppCache) {
      base = await getApplicationCacheDirectory();
    } else {
      base = await getTemporaryDirectory();
    }
    final dir = Directory(p.join(base.path, _cacheDirName));
    if (_cacheBelongsInAppCache) {
      final temp = await getTemporaryDirectory();
      await adoptCacheFrom(Directory(p.join(temp.path, _cacheDirName)), dir);
    }
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    _cacheDir = dir;
    return dir;
  }

  /// One-time move of the cache from its old temp location, so tracks cached
  /// before the move are kept. Does nothing when the new folder already
  /// exists, the old one is gone, or both are the same folder; a failed move
  /// (another drive, a file in use) just leaves the old folder behind and the
  /// cache refills on its own.
  @visibleForTesting
  static Future<void> adoptCacheFrom(Directory oldDir, Directory newDir) async {
    try {
      if (p.equals(oldDir.path, newDir.path)) return;
      if (await newDir.exists() || !await oldDir.exists()) return;
      await newDir.parent.create(recursive: true);
      await oldDir.rename(newDir.path);
      DebugLog.write('[cache] Moved the stream cache to ${newDir.path}');
    } catch (e) {
      DebugLog.write('[cache] Could not move the old stream cache: $e');
    }
  }

  static Directory? _ytdlpCacheDir;

  /// Dedicated persistent cache directory for yt-dlp to preserve player JS functions and session tokens.
  static Future<Directory> getYtDlpCacheDirectory() async {
    if (_ytdlpCacheDir != null && await _ytdlpCacheDir!.exists()) {
      return _ytdlpCacheDir!;
    }
    final baseDir = await getCacheDirectory();
    final ytdlpCache = Directory(p.join(baseDir.path, '.ytdlp_cache'));
    if (!await ytdlpCache.exists()) {
      await ytdlpCache.create(recursive: true);
    }
    _ytdlpCacheDir = ytdlpCache;
    return ytdlpCache;
  }

  /// Test switch: build with `--dart-define=PM_FORCE_BACKUP_ENGINE=true` and
  /// every fetch skips yt-dlp and goes straight to the backup engine, so the
  /// backup can be tried on a device where yt-dlp works fine. Off (and compiled
  /// out) in normal builds.
  static const bool forceBackupEngine =
      bool.fromEnvironment('PM_FORCE_BACKUP_ENGINE');

  /// Whether a song yt-dlp could not fetch is tried once more with the backup
  /// engine (see [BackupAudioEngine]). Set from the Settings switch.
  static bool backupEngineEnabled = true;

  /// Which failures are worth a second engine. A video that is gone, a dead
  /// network, or YouTube refusing the connection (a bot check or rate limit)
  /// would fail the same way again, and trying again only adds load while the
  /// block is on; a missing, out-of-date or unexplained yt-dlp failure might
  /// not. (On a phone test the backup was rate limited a moment after yt-dlp
  /// got a bot check.)
  @visibleForTesting
  static bool backupEngineShouldRetry(StreamFetchFailureKind? kind) =>
      kind != StreamFetchFailureKind.unavailable &&
      kind != StreamFetchFailureKind.network &&
      kind != StreamFetchFailureKind.blocked;

  static final BackupEngineGuard _backupGuard = BackupEngineGuard();

  /// Whether a song is tried with the fast engine ([InnerTubeAudioEngine])
  /// before yt-dlp. Set from the Settings switch.
  static bool fastEngineEnabled = true;

  /// A test run never sends the fast engine's requests to YouTube; a test that
  /// feeds it through its own seams turns this on.
  @visibleForTesting
  static bool debugAllowFastEngineInTests = false;

  /// A test run never starts or downloads a desktop yt-dlp: a test that only
  /// checks whether the fallback was reached turns this on so a regression
  /// cannot touch the network.
  @visibleForTesting
  static bool debugSkipFallbackEngines = false;

  static final bool _underFlutterTest =
      !kIsWeb && Platform.environment.containsKey('FLUTTER_TEST');

  /// Records a file an engine just finished writing as a cache entry.
  static Future<void> _adoptFetchedFile(String videoId, File file) async {
    _lastFetchFailures.remove(videoId);
    final stat = await file.stat();
    final prevSize = _cachedFileSizes[videoId] ?? 0;
    _cachedVideoIds.add(videoId);
    _cachedFilePaths[videoId] = file.path;
    _cachedFileSizes[videoId] = stat.size;
    _cachedFileMtimes[videoId] = stat.modified;
    final nextTotal = _cachedTotalBytes - prevSize + stat.size;
    _setCachedTotalBytes(nextTotal < 0 ? 0 : nextTotal);
    unawaited(_enforceCacheQuotaAfterAdopt());
  }

  /// Adopts a completed [RamAudioBuffer] produced by [ExternalSourceService]
  /// into the LRU RAM cache so replays and preloads skip re-downloading.
  static void adoptExternalRamBuffer(String videoId, RamAudioBuffer buffer) {
    if (!buffer.isComplete) return;
    _adoptRamBuffer(videoId, buffer);
  }

  /// Adopts a completed disk file produced by [ExternalSourceService] into the
  /// disk cache index.
  static Future<void> adoptExternalCachedFile(String videoId, File file) =>
      _adoptFetchedFile(videoId, file);

  /// Tries the fast pure-Dart resolver for external sources (Bilibili/SoundCloud)
  /// before spawning `yt-dlp`. Streams packets into RAM (or disk for >24 MB
  /// tracks) so foreground plays start at 96 KB and preloads finish with zero
  /// subprocess cold-start.
  static Future<({File? file, bool cachedInRam})> _fetchExternalWithFastEngine(
    String videoId,
    Directory dir, {
    required int token,
    required bool isPreload,
    required int preloadSeq,
  }) async {
    if (_underFlutterTest && !debugAllowFastEngineInTests) {
      return (file: null, cachedInRam: false);
    }
    if (token != _downloadInvocationToken) {
      return (file: null, cachedInRam: false);
    }
    final entry = ExternalSourceService.lookup(videoId);
    if (entry == null || entry.isDirectStream) {
      return (file: null, cachedInRam: false);
    }
    bool isStale() =>
        token != _downloadInvocationToken ||
        _activeDownloadingVideoId != videoId ||
        (isPreload && _preloadFetchStale(preloadSeq, videoId));

    final prefetched = linkCache.take(videoId);
    final fast = prefetched != null
        ? (
            url: prefetched.url,
            ext: prefetched.ext ?? 'm4a',
            headers: prefetched.headers,
            fallbackUrls: prefetched.fallbackUrls,
          )
        : await ExternalSourceService.resolveFastStream(videoId);
    if (fast == null || fast.url.isEmpty || isStale()) {
      return (file: null, cachedInRam: false);
    }
    final stopwatch = Stopwatch()..start();

    if (ExternalSourceService.isHlsUrl(fast.url)) {
      final hls = await ExternalSourceService.startHlsVodRamStream(
        videoId: videoId,
        m3u8Url: fast.url,
        ext: fast.ext,
        headers: fast.headers,
        isStale: isStale,
      );
      if (hls == null || isStale()) {
        return (file: null, cachedInRam: false);
      }
      _publishResolvedStream(
        videoId,
        ResolvedStream(
          url: '',
          ext: fast.ext,
          ramBuffer: hls.buffer,
        ),
      );
      await hls.done;
      if (!hls.buffer.isComplete || isStale()) {
        return (file: null, cachedInRam: false);
      }
      _adoptRamBuffer(videoId, hls.buffer);
      DebugLog.write(
        '[cache] Fast external HLS buffered $videoId in RAM in '
        '${stopwatch.elapsedMilliseconds}ms '
        '(${(hls.buffer.length / 1024).round()} KB)',
      );
      return (file: null, cachedInRam: true);
    }

    final started = await ExternalSourceService.startHeaderedAudioStream(
      videoId: videoId,
      url: fast.url,
      ext: fast.ext,
      headers: fast.headers,
      fallbackUrls: fast.fallbackUrls,
      cacheDir: dir,
      isStale: isStale,
    );
    if (started == null || isStale()) {
      return (file: null, cachedInRam: false);
    }
    _publishResolvedStream(
      videoId,
      ResolvedStream(
        url: '',
        ext: fast.ext,
        filesize: started.expectedLength,
        ramBuffer: started.ramBuffer,
        localPath: started.localPath,
      ),
    );
    final file = await started.done;
    if (isStale()) return (file: null, cachedInRam: false);
    if (file != null) {
      await _adoptFetchedFile(videoId, file);
      DebugLog.write(
        '[cache] Fast external engine cached $videoId to disk in '
        '${stopwatch.elapsedMilliseconds}ms (${((await file.length()) / 1024).round()} KB)',
      );
      return (file: file, cachedInRam: false);
    }
    final buf = started.ramBuffer;
    if (buf == null || !buf.isComplete) {
      return (file: null, cachedInRam: false);
    }
    _adoptRamBuffer(videoId, buf);
    DebugLog.write(
      '[cache] Fast external engine buffered $videoId in RAM in '
      '${stopwatch.elapsedMilliseconds}ms '
      '(${(buf.length / 1024).round()} KB)',
    );
    return (file: null, cachedInRam: true);
  }

  // Stream foreground transfers from memory. Preloads go straight to
  // disk so memory compaction cannot force a second download. A play
  // joining a preload can read the growing file on either platform.
  static void Function(RamAudioBuffer, BackupAudioCandidate) _publishBuffer(
    String id,
  ) => (buffer, pick) => _publishResolvedStream(
    id,
    ResolvedStream(
      url: '',
      ext: buffer.ext,
      filesize: pick.bytes > 0 ? pick.bytes : null,
      ramBuffer: buffer,
    ),
  );

  static void Function(File, BackupAudioCandidate) _publishFile(String id) =>
      (temp, pick) => _publishResolvedStream(
        id,
        ResolvedStream(
          url: '',
          ext: p.extension(temp.path).replaceFirst('.', ''),
          filesize: pick.bytes > 0 ? pick.bytes : null,
          localPath: temp.path,
        ),
      );

  /// Tries the fast engine for [videoId]. Returns a record describing whether
  /// the track landed on disk or in the RAM cache.
  static Future<({File? file, bool cachedInRam})> _fetchWithFastEngine(
    String videoId,
    Directory dir, {
    required int token,
    required bool isPreload,
    required int preloadSeq,
  }) async {
    if (!fastEngineEnabled) return (file: null, cachedInRam: false);
    if (_underFlutterTest && !debugAllowFastEngineInTests) {
      return (file: null, cachedInRam: false);
    }
    if (token != _downloadInvocationToken) {
      return (file: null, cachedInRam: false);
    }
    final stopwatch = Stopwatch()..start();
    final result = await InnerTubeAudioEngine.fetch(
      videoId,
      dir: dir,
      preferAac: !_isDesktopEngine,
      writeToDisk: isPreload,
      shouldAbort: () =>
          token != _downloadInvocationToken ||
          _activeDownloadingVideoId != videoId ||
          (isPreload && _preloadFetchStale(preloadSeq, videoId)),
      onReadableBuffer: isPreload ? null : _publishBuffer(videoId),
      onReadableFile: _publishFile(videoId),
    );
    final buffer = result.buffer;
    if (buffer != null) {
      _adoptRamBuffer(videoId, buffer);
      DebugLog.write(
        '[cache] Fast engine buffered $videoId in RAM in '
        '${stopwatch.elapsedMilliseconds}ms '
        '(${(buffer.length / 1024).round()} KB)',
      );
      return (file: null, cachedInRam: true);
    }
    final file = result.file;
    if (result.error == InnerTubeAudioEngine.liveStreamError) {
      DebugLog.write('[cache] $videoId is a live stream, not caching it');
      _recordLiveVideo(videoId, DateTime.now());
      return (file: null, cachedInRam: false);
    }
    if (file == null) {
      if (result.error != 'cancelled') {
        DebugLog.write(
          '[cache] Fast engine could not fetch $videoId after '
          '${stopwatch.elapsedMilliseconds}ms (${result.error}), using yt-dlp',
        );
      }
      return (file: null, cachedInRam: false);
    }
    await _adoptFetchedFile(videoId, file);
    DebugLog.write(
      '[cache] Fast engine cached $videoId in ${stopwatch.elapsedMilliseconds}ms '
      '(${((await file.length()) / 1024).round()} KB)',
    );
    return (file: file, cachedInRam: false);
  }

  /// Fetches [videoId] with the backup engine after yt-dlp failed.
  static Future<({File? file, bool cachedInRam})> _fetchWithBackupEngine(
    String videoId,
    Directory dir, {
    required int token,
    required bool isPreload,
    required int preloadSeq,
  }) async {
    if (!backupEngineEnabled) return (file: null, cachedInRam: false);
    if (!backupEngineShouldRetry(_lastFetchFailures[videoId]?.kind)) {
      return (file: null, cachedInRam: false);
    }
    if (token != _downloadInvocationToken) {
      return (file: null, cachedInRam: false);
    }
    if (!_backupGuard.allow(videoId, DateTime.now())) {
      DebugLog.write('[cache] Backup engine is resting, not trying it for $videoId');
      return (file: null, cachedInRam: false);
    }
    DebugLog.write('[cache] yt-dlp could not fetch $videoId, trying the backup engine');
    final result = await BackupAudioEngine.fetch(
      videoId,
      dir: dir,
      preferAac: !_isDesktopEngine,
      writeToDisk: isPreload,
      shouldAbort: () =>
          token != _downloadInvocationToken ||
          _activeDownloadingVideoId != videoId ||
          (isPreload && _preloadFetchStale(preloadSeq, videoId)),
      onReadableBuffer: isPreload ? null : _publishBuffer(videoId),
      onReadableFile: _publishFile(videoId),
    );
    final buffer = result.buffer;
    if (buffer != null) {
      _backupGuard.recordSuccess(videoId);
      _adoptRamBuffer(videoId, buffer);
      DebugLog.write(
        '[cache] Backup engine buffered $videoId in RAM '
        '(${(buffer.length / 1024).round()} KB)',
      );
      return (file: null, cachedInRam: true);
    }
    final file = result.file;
    if (file == null) {
      DebugLog.write('[cache] Backup engine failed for $videoId: ${result.error}');
      // A cancelled play is not the engine's failure.
      if (result.error != 'cancelled') {
        _backupGuard.recordFailure(videoId, DateTime.now());
      }
      return (file: null, cachedInRam: false);
    }
    _backupGuard.recordSuccess(videoId);
    await _adoptFetchedFile(videoId, file);
    return (file: file, cachedInRam: false);
  }

  static const int maxRamCacheTracks = 2;
  static const int maxRamCacheBytes = 12 * 1024 * 1024;
  static final LinkedHashMap<String, RamAudioBuffer> _ramCache =
      LinkedHashMap();
  static int _ramCacheBytes = 0;
  static final Map<String, Future<File?>> _inFlightFlushes = {};

  /// Evicts idle completed RAM audio buffers (preserving active downloads,
  /// the next preloaded track, and optional [keepVideoId]) to reclaim Dart heap.
  static void compactRamCache({String? keepVideoId}) {
    final victims = <String>[];
    for (final key in _ramCache.keys) {
      if (key == keepVideoId ||
          key == _activeDownloadingVideoId ||
          key == _preservedPreloadVideoId) {
        continue;
      }
      victims.add(key);
    }
    for (final key in victims) {
      final removed = _ramCache.remove(key);
      if (removed != null) {
        final next = _ramCacheBytes - removed.length;
        _ramCacheBytes = next < 0 ? 0 : next;
      }
    }
  }

  /// Returns the completed in-memory buffer for [videoId] and marks it most
  /// recently used, or null if not buffered in RAM.
  static RamAudioBuffer? getRamCachedBuffer(String videoId) {
    final buf = _ramCache.remove(videoId);
    if (buf == null) return null;
    if (!buf.isComplete) {
      final next = _ramCacheBytes - buf.length;
      _ramCacheBytes = next < 0 ? 0 : next;
      return null;
    }
    _ramCache[videoId] = buf;
    return buf;
  }

  static void _adoptRamBuffer(String videoId, RamAudioBuffer buffer) {
    _lastFetchFailures.remove(videoId);
    final prev = _ramCache.remove(videoId);
    if (prev != null) {
      final next = _ramCacheBytes - prev.length;
      _ramCacheBytes = next < 0 ? 0 : next;
    }
    _ramCache[videoId] = buffer;
    _ramCacheBytes += buffer.length;
    while (_ramCacheBytes > maxRamCacheBytes ||
        _ramCache.length > maxRamCacheTracks) {
      String? victim;
      for (final key in _ramCache.keys) {
        if (key == videoId ||
            key == _activeDownloadingVideoId ||
            key == _preservedPreloadVideoId) {
          continue;
        }
        victim = key;
        break;
      }
      if (victim == null) break;
      final removed = _ramCache.remove(victim);
      if (removed != null) {
        final next = _ramCacheBytes - removed.length;
        _ramCacheBytes = next < 0 ? 0 : next;
        DebugLog.write(
          '[cache] Evicted $victim from RAM cache (${(removed.length / 1024).round()} KB)',
        );
      }
    }
  }

  /// Writes a completed RAM-cached track once atomically to the disk cache
  /// and removes it from the RAM LRU cache.
  static Future<File?> flushRamToDisk(String videoId) {
    final existingFlush = _inFlightFlushes[videoId];
    if (existingFlush != null) return existingFlush;
    final future = _flushRamToDiskImpl(videoId).whenComplete(() {
      _inFlightFlushes.remove(videoId);
    });
    _inFlightFlushes[videoId] = future;
    return future;
  }

  static Future<File?> _flushRamToDiskImpl(String videoId) async {
    final existingDisk = await getCachedFile(videoId);
    if (existingDisk != null) {
      final removed = _ramCache.remove(videoId);
      if (removed != null) {
        final next = _ramCacheBytes - removed.length;
        _ramCacheBytes = next < 0 ? 0 : next;
      }
      return existingDisk;
    }
    final buffer = _ramCache[videoId];
    if (buffer == null || !buffer.isComplete) return null;
    File? temp;
    try {
      final dir = await getCacheDirectory();
      final ext = buffer.ext.isEmpty ? 'webm' : buffer.ext;
      temp = File(p.join(dir.path, '$videoId.tmp.$ext'));
      final finalFile = File(p.join(dir.path, '$videoId.$ext'));
      if (await temp.exists()) await temp.delete();
      await buffer.writeTo(temp);
      if (await finalFile.exists()) await finalFile.delete();
      await temp.rename(finalFile.path);
      temp = null;
      await _adoptFetchedFile(videoId, finalFile);
      final removed = _ramCache.remove(videoId);
      if (removed != null) {
        final next = _ramCacheBytes - removed.length;
        _ramCacheBytes = next < 0 ? 0 : next;
      }
      DebugLog.write(
        '[cache] Flushed $videoId from RAM to disk (${(buffer.length / 1024).round()} KB)',
      );
      return finalFile;
    } catch (e) {
      DebugLog.write('[cache] Failed to flush $videoId from RAM to disk: $e');
      return null;
    } finally {
      if (temp != null) {
        try {
          if (await temp.exists()) await temp.delete();
        } catch (_) {}
      }
    }
  }

  @visibleForTesting
  static void clearRamCacheForTesting() {
    _ramCache.clear();
    _ramCacheBytes = 0;
  }

  static final Map<String, Completer<File?>> _inFlightDownloads = {};
  static final Set<String> _cachedVideoIds = {};
  static final Map<String, String> _cachedFilePaths = {};
  static final Map<String, int> _cachedFileSizes = {};
  static final Map<String, DateTime> _cachedFileMtimes = {};
  static DateTime? _lastFullQuotaScan;
  static const Duration _periodicSweepInterval = Duration(minutes: 10);
  static String? _warmedUpDirPath;
  static bool _disposed = false;
  static int _slidingWindowSequence = 0;
  static int _downloadInvocationToken = 0;
  static int _cachedTotalBytes = 0;

  static String _videoIdFromFileName(String name) {
    final rawName = p.basenameWithoutExtension(name);
    return rawName.contains('.') ? rawName.split('.').first : rawName;
  }

  /// Live notifier broadcasting current cache bytes for immediate reactive UI binding.
  static final ValueNotifier<int> cacheBytesNotifier = ValueNotifier<int>(0);

  static void _setCachedTotalBytes(int bytes) {
    _cachedTotalBytes = bytes;
    cacheBytesNotifier.value = bytes;
  }

  /// Whether a fetch is still writing [videoId]'s file. Such a file must not
  /// be handed out as a cache hit and must not be evicted while it grows.
  static bool _isFileWriteInProgress(String videoId) =>
      _inFlightDownloads.containsKey(videoId) ||
      _activeDownloadingVideoId == videoId ||
      _preservedPreloadVideoId == videoId;

  /// Returns live O(1) stats of cache size, track count, and active downloads.
  static ({int trackCount, int totalBytes, int inFlightCount}) getCacheStats() {
    return (
      trackCount: _cachedVideoIds.length,
      totalBytes: _cachedTotalBytes,
      inFlightCount: _inFlightDownloads.length,
    );
  }

  /// Pre-scans existing cache files on app launch for instantaneous lookup.
  static Future<void> warmUp() async {
    _disposed = false;
    final startBytes = _cachedTotalBytes;
    try {
      final dir = await getCacheDirectory();
      final files = await dir.list().where((e) => e is File).cast<File>().toList();
      int total = 0;
      final now = DateTime.now();
      for (final f in files) {
        final name = p.basename(f.path);
        final stat = await f.stat();
        if (name.contains('.tmp.') || name.contains('.part.') || name.startsWith('tmp_')) {
          if (now.difference(stat.modified) > const Duration(minutes: 2)) {
            try {
              await f.delete();
            } catch (_) {}
          }
          continue;
        }
        final id = _videoIdFromFileName(name);
        if (stat.size <= 50000) {
          if (!_isFileWriteInProgress(id) &&
              now.difference(stat.modified) > const Duration(minutes: 2)) {
            try {
              await f.delete();
            } catch (_) {}
          }
          continue;
        }
        _cachedVideoIds.add(id);
        _cachedFilePaths[id] = f.path;
        _cachedFileSizes[id] = stat.size;
        _cachedFileMtimes[id] = stat.modified;
        total += stat.size;
      }
      _warmedUpDirPath = dir.path;
      _lastFullQuotaScan = now;
      final concurrentDelta = _cachedTotalBytes - startBytes;
      _setCachedTotalBytes(total + (concurrentDelta > 0 ? concurrentDelta : 0));
      DebugLog.write('[cache] Warmed up ${_cachedVideoIds.length} tracks from disk cache');
      unawaited(enforceCacheQuota());
      if (!_underFlutterTest) {
        unawaited(YoutubeService.cleanupOrphanedTempDirs());
      }
    } catch (e) {
      debugPrint('[StreamCacheManager] warmUp error: $e');
    }
  }

  /// Synchronous memory check whether a track is cached on disk or in RAM.
  static bool isStreamCachedSync(String videoId) {
    return _cachedVideoIds.contains(videoId) ||
        (_ramCache[videoId]?.isComplete ?? false);
  }

  /// Returns the in-flight download future if this track is currently being cached.
  static Future<File?>? getInFlightDownload(String videoId) {
    return _inFlightDownloads[videoId]?.future;
  }

  /// Marks a cached track as just played. Eviction removes the tracks that
  /// were played longest ago, so songs played often stay cached instead of
  /// going first because they were downloaded early.
  static Future<void> markPlayed(File file) async {
    try {
      final now = DateTime.now();
      await file.setLastModified(now);
      final id = _videoIdFromFileName(p.basename(file.path));
      if (_cachedVideoIds.contains(id)) {
        _cachedFileMtimes[id] = now;
      }
    } catch (e) {
      DebugLog.write('[cache] could not mark ${p.basename(file.path)} as played: $e');
    }
  }

  /// Quick cache check: returns the cached file if it exists.
  ///
  /// A file a fetch is still writing is not a cache hit: the desktop and the
  /// embedded yt-dlp both write to the final name while they download, so
  /// serving that name mid-download plays a truncated file. Pass
  /// [allowWhileDownloading] from a fetch's own adoption after it finished
  /// writing.
  static Future<File?> getCachedFile(
    String videoId, {
    bool allowWhileDownloading = false,
  }) async {
    if (!allowWhileDownloading && _isFileWriteInProgress(videoId)) {
      return null;
    }
    // Avoid filesystem round trips on both the player and downloader
    // cache checks for an indexed miss. Writers still probe the final file.
    if (!allowWhileDownloading &&
        _warmedUpDirPath != null &&
        _warmedUpDirPath == _cacheDir?.path &&
        !_cachedVideoIds.contains(videoId) &&
        !_cachedFilePaths.containsKey(videoId)) {
      return null;
    }
    final dir = await getCacheDirectory();

    // Fast path: check the known path for this videoId before probing 25 names.
    final knownPath = _cachedFilePaths[videoId];
    if (knownPath != null && p.isWithin(dir.path, knownPath)) {
      final knownFile = File(knownPath);
      if (await knownFile.exists() && (await knownFile.length()) > 50000) {
        _cachedVideoIds.add(videoId);
        return knownFile;
      }
      _cachedFilePaths.remove(videoId);
      _cachedVideoIds.remove(videoId);
    }

    // Once warmUp() has indexed this cache directory, an absent ID cannot be
    // on disk unless a download just wrote it (which passes allowWhileDownloading).
    if (!allowWhileDownloading &&
        _warmedUpDirPath == dir.path &&
        !_cachedVideoIds.contains(videoId)) {
      return null;
    }

    // 1. Direct cache files: $videoId.$ext
    for (final ext in ['m4a', 'opus', 'webm', 'mp4', 'ogg', 'mp3']) {
      final f = File(p.join(dir.path, '$videoId.$ext'));
      if (await f.exists() && (await f.length()) > 50000) {
        _cachedVideoIds.add(videoId);
        _cachedFilePaths[videoId] = f.path;
        return f;
      }
    }
    final bare = File(p.join(dir.path, videoId));
    if (await bare.exists() && (await bare.length()) > 50000) {
      _cachedVideoIds.add(videoId);
      _cachedFilePaths[videoId] = bare.path;
      return bare;
    }

    // 2. Backward compatibility with legacy tagged files: $videoId.*.$ext
    for (final tag in ['standard', 'high', 'dataSaver']) {
      for (final ext in ['opus', 'm4a', 'webm', 'mp4', 'ogg', 'mp3']) {
        final f = File(p.join(dir.path, '$videoId.$tag.$ext'));
        if (await f.exists() && (await f.length()) > 50000) {
          _cachedVideoIds.add(videoId);
          _cachedFilePaths[videoId] = f.path;
          return f;
        }
      }
    }

    return null;
  }

  /// Deletes a cached file that turned out not to play and forgets it, so
  /// it is fetched again rather than still counted as cached. Files outside
  /// the cache (a library copy) are left alone.
  static Future<void> evictUnplayable(File file) async {
    try {
      final dir = await getCacheDirectory();
      if (!p.isWithin(dir.path, file.path)) return;
      final videoId = _videoIdFromFileName(p.basename(file.path));
      _cachedVideoIds.remove(videoId);
      _cachedFilePaths.remove(videoId);
      final trackedSize = _cachedFileSizes.remove(videoId);
      _cachedFileMtimes.remove(videoId);
      if (await file.exists()) {
        final len = await file.length();
        await file.delete();
        final delta = trackedSize ?? len;
        _setCachedTotalBytes(
          _cachedTotalBytes - delta < 0 ? 0 : _cachedTotalBytes - delta,
        );
      } else if (trackedSize != null) {
        _setCachedTotalBytes(
          _cachedTotalBytes - trackedSize < 0
              ? 0
              : _cachedTotalBytes - trackedSize,
        );
      }
    } catch (e) {
      DebugLog.write('[cache] could not evict ${p.basename(file.path)}: $e');
    }
  }

  /// Inspects any cached file details on disk for a given [videoId].
  static Future<({bool isCached, String? filePath, int? fileSize, String? ext})> inspectTrackCache(String videoId) async {
    try {
      final file = await getCachedFile(videoId);
      if (file != null && await file.exists()) {
        final len = await file.length();
        final ext = p.extension(file.path).replaceFirst('.', '');
        return (
          isCached: true,
          filePath: file.path,
          fileSize: len,
          ext: ext,
        );
      }
    } catch (e) {
      DebugLog.write('[cache] cached file lookup failed: $e');
    }
    return (
      isCached: false,
      filePath: null,
      fileSize: null,
      ext: null,
    );
  }

  /// Prefix of the line the desktop fetch prints once the format is chosen
  /// (see [_desktopStreamArgs]), so it can be told apart from anything else
  /// yt-dlp writes to stdout.
  static const String streamLinePrefix = 'PEARSTREAM ';

  /// Parses a stream line printed by yt-dlp into a [ResolvedStream], or null
  /// when [line] is not one (or is malformed).
  @visibleForTesting
  static ResolvedStream? parseStreamLine(String line) {
    final trimmed = line.trim();
    if (!trimmed.startsWith(streamLinePrefix)) return null;
    try {
      final data = jsonDecode(trimmed.substring(streamLinePrefix.length));
      if (data is! Map) return null;
      final url = data['url'];
      if (url is! String || !url.startsWith('http')) return null;
      final rawHeaders = data['http_headers'];
      final headers = <String, String>{};
      if (rawHeaders is Map) {
        rawHeaders.forEach((key, value) {
          if (key is String && value is String) headers[key] = value;
        });
      }
      final ext = data['ext'];
      final filesize = data['filesize'];
      return ResolvedStream(
        url: url,
        headers: headers,
        ext: ext is String ? ext : null,
        filesize: filesize is int && filesize > 0 ? filesize : null,
      );
    } catch (_) {
      return null;
    }
  }

  /// Links printed by fetches that are still running, keyed by video id, so a
  /// caller that joins an in-flight fetch late still gets the link.
  static final Map<String, ResolvedStream> _resolvedStreams = {};

  /// Callers waiting for a video's link (see [ensureStreamCached]'s
  /// `onStreamUrl`).
  static final Map<String, List<void Function(ResolvedStream)>>
      _streamListeners = {};

  /// Test seam: acts as if the running fetch for [videoId] printed [stream].
  @visibleForTesting
  static void debugPublishResolvedStream(
    String videoId,
    ResolvedStream stream,
  ) => _publishResolvedStream(videoId, stream);

  static void _publishResolvedStream(String videoId, ResolvedStream stream) {
    _resolvedStreams[videoId] = stream;
    final listeners = _streamListeners[videoId];
    if (listeners == null) return;
    for (final listener in List.of(listeners)) {
      listener(stream);
    }
  }

  /// Video id of each running Android fetch, keyed by its process id, so a
  /// link the plugin reports can be matched to its video.
  static final Map<String, String> _androidFetchVideoIds = {};

  /// Output file of each running Android fetch, keyed by its process id.
  static final Map<String, String> _androidFetchPaths = {};
  static bool _androidLinkHandlerInstalled = false;

  /// Listens for the Android plugin's `streamResolved` calls: the embedded
  /// yt-dlp prints the same stream line as the desktop fetch, and the plugin
  /// forwards it (with the process id) as soon as it appears.
  static void _installAndroidLinkHandler() {
    if (_androidLinkHandlerInstalled) return;
    _androidLinkHandlerInstalled = true;
    const MethodChannel(
      'peerm/ytdlp',
    ).setMethodCallHandler(handleAndroidPluginCall);
  }

  /// Handles calls from the Android yt-dlp plugin (see
  /// [_installAndroidLinkHandler]).
  @visibleForTesting
  static Future<Object?> handleAndroidPluginCall(MethodCall call) async {
    if (call.method != 'streamResolved') return null;
    final args = call.arguments;
    if (args is! Map) return null;
    final processId = args['processId'];
    final line = args['line'];
    if (processId is! String || line is! String) return null;
    final videoId = _androidFetchVideoIds[processId];
    final parsed = parseStreamLine(line);
    if (videoId != null && parsed != null) {
      // Playback reads the file yt-dlp is writing rather than the link:
      // YouTube turns the phone's player away when it requests it directly.
      final path = _androidFetchPaths[processId];
      final stream = path == null ? parsed : parsed.withLocalPath(path);
      DebugLog.write('[cache] Android stream ready for $videoId (file: $path)');
      _publishResolvedStream(videoId, stream);
    }
    return null;
  }

  /// Test seam: registers a running Android fetch, as the embedded download
  /// path does, so [handleAndroidPluginCall] can match its links.
  @visibleForTesting
  static void debugTrackAndroidFetch(
    String processId,
    String videoId, {
    String? outputPath,
  }) {
    _androidFetchVideoIds[processId] = videoId;
    if (outputPath != null) _androidFetchPaths[processId] = outputPath;
  }

  static String? _activeDownloadingVideoId;
  static bool _isActiveDownloadPreload = false;
  static String? _activeProcessId;
  static Process? _activeDesktopProcess;

  /// The video whose preload the UI asked to preserve while it starts playing
  /// it (see [cancelPreload]): the preload sequence is over, but the fetch
  /// itself is exactly what playback wants.
  static String? _preservedPreloadVideoId;

  /// Whether a preload fetch started with [seq] for [videoId] has been
  /// abandoned. A preserved fetch is not abandoned even though its sequence
  /// number is stale.
  static bool _preloadFetchStale(int seq, String videoId) =>
      seq != _slidingWindowSequence && videoId != _preservedPreloadVideoId;

  /// Kills the running desktop fetch process, if any. Cancellation frees the
  /// single connection immediately, which is what keeps skips and foreground
  /// plays snappy; the pre-booted spare is idle and is left alone.
  static void _killActiveDesktopEngine() {
    final process = _activeDesktopProcess;
    if (process != null) {
      _activeDesktopProcess = null;
      try {
        YoutubeService.killProcessTree(process.pid);
      } catch (_) {}
    }
  }

  /// Options for a desktop stream fetch. The URL and the `-o` template are
  /// added per invocation (see [YtDlpPrewarmer.buildStdinArgs]).
  ///
  /// The `--print` line hands playback the chosen format's direct link (plus
  /// the headers to fetch it with) as soon as the format is picked, before
  /// the download starts, so a track can play while it is still being
  /// cached. `--print` normally implies a dry run, hence `--no-simulate`.
  /// Every fetch prints it (preloads just ignore it), which keeps the args
  /// identical so the pre-booted spare process always matches. The Android
  /// plugin adds the same line to its downloads (see YtDlpPlugin.kt).
  ///
  /// With [skipPlayerJs] yt-dlp only takes formats that need nothing from
  /// YouTube's player code. Most videos offer one, and it skips downloading
  /// that code and solving its JavaScript challenges (seconds on a desktop,
  /// about 8 s on a phone). A fetch that finds no such format retries without.
  /// Resolves [videoId] to its upstream URL (external source URL when
  /// registered via [ExternalSourceService], otherwise default watch URL).
  static String resolveTargetUrl(String videoId) =>
      ExternalSourceService.lookup(videoId)?.url ??
      'https://www.youtube.com/watch?v=$videoId';

  static List<String> _desktopStreamArgs(
    String ytdlpCachePath, {
    bool skipPlayerJs = true,
    bool externalSource = false,
  }) {
    return [
      '--no-simulate',
      '--print',
      'video:$streamLinePrefix%(.{url,http_headers,ext,filesize})j',
      '-f',
      getAudioFormatArg(),
      '--cache-dir',
      ytdlpCachePath,
      if (!externalSource) ...[
        '--extractor-args',
        skipPlayerJs
            ? 'youtube:skip=webpage,authcheck,translated_subs,hls;player_skip=js'
            : 'youtube:skip=webpage,authcheck,translated_subs,hls',
      ],
      '--no-playlist',
      '--no-part',
      '--no-mtime',
      // Warnings stay on: a missing JavaScript runtime only shows up there.
      '--no-check-certificates',
      '--quiet',
      '--force-ipv4',
      '--concurrent-fragments',
      '2',
      '--http-chunk-size',
      '5M',
      '--buffer-size',
      '64k',
      '--socket-timeout',
      '10',
      '--retries',
      '2',
      '--extractor-retries',
      '1',
    ];
  }

  static bool get _isDesktopEngine => !kIsWeb && !Platform.isAndroid;

  /// Links resolved ahead of a play by [prefetchLink].
  static final ResolvedLinkCache linkCache = ResolvedLinkCache();

  /// Whether links are resolved ahead of a play at all. Set
  /// `PEERM_LINK_PREFETCH=0` to turn it off.
  static bool get linkPrefetchEnabled =>
      _linkPrefetchEnabled ??= _readLinkPrefetchEnabled();

  static bool? _linkPrefetchEnabled;

  static bool _readLinkPrefetchEnabled() {
    try {
      final raw = Platform.environment['PEERM_LINK_PREFETCH']?.toLowerCase();
      if (raw == '0' || raw == 'false' || raw == 'off') return false;
    } catch (_) {}
    return true;
  }

  @visibleForTesting
  static void setLinkPrefetchEnabledForTesting(bool? value) =>
      _linkPrefetchEnabled = value;

  static Process? _linkPrefetchProcess;
  static String? _linkPrefetchVideoId;

  /// Longest a link lookup may take before it is given up on.
  static const Duration _linkPrefetchTimeout = Duration(seconds: 25);

  /// Options for a link-only lookup: the same format choice and yt-dlp cache
  /// as a fetch, but without `--no-simulate`, so nothing is downloaded.
  static List<String> _linkPrefetchArgs(String ytdlpCachePath) {
    return [
      '--print',
      'video:$streamLinePrefix%(.{url,http_headers,ext,filesize})j',
      '-f',
      getAudioFormatArg(),
      '--cache-dir',
      ytdlpCachePath,
      '--extractor-args',
      'youtube:skip=webpage,authcheck,translated_subs,hls;player_skip=js',
      '--no-playlist',
      '--quiet',
      '--force-ipv4',
      '--socket-timeout',
      '10',
      '--extractor-retries',
      '1',
    ];
  }

  /// Resolves the direct audio link for [videoId] in the background and keeps
  /// it in [linkCache], so a play of a track nobody could preload (a pick
  /// from a list) starts from that link instead of waiting for yt-dlp.
  ///
  /// Meant for a cheap signal such as the pointer resting on a row. It never
  /// competes with real work: it does nothing while a download is running,
  /// uses its own process (the pre-booted spare stays for the real fetch),
  /// and is cancelled the moment a fetch starts. Failures are only logged.
  static Future<void> prefetchLink(String videoId) async {
    if (!linkPrefetchEnabled || videoId.isEmpty) return;
    if (_activeDownloadingVideoId != null) return;
    if (_linkPrefetchVideoId == videoId) return;
    if (linkCache.contains(videoId) || isStreamCachedSync(videoId)) return;

    // External Bilibili/SoundCloud tracks resolve via fast pure-Dart HTTP
    // (works on Windows and Android without spawning yt-dlp).
    if (ExternalSourceService.isExternalId(videoId)) {
      _linkPrefetchVideoId = videoId;
      try {
        final stopwatch = Stopwatch()..start();
        final fast = await ExternalSourceService.resolveFastStream(videoId);
        if (fast != null && fast.url.isNotEmpty && _linkPrefetchVideoId == videoId) {
          linkCache.put(
            videoId,
            ResolvedStream(
              url: fast.url,
              ext: fast.ext,
              headers: fast.headers,
              fallbackUrls: fast.fallbackUrls,
            ),
          );
          if (ExternalSourceService.isHlsUrl(fast.url)) {
            await ExternalSourceService.prefetchHlsManifest(
              videoId,
              fast.url,
              headers: fast.headers,
            );
          }
          DebugLog.write(
            '[prefetch] Fast external link for $videoId ready in ${stopwatch.elapsedMilliseconds}ms',
          );
        }
      } catch (_) {} finally {
        if (_linkPrefetchVideoId == videoId) _linkPrefetchVideoId = null;
      }
      return;
    }

    if (!_isDesktopEngine) return;
    cancelLinkPrefetch();
    _linkPrefetchVideoId = videoId;
    Process? process;
    try {
      final bin = await YoutubeService.ytDlpPath();
      if (bin == null || _linkPrefetchVideoId != videoId) return;
      final ytdlpCache = await getYtDlpCacheDirectory();
      // A fetch may have started while the paths were being looked up.
      if (_linkPrefetchVideoId != videoId || _activeDownloadingVideoId != null) {
        return;
      }
      final stopwatch = Stopwatch()..start();
      process = await Process.start(bin, [
        ..._linkPrefetchArgs(ytdlpCache.path),
        'https://www.youtube.com/watch?v=$videoId',
      ]);
      if (_linkPrefetchVideoId != videoId) {
        YoutubeService.killProcessTree(process.pid);
        return;
      }
      _linkPrefetchProcess = process;
      // The link is kept the moment its line is read: yt-dlp is done with the
      // useful part then, and the stdout pipe can stay open for a while after
      // the process ends, so the end of the stream is not waited for.
      var stored = false;
      final stdout = process.stdout
          .transform(const Utf8Decoder(allowMalformed: true))
          .transform(const LineSplitter())
          .listen((line) {
        if (stored || _linkPrefetchVideoId != videoId) return;
        final stream = parseStreamLine(line);
        if (stream == null) return;
        stored = true;
        linkCache.put(videoId, stream);
        DebugLog.write(
          '[prefetch] Link for $videoId ready in ${stopwatch.elapsedMilliseconds}ms',
        );
      }, onError: (_) {});
      unawaited(process.stderr.drain<void>().catchError((_) {}));
      await process.exitCode.timeout(_linkPrefetchTimeout);
      unawaited(stdout.cancel());
    } on TimeoutException {
      DebugLog.write('[prefetch] Link lookup for $videoId timed out');
      if (process != null) YoutubeService.killProcessTree(process.pid);
    } catch (e) {
      DebugLog.write('[prefetch] Link lookup for $videoId failed: $e');
    } finally {
      if (identical(_linkPrefetchProcess, process)) {
        _linkPrefetchProcess = null;
      }
      if (_linkPrefetchVideoId == videoId) _linkPrefetchVideoId = null;
    }
  }

  /// Videos the fast engine found to be live, and when. The cache skips them
  /// while they are (there is no file to fetch) and playback uses
  /// [resolveLiveLink]. The finding expires: a broadcast ends and becomes an
  /// ordinary video, which the next play then checks again and caches.
  static final Map<String, DateTime> _liveVideoIds = {};
  static const Duration _liveRecheckAfter = Duration(minutes: 30);
  static const int _maxLiveEntries = 200;

  static void _recordLiveVideo(String videoId, DateTime since) {
    final now = DateTime.now();
    _liveVideoIds.removeWhere((_, at) => now.difference(at) > _liveRecheckAfter);
    _liveVideoIds[videoId] = since;
    while (_liveVideoIds.length > _maxLiveEntries) {
      _liveVideoIds.remove(_liveVideoIds.keys.first);
    }
  }

  /// Test seam: records [videoId] as found live at [since].
  @visibleForTesting
  static void debugMarkLive(String videoId, DateTime since) =>
      _recordLiveVideo(videoId, since);

  static bool isKnownLive(String videoId) {
    final since = _liveVideoIds[videoId];
    if (since == null) return false;
    if (DateTime.now().difference(since) > _liveRecheckAfter) {
      _liveVideoIds.remove(videoId);
      return false;
    }
    return true;
  }

  /// Resolves the HLS link of a live stream. YouTube offers live audio only
  /// as HLS, which the cache fetch skips for speed, so this asks yt-dlp
  /// without that skip. Nothing is downloaded. Null when it fails.
  static Future<ResolvedStream?> resolveLiveLink(String videoId) async {
    final url = resolveTargetUrl(videoId);
    final isExternal = ExternalSourceService.isExternalId(videoId);
    try {
      if (YoutubeService.isEmbeddedYtDlpSupported) {
        final link = await const MethodChannel('peerm/ytdlp')
            .invokeMethod<String>('getStreamUrl', {'url': url, 'live': true})
            .timeout(_linkPrefetchTimeout);
        return link == null ? null : ResolvedStream(url: link);
      }
      final bin = await YoutubeService.ytDlpPath();
      if (bin == null) return null;
      final ytdlpCache = await getYtDlpCacheDirectory();
      // shortcut: a lookup that times out leaves its yt-dlp to exit on its
      // own (--socket-timeout bounds it); track the process if that bites.
      final result = await Process.run(bin, [
        '--print',
        'video:$streamLinePrefix%(.{url,http_headers,ext})j',
        '-f',
        'bestaudio/best',
        '--cache-dir',
        ytdlpCache.path,
        if (!isExternal) ...[
          '--extractor-args',
          'youtube:skip=webpage,authcheck,translated_subs',
        ],
        '--no-playlist',
        '--quiet',
        '--force-ipv4',
        '--socket-timeout',
        '10',
        url,
      ]).timeout(_linkPrefetchTimeout);
      for (final line in LineSplitter.split('${result.stdout}')) {
        final stream = parseStreamLine(line);
        if (stream != null) return stream;
      }
      DebugLog.write('[cache] No live link for $videoId: ${'${result.stderr}'.trim()}');
      // Recorded so playback says what happened (a bot check reads as
      // "blocked, tap play to retry") instead of a bare "couldn't load".
      recordFetchFailure(videoId, '${result.stderr}');
    } catch (e) {
      DebugLog.write('[cache] Live link lookup for $videoId failed: $e');
      recordFetchFailure(videoId, '$e');
    }
    return null;
  }

  /// A picture-only link for [videoId], at most [maxHeight] lines tall, from
  /// yt-dlp (the desktop binary or the phone's embedded one). The fallback
  /// for the video when the fast engine is resting or its links are refused.
  /// Nothing is downloaded. Null when it fails.
  static Future<ResolvedStream?> resolveVideoLink(
    String videoId, {
    int maxHeight = 720,
  }) async {
    final url = resolveTargetUrl(videoId);
    if (YoutubeService.isEmbeddedYtDlpSupported) {
      // The phone's embedded yt-dlp prints the same line the desktop one does.
      try {
        final line = await const MethodChannel('peerm/ytdlp')
            .invokeMethod<String>('getVideoLink', {
              'url': url,
              'maxHeight': maxHeight,
            })
            .timeout(_linkPrefetchTimeout);
        final stream = line == null ? null : parseStreamLine(line);
        if (stream == null) {
          DebugLog.write('[video] no picture link for $videoId from yt-dlp');
        }
        return stream;
      } catch (e) {
        DebugLog.write('[video] picture link lookup for $videoId failed: $e');
        return null;
      }
    }
    try {
      final bin = await YoutubeService.ytDlpPath();
      if (bin == null) return null;
      final ytdlpCache = await getYtDlpCacheDirectory();
      final result = await Process.run(bin, [
        '--print',
        'video:$streamLinePrefix%(.{url,http_headers,ext})j',
        '-f',
        'bv*[height<=$maxHeight][vcodec^=avc1]/bv*[height<=$maxHeight]'
            '/b[height<=$maxHeight]',
        '--cache-dir',
        ytdlpCache.path,
        '--no-playlist',
        '--quiet',
        '--force-ipv4',
        '--socket-timeout',
        '10',
        url,
      ]).timeout(_linkPrefetchTimeout);
      for (final line in LineSplitter.split('${result.stdout}')) {
        final stream = parseStreamLine(line);
        if (stream != null) return stream;
      }
      DebugLog.write(
        '[video] no picture link for $videoId from yt-dlp: '
        '${'${result.stderr}'.trim()}',
      );
    } catch (e) {
      DebugLog.write('[video] picture link lookup for $videoId failed: $e');
    }
    return null;
  }

  /// Stops a running link lookup (a real fetch is about to use the
  /// connection, or the app is closing).
  static void cancelLinkPrefetch() {
    final process = _linkPrefetchProcess;
    _linkPrefetchProcess = null;
    _linkPrefetchVideoId = null;
    if (process == null) return;
    try {
      YoutubeService.killProcessTree(process.pid);
    } catch (_) {}
  }

  /// Boots a spare yt-dlp process so the next fetch starts without paying the
  /// ~2 s startup. Only useful after a successful desktop fallback.
  static Future<void> prewarmDesktopYtDlp() async {
    if (_disposed || !YtDlpPrewarmer.enabled || kIsWeb || Platform.isAndroid) {
      return;
    }
    try {
      final bin = await YoutubeService.ytDlpPath();
      if (bin == null) return;
      final dir = await getCacheDirectory();
      final ytdlpCache = await getYtDlpCacheDirectory();
      await YtDlpPrewarmer.instance.prewarm(
        bin: bin,
        baseArgs: _desktopStreamArgs(ytdlpCache.path),
        outputTemplate: p.join(dir.path, '%(id)s.%(ext)s'),
      );
    } catch (e) {
      DebugLog.write('[ytdlp-prewarm] skipped: $e');
    }
  }

  /// Whether any audio stream download is currently active.
  static bool get isAnyDownloadActive => _activeDownloadingVideoId != null;

  /// Whether the currently active download is a background preload task.
  static bool get isActiveDownloadPreload => _isActiveDownloadPreload;

  /// Whether a foreground (current song) audio download is currently active.
  static bool get isForegroundDownloadActive =>
      _activeDownloadingVideoId != null && !_isActiveDownloadPreload;

  /// Video ID of the current active audio stream download, if any.
  static String? get activeDownloadingVideoId => _activeDownloadingVideoId;

  /// Cancels any active background preload sequence immediately.
  static void cancelPreload({String? exceptVideoId}) {
    _slidingWindowSequence++;
    if (exceptVideoId != null && _activeDownloadingVideoId == exceptVideoId) {
      // Playback is about to use the track this preload is fetching. The
      // sequence is over so the preload loop stops, but this one fetch has to
      // keep running: it is the file the player is waiting for.
      _preservedPreloadVideoId = exceptVideoId;
      DebugLog.write('[preload] Preserving active in-flight download for $exceptVideoId');
      return;
    }
    _preservedPreloadVideoId = null;
    if (_isActiveDownloadPreload) {
      final activeId = _activeProcessId;
      if (activeId != null && YoutubeService.isEmbeddedYtDlpSupported) {
        _activeProcessId = null;
        unawaited(
          const MethodChannel('peerm/ytdlp')
              .invokeMethod('cancel', {'processId': activeId})
              .catchError((Object _) => null),
        );
      }
      _killActiveDesktopEngine();
      final abandoned = _activeDownloadingVideoId;
      if (abandoned != null && _inFlightDownloads.containsKey(abandoned)) {
        if (!_inFlightDownloads[abandoned]!.isCompleted) {
          _inFlightDownloads[abandoned]?.complete(null);
        }
        _inFlightDownloads.remove(abandoned);
      }
      _activeDownloadingVideoId = null;
      _isActiveDownloadPreload = false;
      DebugLog.write('[preload] Preload cancelled, new sequence=$_slidingWindowSequence');
    }
  }

  /// Terminates any ongoing yt-dlp download process (foreground or background preload)
  /// if it does not match [exceptVideoId], releasing native heap, CPU, and network immediately.
  static void cancelActiveDownload({String? exceptVideoId}) {
    // The caller is about to play the track this fetch is downloading: leave
    // the fetch exactly as it is. Bumping the tokens here would abort the fast
    // engine and throw away the transfer the caller wants to keep.
    if (exceptVideoId != null && _activeDownloadingVideoId == exceptVideoId) {
      DebugLog.write('[cache] Preserving active download for $exceptVideoId');
      return;
    }
    _slidingWindowSequence++;
    _downloadInvocationToken++;
    final abandonedId = _activeDownloadingVideoId;
    final activeId = _activeProcessId;
    if (activeId != null && YoutubeService.isEmbeddedYtDlpSupported) {
      _activeProcessId = null;
      unawaited(
        const MethodChannel('peerm/ytdlp')
            .invokeMethod('cancel', {'processId': activeId})
            .catchError((Object _) => null),
      );
    }
    _killActiveDesktopEngine();
    if (exceptVideoId == null) {
      for (final entry in _inFlightDownloads.entries) {
        if (!entry.value.isCompleted) {
          entry.value.complete(null);
        }
      }
      _inFlightDownloads.clear();
    } else if (abandonedId != null && _inFlightDownloads.containsKey(abandonedId)) {
      if (!_inFlightDownloads[abandonedId]!.isCompleted) {
        _inFlightDownloads[abandonedId]?.complete(null);
      }
      _inFlightDownloads.remove(abandonedId);
    }
    _activeDownloadingVideoId = null;
    _isActiveDownloadPreload = false;
    _preservedPreloadVideoId = null;
    if (abandonedId != null) {
      DebugLog.write('[cache] cancelActiveDownload: aborted abandoned download for $abandonedId');
    }
  }

  /// Recheck playback pressure after each disk lookup and before retries.
  /// A new play can supersede the window during either await.
  static void preloadSlidingWindow(
    List<String> videoIds, {
    Future<bool> Function()? allowSecondary,
    bool Function()? canFetch,
    void Function(String videoId)? onTrackCached,
    void Function()? onDone,
  }) {
    final seq = ++_slidingWindowSequence;
    unawaited(() async {
      try {
        // Sequential single-track lookahead window: loads the next track, and only moves
        // to the following one once the current target is fully cached.
        for (var index = 0; index < videoIds.length; index++) {
          final id = videoIds[index];
          if (seq != _slidingWindowSequence) {
            DebugLog.write('[preload] Preload sequence aborted for $id');
            break;
          }
          if (id.isEmpty) continue;
          if (getRamCachedBuffer(id) != null) {
            onTrackCached?.call(id);
            continue;
          }
          final diskCached = await getCachedFile(id);
          if (seq != _slidingWindowSequence) break;
          if (diskCached != null) {
            _cachedVideoIds.add(id);
            onTrackCached?.call(id);
            continue;
          }
          if (index > 0 && allowSecondary != null && !await allowSecondary()) break;
          if (seq != _slidingWindowSequence || canFetch?.call() == false) break;
          try {
            DebugLog.write('[preload] Buffering upcoming track: $id');
            var file = await ensureStreamCached(id, isPreload: true);
            if (seq != _slidingWindowSequence) break;
            var ready = file != null || getRamCachedBuffer(id) != null;
            // A 403 or bot check is usually temporary, so retry once. The
            // yt-dlp cache is left alone: the song being played shares it,
            // and wiping it made that song re-solve YouTube's player code
            // (about 8 s on a phone). Only the manual Retry clears it.
            if (!ready && _lastFetchFailures[id]?.kind == StreamFetchFailureKind.blocked) {
              DebugLog.write('[preload] $id was blocked, retrying once');
              if (seq != _slidingWindowSequence || canFetch?.call() == false) break;
              file = await ensureStreamCached(id, isPreload: true);
              if (seq != _slidingWindowSequence) break;
              ready = file != null || getRamCachedBuffer(id) != null;
            }
            if (ready) {
              DebugLog.write('[preload] Buffered upcoming track ready: $id');
              onTrackCached?.call(id);
            }
          } catch (e) {
            DebugLog.write('[preload] Buffering $id failed: $e');
          }
        }
      } finally {
        if (seq == _slidingWindowSequence) {
          onDone?.call();
        }
      }
    }());
  }

  /// Removes any partially written cache artifacts for [videoId]. Killed or
  /// failed downloads must never be adopted as cache hits, so this drops
  /// every `$videoId.*` file, including `--no-part` truncated finals.
  static Future<void> _deletePartialArtifacts(String videoId) async {
    try {
      final dir = await getCacheDirectory();
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is! File) continue;
        final name = p.basename(entity.path);
        if (name == videoId || name.startsWith('$videoId.')) {
          try {
            await entity.delete();
          } catch (_) {}
        }
      }
      _cachedVideoIds.remove(videoId);
      _cachedFilePaths.remove(videoId);
      final removedSize = _cachedFileSizes.remove(videoId);
      _cachedFileMtimes.remove(videoId);
      if (removedSize != null) {
        final next = _cachedTotalBytes - removedSize;
        _setCachedTotalBytes(next < 0 ? 0 : next);
      }
    } catch (_) {}
  }

  /// Ensures the audio stream for [videoId] is downloaded into the local cache
  /// using yt-dlp exclusively with client emulation to bypass all rate limits and bot challenges.
  /// Strictly enforces single-concurrency to prevent multiple downloads from splitting bandwidth.
  ///
  /// When [onStreamUrl] is given, it is called with the direct audio link as
  /// soon as the fetch has resolved it (before the download is done), on the
  /// desktop engine and on Android's embedded one, including when this call
  /// joins a fetch that is already running. It is not called on a cache hit.
  static Future<File?> ensureStreamCached(
    String videoId, {
    bool isPreload = false,
    bool skipFastExternal = false,
    void Function(ResolvedStream stream)? onStreamUrl,
  }) async {
    if (onStreamUrl == null) {
      return _ensureStreamCached(
        videoId,
        isPreload: isPreload,
        skipFastExternal: skipFastExternal,
      );
    }
    final listeners = _streamListeners.putIfAbsent(videoId, () => []);
    listeners.add(onStreamUrl);
    // A link from a running fetch, or one resolved ahead of this play (see
    // [prefetchLink]), so playback can start before the fetch has its own.
    final alreadyResolved = _resolvedStreams[videoId] ??
        (_isDesktopEngine ? linkCache.take(videoId) : null);
    if (alreadyResolved != null) {
      DebugLog.write('[cache] Using an already resolved link for $videoId');
      onStreamUrl(alreadyResolved);
    }
    try {
      return await _ensureStreamCached(
        videoId,
        isPreload: isPreload,
        skipFastExternal: skipFastExternal,
      );
    } finally {
      listeners.remove(onStreamUrl);
      if (listeners.isEmpty && identical(_streamListeners[videoId], listeners)) {
        _streamListeners.remove(videoId);
      }
    }
  }

  static Future<File?> _ensureStreamCached(
    String videoId, {
    bool isPreload = false,
    bool skipFastExternal = false,
  }) async {
    // Single-flight first, and before touching the tokens: a caller that joins
    // a running fetch must not abort the very fetch it wants to wait for, nor
    // drop the failure explanation the fetch recorded for it.
    final joined = _inFlightDownloads[videoId];
    if (joined != null) {
      DebugLog.write('[cache] Joining in-flight download for $videoId');
      return await joined.future;
    }
    // A preload that will queue behind another song's download takes its
    // token only once it may start: bumping it now aborted that download,
    // which on a slow link was often the song being played.
    final queuesBehind = isPreload &&
        _activeDownloadingVideoId != null &&
        _activeDownloadingVideoId != videoId;
    var token = queuesBehind
        ? _downloadInvocationToken
        : ++_downloadInvocationToken;
    final preloadSeq = _slidingWindowSequence;
    // A new attempt starts clean: any explanation from an earlier attempt for
    // this video must not be reused for the outcome of this one.
    _lastFetchFailures.remove(videoId);

    final existing = await getCachedFile(videoId);
    if (existing != null) {
      DebugLog.write('[cache] Disk cache HIT for $videoId (0ms)');
      return existing;
    }
    if (getRamCachedBuffer(videoId) != null) {
      DebugLog.write('[cache] RAM cache HIT for $videoId (0ms)');
      return null;
    }
    if (isKnownLive(videoId)) return null;
    if (token != _downloadInvocationToken) return null;
    if (isPreload && _preloadFetchStale(preloadSeq, videoId)) return null;

    final override = debugEnsureStreamCachedOverride;
    if (override != null) {
      final result = await override(videoId, isPreload: isPreload);
      if (result == null) {
        _lastFetchFailures.putIfAbsent(
          videoId,
          () => StreamFetchFailure(
            videoId: videoId,
            kind: StreamFetchFailureKind.unknown,
            detail: 'simulated failure',
          ),
        );
      }
      return result;
    }

    // Single-flight deduplication: join existing download if already in progress for this videoId
    if (_inFlightDownloads.containsKey(videoId)) {
      DebugLog.write('[cache] Joining in-flight download for $videoId');
      return await _inFlightDownloads[videoId]!.future;
    }

    // Single-concurrency coordinator:
    // If a background preload requests a download while another download is running,
    // wait for the active download to finish instead of permanently abandoning preload.
    if (isPreload && _activeDownloadingVideoId != null) {
      final activeId = _activeDownloadingVideoId!;
      if (activeId == videoId) {
        return await _inFlightDownloads[videoId]?.future;
      }
      DebugLog.write('[cache] Preload for $videoId waiting for active download $activeId to complete...');
      final activeFuture = _inFlightDownloads[activeId]?.future;
      if (activeFuture != null) {
        try {
          await activeFuture.timeout(const Duration(seconds: 45));
        } catch (_) {}
      } else {
        int waitAttempts = 0;
        while (_activeDownloadingVideoId != null && waitAttempts < 40) {
          await Future.delayed(const Duration(milliseconds: 150));
          waitAttempts++;
        }
      }
      final cachedAfterWait = await getCachedFile(videoId);
      if (cachedAfterWait != null) {
        return cachedAfterWait;
      }
      if (getRamCachedBuffer(videoId) != null) {
        return null;
      }
      if (token != _downloadInvocationToken || (isPreload && _preloadFetchStale(preloadSeq, videoId)) || _activeDownloadingVideoId != null) {
        DebugLog.write('[cache] Another download took concurrency lock after wait or sequence cancelled, deferring $videoId');
        return null;
      }
    }
    if (token != _downloadInvocationToken) return null;
    if (isPreload && _preloadFetchStale(preloadSeq, videoId)) return null;
    if (queuesBehind) token = ++_downloadInvocationToken;

    // If direct playback is requested while another download is running, abort the active download to
    // dedicate 100% bandwidth to the track the user is actively waiting to hear.
    if (!isPreload && _activeDownloadingVideoId != null && _activeDownloadingVideoId != videoId) {
      final preemptedVideoId = _activeDownloadingVideoId!;
      DebugLog.write('[cache] Direct play for $videoId preempting active download $preemptedVideoId');
      if (_activeProcessId != null && YoutubeService.isEmbeddedYtDlpSupported) {
        final preempted = _activeProcessId!;
        _activeProcessId = null;
        unawaited(
          const MethodChannel('peerm/ytdlp')
              .invokeMethod('cancel', {'processId': preempted})
              .catchError((Object _) => null),
        );
      }
      _killActiveDesktopEngine();
      final preemptedCompleter = _inFlightDownloads.remove(preemptedVideoId);
      if (preemptedCompleter != null && !preemptedCompleter.isCompleted) {
        preemptedCompleter.complete(null);
      }
      _preservedPreloadVideoId = null;
      _activeDownloadingVideoId = null;
      _isActiveDownloadPreload = false;
    }

    _activeDownloadingVideoId = videoId;
    _isActiveDownloadPreload = isPreload;
    // A link lookup must not share the connection with a real fetch.
    cancelLinkPrefetch();

    final completer = Completer<File?>();
    _inFlightDownloads[videoId] = completer;
    final stopwatch = Stopwatch()..start();

    var usedDesktopFallback = false;
    var failureRecorded = false;
    void recordFailure(String raw) {
      recordFetchFailure(videoId, raw);
      failureRecorded = true;
    }

    try {
      final dir = await getCacheDirectory();

      final isExternal = ExternalSourceService.isExternalId(videoId);
      final targetUrl = resolveTargetUrl(videoId);

      if (forceBackupEngine) {
        DebugLog.write('[cache] PM_FORCE_BACKUP_ENGINE is on: skipping yt-dlp for $videoId');
      } else if (isExternal && !skipFastExternal) {
        final extFast = await _fetchExternalWithFastEngine(
          videoId,
          dir,
          token: token,
          isPreload: isPreload,
          preloadSeq: preloadSeq,
        );
        if (extFast.file != null) {
          completer.complete(extFast.file);
          return extFast.file;
        }
        if (extFast.cachedInRam) {
          completer.complete(null);
          return null;
        }
      } else if (!isExternal) {
        final fast = await _fetchWithFastEngine(
          videoId,
          dir,
          token: token,
          isPreload: isPreload,
          preloadSeq: preloadSeq,
        );
        if (fast.file != null) {
          completer.complete(fast.file);
          return fast.file;
        }
        if (fast.cachedInRam) {
          completer.complete(null);
          return null;
        }
        final staleRam = _resolvedStreams[videoId]?.ramBuffer;
        if (staleRam != null && !staleRam.isComplete) {
          _resolvedStreams.remove(videoId);
        }
        if (isKnownLive(videoId)) return null;
      }

      // Falling through to another engine is only worth it while this fetch is
      // still wanted. A skip, a pause, a newer play or a finished preload
      // sequence has already thrown this work away; starting yt-dlp here would
      // be a hidden download for a track nobody is waiting for.
      if (token != _downloadInvocationToken ||
          _activeDownloadingVideoId != videoId ||
          (isPreload && _preloadFetchStale(preloadSeq, videoId))) {
        DebugLog.write('[cache] Fetch for $videoId was abandoned, not starting another engine');
        if (!completer.isCompleted) completer.complete(null);
        return null;
      }

      // Android embedded yt-dlp
      if (YoutubeService.isEmbeddedYtDlpSupported && !forceBackupEngine) {
        final tempPart = File(p.join(dir.path, '$videoId.m4a'));
        final processId = 'peerm-fast-$videoId-${DateTime.now().millisecondsSinceEpoch}';
        _activeProcessId = processId;
        _installAndroidLinkHandler();
        _androidFetchVideoIds[processId] = videoId;
        _androidFetchPaths[processId] = tempPart.path;
        const channel = MethodChannel('peerm/ytdlp');
        try {
          DebugLog.write('[cache] Android embedded yt-dlp downloading $videoId');
          // Same persistent yt-dlp cache as desktop: without it every fetch
          // re-downloads YouTube's player code and re-solves its JavaScript
          // challenges before a single byte of audio arrives, which is slow
          // on a phone. refreshYtDlpCache clears it for a retry after a 403.
          final ytdlpCache = await getYtDlpCacheDirectory();
          await channel.invokeMethod('downloadAudioFast', {
            'url': targetUrl,
            'outputPath': tempPart.path,
            'processId': processId,
            'format': getAudioFormatArg(),
            'cacheDir': ytdlpCache.path,
          }).timeout(const Duration(seconds: 120));

          // The embedded download has finished writing but this fetch is still
          // in flight, so the normal cache check would hide the file from us.
          final cached = await getCachedFile(videoId, allowWhileDownloading: true);
          if (cached != null) {
            final len = await cached.length();
            await _adoptFetchedFile(videoId, cached);
            stopwatch.stop();
            DebugLog.write(
              '[cache] Android yt-dlp cached $videoId in ${stopwatch.elapsedMilliseconds}ms (${(len / 1024).round()} KB)',
            );
            if (!completer.isCompleted) {
              completer.complete(cached);
            }
            return cached;
          }
          if (completer.isCompleted) {
            return await completer.future;
          }
        } catch (e) {
          final isCancellation = (e is PlatformException && (e.code == 'cancelled' || e.message?.contains('cancelled') == true)) ||
              _activeProcessId != processId ||
              !_inFlightDownloads.containsKey(videoId);
          if (isCancellation) {
            DebugLog.write('[cache] Android yt-dlp download cancelled for $videoId');
          } else {
            DebugLog.write('[cache] Android yt-dlp FAILED for $videoId: $e');
            recordFailure(
              e is PlatformException
                  ? '${e.code}: ${e.message ?? ''}'
                  : '$e',
            );
          }
          if (e is TimeoutException) {
            // The wait gave up, but the embedded download did not: stop it, or
            // it keeps spending data for a fetch nobody waits for and a retry
            // can run a second download next to it.
            try {
              await channel
                  .invokeMethod('cancel', {'processId': processId})
                  .timeout(const Duration(seconds: 2));
            } catch (_) {
              // The plugin may already be gone; nothing else to do.
            }
          }
          // Drop the half-written file so it can never be served as a cache hit.
          try {
            if (await tempPart.exists()) await tempPart.delete();
          } catch (_) {}
        } finally {
          _androidFetchVideoIds.remove(processId);
          _androidFetchPaths.remove(processId);
          if (_activeProcessId == processId) {
            _activeProcessId = null;
          }
        }
        // On Android, the embedded engine is the only yt-dlp; never fall
        // through to the desktop one. The backup engine still gets a turn.
        if (!kIsWeb && Platform.isAndroid) {
          if (!completer.isCompleted && !isExternal) {
            final backup = await _fetchWithBackupEngine(
              videoId,
              dir,
              token: token,
              isPreload: isPreload,
              preloadSeq: preloadSeq,
            );
            if (backup.file != null) {
              completer.complete(backup.file);
              return backup.file;
            }
            if (backup.cachedInRam) {
              completer.complete(null);
              return null;
            }
            completer.complete(null);
            return null;
          }
          return await completer.future;
        }
      }

      // Desktop yt-dlp engine with client emulation and robust audio format selection
      var bin = debugSkipFallbackEngines
          ? null
          : await YoutubeService.ytDlpPath();
      if (bin == null &&
          !debugSkipFallbackEngines &&
          !kIsWeb &&
          !Platform.isAndroid) {
        DebugLog.write('[cache] Desktop yt-dlp not found on disk, auto-downloading dependency...');
        bin = await YoutubeService.ensureYtDlpAvailable();
      }
      if (bin != null && !forceBackupEngine) {
        final binPath = bin;
        final outputTemplate = isExternal
            ? p.join(dir.path, '$videoId.%(ext)s')
            : p.join(dir.path, '%(id)s.%(ext)s');
        final ytdlpCache = await getYtDlpCacheDirectory();
        const timeoutDuration = Duration(seconds: 120);
        var linkPublished = false;
        var cancelled = false;

        /// One desktop fetch: takes the pre-booted spare when available (it
        /// already paid the ~2 s yt-dlp startup) or spawns on demand, feeds it
        /// the URL over stdin and waits for the process to finish.
        Future<File?> fetchWithYtDlp(List<String> baseArgs) async {
          bool isStale() =>
              token != _downloadInvocationToken ||
              _activeDownloadingVideoId != videoId ||
              (isPreload && _preloadFetchStale(preloadSeq, videoId));
          if (isStale()) return null;
          final process = await YtDlpPrewarmer.instance.startFetch(
            url: targetUrl,
            bin: binPath,
            baseArgs: baseArgs,
            outputTemplate: outputTemplate,
          );
          if (process == null) {
            DebugLog.write('[cache] Could not start yt-dlp for $videoId');
            recordFailure('could not start yt-dlp');
            await _deletePartialArtifacts(videoId);
            return null;
          }
          if (isStale()) {
            YoutubeService.killProcessTree(process.pid);
            await _deletePartialArtifacts(videoId);
            return null;
          }
          DebugLog.write('[cache] Started desktop yt-dlp for $videoId');
          _activeDesktopProcess = process;

          process.stdout
              .transform(const Utf8Decoder(allowMalformed: true))
              .transform(const LineSplitter())
              .listen(
                (line) {
                  final stream = parseStreamLine(line);
                  if (stream != null) {
                    DebugLog.write('[cache] Direct stream link ready for $videoId');
                    linkPublished = true;
                    _publishResolvedStream(videoId, stream);
                  }
                },
                onError: (_) {},
              );
          final stderrBuffer = StringBuffer();
          process.stderr.transform(const Utf8Decoder(allowMalformed: true)).listen(
            (data) {
              stderrBuffer.write(data);
            },
            onError: (_) {},
          );

          int exitCode = -1;
          try {
            exitCode = await process.exitCode.timeout(timeoutDuration);
          } on TimeoutException {
            DebugLog.write(
              '[cache] Desktop yt-dlp timed out for $videoId after ${timeoutDuration.inSeconds}s, killing process',
            );
            recordFailure('download timed out after ${timeoutDuration.inSeconds}s');
            YoutubeService.killProcessTree(process.pid);
            await _deletePartialArtifacts(videoId);
            rethrow;
          } finally {
            if (_activeDesktopProcess == process) {
              _activeDesktopProcess = null;
            } else {
              // _killActiveDesktopEngine already dropped it: a cancel.
              cancelled = true;
            }
          }

          if (exitCode != 0) {
            final err = stderrBuffer.toString().trim();
            if (err.isNotEmpty) {
              DebugLog.write('[cache] yt-dlp exit=$exitCode stderr: $err');
            }
            recordFailure(err.isNotEmpty ? err : 'yt-dlp exited with code $exitCode');
            // The process was killed or failed: a truncated file may be sitting
            // at the final name (--no-part). Drop it so it is never adopted as
            // a valid cache hit; the next attempt refetches cleanly.
            await _deletePartialArtifacts(videoId);
            return null;
          }
          return getCachedFile(videoId, allowWhileDownloading: true);
        }

        var fetched = await fetchWithYtDlp(
          _desktopStreamArgs(ytdlpCache.path, externalSource: isExternal),
        );
        // Retry only a fetch that is still wanted and failed for a reason the
        // player code can fix: not for a gone video, a dead network or a
        // missing yt-dlp, and never after a cancel or a newer request.
        final failureKind = _lastFetchFailures[videoId]?.kind;
        final stillWanted = !cancelled &&
            token == _downloadInvocationToken &&
            !(isPreload && _preloadFetchStale(preloadSeq, videoId)) &&
            _activeDownloadingVideoId == videoId;
        if (!isExternal &&
            fetched == null &&
            !linkPublished &&
            stillWanted &&
            (failureKind == null ||
                failureKind == StreamFetchFailureKind.unknown ||
                failureKind == StreamFetchFailureKind.outdated ||
                failureKind == StreamFetchFailureKind.blocked)) {
          DebugLog.write('[cache] No link without the player code for $videoId, retrying with it');
          fetched = await fetchWithYtDlp(_desktopStreamArgs(ytdlpCache.path, skipPlayerJs: false));
        }

        if (fetched != null) {
          final len = await fetched.length();
          await _adoptFetchedFile(videoId, fetched);
          usedDesktopFallback = !isExternal;
          stopwatch.stop();
          DebugLog.write(
            '[cache] yt-dlp cached $videoId in ${stopwatch.elapsedMilliseconds}ms (${(len / 1024).round()} KB) at ${fetched.path}',
          );
          if (!completer.isCompleted) {
            completer.complete(fetched);
          }
          return fetched;
        }
      } else if (!kIsWeb && !Platform.isAndroid) {
        DebugLog.write('[cache] yt-dlp binary not found on desktop');
        recordFailure('yt-dlp is missing on this device');
      }

      if (!completer.isCompleted && !isExternal) {
        final backup = await _fetchWithBackupEngine(
          videoId,
          dir,
          token: token,
          isPreload: isPreload,
          preloadSeq: preloadSeq,
        );
        if (backup.file != null) {
          DebugLog.write('[cache] Backup engine cached $videoId after ${stopwatch.elapsedMilliseconds}ms');
          completer.complete(backup.file);
          return backup.file;
        }
        if (backup.cachedInRam) {
          DebugLog.write('[cache] Backup engine buffered $videoId in RAM after ${stopwatch.elapsedMilliseconds}ms');
          completer.complete(null);
          return null;
        }
      }

      if (!completer.isCompleted) {
        DebugLog.write('[cache] Download failed for $videoId after ${stopwatch.elapsedMilliseconds}ms');
        if (!failureRecorded) {
          recordFailure('stream download failed');
        }
      }
    } catch (e) {
      DebugLog.write('[cache] ensureStreamCached error for $videoId: $e');
      if (!failureRecorded) {
        recordFailure('$e');
      }
    } finally {
      final ownsInFlight = identical(_inFlightDownloads[videoId], completer);
      if (ownsInFlight) {
        _resolvedStreams.remove(videoId);
        if (_preservedPreloadVideoId == videoId) {
          _preservedPreloadVideoId = null;
        }
        if (_activeDownloadingVideoId == videoId) {
          _activeDownloadingVideoId = null;
          _isActiveDownloadPreload = false;
          _activeProcessId = null;
          _activeDesktopProcess = null;
        }
        _inFlightDownloads.remove(videoId);
      }
      if (!completer.isCompleted) {
        completer.complete(null);
      }
      if (usedDesktopFallback && ownsInFlight && !_disposed) {
        // A fast-engine hit, cancellation or failure never needs a spare.
        unawaited(prewarmDesktopYtDlp());
      }
    }
    return null;
  }

  /// Fast post-adopt quota check: avoids scanning the whole directory and
  /// stating every file when in-memory stats are comfortably under cap.
  static Future<void> _enforceCacheQuotaAfterAdopt() {
    if (_warmedUpDirPath == null ||
        _cachedFileSizes.length != _cachedVideoIds.length ||
        _cachedFileMtimes.length != _cachedVideoIds.length) {
      return enforceCacheQuota();
    }
    final sweepDue =
        _lastFullQuotaScan == null ||
        DateTime.now().difference(_lastFullQuotaScan!) >=
            _periodicSweepInterval;
    if (_cachedTotalBytes <= maxCacheBytes &&
        _cachedVideoIds.length <= maxTrackCount) {
      if (sweepDue) return enforceCacheQuota();
      return Future.value();
    }
    final run = _quotaRun = _runFastEvictionPass(_quotaRun);
    return run;
  }

  static Future<void> _runFastEvictionPass(Future<void>? previous) async {
    if (previous != null) {
      try {
        await previous;
      } catch (_) {}
    }
    if (_cachedTotalBytes <= maxCacheBytes &&
        _cachedVideoIds.length <= maxTrackCount) {
      return;
    }
    if (_cachedFileSizes.length != _cachedVideoIds.length ||
        _cachedFileMtimes.length != _cachedVideoIds.length) {
      await _enforceCacheQuotaOnce();
      return;
    }
    final entries = _cachedFileMtimes.entries.toList()
      ..sort((a, b) => a.value.compareTo(b.value));
    var totalSize = _cachedTotalBytes;
    var trackCount = _cachedVideoIds.length;
    for (final entry in entries) {
      if (totalSize <= targetEvictionBytes && trackCount <= maxTrackCount) {
        break;
      }
      final vId = entry.key;
      if (_activeQueueVideoIds.contains(vId) || _isFileWriteInProgress(vId)) {
        continue;
      }
      final path = _cachedFilePaths[vId];
      final size = _cachedFileSizes[vId] ?? 0;
      if (path == null) {
        await _enforceCacheQuotaOnce();
        return;
      }
      try {
        final f = File(path);
        if (!await f.exists()) {
          await _enforceCacheQuotaOnce();
          return;
        }
        await f.delete();
        _cachedVideoIds.remove(vId);
        _cachedFilePaths.remove(vId);
        _cachedFileSizes.remove(vId);
        _cachedFileMtimes.remove(vId);
        totalSize = totalSize - size < 0 ? 0 : totalSize - size;
        trackCount--;
        DebugLog.write(
          '[cache] Evicted old unqueued track: $vId (${(size / 1024).round()} KB)',
        );
      } catch (_) {
        await _enforceCacheQuotaOnce();
        return;
      }
    }
    _setCachedTotalBytes(totalSize);
  }

  /// Trims stream cache directory to remain strictly under the [maxCacheBytes] and
  /// [maxTrackCount] quota, and purges stale temporary download artifacts.
  static Future<void> enforceCacheQuota() {
    final run = _quotaRun = _runQuotaPass(_quotaRun);
    return run;
  }

  /// The last quota pass. Passes are chained so two of them never scan and
  /// rewrite the byte total at the same time.
  static Future<void>? _quotaRun;

  static Future<void> _runQuotaPass(Future<void>? previous) async {
    if (previous != null) {
      try {
        await previous;
      } catch (_) {}
    }
    await _enforceCacheQuotaOnce();
  }

  /// Adds the bytes a fetch adopted while the scan ran, the same best-effort
  /// correction [warmUp] makes.
  static int _bestEffortTotal(int scanned, int scanStartBytes) {
    final delta = _cachedTotalBytes - scanStartBytes;
    return scanned + (delta > 0 ? delta : 0);
  }

  static Future<void> _enforceCacheQuotaOnce() async {
    try {
      final dir = await getCacheDirectory();
      final scanStartBytes = _cachedTotalBytes;
      final entities = await dir.list().toList();
      final files = entities.whereType<File>().toList();
      int totalSize = 0;
      final fileStats = <File, FileStat>{};
      final fileIds = <File, String>{};
      final now = DateTime.now();

      for (final f in files) {
        final stat = await f.stat();
        final name = p.basename(f.path);

        // Temporary and partial files are not completed cached tracks.
        // Clean up dangling temp files older than 2 minutes, and skip active ones.
        if (name.contains('.tmp.') || name.contains('.part.') || name.startsWith('tmp_')) {
          if (now.difference(stat.modified) > const Duration(minutes: 2)) {
            try {
              await f.delete();
            } catch (_) {}
          }
          continue;
        }

        final fileId = _videoIdFromFileName(name);
        // A file a fetch is still writing is not a completed track: counting it
        // here would double count it (the fetch adds its final length when it
        // finishes) and the eviction below could delete a running download.
        if (_isFileWriteInProgress(fileId)) continue;

        if (stat.size == 0 &&
            now.difference(stat.modified) > const Duration(minutes: 2)) {
          try {
            await f.delete();
          } catch (_) {}
          continue;
        }

        fileStats[f] = stat;
        fileIds[f] = fileId;
        totalSize += stat.size;
      }

      void syncScannedMaps(Iterable<File> kept) {
        _cachedVideoIds.clear();
        _cachedFilePaths.clear();
        _cachedFileSizes.clear();
        _cachedFileMtimes.clear();
        for (final f in kept) {
          final id = fileIds[f]!;
          final stat = fileStats[f]!;
          _cachedVideoIds.add(id);
          _cachedFilePaths[id] = f.path;
          _cachedFileSizes[id] = stat.size;
          _cachedFileMtimes[id] = stat.modified;
        }
        _lastFullQuotaScan = now;
      }

      if (totalSize <= maxCacheBytes && fileStats.length <= maxTrackCount) {
        syncScannedMaps(fileStats.keys);
        _setCachedTotalBytes(_bestEffortTotal(totalSize, scanStartBytes));
        return;
      }

      // Played longest ago first (see [markPlayed]).
      final validFiles = fileStats.keys.toList()
        ..sort((a, b) {
          final statA = fileStats[a]!;
          final statB = fileStats[b]!;
          return statA.modified.compareTo(statB.modified);
        });

      final evicted = <File>{};
      int currentTrackCount = validFiles.length;
      for (final f in validFiles) {
        if (totalSize <= targetEvictionBytes && currentTrackCount <= maxTrackCount) break;
        final vId = fileIds[f]!;
        if (_activeQueueVideoIds.contains(vId)) continue;

        final size = fileStats[f]?.size ?? 0;
        try {
          await f.delete();
          evicted.add(f);
          totalSize -= size;
          currentTrackCount--;
          DebugLog.write('[cache] Evicted old unqueued track: $vId (${(size / 1024).round()} KB)');
        } catch (_) {}
      }
      syncScannedMaps(validFiles.where((f) => !evicted.contains(f)));
      _setCachedTotalBytes(_bestEffortTotal(totalSize, scanStartBytes));
    } catch (e) {
      debugPrint('[StreamCacheManager] Quota enforcement error: $e');
    }
  }

  /// Saves an ephemeral stream track permanently into the user's local [library].
  /// If already in stream cache, copies the file into library instantly in 0 ms.
  static Future<Song?> saveToLibrary(
    Song streamSong,
    LibraryService library, {
    YoutubeService? youtube,
    YoutubeProgressCallback? onProgress,
    @visibleForTesting bool? useEmbeddedYtDlp,
  }) async {
    try {
      final videoId =
          RecommendationService.extractVideoId(streamSong.id) ??
          RecommendationService.extractVideoId(streamSong.fileName) ??
          streamSong.id.replaceFirst('stream_', '');
      final saved = library.findLocalByVideoId(videoId);
      if (saved != null) {
        final stat = await library.songFile(saved).stat();
        if (stat.type == FileSystemEntityType.file && stat.size > 0) return saved;
      }
      var cached = await getCachedFile(videoId);
      if (cached == null && getRamCachedBuffer(videoId) != null) {
        cached = await flushRamToDisk(videoId);
      }

      if (cached != null && await cached.exists()) {
        final base64Art = await YoutubeService.downloadArtworkAsBase64(
          streamSong.artwork,
          videoId: videoId,
        );
        // Fast 0 ms promotion from stream cache
        final song = await library.addScrapedFile(
          cached,
          title: streamSong.title,
          artwork: base64Art ?? streamSong.artwork,
          artist: streamSong.artist,
        );
        if (song != null) return song;
        // Null here means this audio is already in the library: hand back
        // that song instead of downloading it all over again.
        final existing =
            library.findByChecksum(await LibraryService.checksum(cached));
        if (existing != null) return existing;
      }

      final targetUrl = resolveTargetUrl(videoId);
      final youtubeService = youtube ?? YoutubeService();
      final embedded =
          useEmbeddedYtDlp ?? YoutubeService.isEmbeddedYtDlpSupported;

      if (embedded) {
        return await youtubeService.scrapeAndAddWithEmbeddedYtDlp(
          library,
          targetUrl,
          artist: streamSong.artist,
          onProgress: onProgress,
        );
      }

      return await youtubeService.scrapeAndAddWithYtDlp(
        library,
        targetUrl,
        artist: streamSong.artist,
        onProgress: onProgress,
      );
    } catch (e) {
      DebugLog.write('[StreamCacheManager] Failed to save stream song: $e');
      debugPrint('[StreamCacheManager] Failed to save stream song: $e');
      return null;
    }
  }

  /// Purges all cached radio and streaming audio files and clears in-memory caches.
  static Future<void> clearCache() {
    final run = _quotaRun = _clearCachePass(_quotaRun);
    return run;
  }

  static Future<void> _clearCachePass(Future<void>? previous) async {
    if (previous != null) {
      try {
        await previous;
      } catch (_) {}
    }
    cancelActiveDownload();
    try {
      final dir = await getCacheDirectory();
      _cachedVideoIds.clear();
      _cachedFilePaths.clear();
      _cachedFileSizes.clear();
      _cachedFileMtimes.clear();
      _lastFullQuotaScan = null;
      _ytdlpCacheDir = null;
      linkCache.clear();
      _ramCache.clear();
      _ramCacheBytes = 0;

      var remainingBytes = 0;
      if (await dir.exists()) {
        final entities = await dir.list().toList();
        for (final entity in entities) {
          try {
            await entity.delete(recursive: true);
          } catch (_) {
            if (entity is File && await entity.exists()) {
              try {
                final stat = await entity.stat();
                final name = p.basename(entity.path);
                if (!name.contains('.tmp.') &&
                    !name.contains('.part.') &&
                    !name.startsWith('tmp_') &&
                    stat.size > 50000) {
                  final id = _videoIdFromFileName(name);
                  _cachedVideoIds.add(id);
                  _cachedFilePaths[id] = entity.path;
                  _cachedFileSizes[id] = stat.size;
                  _cachedFileMtimes[id] = stat.modified;
                  remainingBytes += stat.size;
                }
              } catch (_) {}
            }
          }
        }
      }
      _setCachedTotalBytes(remainingBytes);
      DebugLog.write(
        remainingBytes == 0
            ? '[stream] Cleared all radio and streaming cache files'
            : '[stream] Cleared radio cache (${(remainingBytes / 1024).round()} KB still in use)',
      );
    } catch (e) {
      DebugLog.write('[stream] clearCache error: $e');
    }
  }

  /// Clean up resources on shutdown.
  static void dispose() {
    _disposed = true;
    cancelLinkPrefetch();
    linkCache.clear();
    _ramCache.clear();
    _ramCacheBytes = 0;
    cancelActiveDownload();
    cancelPreload();
    YtDlpPrewarmer.instance.killSpare();
  }

  /// Test seam to re-enable prewarm/cache checks after calling [dispose].
  @visibleForTesting
  static void resetDisposedForTesting() {
    _disposed = false;
    _warmedUpDirPath = null;
    _cachedFilePaths.clear();
    _cachedFileSizes.clear();
    _cachedFileMtimes.clear();
    _lastFullQuotaScan = null;
  }
}

