/// `package:media_kit` bindings for `just_audio` to support Linux and Windows.
library;

import 'dart:async';
import 'dart:collection';

import 'package:flutter/services.dart';
import 'package:just_audio_media_kit/mediakit_player.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:logging/logging.dart';
import 'package:media_kit/media_kit.dart';
import 'package:universal_platform/universal_platform.dart';

class JustAudioMediaKit extends JustAudioPlatform {
  JustAudioMediaKit();

  /// The internal MPV player's logLevel
  static MPVLogLevel mpvLogLevel = MPVLogLevel.error;

  /// Sets the demuxer's forward cache size (in bytes)
  static int bufferSize = 32 * 1024 * 1024;

  /// Optional cap for the demuxer's backward cache (`demuxer-max-back-bytes`).
  /// When null, libmpv uses [bufferSize] for both directions.
  static int? backBufferSize;

  /// Length of libmpv's audio output buffer in seconds (`audio-buffer`).
  /// Raising this above libmpv's 0.2 s default prevents WASAPI/desktop
  /// underrun stutters during transient CPU, UI, or disk spikes.
  static double audioBufferSeconds = 0.5;

  /// Whether libmpv may spill its demuxer cache to temporary files on disk
  /// (`cache-on-disk`). Disabled by default for audio-only playback so disk
  /// I/O or antivirus scans on temp files cannot stall audio reads.
  static bool cacheOnDisk = false;

  /// Sets the name of the underlying window & process for native backend. This is visible inside the Windows' volume mixer.
  static String title = 'JustAudioMediaKit';

  /// Sets the list of allowed protocols for native backend.
  static List<String> protocolWhitelist = const [
    'udp',
    'rtp',
    'tcp',
    'tls',
    'data',
    'file',
    'http',
    'https',
    'crypto',
  ];

  /// Enables or disables pitch shift control for native backend (with this set to false, [setPitch] won't work).
  ///
  /// This uses `scaletempo` under the hood & disables `audio-pitch-correction`.
  static bool pitch = true;

  /// Enables gapless playback via the [`--prefetch-playlist`](https://mpv.io/manual/stable/#options-prefetch-playlist) in libmpv
  ///
  /// This is highly experimental. Use at your own risk.
  ///
  /// Check [mpv's docs](https://mpv.io/manual/stable/#options-prefetch-playlist) and
  /// [the related issue](https://github.com/Pato05/just_audio_media_kit/issues/11) for more information
  static bool prefetchPlaylist = false;

  static final _logger = Logger('JustAudioMediaKit');
  static String _audioFilter = '';
  static String _eqSignature = '';
  static List<double> _eqGains = const [];
  final _players = HashMap<String, MediaKitPlayer>();

  /// Sets the mpv `af` audio filter string on every active player and any
  /// player created afterwards (used for the desktop equalizer).
  static Future<void> setAudioFilter(String filter) async {
    _audioFilter = filter;
    _eqSignature = '';
    _eqGains = const [];
    final instance = JustAudioPlatform.instance;
    if (instance is JustAudioMediaKit && instance._players.isNotEmpty) {
      await Future.wait(
        instance._players.values.map((p) => p.setAudioFilter(filter)),
      );
    }
  }

  /// Updates the desktop equalizer across all active and future players.
  /// Uses in-place `af-command` updates when the filter topology matches.
  /// When [bypassed] is true, newly created players start with no `af` filter
  /// while active players zero their bands smoothly and clear `af` on next load.
  static Future<void> updateEqualizer({
    required String fullFilter,
    required String signature,
    required List<double> gains,
    bool bypassed = false,
  }) async {
    if (bypassed || signature.isEmpty) {
      _audioFilter = '';
      _eqSignature = '';
      _eqGains = const [];
    } else {
      _audioFilter = fullFilter;
      _eqSignature = signature;
      _eqGains = List<double>.from(gains);
    }
    final instance = JustAudioPlatform.instance;
    if (instance is JustAudioMediaKit && instance._players.isNotEmpty) {
      await Future.wait(
        instance._players.values.toList().map(
          (p) => p.updateEqualizer(
            fullFilter: fullFilter,
            signature: signature,
            gains: gains,
            bypassed: bypassed,
          ),
        ),
      );
    }
  }

  /// Players that are disposing (player id -> future that completes when the player is disposed)
  final _disposingPlayers = HashMap<String, Future<void>>();

  /// Initializes the plugin if the platform we're running on is marked
  /// as true, otherwise it will leave everything unchanged.
  ///
  /// Can also be safely called from Web, even though it'll have no effect
  static void ensureInitialized({
    bool linux = true,
    bool windows = true,
    bool android = false,
    bool iOS = false,
    bool macOS = false,

    /// The path to the libmpv dynamic library.
    /// The name of the library is generally `libmpv.so` on GNU/Linux and `libmpv-2.dll` on Windows.
    String? libmpv,
  }) {
    if ((UniversalPlatform.isLinux && linux) ||
        (UniversalPlatform.isWindows && windows) ||
        (UniversalPlatform.isAndroid && android) ||
        (UniversalPlatform.isIOS && iOS) ||
        (UniversalPlatform.isMacOS && macOS)) {
      registerWith();
      MediaKit.ensureInitialized(libmpv: libmpv);
    }
  }

  static void prepareFirstEngine() {
    if (JustAudioPlatform.instance is JustAudioMediaKit) {
      MediaKitPlayer.prepareFirstEngine();
    }
  }

  /// Registers the plugin with [JustAudioPlatform]
  static void registerWith() {
    JustAudioPlatform.instance = JustAudioMediaKit();
  }

  @override
  Future<AudioPlayerPlatform> init(InitRequest request) async {
    if (_players.containsKey(request.id)) {
      throw PlatformException(
          code: 'error', message: 'Player ${request.id} already exists!');
    }

    _logger.fine('instantiating new player ${request.id}');
    final player = MediaKitPlayer(
      request.id,
      initialAudioFilter: _audioFilter,
      initialEqSignature: _eqSignature,
      initialEqGains: _eqGains,
    );
    _players[request.id] = player;
    await player.ready();
    _logger.fine('player ready! (players: $_players)');
    return player;
  }

  @override
  Future<DisposePlayerResponse> disposePlayer(
      DisposePlayerRequest request) async {
    _logger.fine('disposing player ${request.id}');

    // temporary workaround because disposePlayer is called more than once
    if (_disposingPlayers.containsKey(request.id)) {
      _logger.fine('disposePlayer() called more than once!');
      await _disposingPlayers[request.id]!;
      return DisposePlayerResponse();
    }

    if (!_players.containsKey(request.id)) {
      throw PlatformException(
          code: 'error', message: 'Player ${request.id} doesn\'t exist.');
    }

    final future = _players[request.id]!.release();
    _players.remove(request.id);
    _disposingPlayers[request.id] = future;
    await future;
    _disposingPlayers.remove(request.id);

    _logger.fine('player ${request.id} disposed!');
    return DisposePlayerResponse();
  }

  @override
  Future<DisposeAllPlayersResponse> disposeAllPlayers(
      DisposeAllPlayersRequest request) async {
    _logger.fine('disposing of all players...');
    // just_audio calls this before its very first init as well as on restart.
    // The unclaimed engine has no player id and its own expiration timer.
    if (_players.isNotEmpty) {
      final snapshot = _players.values.toList();
      _players.clear();
      await Future.wait(snapshot.map((e) => e.release()));
    }
    return DisposeAllPlayersResponse();
  }
}
