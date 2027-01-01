part of '../player_service.dart';

mixin _PlayerPreload on ChangeNotifier {
  // What the lookahead preloader needs from the player it is mixed into.
  AudioPlayer get _player;
  LibraryService get library;
  abstract Song? currentSong;
  abstract List<Song> _queue;
  abstract int _queueIndex;
  abstract bool _shuffle;
  abstract bool _autoplay;
  abstract LoopSetting _loopMode;
  abstract bool _autoRerollSeed;
  abstract String? queueSourceId;
  Set<String> get _autoAddedSongIds;
  abstract Timer? _autoRerollDebounceTimer;
  abstract bool _isRerolling;
  abstract bool _isManuallyPaused;
  abstract bool _isLoadingTrack;
  bool get isBuffering;
  abstract String? _bufferingVideoId;
  abstract bool _isPreloadingUpcoming;
  abstract bool _isLoadingRecommendations;
  abstract int _playRequestToken;
  void _levelNextSong();
  Future<bool> fetchAndAppendRecommendations();

  int? _planShuffle();
  Timer? _preloadDebounceTimer;
  int _preloadRevision = 0;

  void _setPreloading(bool active) {
    if (_isPreloadingUpcoming == active) return;
    _isPreloadingUpcoming = active;
    notifyListeners();
  }

  bool _isSongInLocalLibrary(String videoId) =>
      library.findLocalByVideoId(videoId) != null;

  /// Kicks off a debounced lookahead preloader for the next stream
  /// track in the queue. Waits 2 seconds
  /// before initiating background download so rapid song skips consume 0 KB of data.
  // Called through the declarations in the recommendations and queue edit
  // mixins, which this one cannot build on (they need it too).
  // ignore: unused_element
  void _preloadUpcomingStreams({Duration delay = const Duration(seconds: 2)}) {
    _preloadDebounceTimer?.cancel();
    // Queue edits do not change the playback token. Retire callbacks from
    // the previous plan even when this edit leaves nothing to preload.
    final revision = ++_preloadRevision;
    final token = _playRequestToken;
    bool current() =>
        revision == _preloadRevision && token == _playRequestToken;
    _setPreloading(false);
    if (!current() || _loopMode == LoopSetting.one) return;
    if (_queueIndex < 0 || _queue.isEmpty) {
      DebugLog.write(
        '[preload] Skipping preload: queueIdx=$_queueIndex queueLen=${_queue.length}',
      );
      return;
    }
    if (_autoRerollSeed && (_isRerolling || _autoRerollDebounceTimer != null)) {
      DebugLog.write(
        '[preload] Auto-reroll option is ON (reroll active/pending); waiting for reroll before preloading',
      );
      return;
    }
    const maxLookahead = 3;
    final upcomingVideoIds = <String>[];
    if (_shuffle) {
      final pick = _planShuffle();
      if (pick != null) {
        final song = _queue[pick];
        if (song.sourceDeviceId != 'stream') return;
        final id = StreamPlaybackResolver.videoIdFor(song);
        if (id.isNotEmpty) upcomingVideoIds.add(id);
      }
    } else {
      // Auto-reroll swaps each app-picked track for a fresh one as it becomes
      // next, so one further ahead never plays: fetching it only wasted data.
      bool rerolledBeforePlaying(int idx, Song s) =>
          _autoRerollSeed &&
          idx != _queueIndex + 1 &&
          (queueSourceId == 'radio' || _autoAddedSongIds.contains(s.id));
      for (int idx = _queueIndex + 1; idx < _queue.length; idx++) {
        final s = _queue[idx];
        if (rerolledBeforePlaying(idx, s)) continue;
        if (s.sourceDeviceId == 'stream') {
          final vId = StreamPlaybackResolver.videoIdFor(s);
          if (vId.isNotEmpty && !upcomingVideoIds.contains(vId)) {
            upcomingVideoIds.add(vId);
            if (upcomingVideoIds.length >= maxLookahead) break;
          }
        }
      }
      if (upcomingVideoIds.length < maxLookahead &&
          _loopMode == LoopSetting.all) {
        for (int idx = 0; idx < _queueIndex; idx++) {
          final s = _queue[idx];
          if (rerolledBeforePlaying(idx, s)) continue;
          if (s.sourceDeviceId == 'stream') {
            final vId = StreamPlaybackResolver.videoIdFor(s);
            if (vId.isNotEmpty && !upcomingVideoIds.contains(vId)) {
              upcomingVideoIds.add(vId);
              if (upcomingVideoIds.length >= maxLookahead) break;
            }
          }
        }
      }
    }
    if (upcomingVideoIds.isEmpty) {
      if (_autoplay &&
          currentSong != null &&
          _queueIndex >= _queue.length - 1 &&
          !_isLoadingRecommendations) {
        DebugLog.write(
          '[preload] Queue on last song with autoplay ON, pre-fetching recommendations...',
        );
        unawaited(fetchAndAppendRecommendations());
      }
      DebugLog.write('[preload] No upcoming stream tracks to preload');
      return;
    }
    final uncachedTrackIds = upcomingVideoIds
        .where(
          (id) =>
              !StreamCacheManager.isStreamCachedSync(id) &&
              !_isSongInLocalLibrary(id),
        )
        .toList();
    if (uncachedTrackIds.isEmpty) {
      DebugLog.write(
        '[preload] All upcoming stream tracks already cached on disk',
      );
      return;
    }

    _preloadDebounceTimer = Timer(delay, () {
      if (!current()) return;
      if (_isManuallyPaused || (!_player.playing && !_isLoadingTrack)) {
        DebugLog.write(
          '[preload] Playback is paused or idle; skipping upcoming stream preload',
        );
        return;
      }
      if (_isRerolling ||
          _isLoadingRecommendations ||
          (_autoRerollSeed && _autoRerollDebounceTimer != null)) {
        DebugLog.write(
          '[preload] Reroll or recommendation in progress; deferring preload until settled',
        );
        _preloadDebounceTimer = Timer(const Duration(milliseconds: 500), () {
          if (current()) {
            _preloadUpcomingStreams(delay: Duration.zero);
          }
        });
        return;
      }
      if (isBuffering ||
          _bufferingVideoId != null ||
          StreamCacheManager.isForegroundDownloadActive) {
        DebugLog.write(
          '[preload] Current track is still downloading/buffering; deferring preload until completion',
        );
        final activeId = StreamCacheManager.activeDownloadingVideoId;
        final inFlight = activeId != null
            ? StreamCacheManager.getInFlightDownload(activeId)
            : null;
        if (inFlight != null) {
          void resume() {
            if (current()) {
              _preloadUpcomingStreams(delay: const Duration(milliseconds: 300));
            }
          }

          unawaited(
            inFlight.then<void>(
              (_) => resume(),
              onError: (Object _) => resume(),
            ),
          );
        } else {
          _preloadDebounceTimer = Timer(const Duration(seconds: 1), () {
            if (current()) {
              _preloadUpcomingStreams(delay: Duration.zero);
            }
          });
        }
        return;
      }
      // The foreground load or a library import can fill the window while
      // the debounce timer is waiting.
      final nextTrackWindow = uncachedTrackIds
          .where(
            (id) =>
                !StreamCacheManager.isStreamCachedSync(id) &&
                !_isSongInLocalLibrary(id),
          )
          .take(2)
          .toList();
      if (nextTrackWindow.isEmpty) return;
      final nextTrackId = nextTrackWindow.first;
      _setPreloading(true);
      if (!current()) return;
      StreamCacheManager.preloadSlidingWindow(
        nextTrackWindow,
        canFetch: () =>
            current() &&
            !_isManuallyPaused &&
            _player.playing &&
            !isBuffering &&
            !StreamCacheManager.isForegroundDownloadActive,
        allowSecondary: () async {
          if (!current()) return false;
          final battery = await SessionDiagnostics.updateBatterySnapshot();
          return battery?.powerSave != true;
        },
        onTrackCached: (cachedId) {
          if (!current()) return;
          _levelNextSong();
          if (current() && cachedId == nextTrackId) _setPreloading(false);
        },
        onDone: () {
          if (current()) _setPreloading(false);
        },
      );
    });
  }
}
