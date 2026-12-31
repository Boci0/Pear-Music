import 'dart:async';
import 'dart:io';

import 'package:just_audio/just_audio.dart';
import 'package:path/path.dart' as p;

import '../../models/song.dart';
import '../debug_log.dart';
import '../external_source_service.dart';
import '../growing_file_audio_source.dart';
import '../library_service.dart';
import '../ram_audio_source.dart';
import '../recommendation_service.dart';
import '../stream_cache_manager.dart';

/// Route through which the active song is being served.
enum StreamRouteType {
  cached, // Local disk cache (0ms instant)
  direct, // Primary Innertube direct stream
  fallback, // Secondary Piped / yt-dlp fallback
  local, // Local file
}

/// Metadata reported by [StreamPlaybackResolver] once a stream source is ready
/// to open or has started playing.
class StreamLoadMetadata {
  const StreamLoadMetadata({
    required this.routeType,
    required this.elapsedMs,
    this.loadedFile,
    this.loadedFileSize,
    this.loadedFormat,
    this.ramSource,
    this.growingSource,
    this.buffering = false,
    this.bufferingVideoId,
  });

  final StreamRouteType routeType;
  final int elapsedMs;
  final File? loadedFile;
  final int? loadedFileSize;
  final String? loadedFormat;
  final RamAudioSource? ramSource;
  final GrowingFileAudioSource? growingSource;
  final bool buffering;
  final String? bufferingVideoId;
}

/// Outcome of [StreamPlaybackResolver.resolveAndOpen].
sealed class StreamResolutionOutcome {
  const StreamResolutionOutcome();
}

/// A source was opened successfully in the audio engine.
class StreamResolutionOpened extends StreamResolutionOutcome {
  const StreamResolutionOpened({
    this.pendingDownload,
    this.ramSource,
    this.growingSource,
  });

  final Future<File?>? pendingDownload;
  final RamAudioSource? ramSource;
  final GrowingFileAudioSource? growingSource;
}

/// A newer play request superseded this one before completion.
class StreamResolutionSuperseded extends StreamResolutionOutcome {
  const StreamResolutionSuperseded();
}

/// Resolution failed and no playable source could be opened.
class StreamResolutionFailed extends StreamResolutionOutcome {
  const StreamResolutionFailed({this.failure});

  final StreamFetchFailure? failure;
}

/// Small interface over [StreamCacheManager] so [StreamPlaybackResolver] can be
/// unit-tested without static cache state.
class StreamCachePort {
  const StreamCachePort();

  void cancelPreload({String? exceptVideoId}) =>
      StreamCacheManager.cancelPreload(exceptVideoId: exceptVideoId);

  void cancelActiveDownload({String? exceptVideoId}) =>
      StreamCacheManager.cancelActiveDownload(exceptVideoId: exceptVideoId);

  Future<File?> getCachedFile(String videoId) =>
      StreamCacheManager.getCachedFile(videoId);

  Future<void> markPlayed(File file) => StreamCacheManager.markPlayed(file);

  RamAudioBuffer? getRamCachedBuffer(String videoId) =>
      StreamCacheManager.getRamCachedBuffer(videoId);

  bool isStreamCachedSync(String videoId) =>
      StreamCacheManager.isStreamCachedSync(videoId);

  bool isKnownLive(String videoId) => StreamCacheManager.isKnownLive(videoId);

  Future<void> evictUnplayable(File file) =>
      StreamCacheManager.evictUnplayable(file);

  Future<File?> ensureStreamCached(
    String videoId, {
    bool skipFastExternal = false,
    void Function(ResolvedStream stream)? onStreamUrl,
  }) => StreamCacheManager.ensureStreamCached(
    videoId,
    skipFastExternal: skipFastExternal,
    onStreamUrl: onStreamUrl,
  );

  StreamFetchFailure? takeFetchFailure(String videoId) =>
      StreamCacheManager.takeFetchFailure(videoId);
}

/// Resolves and opens a streamed [Song] (local library copy -> disk cache ->
/// RAM cache -> concurrent stream/download -> single retry -> live fallback).
class StreamPlaybackResolver {
  const StreamPlaybackResolver({this.cache = const StreamCachePort()});

  final StreamCachePort cache;

  static String videoIdFor(Song song) =>
      RecommendationService.extractVideoId(song.id) ??
      song.id.replaceFirst('stream_', '');

  /// Resolves [song] and opens its [AudioSource] via [openSource].
  ///
  /// Throws [PlayerInterruptedException] or source-open errors directly when
  /// the engine fails to open a resolved cache/download file so the caller's
  /// unified error handler applies.
  Future<StreamResolutionOutcome> resolveAndOpen({
    required Song song,
    required LibraryService library,
    required Stopwatch stopwatch,
    void Function()? onLink,
    void Function()? onFirstData,
    required Duration earlyStreamOpenTimeout,
    required bool Function() isStale,
    required Future<void> Function(AudioSource source, {Duration? timeout})
    openSource,
    required void Function(StreamLoadMetadata metadata) onMetadata,
    required void Function({required bool buffering, String? videoId})
    onBuffering,
    required void Function() onOpened,
    required Future<bool> Function(String videoId) tryOpenLive,
    required StreamRouteType cachedRouteType,
    required StreamRouteType directRouteType,
    Future<void> Function()? abandonPendingOpen,
    Duration retryDelay = const Duration(milliseconds: 500),
  }) async {
    final videoId = videoIdFor(song);
    if (isStale()) return const StreamResolutionSuperseded();
    DebugLog.write(
      '[player] Stream path: checking active preload for $videoId',
    );
    cache.cancelPreload(exceptVideoId: videoId);
    cache.cancelActiveDownload(exceptVideoId: videoId);

    Future<StreamResolutionOutcome?> openFile(
      File file, {
      required bool saved,
    }) async {
      final stat = await file.stat();
      if (isStale()) return const StreamResolutionSuperseded();
      if (stat.type != FileSystemEntityType.file || stat.size == 0) return null;
      if (!saved) unawaited(cache.markPlayed(file));
      onMetadata(
        StreamLoadMetadata(
          routeType: saved ? StreamRouteType.local : cachedRouteType,
          elapsedMs: stopwatch.elapsedMilliseconds,
          loadedFile: file,
          loadedFileSize: stat.size,
          loadedFormat: p.extension(file.path).replaceFirst('.', ''),
        ),
      );
      if (isStale()) return const StreamResolutionSuperseded();
      try {
        await openSource(AudioSource.file(file.path));
      } on PlayerInterruptedException {
        rethrow;
      } catch (e) {
        if (isStale()) return const StreamResolutionSuperseded();
        // Only disposable cache entries can be evicted on a decoder error.
        if (!saved) await cache.evictUnplayable(file);
        rethrow;
      }
      if (isStale()) return const StreamResolutionSuperseded();
      onOpened();
      return const StreamResolutionOpened();
    }

    // Playlists and history can keep the online ID after a download. Probe
    // actual files before any external lookup, even after a partial folder scan.
    final matches = library.findByVideoId(videoId);
    if (matches.isNotEmpty) {
      for (final copy in matches.toList(growable: false)) {
        final result = await openFile(library.songFile(copy), saved: true);
        if (result != null) return result;
      }
    }

    // Registered radio and direct audio URLs never populate the stream
    // cache. A saved library file above still takes precedence.
    var extEntry = ExternalSourceService.lookup(videoId);
    final direct = extEntry?.isDirectStream ?? false;
    final cachedFile = direct ? null : await cache.getCachedFile(videoId);
    if (isStale()) return const StreamResolutionSuperseded();
    if (cachedFile != null) {
      final result = await openFile(cachedFile, saved: false);
      if (result != null) return result;
    }

    final ramBuf = direct ? null : cache.getRamCachedBuffer(videoId);
    if (ramBuf != null) {
      final ramSource = RamAudioSource(
        buffer: ramBuf,
        contentType: ramBuf.ext == 'webm' ? 'audio/webm' : 'audio/mp4',
      );
      onMetadata(
        StreamLoadMetadata(
          routeType: cachedRouteType,
          elapsedMs: stopwatch.elapsedMilliseconds,
          loadedFile: null,
          loadedFileSize: ramBuf.length,
          loadedFormat: ramBuf.ext,
          ramSource: ramSource,
        ),
      );
      DebugLog.write(
        '[player] RAM CACHE HIT (${stopwatch.elapsedMilliseconds}ms): '
        '"${song.title}" [$videoId] (${(ramBuf.length / 1024).round()} KB)',
      );
      try {
        await openSource(ramSource);
        onOpened();
        return StreamResolutionOpened(ramSource: ramSource);
      } catch (e) {
        ramSource.close();
        rethrow;
      }
    }

    // Direct audio/radio URLs (.mp3, .flac, .m3u8, etc.) play natively
    // when there is no offline copy.
    if (extEntry == null && ExternalSourceService.isExternalId(videoId)) {
      onBuffering(buffering: true, videoId: videoId);
      extEntry = await ExternalSourceService.recoverMissingEntry(
        videoId,
        title: song.title,
        artist: song.artist,
      );
      if (isStale()) return const StreamResolutionSuperseded();
    }
    if (extEntry != null && extEntry.isDirectStream) {
      DebugLog.write('[player] Opening direct audio stream: ${extEntry.url}');
      onMetadata(
        StreamLoadMetadata(
          routeType: directRouteType,
          elapsedMs: stopwatch.elapsedMilliseconds,
          loadedFormat: 'direct',
        ),
      );
      await openSource(
        AudioSource.uri(
          Uri.parse(extEntry.url),
          headers: extEntry.headers.isEmpty ? null : extEntry.headers,
        ),
      );
      if (isStale()) return const StreamResolutionSuperseded();
      onOpened();
      return const StreamResolutionOpened();
    }

    // Fast pure-Dart audio stream resolution for Bilibili and SoundCloud
    // (~400-900ms, zero yt-dlp cold start). Falls through to yt-dlp on failure.
    var attemptedFastExternal = false;
    if (extEntry != null && !extEntry.isDirectStream) {
      attemptedFastExternal = true;
      onBuffering(buffering: true, videoId: videoId);
      final prefetched = StreamCacheManager.linkCache.take(videoId);
      final fast = prefetched != null
          ? (
              url: prefetched.url,
              ext: prefetched.ext ?? 'm4a',
              headers: prefetched.headers,
              fallbackUrls: prefetched.fallbackUrls,
            )
          : await ExternalSourceService.resolveFastStream(videoId);
      if (isStale()) return const StreamResolutionSuperseded();
      if (fast != null && fast.url.isNotEmpty) {
        onLink?.call();
        RamAudioSource? fastRamSource;
        GrowingFileAudioSource? fastGrowingSource;
        Future<File?>? pendingExtDownload;
        try {
          if (ExternalSourceService.isHlsUrl(fast.url)) {
            final hls = await ExternalSourceService.startHlsVodRamStream(
              videoId: videoId,
              m3u8Url: fast.url,
              ext: fast.ext,
              headers: fast.headers,
              isStale: isStale,
            );
            if (isStale()) return const StreamResolutionSuperseded();
            if (hls != null) {
              if (hls.buffer.length > 0) onFirstData?.call();
              fastRamSource = RamAudioSource(
                buffer: hls.buffer,
                contentType: 'audio/mp4',
              );
              await openSource(fastRamSource, timeout: earlyStreamOpenTimeout);
              pendingExtDownload = hls.done.then<File?>((_) {
                if (hls.buffer.isComplete) {
                  StreamCacheManager.adoptExternalRamBuffer(
                    videoId,
                    hls.buffer,
                  );
                }
                return null;
              });
            } else {
              await openSource(
                AudioSource.uri(
                  Uri.parse(fast.url),
                  headers: fast.headers.isEmpty ? null : fast.headers,
                ),
                timeout: earlyStreamOpenTimeout,
              );
            }
          } else {
            Directory? cacheDir;
            try {
              cacheDir = await StreamCacheManager.getCacheDirectory();
            } catch (_) {}
            final started =
                await ExternalSourceService.startHeaderedAudioStream(
                  videoId: videoId,
                  url: fast.url,
                  ext: fast.ext,
                  headers: fast.headers,
                  fallbackUrls: fast.fallbackUrls,
                  cacheDir: cacheDir,
                  isStale: isStale,
                );
            if (isStale()) return const StreamResolutionSuperseded();
            if (started == null) {
              throw StateError('headered audio stream returned empty');
            }
            if ((started.ramBuffer?.length ?? 0) > 0) onFirstData?.call();
            if (started.ramBuffer != null) {
              final buf = started.ramBuffer!;
              fastRamSource = RamAudioSource(
                buffer: buf,
                contentType: fast.ext == 'webm'
                    ? 'audio/webm'
                    : (fast.ext == 'mp3' ? 'audio/mpeg' : 'audio/mp4'),
              );
              await openSource(fastRamSource, timeout: earlyStreamOpenTimeout);
              pendingExtDownload = started.done.then<File?>((f) {
                if (buf.isComplete) {
                  StreamCacheManager.adoptExternalRamBuffer(videoId, buf);
                }
                return f;
              });
            } else if (started.localPath != null) {
              fastGrowingSource = GrowingFileAudioSource(
                path: started.localPath!,
                done: started.done.then((_) {}, onError: (_) {}),
                expectedLength: started.expectedLength,
                contentType: fast.ext == 'webm'
                    ? 'audio/webm'
                    : (fast.ext == 'mp3' ? 'audio/mpeg' : 'audio/mp4'),
              );
              await openSource(
                fastGrowingSource,
                timeout: earlyStreamOpenTimeout,
              );
              pendingExtDownload = started.done.then<File?>((file) async {
                if (file != null) {
                  await StreamCacheManager.adoptExternalCachedFile(
                    videoId,
                    file,
                  );
                }
                return file;
              });
            } else {
              throw StateError('headered audio stream produced no source');
            }
          }
          if (isStale()) {
            fastRamSource?.close();
            if (fastGrowingSource != null) {
              unawaited(fastGrowingSource.close());
            }
            return const StreamResolutionSuperseded();
          }
          onMetadata(
            StreamLoadMetadata(
              routeType: directRouteType,
              elapsedMs: stopwatch.elapsedMilliseconds,
              loadedFormat: fast.ext,
              ramSource: fastRamSource,
              growingSource: fastGrowingSource,
            ),
          );
          DebugLog.write(
            '[player] FAST EXTERNAL STREAM (${stopwatch.elapsedMilliseconds}ms): '
            '"${song.title}" [$videoId] (${extEntry.kind.label})',
          );
          onOpened();
          return StreamResolutionOpened(
            pendingDownload: pendingExtDownload,
            ramSource: fastRamSource,
            growingSource: fastGrowingSource,
          );
        } on PlayerInterruptedException {
          fastRamSource?.close();
          if (fastGrowingSource != null) {
            unawaited(fastGrowingSource.close());
          }
          rethrow;
        } catch (e) {
          fastRamSource?.close();
          if (fastGrowingSource != null) {
            unawaited(fastGrowingSource.close());
          }
          if (isStale()) return const StreamResolutionSuperseded();
          DebugLog.write(
            '[player] Fast ${extEntry.kind.label} stream failed to open ($e); falling back to yt-dlp',
          );
        }
      }
    }

    onBuffering(buffering: true, videoId: videoId);
    DebugLog.write(
      '[player] DISK CACHE MISS for $videoId, downloading via ensureStreamCached...',
    );

    final linkReady = Completer<ResolvedStream?>();
    final download = cache.ensureStreamCached(
      videoId,
      skipFastExternal: attemptedFastExternal,
      onStreamUrl: (stream) {
        if (!linkReady.isCompleted) {
          if (stream.url.isNotEmpty) onLink?.call();
          if ((stream.ramBuffer?.length ?? 0) > 0) onFirstData?.call();
          linkReady.complete(stream);
        }
      },
    );
    unawaited(
      download.then(
        (_) {
          if (!linkReady.isCompleted) linkReady.complete(null);
        },
        onError: (_) {
          if (!linkReady.isCompleted) linkReady.complete(null);
        },
      ),
    );
    final link = await linkReady.future;
    if (isStale()) return const StreamResolutionSuperseded();

    var streaming = false;
    RamAudioSource? openedRam;
    GrowingFileAudioSource? openedGrowing;

    if (link != null) {
      final ramBuffer = link.ramBuffer;
      final ramSource = ramBuffer == null
          ? null
          : RamAudioSource(
              buffer: ramBuffer,
              contentType: link.ext == 'webm' ? 'audio/webm' : 'audio/mp4',
            );
      final localPath = link.localPath;
      final growing = (ramSource != null || localPath == null)
          ? null
          : GrowingFileAudioSource(
              path: localPath,
              done: download.then((_) {}, onError: (_) {}),
              expectedLength: link.filesize,
              contentType: link.ext == 'webm' ? 'audio/webm' : 'audio/mp4',
            );
      final canOpenEarly =
          ramSource != null ||
          growing != null ||
          !link.headers.containsKey('Referer');
      if (canOpenEarly) {
        try {
          final opening = openSource(
            ramSource ??
                growing ??
                AudioSource.uri(Uri.parse(link.url), headers: link.headers),
            timeout: earlyStreamOpenTimeout,
          );
          unawaited(opening.catchError((Object _) {}));

          // A direct URL can hang, or a growing file can be renamed
          // before its reader opens it. Once the final file exists, give
          // a healthy decoder a short grace period, then use that file.
          final fallback = Completer<void>();
          Timer? grace;
          var settled = false;
          unawaited(
            download.then<void>(
              (file) {
                if (settled) return;
                if (file != null && abandonPendingOpen != null) {
                  grace = Timer(const Duration(milliseconds: 400), () {
                    fallback.complete();
                  });
                } else if (file == null &&
                    !(ramBuffer?.isComplete ?? false) &&
                    !cache.isStreamCachedSync(videoId)) {
                  fallback.complete();
                }
              },
              onError: (Object _) {
                if (!settled) fallback.complete();
              },
            ),
          );
          try {
            final useCache = await Future.any<bool>([
              opening.then((_) => false),
              fallback.future.then((_) => true),
            ]);
            if (useCache) {
              if (!isStale()) await abandonPendingOpen?.call();
              throw StateError('fetch finished before the stream opened');
            }
          } finally {
            settled = true;
            grace?.cancel();
          }
          if (isStale()) {
            if (growing != null) unawaited(growing.close());
            ramSource?.close();
            return const StreamResolutionSuperseded();
          }
          openedGrowing = growing;
          openedRam = ramSource;
          onMetadata(
            StreamLoadMetadata(
              routeType: directRouteType,
              elapsedMs: stopwatch.elapsedMilliseconds,
              loadedFile: null,
              loadedFileSize: ramBuffer?.isComplete == true
                  ? ramBuffer!.length
                  : null,
              loadedFormat: link.ext,
              ramSource: ramSource,
              growingSource: growing,
            ),
          );
          onOpened();
          streaming = true;
          DebugLog.write(
            '[player] STREAMING while caching (${stopwatch.elapsedMilliseconds}ms): '
            '"${song.title}" [$videoId]',
          );
          unawaited(download.catchError((_) => null));
        } catch (e) {
          if (growing != null) unawaited(growing.close());
          ramSource?.close();
          if (e is PlayerInterruptedException) rethrow;
          if (isStale()) return const StreamResolutionSuperseded();
          DebugLog.write(
            '[player] Early stream would not play ($e); waiting for the cached file instead',
          );
        }
      }
    }

    if (streaming) {
      return StreamResolutionOpened(
        pendingDownload: download,
        ramSource: openedRam,
        growingSource: openedGrowing,
      );
    }

    File? downloadedFile = await download;
    var ramAfter = downloadedFile != null
        ? null
        : cache.getRamCachedBuffer(videoId);

    if (downloadedFile == null &&
        ramAfter == null &&
        !cache.isKnownLive(videoId) &&
        !isStale()) {
      DebugLog.write(
        '[player] Initial stream fetch for $videoId returned null, retrying once...',
      );
      await Future.delayed(retryDelay);
      if (isStale()) return const StreamResolutionSuperseded();
      downloadedFile = await cache.ensureStreamCached(videoId);
      if (downloadedFile == null) {
        ramAfter = cache.getRamCachedBuffer(videoId);
      }
    }

    if (isStale()) {
      DebugLog.write('[player] Token stale after download, aborting');
      return const StreamResolutionSuperseded();
    }

    onBuffering(buffering: false, videoId: null);
    if (downloadedFile != null && await downloadedFile.exists()) {
      final len = await downloadedFile.length();
      if (isStale()) return const StreamResolutionSuperseded();
      onMetadata(
        StreamLoadMetadata(
          routeType: directRouteType,
          elapsedMs: stopwatch.elapsedMilliseconds,
          loadedFile: downloadedFile,
          loadedFileSize: len,
          loadedFormat: p.extension(downloadedFile.path).replaceFirst('.', ''),
        ),
      );
      DebugLog.write(
        '[player] DOWNLOADED OK (${stopwatch.elapsedMilliseconds}ms): '
        '"${song.title}" [$videoId] file=${downloadedFile.path} size=$len bytes',
      );
      try {
        await openSource(AudioSource.file(downloadedFile.path));
        onOpened();
        return StreamResolutionOpened(pendingDownload: download);
      } on PlayerInterruptedException {
        DebugLog.write(
          '[player] Downloaded file load was superseded; keeping it in the cache',
        );
        rethrow;
      } catch (e) {
        DebugLog.write(
          '[player] Downloaded stream unplayable or corrupt: $e. Evicting file.',
        );
        await cache.evictUnplayable(downloadedFile);
        rethrow;
      }
    }

    if (ramAfter != null) {
      final ramSource = RamAudioSource(
        buffer: ramAfter,
        contentType: ramAfter.ext == 'webm' ? 'audio/webm' : 'audio/mp4',
      );
      onMetadata(
        StreamLoadMetadata(
          routeType: directRouteType,
          elapsedMs: stopwatch.elapsedMilliseconds,
          loadedFile: null,
          loadedFileSize: ramAfter.length,
          loadedFormat: ramAfter.ext,
          ramSource: ramSource,
        ),
      );
      DebugLog.write(
        '[player] BUFFERED IN RAM OK (${stopwatch.elapsedMilliseconds}ms): '
        '"${song.title}" [$videoId] size=${ramAfter.length} bytes',
      );
      try {
        await openSource(ramSource);
        onOpened();
        return StreamResolutionOpened(
          pendingDownload: download,
          ramSource: ramSource,
        );
      } catch (e) {
        ramSource.close();
        rethrow;
      }
    }

    if (cache.isKnownLive(videoId) && await tryOpenLive(videoId)) {
      if (isStale()) return const StreamResolutionSuperseded();
      onOpened();
      return StreamResolutionOpened(pendingDownload: download);
    }

    return StreamResolutionFailed(failure: cache.takeFetchFailure(videoId));
  }
}
