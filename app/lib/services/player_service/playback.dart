part of '../player_service.dart';

mixin _PlayerPlayback
    on
        ChangeNotifier,
        _PlayerEqualizer,
        _PlayerCrossfade,
        _PlayerLive,
        _PlayerRecommendations,
        _PlayerPreload,
        _PlayerQueueEdit {
  // What playback and the transport controls need from the player they are
  // mixed into (the rest comes from the mixins above).
  List<Song> get queue;
  DateTime get _lastInteraction;
  abstract int _consecutiveStreamFailures;
  set _currentLoadedFileSize(int? value);
  set _currentLoadedFormat(String? value);
  set _currentRouteType(StreamRouteType value);
  abstract GrowingFileAudioSource? _growingSource;
  abstract RamAudioSource? _ramSource;
  abstract String? _loadedSongId;
  int _advanceId = 0;
  abstract String? _lastAutoRerolledSongId;
  abstract int _lastTrackLoadMs;
  Future<({File file, FileStat stat})?> _probeLocal(Song song) async {
    try {
      final file = library.songFile(song);
      final stat = await file.stat();
      // Only use a positive probe. Recheck a missing or empty file at the
      // point of use before the library can prune a newly finished import.
      if (stat.type != FileSystemEntityType.file || stat.size == 0) return null;
      return (file: file, stat: stat);
    } catch (_) {
      // A speculative read can outlive its request. Retry under the normal
      // playback error handler if this is still the selected track.
      return null;
    }
  }

  int? _localOpenToken;
  bool get switchingLocalTrack =>
      _isLoadingTrack && _localOpenToken == _playRequestToken;

  PlaybackTiming? _timing;
  Map<String, int> get playbackTiming => _timing?.metrics ?? const {};

  void _levelSong(Song song, int token, Future<File?>? pendingDownload);
  Future<void> _preparePlaybackMeter({bool live = false});
  void _maybeCompactMemory();
  bool get _nextIsAutoRerollable;
  void _notifyUser(String message);
  abstract bool _pendingNaturalAdvance;
  abstract PlaybackError? _playbackError;
  // ignore: unused_element_parameter
  abstract Timer? _saveVolumeDebounceTimer;
  void _setPlaybackError(PlaybackError error);
  set _songGain(double value);
  @override
  set _androidEqActivated(bool value);
  void _syncEngineLoop();
  @override
  abstract double _userVolume;
  PearAudioHandler? get audioHandler;
  void cancelSleepTimer();
  void clearPlaybackError({bool notify = true});
  HistoryService? get history;
  ValueNotifier<double> get volumeNotifier;

  Future<void> _updateNotificationCover(
    PearAudioHandler handler, Song song, int token,
  ) async {
    try {
      final uri = await ArtworkService.songArtworkUri(song);
      if (token == _playRequestToken && currentSong?.id == song.id) {
        handler.updateSongMediaItem(song, artUri: uri);
      }
    } catch (e) {
      DebugLog.write('[player] Notification cover unavailable: $e');
    }
  }

  /// Opens [source] for playback, giving up after [timeout]. The desktop
  /// engine never reports a file it can neither play nor reject (a video
  /// download with no sound track, a cut-off file) as loaded or failed, and
  /// while the first load after startup hangs, every later engine call waits
  /// behind it: no song would play again until a restart. Stopping swaps in a
  /// fresh engine. An open that a newer one took over throws
  /// [PlayerInterruptedException], so it is not reported as a broken file.
  @override
  Future<void> _openSource(
    AudioSource source, {
    Duration? timeout,
    bool live = false,
  }) async {
    final attempt = ++_openAttempt;
    final limit = timeout ?? PlayerService.fileOpenTimeout;
    _openPending = true;
    try {
      if (Platform.isAndroid) {
        final request = _playRequestToken;
        await _preparePlaybackMeter(live: live);
        if (attempt != _openAttempt || request != _playRequestToken) {
          throw PlayerInterruptedException('a newer song was opened');
        }
      }
      await _player.setAudioSource(source).timeout(limit);
      final eq = _androidEqualizer;
      if (eq != null) {
        _androidEqActivated = true;
        unawaited(_syncAndroidEqualizerInstance(eq, force: true));
      }
    } on TimeoutException {
      if (attempt != _openAttempt) {
        throw PlayerInterruptedException('a newer song was opened');
      }
      DebugLog.write('[player] opening took over ${limit.inSeconds} s, resetting the engine');
      await _player.stop();
      rethrow;
    } finally {
      if (attempt == _openAttempt) _openPending = false;
    }
  }

  /// Called before a new song touches the engine. If the previous song is
  /// still opening, the engine may be stuck on it (see [_openSource]) and
  /// would hold the new song's calls behind it for good, so it is reset.
  @override
  Future<void> _abandonPendingOpen() async {
    if (!_openPending) return;
    _openAttempt++;
    _openPending = false;
    DebugLog.write('[player] previous song still opening, resetting the engine');
    await _player.stop();
  }

  int _openAttempt = 0;
  bool _openPending = false;

  /// Plays a live stream from its HLS link; it never ends, so it is never
  /// cached. False when no link resolved or it would not open. True when a
  /// newer play request took over meanwhile, so the caller just stops.
  Future<bool> _playLiveStream(
    Song song,
    String videoId,
    int token,
    Stopwatch stopwatch,
  ) async {
    final link = await StreamCacheManager.resolveLiveLink(videoId);
    if (token != _playRequestToken) return true;
    if (link == null) return false;
    try {
      // Every platform plays one continuous local stream, not the playlist:
      // the desktop engine cannot play it at all (it would end the "song"
      // after each five-second segment), and the phone's player re-reads the
      // 900 KB playlist uncompressed every few seconds, which measured about
      // 230 KB/s (13 MB a minute) of mobile data against about 20 KB/s here.
      final source = AudioSource.uri(await LiveHlsProxy.serve(
        link.url,
        refresh: () async =>
            (await StreamCacheManager.resolveLiveLink(videoId))?.url,
      ));
      await _openSource(source, timeout: PlayerService.earlyStreamOpenTimeout, live: true);
    } catch (e) {
      DebugLog.write('[player] Live stream $videoId would not play: $e');
      return token != _playRequestToken;
    }
    if (token != _playRequestToken) return true;
    _currentRouteType = StreamRouteType.direct;
    _lastTrackLoadMs = stopwatch.elapsedMilliseconds;
    _currentLoadedFile = null;
    _currentLoadedFileSize = null;
    _currentLoadedFormat = 'hls';
    _isLive = true;
    _liveBehind = 0;
    _livePausedSince = null;
    _resetStreamFailureCounters();
    notifyListeners();
    DebugLog.write('[player] LIVE (${_lastTrackLoadMs}ms): "${song.title}" [$videoId]');
    return true;
  }

  /// Logs [song] as played. Stream songs are also registered as known online
  /// songs so the history row can still resolve its title/artwork later (they
  /// are not in the library until the user saves them).
  void _recordHistory(Song song) {
    final log = history;
    if (log == null) return;
    final id = identity;
    if (id != null && song.sourceDeviceId == 'stream') {
      unawaited(id.registerOnlineSong(song));
    }
    log.record(song);
  }

  StreamPlaybackResolver get _streamResolver;

  // A pause cancels a pending play request, but an already open stream must
  // keep receiving its segments. Only replacing or closing it ends its life.
  int _sourceGeneration = 0;
  Future<File?>? _seekableCopy;
  Duration? _pendingSeek;
  Duration? get pendingSeek => _pendingSeek;
  bool _reopeningForSeek = false;

  bool get _needsSeekableCopy =>
      _ramSource?.openedWithoutRanges == true ||
      (_growingSource != null && _growingSource!.expectedLength == null);

  void setScrubbingPosition(Duration? position);

  void _resetStreamSeek() {
    setScrubbingPosition(null);
    _sourceGeneration++;
    _seekableCopy = null;
    _pendingSeek = null;
    _reopeningForSeek = false;
  }

  /// Play [song], optionally in the context of [queue] (e.g. a playlist).
  @override
  Future<void> playSong(
    Song song, {
    List<Song>? queue,
    String? sourceId,
    String? sourceTitle,
    int? requestToken,
    int? initialIndex,
    bool userInitiated = true,
  }) async {
    final stopwatch = Stopwatch()..start();
    // Songs that start on their own (autoplay, the end of a song) do not
    // count as the listener being around, or the inactivity guard in [next]
    // could never pause an all-night autoplay.
    if (userInitiated) _lastInteraction = DateTime.now();
    final crossfadeIn = _pendingFadeIn;
    final fadeIn = crossfadeIn ?? const Duration(milliseconds: 80);
    if (_pendingFadeIn == null) _silenceTail();
    _pendingFadeIn = null;
    if (identity != null && identity!.isFavorite(song.id)) {
      unawaited(identity!.cacheFavoriteSongMetadata(song));
    }
    final token = requestToken ?? ++_playRequestToken;
    if (token != _playRequestToken) return;
    final timing = _timing = PlaybackTiming(stopwatch, token);
    _resetStreamSeek();
    final generation = _sourceGeneration;
    _isManuallyPaused = false;
    _pendingNaturalAdvance = false;
    clearPlaybackError(notify: false);
    _preloadDebounceTimer?.cancel();
    _isPreloadingUpcoming = false;
    _isAdvancing = true;
    _isLoadingTrack = true;

    _localOpenToken = song.sourceDeviceId == 'stream' ? null : token;
    if (_isBufferingNext && _localOpenToken != null) {
      // A direct library play bypasses the resolver's cancellation path.
      _streamResolver.cache.cancelActiveDownload();
    }
    _isBufferingNext = false;
    _bufferingVideoId = null;
    // Overlap the read-only disk probe with silencing the outgoing decoder.
    // File.stat reports notFound for missing files. Only the owning request
    // may act on that result, including pruning a missing library entry.
    final localProbe = _localOpenToken == null ? null : _probeLocal(song);
    await _abandonPendingOpen();
    if (token != _playRequestToken) return;
    // Immediately mute and pause existing playback so the previous track does not
    // produce an audio pop, crackle, or continue playing while the new track is resolving.
    final wasPlaying = _player.playing;
    if (wasPlaying) {
      _volumeFadeToken++;
      if (_player.volume != 0.0) await _player.setVolume(0.0);
      if (token != _playRequestToken) return;
      await _player.pause();
    }
    // A pause (or a newer play) that lands while the previous source is being
    // silenced wins over this request; nothing below has been changed yet.
    if (token != _playRequestToken) return;

    // The request still owns the session, so it counts as a play for history
    // and radio exclusions. Superseded taps are excluded above; this keeps the
    // same observable point in playSong as recording it before the load.
    RecommendationService.markPlayed(song.id);
    _recordHistory(song);

    // Android 13+ blocks the media notification unless the app holds the
    // notification permission. Ask for it (fire-and-forget) so the first
    // play shows the notification; the prompt does not delay playback.
    _requestNotificationPermissionIfNeeded();

    if (queue != null) {
      // A queue the listener just picked (not this queue handed back when
      // moving along it) starts with nothing added by the app, and starts
      // shuffle over: ids played in the old queue are not part of this one.
      if (!identical(queue, _queue) && !identical(queue, this.queue)) {
        _autoAddedSongIds.clear();
        _shufflePlayedSongIds.clear();
        _queue = List<Song>.of(queue);
      }
    } else if (_queue.isEmpty) {
      _queue = library.songs.isNotEmpty ? List<Song>.from(library.songs) : [song];
    }
    if (sourceId != null) {
      queueSourceId = sourceId;
      queueTitle = sourceTitle;
    } else if (queue == null && queueSourceId == null) {
      queueSourceId = 'library';
      queueTitle = 'Library';
    }
    if (_queue.isEmpty) _queue = [song];
    if (initialIndex != null &&
        initialIndex >= 0 &&
        initialIndex < _queue.length &&
        _queue[initialIndex].id == song.id) {
      _queueIndex = initialIndex;
    } else {
      _queueIndex = _queue.indexWhere((s) => s.id == song.id);
    }
    if (_queueIndex < 0) {
      _queue = [song, ..._queue];
      _queueIndex = 0;
    }
    if (_shuffle) {
      _shufflePlayedSongIds.add(song.id);
    }
    _plannedShuffleId = null;
    _loadedSongId = null;
    currentSong = song;
    _currentLoadedFile = null;
    _currentLoadedFileSize = null;
    _currentLoadedFormat = null;
    _pendingNaturalAdvance = false;
    _lastTrackLoadMs = -1;
    _updateActiveQueueCacheProtection();
    DebugLog.write(
      '[player] === playSong START === token=$token '
      'song="${song.title}" id=${song.id} source=${song.sourceDeviceId} '
      'queueIdx=$_queueIndex queueLen=${_queue.length} '
      'queueSource=$queueSourceId',
    );
    notifyListeners();

    // Publish the title immediately. Cover I/O must not delay the decoder.
    if (token != _playRequestToken) return;
    final handler = audioHandler;
    if (handler != null) {
      handler.updateSongMediaItem(song);
      unawaited(_updateNotificationCover(handler, song, token));
    }

    _isLive = false;
    Future<File?>? pendingDownload;
    final previousGrowing = _growingSource;
    _growingSource = null;
    if (previousGrowing != null) unawaited(previousGrowing.close());
    final previousRam = _ramSource;
    _ramSource = null;
    previousRam?.close();
    try {
      await _player.setLoopMode(_engineLoopMode);
      if (token != _playRequestToken) return;

      if (song.sourceDeviceId == 'stream') {
        var opened = false;
        final outcome = await _streamResolver.resolveAndOpen(
          song: song,
          library: library,
          stopwatch: stopwatch,
          onLink: timing.link,
          onFirstData: timing.firstData,
          earlyStreamOpenTimeout: PlayerService.earlyStreamOpenTimeout,
          isStale: () => generation != _sourceGeneration ||
              (!opened && token != _playRequestToken),
          openSource: _openSource,
          abandonPendingOpen: _abandonPendingOpen,
          onMetadata: (meta) {
            _currentRouteType = meta.routeType;
            if (meta.routeType == StreamRouteType.local) _localOpenToken = token;
            _lastTrackLoadMs = meta.elapsedMs;
            _currentLoadedFile = meta.loadedFile;
            _currentLoadedFileSize = meta.loadedFileSize;
            _currentLoadedFormat = meta.loadedFormat;
            if (meta.ramSource != null) _ramSource = meta.ramSource;
            if (meta.growingSource != null) {
              _growingSource = meta.growingSource;
            }
            _isBufferingNext = meta.buffering;
            _bufferingVideoId = meta.bufferingVideoId;
            notifyListeners();
          },
          onBuffering: ({required bool buffering, String? videoId}) {
            _isBufferingNext = buffering;
            _bufferingVideoId = videoId;
            notifyListeners();
          },
          onOpened: () {
            opened = true;
            _loadedSongId = song.id;
            _resetStreamFailureCounters();
          },
          tryOpenLive: (id) => _playLiveStream(song, id, token, stopwatch),
          cachedRouteType: StreamRouteType.cached,
          directRouteType: StreamRouteType.direct,
        );
        switch (outcome) {
          case StreamResolutionSuperseded():
            return;
          case StreamResolutionOpened():
            pendingDownload = outcome.pendingDownload;
            if (outcome.ramSource != null) _ramSource = outcome.ramSource;
            if (outcome.growingSource != null) {
              _growingSource = outcome.growingSource;
            }
          case StreamResolutionFailed(:final failure):
            _pendingNaturalAdvance = false;
            _consecutiveStreamFailures++;
            DebugLog.write(
              '[player] Stream failed for ${song.title} '
              '(failure $_consecutiveStreamFailures/3, '
              'kind=${failure?.kind.name ?? 'unknown'}, '
              'detail=${failure?.detail ?? 'n/a'})',
            );
            _isAdvancing = false;
            _isLoadingTrack = false;
            notifyListeners();

            final described = PlayerService.describeStreamFailure(failure, song);

            // A deleted/private video can never start playing, so skipping is
            // the only way forward. The skip stays bounded: three dead tracks
            // in a row stop playback instead of cascading through the queue.
            // Everything else (403 blocks, network trouble, missing engine)
            // stays on this track with an explanation and a retry, because it
            // usually works again a moment later.
            if (failure?.kind == StreamFetchFailureKind.unavailable &&
                _consecutiveStreamFailures < 3 &&
                _queue.length > 1) {
              DebugLog.write(
                '[player] Auto-advancing past unavailable stream "${song.title}"',
              );
              _notifyUser(described.message);
              unawaited(next());
              return;
            }

            _setPlaybackError(described);
            _notifyUser(described.message);
            await _player.pause();
            notifyListeners();
            return;
        }
      } else {
        // Local song: play directly from local file
        _currentRouteType = StreamRouteType.local;
        _lastTrackLoadMs = stopwatch.elapsedMilliseconds;
        _isBufferingNext = false;
        _bufferingVideoId = null;
        DebugLog.write('[player] Playing LOCAL file (${_lastTrackLoadMs}ms): ${song.title}');
        final probe = await localProbe;
        if (token != _playRequestToken) return;
        final file = probe?.file ?? library.songFile(song);
        final stat = probe?.stat ?? await file.stat();
        if (token != _playRequestToken) return;
        if (stat.type != FileSystemEntityType.file || stat.size == 0) {
          DebugLog.write('[player] File missing or empty on disk for ${song.title} (${file.path}). Pruning ghost song.');
          unawaited(library.removeSong(song.id));
          _pendingNaturalAdvance = false;
          _isLoadingTrack = false;
          _isAdvancing = false;
          removeSongsFromQueue({song.id});
          return;
        }
        _currentLoadedFile = file;
        _currentLoadedFileSize = stat.size;
        _currentLoadedFormat = p.extension(file.path).replaceFirst('.', '');
        notifyListeners();
        try {
          // just_audio applies the current volume when activating the decoder.
          // Prepare silence before opening so the first play need not wait
          // behind the new file's native events for a second mixer command.
          if (!wasPlaying) {
            _volumeFadeToken++;
            await _player.setVolume(0.0);
            if (token != _playRequestToken) return;
          }
          await _openSource(AudioSource.file(file.path));
          if (token != _playRequestToken) return;
          _loadedSongId = song.id;
        } catch (e) {
          // Never delete the song here. Failing to open a file says little about
          // the file: the audio backend may not have started, the output device
          // may be busy, or the file may be locked for a moment. Removing the
          // entry also deletes the user's copy, which cannot be undone, so the
          // song stays and the user is told, with a retry.
          if (e is PlayerInterruptedException || token != _playRequestToken) {
            // Another song took over while this one was opening.
            return;
          }
          DebugLog.write('[player] Could not open ${song.title} ($e). Keeping it in the library.');
          _pendingNaturalAdvance = false;
          _isLoadingTrack = false;
          _isAdvancing = false;
          final message = 'Couldn\'t play "${song.title}": the audio engine could not open the '
              'file. It is still in your library. Tap play to retry, or remove '
              'it yourself if it is damaged.';
          _setPlaybackError(PlaybackError(
            song: song,
            label: 'Couldn\'t open this file. Tap play to retry.',
            message: message,
          ));
          _notifyUser(message);
          notifyListeners();
          return;
        }
      }

      if (token != _playRequestToken) {
        DebugLog.write('[player] Token stale before play() ($token != $_playRequestToken), aborting');
        return;
      }
      timing.opened();
      if ((_speed - 1.0).abs() > 0.01) {
        try {
          await _player.setSpeed(_speed);
        } catch (e) {
          DebugLog.write('[player] setSpeed failed: $e');
        }
      }
      if (token != _playRequestToken) return;
      _songGain = LoudnessService.startGainFor(song);
      final targetVol = _effectiveVolume;
      // Streams may replace the engine. Also re-mute after a volume change
      // during open, before the existing intro seek and fade-in.
      if (localProbe == null || _player.volume != 0.0) {
        await _player.setVolume(0.0);
      }
      final musicStart = _musicStartFor(song);
      if (token != _playRequestToken) return;
      if (musicStart > Duration.zero && _pendingSeek == null && !_needsSeekableCopy) {
        try {
          await _player.seek(musicStart);
        } catch (e) {
          DebugLog.write('[player] could not skip the silent intro: $e');
        }
      }
      if (token != _playRequestToken) return;
      _lastTrackLoadMs = stopwatch.elapsedMilliseconds;
      DebugLog.write('[player] Play requested after ${_lastTrackLoadMs}ms '
          '(token=$token)');
      timing.requestPlay(_player.position);
      unawaited(_player.play());
      _levelSong(song, token, pendingDownload);
      if (song.sourceDeviceId == 'stream' && _localOpenToken != token) {
        // Keep a played song on disk once its fetch is done, not only when it
        // ends: skipped or interrupted songs stayed in RAM, fell out of it,
        // and then streamed (and buffered) again on a slow connection.
        final id = StreamPlaybackResolver.videoIdFor(song);
        final cached = (pendingDownload ?? Future<File?>.value())
            .catchError((Object _) => null)
            .then((file) async => await StreamCacheManager.flushRamToDisk(id) ?? file)
            .catchError((Object _) => null);
        if (_needsSeekableCopy) _seekableCopy = cached;
      }
      if (LoudnessService.isMeasured(song)) _levelNextSong();
      _maybeCompactMemory();
      if (targetVol > 0.01) {
        unawaited(crossfadeIn != null
            ? _fadeInOverTail(targetVol, crossfadeIn)
            : _fadeVolume(
                targetVol,
                duration: musicStart > Duration.zero ? _PlayerCrossfade._introFadeIn : fadeIn,
              ));
      }
      _isManuallyPaused = false;
      _isLoadingTrack = false;
      _isAdvancing = false;
      _consecutiveStreamFailures = 0;
      audioHandler?.updateSongDuration(song.id, duration);
      final queued = _pendingSeek;
      _pendingSeek = null;
      if (queued != null && !_isLive) unawaited(seek(queued));
      _publishNotificationState();
      var willAutoReroll = false;
      if (_autoRerollSeed) {
        final hasUpcoming = _queueIndex < _queue.length - 1;
        // Only a next song the app picked (radio, or recommendations after
        // the listener's own queue ran out) is rerolled; playlists and
        // albums keep their order even when their songs stream.
        if (!hasUpcoming || _nextIsAutoRerollable) {
          if (song.id != _lastAutoRerolledSongId || !hasUpcoming) {
            _lastAutoRerolledSongId = song.id;
            willAutoReroll = true;
            _scheduleAutoReroll(token);
          }
        }
      }
      DebugLog.write('[player] === playSong SUCCESS === "${song.title}" queueIdx=$_queueIndex${willAutoReroll ? ", waiting for auto-reroll before preload" : ", triggering preload"}');
      if (!willAutoReroll) {
        _preloadUpcomingStreams(delay: const Duration(milliseconds: 500));
      }
    } catch (e) {
      DebugLog.write('[player] playSong ERROR: $e');
      if (e is PlayerInterruptedException) {
        // Another load took over the engine. That is a superseded request,
        // not a playback failure: no error banner and no failure count. Its
        // flags are cleared only while it still owns the token, so a newer
        // request's state is left alone.
        if (token == _playRequestToken) {
          _pendingNaturalAdvance = false;
          _isAdvancing = false;
          _isLoadingTrack = false;
          _isBufferingNext = false;
          _bufferingVideoId = null;
          notifyListeners();
        }
        return;
      }
      if (token != _playRequestToken) return;
      _pendingNaturalAdvance = false;
      _consecutiveStreamFailures++;
      _isAdvancing = false;
      _isLoadingTrack = false;
      final described = PlaybackError(
        song: song,
        label: 'Couldn\'t play this track. Tap play to retry.',
        message: 'Couldn\'t play "${song.title}". Tap play to retry.',
      );
      _setPlaybackError(described);
      _notifyUser(described.message);
      await _player.pause();
      notifyListeners();
    } finally {
      if (token == _playRequestToken) {
        _isAdvancing = false;
        _isLoadingTrack = false;
        _isBufferingNext = false;
        _bufferingVideoId = null;
        if (!_reopeningForSeek) _pendingSeek = null;
        // The previous live stream's relay is stopped only now that this song
        // has its own source: stopping it earlier makes the player report the
        // old stream's end, about five seconds on, as a finished song.
        if (!_isLive) LiveHlsProxy.stop();
        if (_pendingNaturalAdvance) {
          _pendingNaturalAdvance = false;
          DebugLog.write('[player] Song in completed state during finally; auto-advancing next');
          if (_sleep.endOfSong) {
            cancelSleepTimer();
            unawaited(pause(smooth: true));
          } else {
            unawaited(next());
          }
        }
        notifyListeners();
      }
    }
  }

  /// Resets the player's consecutive-failure counter. Called after any
  /// successful playback.
  void _resetStreamFailureCounters() {
    if (_consecutiveStreamFailures > 0) {
      DebugLog.write('[player] Resetting stream failure counters (was $_consecutiveStreamFailures failures)');
    }
    _consecutiveStreamFailures = 0;
  }

  void _scheduleAutoReroll(int token) {
    _autoRerollDebounceTimer?.cancel();
    _autoRerollDebounceTimer = Timer(const Duration(milliseconds: 350), () async {
      _autoRerollDebounceTimer = null;
      if (token != _playRequestToken || !_autoRerollSeed || currentSong == null || _isRerolling) {
        return;
      }
      DebugLog.write('[radio] Auto-rerolling next track for "${currentSong!.title}"');
      // The queue may have changed since this was scheduled.
      final changed =
          _nextIsAutoRerollable ? await rerollNextTrackOnly() : false;
      if (!changed && token == _playRequestToken) {
        _preloadUpcomingStreams(delay: Duration.zero);
      }
    });
  }

  /// Updates the current queue without restarting playback. Adjusts the active
  /// index to keep tracking [currentSong] in the updated list.
  void updateQueue(
    List<Song> newQueue, {
    String? sourceId,
    String? sourceTitle,
  }) {
    if (newQueue.isEmpty) return;
    // A different list is a new shuffle pool: ids played in the previous
    // queue must not make songs of this one count as already played. An
    // identical list (same songs in the same order) keeps the shuffle history.
    final reuse = identical(newQueue, _queue) || identical(newQueue, queue);
    var sameQueue = newQueue.length == _queue.length;
    if (!reuse && sameQueue) {
      for (var i = 0; i < newQueue.length; i++) {
        if (newQueue[i].id != _queue[i].id) {
          sameQueue = false;
          break;
        }
      }
    }
    if (!reuse) _queue = List.of(newQueue);
    if (!sameQueue) {
      _shufflePlayedSongIds.clear();
      if (_shuffle && currentSong != null) {
        _shufflePlayedSongIds.add(currentSong!.id);
      }
    }
    if (sourceId != null) {
      queueSourceId = sourceId;
      queueTitle = sourceTitle;
    }
    if (currentSong != null) {
      final idx = sameQueue && _queueIndex >= 0 &&
              _queueIndex < _queue.length && _queue[_queueIndex].id == currentSong!.id
          ? _queueIndex
          : _queue.indexWhere((s) => s.id == currentSong!.id);
      if (idx >= 0) {
        _queueIndex = idx;
      } else {
        // Retain the current song at the beginning if not in the new filter.
        _queue = [currentSong!, ..._queue];
        _queueIndex = 0;
      }
    } else {
      _queueIndex = -1;
    }
    _updateActiveQueueCacheProtection();
    _preloadUpcomingStreams();
    notifyListeners();
  }

  @override
  void _updateActiveQueueCacheProtection() {
    final vIds = <String>{};
    if (currentSong != null && currentSong!.sourceDeviceId == 'stream') {
      final vId = StreamPlaybackResolver.videoIdFor(currentSong!);
      if (vId.isNotEmpty) vIds.add(vId);
    }
    // Protect only a sliding window around the active track (2 behind for Back,
    // 15 ahead for upcoming queue) so played history does not defeat the disk
    // cache quota during long radio sessions.
    if (_queue.isNotEmpty) {
      final center = _queueIndex >= 0 ? _queueIndex : 0;
      final start = (center - 2).clamp(0, _queue.length);
      final end = (center + 16).clamp(0, _queue.length);
      for (var i = start; i < end; i++) {
        final song = _queue[i];
        if (song.sourceDeviceId == 'stream') {
          final vId = StreamPlaybackResolver.videoIdFor(song);
          if (vId.isNotEmpty) vIds.add(vId);
        }
      }
    }
    StreamCacheManager.setActiveQueueVideoIds(vIds);
  }

  Future<void> pause({bool smooth = false}) async {
    _lastInteraction = DateTime.now();
    _silenceTail();
    _isManuallyPaused = true;
    final pauseToken = ++_playRequestToken;
    _preloadDebounceTimer?.cancel();
    _preloadDebounceTimer = null;
    if (_isPreloadingUpcoming || StreamCacheManager.isActiveDownloadPreload) {
      StreamCacheManager.cancelPreload();
      _isPreloadingUpcoming = false;
    }
    if (_isLoadingTrack || _isBufferingNext) {
      _pendingSeek = null;
      _isLoadingTrack = false;
      _isBufferingNext = false;
      _bufferingVideoId = null;
      _isAdvancing = false;
      StreamCacheManager.cancelActiveDownload();
    }
    _publishNotificationState();
    notifyListeners();
    final targetVol = _effectiveVolume;
    if (_player.playing) {
      if (smooth && targetVol > 0.05) {
        try {
          await _fadeVolume(0.0, duration: const Duration(milliseconds: 100));
        } catch (e) {
          // A failure to fade must not leave the player audible: fall
          // through to the pause below.
          DebugLog.write('[player] pause fade failed: $e');
        }
        if (_playRequestToken != pauseToken || !_isManuallyPaused) {
          return;
        }
      }
      await _player.pause();
      await _player.setVolume(targetVol);
    } else {
      await _player.setVolume(targetVol);
    }
    _publishNotificationState();
    notifyListeners();
  }

  Future<void> resume() async {
    _lastInteraction = DateTime.now();
    if (_isLoadingTrack || _isBufferingNext) {
      return;
    }
    if (currentSong == null) {
      if (library.songs.isNotEmpty) {
        await playSong(library.songs.first);
      }
      return;
    }
    // A failed load never produced a playable source, so the play button
    // doubles as "retry this track" while an error is on screen.
    if (_playbackError != null) {
      await retryCurrent();
      return;
    }
    if (_loadedSongId != currentSong!.id) {
      await playSong(
        currentSong!,
        queue: _queue,
        sourceId: queueSourceId,
        sourceTitle: queueTitle,
      );
      return;
    }
    final token = _playRequestToken;
    _isManuallyPaused = false;
    _publishNotificationState();
    notifyListeners();

    if (_player.processingState == ProcessingState.completed) {
      if (currentSong != null) {
        await playSong(currentSong!, queue: _queue, sourceId: queueSourceId, sourceTitle: queueTitle);
        return;
      }
      await _player.seek(Duration.zero);
    }
    final pausedSince = _livePausedSince;
    if (_isLive &&
        pausedSince != null &&
        DateTime.now().difference(pausedSince) > PlayerService._liveReopenAfter) {
      final window = liveWindow;
      await _openLive(liveBehind.clamp(0.0, window > 0 ? window : liveBehind).toDouble());
    }
    if (token != _playRequestToken) return;
    final targetVol = _effectiveVolume;
    if (_player.volume != targetVol) await _player.setVolume(targetVol);
    if (token != _playRequestToken) return;
    unawaited(_playLoadedTrack(token));
    _resetStreamFailureCounters();
    _preloadUpcomingStreams(delay: const Duration(milliseconds: 500));
    _publishNotificationState();
    notifyListeners();
  }

  // just_audio completes play() at pause, stop or end of track. Waiting for
  // it in a transport action blocks the caller and can restore stale volume.
  Future<void> _playLoadedTrack(int token) async {
    try {
      await _player.play();
    } catch (e) {
      if (token != _playRequestToken || _isManuallyPaused) return;
      final song = currentSong;
      DebugLog.write('[player] playback failed ($e), reloading: ${song?.title}');
      if (song != null) await playSong(song);
    }
  }

  /// Retries the track that failed last: clears the error state and runs a
  /// fresh load. When YouTube had blocked the request, yt-dlp's cached player
  /// is dropped first because a stale player is a common cause of 403s.
  Future<void> retryCurrent() async {
    final song = currentSong;
    if (song == null) return;
    _lastInteraction = DateTime.now();
    final wasBlocked = _playbackError?.kind == StreamFetchFailureKind.blocked;
    clearPlaybackError(notify: false);
    if (wasBlocked && song.sourceDeviceId == 'stream' &&
        library.findLocalByVideoId(StreamPlaybackResolver.videoIdFor(song)) == null) {
      final request = _playRequestToken;
      DebugLog.write('[player] Retrying blocked stream "${song.title}" with a fresh yt-dlp player cache');
      await StreamCacheManager.refreshYtDlpCache();
      if (request != _playRequestToken) return;
    }
    notifyListeners();
    await playSong(
      song,
      queue: _queue.isEmpty ? null : _queue,
      sourceId: queueSourceId,
      sourceTitle: queueTitle,
      initialIndex:
          _queueIndex >= 0 && _queueIndex < _queue.length ? _queueIndex : null,
    );
  }

  Future<void> toggle() async {
    _lastInteraction = DateTime.now();
    if (_isLoadingTrack || _isBufferingNext) {
      DebugLog.write('[player] toggle() tapped while audio is buffering; cancelling load and pausing');
      _playRequestToken++;
      _pendingSeek = null;
      _isLoadingTrack = false;
      _isBufferingNext = false;
      _bufferingVideoId = null;
      _isAdvancing = false;
      _isManuallyPaused = true;
      StreamCacheManager.cancelActiveDownload();
      StreamCacheManager.cancelPreload();
      await _player.pause();
      _publishNotificationState();
      notifyListeners();
      return;
    }
    if (currentSong == null) {
      if (library.songs.isNotEmpty) {
        await playSong(library.songs.first);
      }
      return;
    }
    DebugLog.write('[player] toggle() called: playing=$playing, isManuallyPaused=$_isManuallyPaused');
    if (playing) {
      await pause(smooth: false);
    } else {
      await resume();
    }
  }

  // Automatic advances must not overlap. A manual skip, however, must not
  // wait for a stalled provider. Keep the pending song if there is no target.
  Future<void> _skipPendingStream({required bool forward}) async {
    if (!_isBufferingNext || _loadedSongId != null) return;
    _syncQueueIndexWithCurrentSong();
    final int? index;
    if (forward) {
      index = _pickNextIndex();
    } else if (_queueIndex > 0) {
      index = _queueIndex - 1;
    } else {
      index = _loopMode == LoopSetting.all ? _queue.length - 1 : null;
    }
    if (index == null || index == _queueIndex) return;
    _advanceId++;
    await playSong(_queue[index], queue: _queue, initialIndex: index);
  }

  @override
  Future<void> next({bool userAction = false, bool crossfade = false}) async {
    if (userAction) {
      _lastInteraction = DateTime.now();
    }
    if (userAction && _isAdvancing && _queue.isNotEmpty) {
      return _skipPendingStream(forward: true);
    }
    if (_queue.isEmpty || _isAdvancing) {
      if (crossfade) {
        // Nothing to hand over to: keep the song going on the main player.
        _silenceTail();
        unawaited(_player.setVolume(_effectiveVolume));
      }
      return;
    }
    _isAdvancing = true;
    final myAdvance = ++_advanceId;
    final advanceToken = _playRequestToken;
    try {
      if (!crossfade && _player.playing && _userVolume > 0.05) {
        await _fadeVolume(
          0.0,
          duration: userAction && Platform.isAndroid
              ? const Duration(milliseconds: 36)
              : const Duration(milliseconds: 80),
        );
        // A pause (which bumps the token) or a newer play during the fade
        // wins over this advance: stay on the current track and hand the
        // listener their volume back.
        if (advanceToken != _playRequestToken) {
          if (_player.playing && _player.volume < _effectiveVolume) {
            unawaited(_player.setVolume(_effectiveVolume));
          }
          return;
        }
      }
      if (_loopMode == LoopSetting.one && !userAction) {
        await _replayCurrent();
        return;
      }
      final nextIndex = _pickNextIndex();
      if (nextIndex == null) {
        if (_sleep.endOfQueue) {
          cancelSleepTimer();
          await _player.pause();
          await _player.seek(Duration.zero);
          notifyListeners();
          return;
        }
        // Check 2-hour inactivity guard
        if (DateTime.now().difference(_lastInteraction) > const Duration(hours: 2)) {
          debugPrint('[PlayerService] Autoplay paused due to 2-hour inactivity guard.');
          await _player.pause();
          await _player.seek(Duration.zero);
          notifyListeners();
          return;
        }

        // Autoplay: fetch next batch and continue when at the end of queue
        if (_autoplay && currentSong != null) {
          final token = _playRequestToken;
          final appended = await fetchAndAppendRecommendations();
          if (token != _playRequestToken || _isManuallyPaused) {
            DebugLog.write('[player] Autoplay aborted because playback was manually paused or cancelled during recommendation fetch');
            return;
          }
          if (appended && _queueIndex + 1 < _queue.length) {
            final target = _queue[_queueIndex + 1];
            _queueIndex = _queueIndex + 1;
            currentSong = target;
            if (_shuffle) {
              _shufflePlayedSongIds.add(target.id);
            }
            notifyListeners();
            await playSong(target, queue: _queue, userInitiated: userAction);
            return;
          }
        }

        // Loop off + end of queue: stop cleanly at the end.
        await _player.pause();
        await _player.seek(Duration.zero);
        notifyListeners();
        return;
      }
      // Optimistically update UI immediately to eliminate skip perceived delay
      final nextTrack = _queue[nextIndex];
      _queueIndex = nextIndex;
      currentSong = nextTrack;
      DebugLog.write('[player] Advancing to track ${_queueIndex + 1}/${_queue.length}: ${nextTrack.title}');
      notifyListeners();

      await playSong(
        nextTrack,
        queue: _queue,
        initialIndex: nextIndex,
        userInitiated: userAction,
      );
    } catch (e) {
      DebugLog.write('[player] next error: $e');
    } finally {
      if (_advanceId == myAdvance) {
        _isAdvancing = false;
        // Only a hand-off that reached playSong uses the long fade-in.
        _pendingFadeIn = null;
      }
    }
  }

  Future<void> previous() async {
    if (_queue.isEmpty) return;
    if (_isAdvancing) return _skipPendingStream(forward: false);
    _isAdvancing = true;
    final myAdvance = ++_advanceId;
    final advanceToken = _playRequestToken;
    try {
      if (_player.playing && _userVolume > 0.05) {
        await _fadeVolume(
          0.0,
          duration: Platform.isAndroid
              ? const Duration(milliseconds: 36)
              : const Duration(milliseconds: 80),
        );
        // Paused or superseded during the fade: stay put and hand the
        // listener their volume back.
        if (advanceToken != _playRequestToken) {
          if (_player.playing && _player.volume < _effectiveVolume) {
            unawaited(_player.setVolume(_effectiveVolume));
          }
          return;
        }
      }
      _syncQueueIndexWithCurrentSong();
      final pos = _player.position;
      // A live stream has no start to go back to: Previous goes to the
      // previous song.
      if (pos > const Duration(seconds: 3) && !_isLive) {
        await seek(Duration.zero);
        return;
      }
      if (_loopMode == LoopSetting.one && _queueIndex <= 0) {
        await _replayCurrent();
        return;
      }
      if (_queueIndex > 0 && _queueIndex - 1 < _queue.length) {
        _queueIndex = _queueIndex - 1;
        final prevTrack = _queue[_queueIndex];
        currentSong = prevTrack;
        notifyListeners();
        await playSong(prevTrack, queue: _queue, initialIndex: _queueIndex);
      } else if (_loopMode == LoopSetting.all && _queue.length > 1) {
        _queueIndex = _queue.length - 1;
        final prevTrack = _queue[_queueIndex];
        currentSong = prevTrack;
        notifyListeners();
        await playSong(prevTrack, queue: _queue, initialIndex: _queueIndex);
      } else if (_queue.isNotEmpty) {
        await seek(Duration.zero);
      }
    } catch (e) {
      DebugLog.write('[player] previous error: $e');
      // The fade may have been cut off halfway: do not leave the song quiet.
      if (_player.playing && _player.volume < _effectiveVolume) {
        try {
          await _player.setVolume(_effectiveVolume);
        } catch (_) {}
      }
    } finally {
      // No volume restore here: playSong, seek and _replayCurrent set their
      // own, and forcing full volume after playSong cut into its fade-in.
      if (_advanceId == myAdvance) {
        _isAdvancing = false;
      }
    }
  }


  Future<void> toggleLoop() {
    _loopMode = switch (_loopMode) {
      LoopSetting.off => LoopSetting.all,
      LoopSetting.all => LoopSetting.one,
      LoopSetting.one => LoopSetting.off,
    };
    _syncEngineLoop();
    if (_player.playing) _preloadUpcomingStreams(delay: const Duration(milliseconds: 500));
    _publishNotificationState();
    notifyListeners();
    return Future.value();
  }

  void toggleShuffle() {
    _shuffle = !_shuffle;
    _plannedShuffleId = null;
    _shufflePlayedSongIds.clear();
    if (_shuffle && currentSong != null) {
      _shufflePlayedSongIds.add(currentSong!.id);
    }
    if (_player.playing) _preloadUpcomingStreams(delay: const Duration(milliseconds: 500));
    _publishNotificationState();
    notifyListeners();
  }

  /// Index of the next track, honouring shuffle + loop modes. Null means
  /// "stop" (loop off and at the end of the queue).
  int? _pickNextIndex() {
    if (_queue.isEmpty) return null;
    _syncQueueIndexWithCurrentSong();
    if (_shuffle) {
      final committed = _crossfadeShuffleIndex;
      _crossfadeShuffleIndex = null;
      if (committed != null && committed < _queue.length && committed != _queueIndex) {
        _shufflePlayedSongIds.add(_queue[committed].id);
        return committed;
      }
      if (_queue.length <= 1) {
        // Nothing else to shuffle to: behave like the end of the queue.
        if (_sleep.endOfQueue) return null;
        return _loopMode == LoopSetting.all ? 0 : null;
      }
      final picked = _planShuffle();
      if (picked == null) {
        if (_sleep.endOfQueue) return null;
        if (_loopMode == LoopSetting.all) {
          _shufflePlayedSongIds.clear();
          if (currentSong != null) _shufflePlayedSongIds.add(currentSong!.id);
          final pool = [
            for (var i = 0; i < _queue.length; i++)
              if (i != _queueIndex) i,
          ];
          final r = pool.isNotEmpty
              ? pool[_random.nextInt(pool.length)]
              : _random.nextInt(_queue.length);
          _shufflePlayedSongIds.add(_queue[r].id);
          return r;
        }
        return null;
      }
      _shufflePlayedSongIds.add(_queue[picked].id);
      return picked;
    }
    final next = _queueIndex + 1;
    if (next < _queue.length) return next;
    if (_sleep.endOfQueue) return null;
    if (_loopMode == LoopSetting.all) return 0;
    return null;
  }

  Future<void> _replayCurrent() async {
    final token = _playRequestToken;
    _outroSkippedToken = -1;
    try {
      final song = currentSong;
      final start = song == null ? Duration.zero : _musicStartFor(song);
      final source = _player.audioSource;
      if (_player.processingState == ProcessingState.completed &&
          source != null) {
        // After a natural end just_audio still reports playing, so play()
        // alone is a no-op, and the media_kit backend only leaves the
        // completed state on a load or a buffering event (a seek within a
        // file on disk gives neither). The song would sit at its start
        // showing a play button, and the next tap reloads it from 0. Pause
        // so play() sends a real request, and reload the same source so the
        // state goes back to ready.
        await _player.pause();
        if (token != _playRequestToken) return;
        if (Platform.isAndroid) {
          await _preparePlaybackMeter();
          if (token != _playRequestToken) return;
        }
        await _player.setAudioSource(source, initialPosition: start);
      } else {
        await _player.seek(start);
      }
      if (token != _playRequestToken) return;
      await _player.setVolume(_effectiveVolume);
      if (token != _playRequestToken) return;
      _isManuallyPaused = false;
      unawaited(_playLoadedTrack(token));
      _publishNotificationState();
      notifyListeners();
    } catch (e) {
      if (token != _playRequestToken) return;
      DebugLog.write('[player] _replayCurrent error: $e; reloading current song');
      if (currentSong != null) {
        await playSong(currentSong!);
      }
    }
  }

  DateTime? _lastNotifAt;
  bool? _lastNotifPlaying;
  ProcessingState? _lastNotifProcessing;
  Duration _lastNotifPosition = Duration.zero;
  Duration _lastNotifBuffered = Duration.zero;
  double? _lastNotifSpeed;
  LoopSetting? _lastNotifLoop;
  bool? _lastNotifShuffle;
  int? _lastNotifQueueIndex;

  /// Keep the notification's repeat / shuffle icons and playback state in sync with our state.
  void _publishNotificationState({bool fromPlaybackEvent = false}) {
    final handler = audioHandler;
    if (handler == null) return;

    final playing = _player.playing;
    final processingState = _player.processingState;
    final position = _player.position;
    final bufferedPosition = _player.bufferedPosition;
    final speed = _player.speed;
    final queueIndex = _queueIndex >= 0 ? _queueIndex : null;
    final now = DateTime.now();

    if (fromPlaybackEvent && _lastNotifAt != null) {
      final discreteChanged =
          playing != _lastNotifPlaying ||
          processingState != _lastNotifProcessing ||
          speed != _lastNotifSpeed ||
          _loopMode != _lastNotifLoop ||
          _shuffle != _lastNotifShuffle ||
          queueIndex != _lastNotifQueueIndex;
      final elapsed = now.difference(_lastNotifAt!);
      final expectedPos = _lastNotifPlaying == true
          ? _lastNotifPosition +
                Duration(microseconds: (elapsed.inMicroseconds * speed).round())
          : _lastNotifPosition;
      final positionJumped =
          (position - expectedPos).abs() >= const Duration(milliseconds: 750);
      // Android extrapolates position. Batch buffer-only notification
      // changes while keeping transport, seeks and the final buffer immediate.
      final end = Platform.isAndroid ? _player.duration : null;
      final bufferedToEnd = end != null &&
          bufferedPosition >= end &&
          _lastNotifBuffered < end;
      final bufferedProgressed = bufferedToEnd ||
          elapsed >= Duration(seconds: Platform.isAndroid ? 5 : 1) &&
          (bufferedPosition - _lastNotifBuffered).abs() >=
              const Duration(seconds: 1);
      if (!discreteChanged && !positionJumped && !bufferedProgressed) {
        return;
      }
    }

    _lastNotifAt = now;
    _lastNotifPlaying = playing;
    _lastNotifProcessing = processingState;
    _lastNotifPosition = position;
    _lastNotifBuffered = bufferedPosition;
    _lastNotifSpeed = speed;
    _lastNotifLoop = _loopMode;
    _lastNotifShuffle = _shuffle;
    _lastNotifQueueIndex = queueIndex;

    handler.updateState(
      playing: playing,
      processingState: processingState,
      position: position,
      bufferedPosition: bufferedPosition,
      speed: speed,
      loopMode: _loopMode,
      shuffle: _shuffle,
      queueIndex: queueIndex,
    );
  }

  // The original HTTP response had no size, so the engine can only seek
  // inside its read-ahead cache. Reopen once, on demand, without replaying
  // the song through history, recommendations or the queue.
  Future<void> _seekWhenCached(Future<File?> cached) async {
    final generation = _sourceGeneration;
    _reopeningForSeek = true;
    var replacing = false;
    try {
      final file = await cached.timeout(const Duration(minutes: 2));
      if (generation != _sourceGeneration) return;
      final ram = _ramSource;
      final growing = _growingSource;
      final disk = file != null && await file.exists() ? file : null;
      final memory = ram != null && ram.buffer.isComplete
          ? RamAudioSource(buffer: ram.buffer, contentType: ram.contentType)
          : null;
      if (disk == null && memory == null) {
        throw StateError('download did not complete');
      }
      if (generation != _sourceGeneration) return;
      final resume = _player.playing;
      if (resume) await _player.pause();
      if (generation != _sourceGeneration) return;
      replacing = true;
      AudioSource source = disk == null ? memory! : AudioSource.file(disk.path);
      try {
        await _openSource(source);
      } on PlayerInterruptedException {
        rethrow;
      } catch (_) {
        // The cache can be cleared between the existence check and open.
        if (generation != _sourceGeneration || disk == null || memory == null) {
          rethrow;
        }
        source = memory;
        await _openSource(source);
      }
      if (generation != _sourceGeneration) return;
      _ramSource = source is RamAudioSource ? source : null;
      _growingSource = null;
      ram?.close();
      if (growing != null) unawaited(growing.close());
      _currentLoadedFile = source is UriAudioSource ? disk : null;
      _seekableCopy = null;
      // A newer tap can arrive even while the file is opening.
      Duration target;
      do {
        target = _pendingSeek!;
        _lastPosition = target;
        await _player.seek(target);
        if (generation != _sourceGeneration) return;
      } while (_pendingSeek != target);
      if (resume && !_isManuallyPaused) unawaited(_player.play());
    } catch (e) {
      if (generation != _sourceGeneration) return;
      DebugLog.write('[player] Could not seek cached stream: $e');
      if (replacing && currentSong != null) {
        // Never resume the half-open engine or replay from zero unnoticed.
        _loadedSongId = null;
        _seekableCopy = null;
        _setPlaybackError(PlaybackError(
          song: currentSong!,
          label: 'Could not seek. Tap play to reload.',
          message: 'Could not reopen the track. Tap play to reload it.',
        ));
      } else {
        _notifyUser('Could not seek this stream. Try again when it finishes loading.');
      }
    } finally {
      if (generation == _sourceGeneration) {
        _pendingSeek = null;
        _reopeningForSeek = false;
        notifyListeners();
      }
    }
  }

  Future<void> seek(Duration position) async {
    _timing?.cancelProgress();
    // A live stream's position is only what has been buffered; it is moved
    // with seekLive.
    if (_isLive) return;
    _silenceTail();
    if (_isLoadingTrack && currentSong?.sourceDeviceId == 'stream') {
      _pendingSeek = position;
      notifyListeners();
      return;
    }
    final cached = _seekableCopy;
    if (cached != null || _reopeningForSeek) {
      _pendingSeek = position;
      notifyListeners();
      if (!_reopeningForSeek) await _seekWhenCached(cached!);
      return;
    }
    // A seek back from the last seconds is the user's, not a loop wrap.
    _lastPosition = position;
    final dur = duration;
    // A live stream's reported length is only what has been buffered, so
    // seeking to its end must not count as the song finishing.
    if (!_isLive &&
        dur != null &&
        dur > Duration.zero &&
        position >= dur - const Duration(milliseconds: 150)) {
      await _player.seek(dur);
      if (!_isAdvancing && !_isLoadingTrack) {
        if (!_player.playing || _isManuallyPaused) {
          // Paused at the end stays paused: seeking there is not a request to
          // start the next song.
          return;
        }
        if (_sleep.endOfSong) {
          cancelSleepTimer();
          unawaited(pause(smooth: true));
        } else {
          unawaited(next());
        }
      } else {
        _pendingNaturalAdvance = true;
      }
      return;
    }
    // A seek takes over from any fade in progress (such as a silent outro
    // fading out), so the song is heard at its level straight away.
    _volumeFadeToken++;
    await _player.seek(position);
    if (_player.volume < _effectiveVolume && _player.playing) {
      unawaited(_player.setVolume(_effectiveVolume));
    }
  }

  Future<void> setVolume(double value) async {
    final clamped = value.clamp(0.0, 1.0);
    if ((_userVolume - clamped).abs() < 0.001) return;
    _volumeFadeToken++;
    _userVolume = clamped;
    volumeNotifier.value = clamped;
    await _player.setVolume(_effectiveVolume);
    if (_androidEqualizer != null && _eqEnabled && _eqPreampDb > 0.05) {
      unawaited(_enqueueEngineApply());
    }
    _saveVolumeDebounceTimer?.cancel();
    _saveVolumeDebounceTimer = Timer(
      const Duration(milliseconds: 400),
      flushSavedVolume,
    );
  }

  /// Saves a volume change still waiting out the save delay. Quitting right
  /// after a change used to drop it and keep the value from before.
  Future<void> flushSavedVolume() async {
    final pending = _saveVolumeDebounceTimer;
    _saveVolumeDebounceTimer = null;
    // Nothing waiting: the volume may not be loaded yet, so never write it.
    if (pending == null) return;
    pending.cancel();
    await identity?.setPlaybackVolume(_userVolume);
  }

  /// Android 13+ (API 33+) requires the POST_NOTIFICATIONS runtime permission
  /// for app notifications to show. The media notification from
  /// audio_service is affected on many devices (vivo/Oppo/Xiaomi are
  /// strict). Request it once per process, on the first play. No-op on other
  /// platforms.
  static bool _notificationPermissionAsked = false;

  Future<void> _requestNotificationPermissionIfNeeded() async {
    if (!Platform.isAndroid) return;
    if (_notificationPermissionAsked) return;
    _notificationPermissionAsked = true;
    try {
      final status = await Permission.notification.status;
      if (!status.isGranted) {
        await Permission.notification.request();
      }
    } catch (e) {
      debugPrint('[player] notification permission request failed: $e');
    }
  }
}
