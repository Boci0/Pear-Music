import 'dart:async';

import 'package:just_audio_media_kit/just_audio_media_kit.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:logging/logging.dart';
import 'package:media_kit/media_kit.dart';
import 'src/set_property.dart';

/// An [AudioPlayerPlatform] which wraps `package:media_kit`'s [Player]
class MediaKitPlayer extends AudioPlayerPlatform {
  static const kErrorCode = 1;

  /// `package:media_kit`'s [Player]
  late final Player _player;

  /// The subscriptions that have to be disposed
  late final List<StreamSubscription> _streamSubscriptions;

  late final Completer<void> _readyCompleter;

  static ({Player player, Completer<void> ready})? _prepared;
  static Timer? _expiry;

  static ({Player player, Completer<void> ready}) _createEngine() {
    final ready = Completer<void>();
    final player = Player(
        configuration: PlayerConfiguration(
      vo: 'null',
      osc: false,
      libass: false,
      pitch: JustAudioMediaKit.pitch,
      protocolWhitelist: JustAudioMediaKit.protocolWhitelist,
      title: JustAudioMediaKit.title,
      bufferSize: JustAudioMediaKit.bufferSize,
      logLevel: JustAudioMediaKit.mpvLogLevel,
      ready: () => ready.complete(),
    ));

    return (player: player, ready: ready);
  }

  /// Start native initialization alongside library I/O. No source or output
  /// device is opened. The first real player owns the engine and applies
  /// its current EQ and volume as usual. An idle launch releases it promptly.
  static void prepareFirstEngine() {
    if (_prepared != null) return;
    _prepared = _createEngine();
    _expiry = Timer(const Duration(seconds: 3), discardPreparedEngine);
  }

  static void discardPreparedEngine() {
    _expiry?.cancel();
    _expiry = null;
    final engine = _prepared;
    _prepared = null;
    if (engine != null) {
      unawaited(engine.player.dispose().catchError((Object error) {
        _logger.warning('Failed to release unused engine', error);
      }));
    }
  }

  late final Future<void> _initPropertiesFuture;

  /// Completes when the player is ready and initial mpv properties are applied.
  Future<void> ready() async {
    await _readyCompleter.future;
    await _initPropertiesFuture;
  }

  static final _logger = Logger('MediaKitPlayer');

  final _eventController = StreamController<PlaybackEventMessage>.broadcast();
  final _dataController = StreamController<PlayerDataMessage>.broadcast();

  ProcessingStateMessage _processingState = ProcessingStateMessage.idle;
  Duration _bufferedPosition = Duration.zero;
  Duration _position = Duration.zero;
  Duration? _duration;
  bool _playing = false;
  bool _mediaOpened = false;
  int? _errorCode;
  String? _errorMessage;
  Completer<Duration?>? _loadCompleter;

  /// The index that's currently playing
  int _currentIndex = 0;

  String _desiredAudioFilter = '';
  String _installedEqSignature = '';
  List<double> _lastSentGains = const [];
  bool _afDirtyForNextLoad = false;
  bool _clearSignatureOnNextLoad = false;
  bool _disposed = false;

  /// [LoadRequest.initialPosition] or [seek] request before [Player.play] was called and/or finished loading.
  Duration? _setPosition;

  Media? get _currentMedia {
    var medias = _player.state.playlist.medias;
    if (medias.isEmpty) return null;
    return medias[_player.state.playlist.index];
  }

  MediaKitPlayer(
    super.id, {
    String initialAudioFilter = '',
    String initialEqSignature = '',
    List<double> initialEqGains = const [],
  }) {
    final engine = _prepared ?? _createEngine();
    _prepared = null;
    _expiry?.cancel();
    _expiry = null;
    _player = engine.player;
    _readyCompleter = engine.ready;

    if (initialAudioFilter.isNotEmpty) {
      _desiredAudioFilter = initialAudioFilter;
      _installedEqSignature = initialEqSignature;
      _lastSentGains = List<double>.from(initialEqGains);
    }

    _initPropertiesFuture = _readyCompleter.future.then(
      (_) => _applyInitialProperties(initialAudioFilter),
    );

    _streamSubscriptions = [
      _player.stream.duration.listen((duration) {
        if (_currentMedia?.extras?['overrideDuration'] != null) return;

        if (_setPosition != null && duration.inSeconds > 0) {
          unawaited(_player.seek(_setPosition!));
          _setPosition = null;
        }
        _updateDuration(duration);
        _updatePlaybackEvent();
      }),
      _player.stream.position.listen((position) {
        _position = position;
        final start = _currentMedia?.start;
        if (start != null) _position -= start;
        if (_position < Duration.zero) _position = Duration.zero;
        _updatePlaybackEvent();
      }),
      _player.stream.buffering.listen((isBuffering) {
        final start = _currentMedia?.start;
        if (!isBuffering && start != null && _bufferedPosition <= start) {
          // Not ready yet, will be triggered by _player.stream.buffer
          return;
        }
        if (_processingState == ProcessingStateMessage.loading) {
          if (!isBuffering && _mediaOpened) {
            _processingState = ProcessingStateMessage.ready;
            if (_loadCompleter?.isCompleted != true) {
              _loadCompleter?.complete(_duration);
            }
          }
        } else if (_processingState != ProcessingStateMessage.completed ||
            isBuffering) {
          _processingState = isBuffering
              ? ProcessingStateMessage.buffering
              : ProcessingStateMessage.ready;
          if (_duration == null) {
            _updateDuration(_player.state.duration);
          }
        }
        _errorCode = null;
        _errorMessage = null;
        _updatePlaybackEvent();
      }),
      _player.stream.buffer.listen((buffer) {
        _bufferedPosition = buffer;
        // Detect ready for clipping audio source
        final start = _currentMedia?.start;
        if (!_player.state.buffering &&
            _mediaOpened &&
            start != null &&
            _bufferedPosition > start) {
          _processingState = ProcessingStateMessage.ready;
          if (_loadCompleter?.isCompleted != true) {
            _loadCompleter?.complete(_duration);
          }
        }
        _updatePlaybackEvent();
      }),
      _player.stream.volume.listen((volume) {
        _dataController.add(PlayerDataMessage(volume: volume / 100.0));
      }),
      _player.stream.completed.listen((completed) {
        _bufferedPosition = _position = Duration.zero;
        if (completed &&
            // is at the end of the [Playlist]
            _currentIndex == _player.state.playlist.medias.length - 1 &&
            // is not looping (technically this shouldn't be fired if the player is looping)
            _player.state.playlistMode == PlaylistMode.none) {
          _processingState = ProcessingStateMessage.completed;
        }
        _errorCode = null;
        _errorMessage = null;

        _updatePlaybackEvent();
      }),
      _player.stream.error.listen((error) {
        final errorUri = RegExp(r'Failed to open (.*)\.').firstMatch(error)?[1];
        if (errorUri == null || errorUri == _currentMedia?.uri) {
          _processingState = ProcessingStateMessage.idle;
          _errorCode = kErrorCode;
          _errorMessage = error;
          _updatePlaybackEvent();
        }
        _logger.severe('ERROR OCCURRED: $error');
      }),
      _player.stream.playlist.listen((playlist) {
        if (_currentIndex != playlist.index) {
          _bufferedPosition = _position = Duration.zero;
          _currentIndex = playlist.index;
        }
        _duration = _currentMedia?.extras?['overrideDuration'];
        _updatePlaybackEvent();
      }),
      _player.stream.playlistMode.listen((playlistMode) {
        _dataController.add(
            PlayerDataMessage(loopMode: _playlistModeToLoopMode(playlistMode)));
      }),
      _player.stream.pitch.listen((pitch) {
        _dataController.add(PlayerDataMessage(pitch: pitch));
      }),
      _player.stream.rate.listen((rate) {
        _dataController.add(PlayerDataMessage(speed: rate));
      }),
      _player.stream.log.listen((event) {
        // ignore: avoid_print
        print("MPV: [${event.level}] ${event.prefix}: ${event.text}");
      }),
    ];
  }

  Future<void> _applyInitialProperties(String initialAudioFilter) async {
    if (_disposed) return;
    final audioBuf = JustAudioMediaKit.audioBufferSeconds
        .clamp(0.05, 5.0)
        .toStringAsFixed(2);
    final props = <MapEntry<String, String>>[
      // The video view owns a separate player. Skip embedded cover and video
      // decoding completely in the audio player, even with null video output.
      const MapEntry('vid', 'no'),
      const MapEntry('sid', 'no'),
      MapEntry('cache-on-disk', JustAudioMediaKit.cacheOnDisk ? 'yes' : 'no'),
      MapEntry('audio-buffer', audioBuf),
      if (JustAudioMediaKit.backBufferSize != null)
        MapEntry(
          'demuxer-max-back-bytes',
          JustAudioMediaKit.backBufferSize.toString(),
        ),
      const MapEntry('demuxer-readahead-secs', '20'),
      const MapEntry(
        'stream-lavf-o',
        'reconnect=1,reconnect_streamed=1,reconnect_delay_max=2',
      ),
      if (JustAudioMediaKit.prefetchPlaylist)
        const MapEntry('prefetch-playlist', 'yes'),
      if (initialAudioFilter.isNotEmpty) MapEntry('af', initialAudioFilter),
    ];
    for (final entry in props) {
      if (_disposed) return;
      try {
        await setProperty(_player, entry.key, entry.value);
      } catch (_) {}
    }
  }

  void _updateDuration(Duration duration) {
    final start = _currentMedia?.start;
    final end = _currentMedia?.end;
    if (end != null) duration = end;
    if (start != null) duration -= start;
    _duration = duration;
  }

  PlaylistMode _loopModeToPlaylistMode(LoopModeMessage loopMode) {
    return switch (loopMode) {
      LoopModeMessage.off => PlaylistMode.none,
      LoopModeMessage.one => PlaylistMode.single,
      LoopModeMessage.all => PlaylistMode.loop,
    };
  }

  LoopModeMessage _playlistModeToLoopMode(PlaylistMode playlistMode) {
    return switch (playlistMode) {
      PlaylistMode.none => LoopModeMessage.off,
      PlaylistMode.single => LoopModeMessage.one,
      PlaylistMode.loop => LoopModeMessage.all,
    };
  }

  @override
  Stream<PlaybackEventMessage> get playbackEventMessageStream =>
      _eventController.stream;

  @override
  Stream<PlayerDataMessage> get playerDataMessageStream =>
      _dataController.stream;

  /// Updates the playback event
  void _updatePlaybackEvent() {
    _eventController.add(PlaybackEventMessage(
      processingState: _processingState,
      updateTime: DateTime.now(),
      updatePosition: _position,
      bufferedPosition: _bufferedPosition,
      duration: _duration,
      icyMetadata: null,
      currentIndex: _currentIndex,
      androidAudioSessionId: null,
      errorCode: _errorCode,
      errorMessage: _errorMessage,
    ));
  }

  @override
  Future<LoadResponse> load(LoadRequest request) async {
    _logger.finest('load(${request.toMap()})');
    _mediaOpened = false;
    _loadCompleter = Completer();
    _currentIndex = request.initialIndex ?? 0;
    _bufferedPosition = Duration.zero;
    _position = Duration.zero;
    _duration = null;
    _processingState = ProcessingStateMessage.loading;
    _errorCode = null;
    _errorMessage = null;
    _updatePlaybackEvent();

    if (_afDirtyForNextLoad) {
      _afDirtyForNextLoad = false;
      if (_clearSignatureOnNextLoad) {
        _clearSignatureOnNextLoad = false;
        _installedEqSignature = '';
        _lastSentGains = const [];
      }
      await setProperty(_player, 'af', _desiredAudioFilter);
    }

    if (request.audioSourceMessage is ConcatenatingAudioSourceMessage) {
      final audioSource =
          request.audioSourceMessage as ConcatenatingAudioSourceMessage;
      final playable = Playlist(
          audioSource.children.map(_convertAudioSourceIntoMediaKit).toList(),
          index: _currentIndex);

      await _player.open(playable, play: _playing);
    } else {
      final playable =
          _convertAudioSourceIntoMediaKit(request.audioSourceMessage);
      _logger.finest('playable is ${playable.toString()}');
      await _player.open(playable, play: _playing);
    }
    _mediaOpened = true;

    if (request.initialPosition != null) {
      _setPosition = _position = request.initialPosition!;
    }

    _updatePlaybackEvent();
    final duration = await _loadCompleter?.future;
    return LoadResponse(duration: duration);
  }

  @override
  Future<PlayResponse> play(PlayRequest request) async {
    _playing = true;
    if (_mediaOpened) {
      await _player.play();
    }
    return PlayResponse();
  }

  @override
  Future<PauseResponse> pause(PauseRequest request) async {
    _playing = false;
    if (_mediaOpened) {
      await _player.pause();
    }
    return PauseResponse();
  }

  @override
  Future<SetVolumeResponse> setVolume(SetVolumeRequest request) {
    return _player
        .setVolume(request.volume * 100.0)
        .then((value) => SetVolumeResponse());
  }

  @override
  Future<SetSpeedResponse> setSpeed(SetSpeedRequest request) {
    return _player.setRate(request.speed).then((_) => SetSpeedResponse());
  }

  @override
  Future<SetPitchResponse> setPitch(SetPitchRequest request) =>
      _player.setPitch(request.pitch).then((_) => SetPitchResponse());

  @override
  Future<SetLoopModeResponse> setLoopMode(SetLoopModeRequest request) async {
    await _player.setPlaylistMode(_loopModeToPlaylistMode(request.loopMode));
    return SetLoopModeResponse();
  }

  @override
  Future<SetShuffleModeResponse> setShuffleMode(
      SetShuffleModeRequest request) async {
    bool shuffling = request.shuffleMode != ShuffleModeMessage.none;
    await _player.setShuffle(shuffling);

    _dataController.add(PlayerDataMessage(
        shuffleMode:
            shuffling ? ShuffleModeMessage.all : ShuffleModeMessage.none));
    return SetShuffleModeResponse();
  }

  @override
  Future<SeekResponse> seek(SeekRequest request) async {
    _logger.finest('seek(${request.toMap()})');
    if (request.index != null) {
      await _player.jump(request.index!);
      if (!_playing) await _player.pause();
    }

    final position = request.position;
    if (position != null) {
      _position = position;

      final start = _currentMedia?.start;
      var nativePosition = position;
      if (start != null) nativePosition += start;
      if (_player.state.duration.inSeconds > 0) {
        await _player.seek(nativePosition);
      } else {
        _setPosition = nativePosition;
      }
    } else {
      _position = Duration.zero;
    }

    // reset position on seek
    _updatePlaybackEvent();
    return SeekResponse();
  }

  @override
  Future<ConcatenatingInsertAllResponse> concatenatingInsertAll(
      ConcatenatingInsertAllRequest request) async {
    // _logger.fine('concatenatingInsertAll(${request.toMap()})');
    for (final source in request.children) {
      await _player.add(_convertAudioSourceIntoMediaKit(source));

      final length = _player.state.playlist.medias.length;

      if (length == 0 || length == 1) continue;

      if (request.index < (length - 1) && request.index >= 0) {
        await _player.move(length, request.index);
      }
    }

    return ConcatenatingInsertAllResponse();
  }

  @override
  Future<ConcatenatingRemoveRangeResponse> concatenatingRemoveRange(
      ConcatenatingRemoveRangeRequest request) async {
    for (var i = request.startIndex; i < request.endIndex; i++) {
      await _player.remove(request.startIndex);
    }

    return ConcatenatingRemoveRangeResponse();
  }

  @override
  Future<ConcatenatingMoveResponse> concatenatingMove(
      ConcatenatingMoveRequest request) {
    return _player
        .move(
            request.currentIndex,
            // not sure why, but apparently there's an underlying difference between just_audio's move implementation
            // and media_kit, so let's fix it
            request.currentIndex > request.newIndex
                ? request.newIndex
                : request.newIndex + 1)
        .then((_) => ConcatenatingMoveResponse());
  }

  /// Applies an mpv `af` audio filter string to the underlying player.
  Future<void> setAudioFilter(String filter) {
    if (_disposed) return Future.value();
    _desiredAudioFilter = filter;
    _installedEqSignature = '';
    _lastSentGains = const [];
    _afDirtyForNextLoad = false;
    _clearSignatureOnNextLoad = false;
    return setProperty(_player, 'af', filter);
  }

  /// Updates the labeled equalizer filter chain in-place via `af-command` when
  /// the topology is already installed, avoiding audio buffer flushes/stutter.
  Future<void> updateEqualizer({
    required String fullFilter,
    required String signature,
    required List<double> gains,
    bool bypassed = false,
  }) async {
    if (_disposed) return;

    if (signature.isEmpty) {
      _desiredAudioFilter = '';
      _clearSignatureOnNextLoad = false;
      if (_installedEqSignature.isNotEmpty) {
        _installedEqSignature = '';
        _lastSentGains = const [];
        _afDirtyForNextLoad = false;
        await setProperty(_player, 'af', '');
      }
      return;
    }

    if (bypassed) {
      _desiredAudioFilter = '';
      if (_installedEqSignature.isEmpty) return;
      if (!_mediaOpened || _installedEqSignature != signature) {
        _installedEqSignature = '';
        _lastSentGains = const [];
        _afDirtyForNextLoad = false;
        _clearSignatureOnNextLoad = false;
        await setProperty(_player, 'af', '');
        return;
      }
      // Smooth zero-stutter A/B bypass while playing; clear `af` on next load
      // so idle lavfi graphs do not linger across tracks.
      await _dispatchBandDeltaCommands(gains);
      _afDirtyForNextLoad = true;
      _clearSignatureOnNextLoad = true;
      return;
    }

    _desiredAudioFilter = fullFilter;
    _clearSignatureOnNextLoad = false;

    if (_installedEqSignature != signature || !_mediaOpened) {
      _installedEqSignature = signature;
      _lastSentGains = List<double>.from(gains);
      _afDirtyForNextLoad = false;
      await setProperty(_player, 'af', fullFilter);
      return;
    }

    final sent = await _dispatchBandDeltaCommands(gains);
    if (sent) {
      _afDirtyForNextLoad = true;
    }
  }

  Future<bool> _dispatchBandDeltaCommands(List<double> gains) async {
    final commands = <Future<void>>[];
    final nextSent = List<double>.generate(
      gains.length,
      (i) => i < _lastSentGains.length ? _lastSentGains[i] : 0.0,
    );
    for (var i = 0; i < gains.length; i++) {
      final prev = nextSent[i];
      if ((gains[i] - prev).abs() >= 0.05) {
        nextSent[i] = gains[i];
        commands.add(
          sendCommand(_player, [
            'af-command',
            'eq$i',
            'g',
            gains[i].toStringAsFixed(1),
          ]),
        );
      }
    }
    _lastSentGains = nextSent;
    if (commands.isEmpty) return false;
    await Future.wait(commands);
    return true;
  }

  /// Release the resources used by this player.
  Future<void> release() async {
    _logger.info('releasing player resources');
    _disposed = true;
    _mediaOpened = false;
    await _player.dispose();
    // cancel all stream subscriptions
    for (final StreamSubscription subscription in _streamSubscriptions) {
      unawaited(subscription.cancel());
    }
    _streamSubscriptions.clear();
  }

  /// Converts an [AudioSourceMessage] into a [Media] for playback
  Media _convertAudioSourceIntoMediaKit(AudioSourceMessage audioSource) {
    switch (audioSource) {
      case final UriAudioSourceMessage uriSource:
        return Media(uriSource.uri, httpHeaders: audioSource.headers);

      // removed because it doesn't seem to be actually working.
      // Related media-kit issue: https://github.com/media-kit/media-kit/issues/28
      // case final SilenceAudioSourceMessage silenceSource:
      //   // from https://github.com/bleonard252/just_audio_mpv/blob/main/lib/src/mpv_player.dart#L137
      //   return Media(
      //     'av://lavfi:anullsrc=d=${silenceSource.duration.inMilliseconds}ms',
      //     extras: {'overrideDuration': silenceSource.duration},
      //   );

      case final ClippingAudioSourceMessage clippingSource:
        return Media(clippingSource.child.uri,
            start: clippingSource.start, end: clippingSource.end);

      default:
        throw UnsupportedError(
            '${audioSource.runtimeType} is currently not supported');
    }
  }
}
