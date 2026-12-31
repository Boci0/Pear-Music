import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../models/song.dart';
import 'debug_log.dart';
import 'external_source_service.dart';
import 'identity_service.dart';
import 'innertube_audio_engine.dart';
import 'library_service.dart';
import 'player_service.dart';
import 'stream_cache_manager.dart';
import 'video_relay.dart';
import 'window_occlusion.dart';

/// The video library could not be started on this device.
class VideoUnavailable implements Exception {
  const VideoUnavailable(this.reason);
  final String reason;

  @override
  String toString() => reason;
}

/// A refused URL can take up to 25 seconds to replace. Give a replacement
/// its own first-frame deadline without slowing ordinary startup failures.
class VideoStartup {
  final _ready = Completer<bool>();
  Timer? _deadline;
  bool _refreshing = false;
  StreamSubscription<int?>? _width;

  void _arm(Duration limit) {
    if (_ready.isCompleted) return;
    _deadline?.cancel();
    _deadline = Timer(limit, () => _finish(false));
  }

  void refreshing() {
    _refreshing = true;
    _arm(const Duration(seconds: 27));
  }

  void refreshed(bool available) {
    _refreshing = false;
    if (available) {
      _arm(const Duration(seconds: 15));
    } else {
      _finish(false);
    }
  }

  Future<bool> waitForWidth(Stream<int?> widths, {required bool local}) {
    if (_ready.isCompleted) return _ready.future;
    if (!_refreshing) _arm(Duration(seconds: local ? 5 : 15));
    _width = widths.listen(
      (width) {
        if ((width ?? 0) > 0) _finish(true);
      },
      onDone: () => _finish(false),
      onError: (Object _) => _finish(false),
    );
    return _ready.future;
  }

  void _finish(bool result) {
    if (_ready.isCompleted) return;
    _deadline?.cancel();
    unawaited(_width?.cancel());
    _ready.complete(result);
  }

  void dispose() => _finish(false);
}

typedef _Link = ({
  String url,
  Map<String, String> headers,
  int height,
  // The tallest picture asked for, and every rung the lookup found within it
  // (tallest first), so a step down needs no new lookup.
  int cap,
  List<InnerTubeVideoLink> ladder,
  DateTime at,
});

/// Counts recent stalls of the picture; says when the link cannot keep up.
@visibleForTesting
class StallMeter {
  static const Duration window = Duration(seconds: 30);
  static const int limit = 2;
  final List<DateTime> _at = [];

  /// Notes a stall that began at [now]; true once [limit] fell in [window].
  bool record(DateTime now) {
    _at.removeWhere((t) => now.difference(t) > window);
    _at.add(now);
    return _at.length >= limit;
  }

  void clear() => _at.clear();
}

/// Outcome of one sync tick in [VideoService._followAudio], extracted so the
/// timing and lead-compensation state machine can be unit-tested directly.
@visibleForTesting
class VideoSyncPlan {
  const VideoSyncPlan({
    this.play,
    this.rate,
    this.seekTo,
    this.reopen = false,
    required this.holdingAhead,
    required this.landing,
    required this.lead,
    required this.clearPendingSeek,
    required this.recordSeek,
  });

  final bool? play;
  final double? rate;
  final Duration? seekTo;
  final bool reopen;
  final bool holdingAhead;
  final bool landing;
  final Duration lead;
  final bool clearPendingSeek;
  final bool recordSeek;
}

/// Whether the buffer ahead of the sound is enough to start the picture.
enum Preroll { ready, waiting, tooSlow }

/// Shows the picture of a song that has one, next to the audio the
/// [PlayerService] already plays.
///
/// The audio player stays the master. This holds a second, muted `media_kit`
/// player that only renders video and follows the audio player's play state
/// and position; it exists only while the video is shown. A local video file
/// plays from disk; a streamed song gets a picture-only link through the
/// counting [VideoRelay], capped by the quality setting. A song downloaded as
/// audio streams the picture of its YouTube id the same way.
class VideoService extends ChangeNotifier with WidgetsBindingObserver {
  VideoService(this._player, this._library, [this._identity]);

  final PlayerService _player;
  final LibraryService _library;
  final IdentityService? _identity;

  static bool get supported =>
      !kIsWeb && (Platform.isWindows || Platform.isAndroid);

  /// Video files can be imported from the file picker (Windows only).
  static bool get canImportVideoFiles => !kIsWeb && Platform.isWindows;

  static const MethodChannel _network =
      MethodChannel('com.peerm.peerm_app/network');

  /// The tallest picture to ask for: [setting] is the saved choice (0 = let
  /// the app decide); mobile data gets 360p, everything else 720p. 1080p is
  /// the top choice: it is the tallest YouTube publishes as H.264, which the
  /// device's decoder handles; above it the picture is VP9 or AV1, which many
  /// phones would decode in software.
  static int pickHeight({required int setting, required bool metered}) {
    if (setting == 360 || setting == 480 || setting == 720 || setting == 1080) {
      return setting;
    }
    return metered ? 360 : 720;
  }

  /// The pictures YouTube publishes as H.264, tallest first. 240p and 144p
  /// are only stepped down to (never chosen), for links under about 1 Mbit/s.
  static const List<int> _rungs = [1080, 720, 480, 360, 240, 144];

  /// What each rung typically costs in kbit/s (YouTube's H.264).
  static const Map<int, int> _rungKbps = {
    1080: 3500,
    720: 1800,
    480: 1000,
    360: 500,
    240: 300,
    144: 130,
  };

  /// What the rung at or under [height] typically costs, in kbit/s.
  static int rungKbps(int height) =>
      _rungKbps[_rungs.firstWhere((r) => r <= height, orElse: () => 144)]!;

  /// The rung to drop to from [height], or null when it is already the
  /// lowest. With [linkKbps], the speed measured while [height] was tried, it
  /// is the tallest rung that speed carries with a margin (so a very slow
  /// link goes straight to the bottom instead of trying every rung for a
  /// dozen seconds); without it, the next one down.
  @visibleForTesting
  static int? lowerHeight(int height, {int? linkKbps}) {
    final lower = [for (final r in _rungs) if (r < height) r];
    if (lower.isEmpty) return null;
    if (linkKbps == null) return lower.first;
    for (final r in lower) {
      if (_rungKbps[r]! * 1.3 <= linkKbps) return r;
    }
    return lower.last;
  }

  /// How long a stepped-down choice holds before the chosen quality is tried
  /// again. shortcut: one timer for every song, not a per-song memory.
  static const Duration stepCapLife = Duration(minutes: 10);

  /// A song whose picture played this long without a stall lets the next
  /// song start one rung higher. The climb happens only between songs: a
  /// reload mid-song froze the picture on phones (branch video-climb).
  static const Duration steadyToClimb = Duration(seconds: 60);

  /// The rung above [height], or null at the top.
  @visibleForTesting
  static int? higherHeight(int height) {
    final higher = [for (final r in _rungs) if (r > height) r];
    return higher.isEmpty ? null : higher.last;
  }

  /// The picture waits for this much buffer ahead of the sound before it
  /// starts, so it does not begin by stalling.
  static const Duration prerollLead = Duration(seconds: 3);

  /// ...but not longer than this; then it starts if a little is buffered, or
  /// the quality steps down if almost nothing is.
  static const Duration prerollMax = Duration(seconds: 12);
  static const Duration _prerollLeast = Duration(seconds: 2);

  /// Link speed over the picture's rate at which it starts without waiting
  /// for a reported buffer.
  static const double _prerollTrustRate = 1.5;

  /// A stall lasting this long steps down at once, without waiting for more.
  static const Duration longStall = Duration(seconds: 6);

  /// After this long the pace of the buffer says whether the lead can come.
  static const Duration _prerollProbe = Duration(seconds: 4);

  @visibleForTesting
  static Preroll prerollVerdict({
    required Duration buffered,
    required Duration at,
    required Duration waited,
    Duration? total,
    double? rate,
  }) {
    final ahead = buffered - at;
    if (ahead >= prerollLead) return Preroll.ready;
    // On Android the player reports almost no buffer until the picture plays,
    // so a link measured well above the picture's rate is trusted instead:
    // without this, every rung down to the lowest looked too slow.
    if (rate != null && rate >= _prerollTrustRate && waited >= _prerollProbe) {
      return Preroll.ready;
    }
    // The end of a short video is as far as it can buffer.
    if (total != null &&
        total > Duration.zero &&
        buffered >= total - const Duration(seconds: 1)) {
      return Preroll.ready;
    }
    if (waited < prerollMax) {
      // The sound runs on while this waits, so the lead only grows when the
      // picture arrives faster than it plays. If it does not, say so now.
      if (waited >= _prerollProbe && rate != null) {
        final left = (prerollMax - waited).inMilliseconds / 1000;
        final projected = ahead.inMilliseconds / 1000 + (rate - 1) * left;
        if (projected < _prerollLeast.inSeconds) return Preroll.tooSlow;
      }
      return Preroll.waiting;
    }
    return ahead >= _prerollLeast ? Preroll.ready : Preroll.tooSlow;
  }

  Future<bool> _isMetered() async {
    if (kIsWeb || !Platform.isAndroid) return false;
    try {
      return await _network.invokeMethod<bool>('isMetered') ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<int> _maxHeight() async {
    final chosen = pickHeight(
      setting: _identity?.videoQuality ?? 0,
      metered: await _isMetered(),
    );
    final cap = _stepCap;
    if (cap != null && DateTime.now().difference(cap.at) < stepCapLife) {
      return math.min(chosen, cap.height);
    }
    return chosen;
  }

  /// Containers that can carry a picture. A first filter only: cached stream
  /// audio is `.mp4`/`.webm` too, so [_load] checks for a video track.
  static const Set<String> videoExtensions = {
    'mp4', 'mkv', 'webm', 'mov', 'm4v', 'avi',
  };

  /// How far the picture may drift from the sound before it is pulled back.
  static const Duration maxDrift = Duration(milliseconds: 350);

  static const Duration _followEvery = Duration(milliseconds: 300);

  /// A streamed picture further than this from the sound is reopened at the
  /// right place: mpv's own seek in a network stream reads tens of MB.
  static const Duration reopenDrift = Duration(seconds: 4);

  /// The YouTube video id of a streamed song, or null for anything else.
  static String? streamVideoId(Song song) =>
      !song.isLive && song.id.startsWith('stream_') && song.id.length > 7
          ? song.id.substring(7)
          : null;

  /// Set by the control port (`/video?base=`) so a slow-link check can point
  /// every audio file's picture at a local server that serves `v720.mp4`,
  /// `v480.mp4` and `v360.mp4`; nothing is asked of YouTube then.
  static String? debugPictureBase;
  static const String _debugPictureId = 'debugpic001';

  /// The YouTube id a download keeps in its file name (`<uuid> [<id>].ext`),
  /// or null. A song downloaded as audio has no picture of its own, but this
  /// id lets the app fetch the video when asked.
  static String? downloadVideoId(Song song) {
    if (song.isLive || song.sourceDeviceId == 'stream') return null;
    if (debugPictureBase != null) return _debugPictureId;
    return RegExp(r' \[([a-zA-Z0-9_-]{11})\]\.[A-Za-z0-9]+$')
        .firstMatch(song.fileName)
        ?.group(1);
  }

  /// The video id to stream the picture for, or null when the picture comes
  /// from the file: a local file in a video container always plays its own
  /// picture, a streamed song or an audio download fetches YouTube's.
  static String? pictureStreamId(Song song) =>
      streamVideoId(song) ??
      (videoExtensions.contains(song.extension) ? null : downloadVideoId(song));

  static bool mayHaveVideo(Song song) {
    if (song.isLive) return false;
    final streamId = streamVideoId(song);
    if (streamId != null) return ExternalSourceService.supportsVideo(streamId);
    if (song.sourceDeviceId != 'stream' &&
        videoExtensions.contains(song.extension)) {
      return true;
    }
    return downloadVideoId(song) != null;
  }

  @visibleForTesting
  static bool needsSeek(
    Duration video,
    Duration audio, {
    Duration allowed = maxDrift,
  }) => (video - audio).abs() > allowed;

  /// How long a seek is given to land; asking again every tick would restart
  /// a streamed seek each time.
  static const Duration seekGrace = Duration(seconds: 4);

  /// A streamed picture is a network seek away from the sound, which on a slow
  /// link takes longer than [seekGrace] and lands late: chasing it every few
  /// seconds restarted the stream for ever and it never caught up. So it is
  /// allowed more drift, given longer to land, and aimed ahead of the sound
  /// by what the last landing took ([streamLead] to start with, at most
  /// [maxLead]) so that it lands on it.
  static const Duration streamDrift = Duration(milliseconds: 2500);
  static const Duration streamGrace = Duration(seconds: 15);
  static const Duration streamLead = Duration(seconds: 3);
  static const Duration maxLead = Duration(seconds: 15);

  /// Maximum time to pause an early-landed picture waiting for audio to catch
  /// up; larger ahead gaps (e.g. a rewind or huge overshoot) seek directly.
  static const Duration maxHoldAhead = Duration(seconds: 6);
  static const Duration _holdRelease = Duration(milliseconds: 120);

  /// The lead to aim the next seek with, from how long the last one took to
  /// land (the picture playing again).
  @visibleForTesting
  static Duration leadAfterLanding(Duration took) {
    final lead = took + const Duration(seconds: 1);
    if (lead < streamLead) return streamLead;
    return lead > maxLead ? maxLead : lead;
  }

  /// Whether an in-flight seek/reopen aimed at [aim] from [origin] has
  /// settled onto its target position.
  @visibleForTesting
  static bool hasSeekLanded({
    required Duration video,
    required Duration aim,
    Duration? origin,
    required Duration sinceSeek,
  }) {
    if (sinceSeek < const Duration(milliseconds: 400)) return false;
    final moved =
        origin == null || (video - origin).abs() > const Duration(milliseconds: 150);
    if ((video - aim).abs() <= const Duration(seconds: 2) &&
        (moved || sinceSeek >= const Duration(seconds: 1))) {
      return true;
    }
    if (origin != null &&
        (origin - aim).abs() > const Duration(seconds: 4) &&
        (video - origin).abs() > const Duration(seconds: 2) &&
        (video - aim).abs() < (origin - aim).abs()) {
      return true;
    }
    return false;
  }

  /// Computes the next sync action for `_followAudio`.
  @visibleForTesting
  static VideoSyncPlan planSync({
    required Duration video,
    required Duration audio,
    Duration buffer = Duration.zero,
    required bool videoPlaying,
    required bool audioPlaying,
    required bool buffering,
    double videoRate = 1.0,
    double audioSpeed = 1.0,
    required bool stream,
    Duration lead = streamLead,
    bool landing = false,
    bool holdingAhead = false,
    Duration? lastSeekTarget,
    Duration? seekAim,
    Duration? seekOrigin,
    Duration? sinceSeek,
  }) {
    if (buffering) {
      bool? play;
      if (!audioPlaying && videoPlaying) {
        play = false;
      } else if (audioPlaying && !holdingAhead && !videoPlaying) {
        play = true;
      }
      return VideoSyncPlan(
        play: play,
        holdingAhead: holdingAhead,
        landing: landing,
        lead: lead,
        clearPendingSeek: false,
        recordSeek: false,
      );
    }

    var nextLanding = landing;
    var nextLead = lead;
    var activeTarget = lastSeekTarget;
    var activeSince = sinceSeek;
    var cleared = false;

    if (activeTarget != null && seekAim != null && activeSince != null) {
      if (hasSeekLanded(
        video: video,
        aim: seekAim,
        origin: seekOrigin,
        sinceSeek: activeSince,
      )) {
        if (nextLanding) {
          nextLanding = false;
          if (stream && audioPlaying) {
            nextLead = leadAfterLanding(activeSince);
          }
        }
        activeTarget = null;
        activeSince = null;
        cleared = true;
      }
    } else if (nextLanding &&
        activeSince != null &&
        activeSince > const Duration(milliseconds: 1500)) {
      nextLanding = false;
      if (stream && audioPlaying) {
        nextLead = leadAfterLanding(activeSince);
      }
    }

    final ahead = video - audio;
    var nextHolding = holdingAhead;
    if (nextHolding) {
      if (ahead > maxHoldAhead) {
        nextHolding = false;
      } else if (!audioPlaying) {
        return VideoSyncPlan(
          play: videoPlaying ? false : null,
          holdingAhead: true,
          landing: nextLanding,
          lead: nextLead,
          clearPendingSeek: cleared,
          recordSeek: false,
        );
      } else if (ahead <= _holdRelease) {
        nextHolding = false;
      } else {
        return VideoSyncPlan(
          play: videoPlaying ? false : null,
          holdingAhead: true,
          landing: nextLanding,
          lead: nextLead,
          clearPendingSeek: cleared,
          recordSeek: false,
        );
      }
    }

    // If a seek/load landed moderately ahead of audio, hold the video frame
    // paused until audio catches up instead of playing out of sync or seeking.
    if (!nextHolding &&
        activeTarget == null &&
        audioPlaying &&
        ahead > maxDrift &&
        ahead <= maxHoldAhead) {
      if (stream && ahead > const Duration(seconds: 2)) {
        nextLead = streamLead;
      }
      return VideoSyncPlan(
        play: videoPlaying ? false : null,
        holdingAhead: true,
        landing: nextLanding,
        lead: nextLead,
        clearPendingSeek: cleared,
        recordSeek: false,
      );
    }

    final bool? play = audioPlaying != videoPlaying ? audioPlaying : null;

    if (shouldSeek(
      video: video,
      audio: audio,
      lastTarget: activeTarget,
      sinceLast: activeSince,
      speed: audioPlaying ? audioSpeed : 0.0,
      stream: stream,
    )) {
      if (ahead > maxHoldAhead && stream) {
        nextLead = streamLead;
      }
      final inBuffer =
          stream && audio >= video && buffer >= audio + const Duration(seconds: 1);
      final aimLead = (stream && audioPlaying && !inBuffer)
          ? Duration(milliseconds: (nextLead.inMilliseconds * audioSpeed).round())
          : Duration.zero;
      final target = audio + aimLead;
      final reopen = stream && ahead.abs() > reopenDrift && !inBuffer;
      return VideoSyncPlan(
        play: play,
        seekTo: target,
        reopen: reopen,
        holdingAhead: false,
        landing: stream,
        lead: nextLead,
        clearPendingSeek: cleared,
        recordSeek: true,
      );
    }

    var desiredRate = audioSpeed;
    if (activeTarget == null && stream && audioPlaying && !nextHolding) {
      final behind = audio - video;
      if (behind > maxDrift &&
          behind <= streamDrift &&
          buffer >= audio + const Duration(seconds: 2)) {
        desiredRate = (audioSpeed * 1.15).clamp(0.5, 2.0);
      }
    }
    final double? rate = (videoRate - desiredRate).abs() > 0.01 ? desiredRate : null;

    return VideoSyncPlan(
      play: play,
      rate: rate,
      holdingAhead: nextHolding,
      landing: nextLanding,
      lead: nextLead,
      clearPendingSeek: cleared,
      recordSeek: false,
    );
  }

  /// Whether to issue a (new) seek now. [lastTarget] and [sinceLast] describe
  /// the previous seek; audio jumping away from where it expects always seeks.
  @visibleForTesting
  static bool shouldSeek({
    required Duration video,
    required Duration audio,
    Duration? lastTarget,
    Duration? sinceLast,
    double speed = 1.0,
    bool stream = false,
  }) {
    if (!needsSeek(video, audio, allowed: stream ? streamDrift : maxDrift)) {
      return false;
    }
    if (lastTarget == null ||
        sinceLast == null ||
        sinceLast > (stream ? streamGrace : seekGrace)) {
      return true;
    }
    final expected = lastTarget + sinceLast * speed;
    return (audio - expected).abs() > const Duration(milliseconds: 1500);
  }

  /// Picture links found a moment ago, so toggling the picture does not ask
  /// YouTube again. Tied to this connection and short lived.
  final Map<String, _Link> _links = {};

  /// Set when the link proved too slow for the quality it was playing at.
  ({int height, DateTime at})? _stepCap;
  final StallMeter _stalls = StallMeter();

  /// When the current picture last started playing without a stall since.
  DateTime? _steadySince;

  /// A song whose picture could not keep up even at the lowest rung: it shows
  /// its cover for the rest of the song, with the sound playing on.
  String? _parkedId;
  StreamSubscription<bool>? _bufferingSub;
  Timer? _longStall;
  static const Duration _linkLife = Duration(minutes: 15);

  static bool _libraryStarted = false;

  bool _shown = false;
  Player? _video;
  VideoStartup? _startup;
  Future<({Player player, VideoController controller})>? _creatingPlayer;
  VideoController? _controller;
  String? _loadedId;
  bool _ready = false;
  bool _buffering = false;
  int _token = 0;
  Timer? _follow;
  Duration? _lastSeekTarget;
  Duration? _seekAim;
  Duration? _seekOrigin;
  Duration _lead = streamLead;
  bool _landing = false;
  bool _holdingAhead = false;
  final Stopwatch _sinceSeek = Stopwatch();
  Media? _streamMedia;
  Rect _crop = const Rect.fromLTRB(0, 0, 1, 1);
  int? _streamHeight;
  bool _streamPicture = false;

  /// Height in lines of the streamed picture; null for a file on disk.
  int? get streamHeight => _streamHeight;

  /// Whether the picture on show is being pulled over the network (as opposed
  /// to a file on disk). The usage line only exists for these.
  bool get streamPicture => _streamPicture;

  /// Pixels of the picture on show, once it has one.
  ({int width, int height})? get pictureSize {
    final w = _video?.state.width ?? 0;
    final h = _video?.state.height ?? 0;
    return w > 0 && h > 0 ? (width: w, height: h) : null;
  }

  /// The part of the frame worth showing, as fractions of it (see [scanBars]).
  Rect get crop => _crop;

  /// Width over height of the whole frame; null until it is known.
  double? get frameAspect {
    final w = _video?.state.width ?? 0;
    final h = _video?.state.height ?? 0;
    return w > 0 && h > 0 ? w / h : null;
  }

  /// A column or row counts as black while its brightest pixel is under this.
  static const int _blackLevel = 14;

  /// A bar must be at least this share of the frame to be worth cutting.
  static const double _minBar = 0.04;

  /// Looks for black bars in a frame's RGBA bytes. `conclusive` is false for
  /// a frame too dark to tell (a fade-in); `crop` is null when there is
  /// nothing to trim.
  @visibleForTesting
  static ({bool conclusive, Rect? crop}) scanBars(
    Uint8List rgba,
    int width,
    int height,
  ) {
    if (width < 16 || height < 16) return (conclusive: false, crop: null);
    final colMax = List<int>.filled(width, 0);
    final rowMax = List<int>.filled(height, 0);
    for (var y = 0; y < height; y += 3) {
      final base = y * width * 4;
      var rowBrightest = 0;
      for (var x = 0; x < width; x++) {
        final i = base + x * 4;
        final v = math.max(rgba[i], math.max(rgba[i + 1], rgba[i + 2]));
        if (v > colMax[x]) colMax[x] = v;
        if (v > rowBrightest) rowBrightest = v;
      }
      rowMax[y] = rowBrightest;
    }
    int firstLit(List<int> a, {int step = 1}) {
      for (var i = 0; i < a.length; i += step) {
        if (a[i] >= _blackLevel) return i;
      }
      return -1;
    }

    int lastLit(List<int> a, {int step = 1}) {
      for (var i = a.length - 1; i >= 0; i -= 1) {
        if (step > 1 && i % step != 0) continue;
        if (a[i] >= _blackLevel) return i;
      }
      return -1;
    }

    final left = firstLit(colMax);
    final right = lastLit(colMax);
    final top = firstLit(rowMax, step: 3);
    final bottom = lastLit(rowMax, step: 3);
    if (left < 0 || top < 0) return (conclusive: false, crop: null);

    // Keep a hair inside the picture so compression fringe is cut too.
    final l = left == 0 ? 0.0 : (left + 2) / width;
    final r = right >= width - 1 ? 1.0 : (right - 1) / width;
    final t = top == 0 ? 0.0 : (top + 2) / height;
    final b = bottom >= height - 3 ? 1.0 : (bottom + 1) / height;
    final w = r - l;
    final h = b - t;
    if (w < 0.2 || h < 0.2) return (conclusive: true, crop: null);
    if (1 - w < _minBar && 1 - h < _minBar) {
      return (conclusive: true, crop: null);
    }
    return (conclusive: true, crop: Rect.fromLTRB(l, t, r, b));
  }

  /// Songs with no video track at all (bounded to prevent unbounded session growth).
  static const int _maxTrackedSongs = 200;
  final Set<String> _noPicture = {};

  /// Songs whose picture failed this time, and why; worth another try.
  /// Cleared by [show] and [retry].
  final Map<String, String> _failed = {};

  void _recordNoPicture(String songId) {
    _noPicture.add(songId);
    while (_noPicture.length > _maxTrackedSongs) {
      _noPicture.remove(_noPicture.first);
    }
  }

  void _recordFailed(String songId, String reason) {
    _failed[songId] = reason;
    while (_failed.length > _maxTrackedSongs) {
      _failed.remove(_failed.keys.first);
    }
  }

  /// Why the picture of the song on show could not start; null if nothing is.
  String? get failure {
    final song = _player.currentSong;
    return song == null ? null : _failed[song.id];
  }

  /// Tries the song on show again, after a failure.
  void retry() {
    final song = _player.currentSong;
    if (song == null) return;
    _failed.remove(song.id);
    _links.remove(pictureStreamId(song));
    _loadedId = null;
    notifyListeners();
    unawaited(_sync());
  }

  /// Where the picture is drawn; null until a file with video is loaded.
  VideoController? get controller => _ready ? _controller : null;

  /// True while an already-open video is rebuffering mid-playback.
  bool get isBuffering => _ready && _buffering;

  /// Whether to offer the video button for [song].
  bool canOffer(Song? song) =>
      supported &&
      song != null &&
      mayHaveVideo(song) &&
      !_noPicture.contains(song.id);

  /// Whether the picture is switched on (before it is ready, a spinner shows).
  bool get isShown => _shown;

  /// Whether the picture, not the artwork, is what [song] shows right now.
  bool showingFor(Song? song) =>
      _shown && canOffer(song) && song?.id != _parkedId;

  void toggle() => _shown ? hide() : show();

  /// Nothing is fetched unseen: the picture stops when the app leaves the
  /// screen. The sound goes on.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // A window that is only covered by others keeps its picture; the app
    // reports hidden then to park rendering, not because it was minimized.
    if ((state == AppLifecycleState.paused ||
            state == AppLifecycleState.hidden) &&
        !WindowOcclusion.covered.value) {
      hide();
    }
  }

  /// What a check driving the app can read (control port).
  Map<String, Object?> get status => {
    'shown': _shown,
    'ready': _ready,
    'videoPositionMs': _video?.state.position.inMilliseconds,
    'videoPlaying': _video?.state.playing,
    'networkBytes': VideoRelay.bytesUsed.value,
    'height': _streamHeight,
    'buffering': _video?.state.buffering,
    'crop': [_crop.left, _crop.top, _crop.right, _crop.bottom],
  };

  void _syncFollowTimer() {
    final want =
        _shown && _ready && _player.playing && !WindowOcclusion.covered.value;
    if (want) {
      _follow ??= Timer.periodic(_followEvery, (_) => _followAudio());
    } else {
      _follow?.cancel();
      _follow = null;
    }
  }

  void show() {
    if (!supported) return;
    if (_shown) {
      // The cover shows because the link was too slow: try again on request.
      if (_parkedId != null) {
        _parkedId = null;
        notifyListeners();
        unawaited(_sync());
      }
      return;
    }
    _shown = true;
    _failed.clear();
    WidgetsBinding.instance.addObserver(this);
    WindowOcclusion.covered.addListener(_onOcclusionChanged);
    _player.addListener(_sync);
    _syncFollowTimer();
    notifyListeners();
    unawaited(_sync());
  }

  void hide() {
    if (!_shown) return;
    _shown = false;
    WidgetsBinding.instance.removeObserver(this);
    WindowOcclusion.covered.removeListener(_onOcclusionChanged);
    _player.removeListener(_sync);
    _follow?.cancel();
    _follow = null;
    _teardown();
    notifyListeners();
  }

  void _onOcclusionChanged() {
    if (!_shown || !_ready) return;
    final video = _video;
    if (video == null) return;
    if (WindowOcclusion.covered.value) {
      // Pause video decoding while another window completely covers us.
      if (video.state.playing) unawaited(video.pause());
      _syncFollowTimer();
    } else {
      // Snap back into sync with audio as soon as the window is visible again.
      _followAudio();
      _syncFollowTimer();
    }
  }

  Future<void> _sync() async {
    if (!_shown) return;
    final song = _player.currentSong;
    // A parked song keeps its cover only while it plays.
    if (_parkedId != null && song?.id != _parkedId) _parkedId = null;
    if (song?.id == _parkedId) return;
    if (song == null || !canOffer(song)) {
      // No picture for this song: show its artwork, keep the switch on.
      if (_loadedId != null) {
        _teardown();
        notifyListeners();
      }
      return;
    }
    if (_loadedId != song.id && !_failed.containsKey(song.id)) {
      await _load(song);
    } else if (_ready && _loadedId == song.id) {
      // React immediately to play, pause, seek, or speed changes instead of
      // waiting for the next 300 ms follow tick.
      _followAudio();
      _syncFollowTimer();
    }
  }

  Future<void> _load(Song song) async {
    _climbIfSteady();
    _steadySince = null;
    final token = ++_token;
    _loadedId = song.id;
    _ready = false;
    _syncFollowTimer();
    _resetPicture(); // nothing of the previous song carries over
    // Gives up on [song]: records why (if given) and drops the picture.
    void giveUp(String? failure) {
      if (failure != null) _recordFailed(song.id, failure);
      _teardown();
      notifyListeners();
    }

    final streamId = pictureStreamId(song);
    final sourceName = streamId != null
        ? ExternalSourceService.sourceLabelForId(streamId)
        : 'The source';

    final startup = _startup = VideoStartup();
    try {
      final Media media;
      if (streamId != null) {
        final isExternal = ExternalSourceService.isExternalId(streamId);
        final maxHeight = await _maxHeight();
        if (token != _token || !_shown) return;
        Future<({String url, Map<String, String> headers})?> ytDlp() async {
          final l = await StreamCacheManager.resolveVideoLink(
            streamId,
            maxHeight: maxHeight,
          );
          return l == null ? null : (url: l.url, headers: l.headers);
        }

        // The tallest rung of a link found earlier that fits [maxHeight].
        InnerTubeVideoLink? rung(_Link l) {
          for (final r in l.ladder) {
            if (r.height <= maxHeight) return r;
          }
          return null;
        }

        var link = _links[streamId];
        final cached = link != null &&
            DateTime.now().difference(link.at) < _linkLife &&
            maxHeight <= link.cap &&
            rung(link) != null;
        if (!cached) {
          if (isExternal) {
            final extVideo = await ExternalSourceService.resolveFastVideoLinks(
              streamId,
              maxHeight: maxHeight,
            );
            if (extVideo != null && extVideo.ladder.isNotEmpty) {
              link = (
                url: extVideo.ladder.first.url,
                headers: extVideo.headers,
                height: extVideo.ladder.first.height,
                cap: maxHeight,
                ladder: extVideo.ladder,
                at: DateTime.now(),
              );
            } else {
              DebugLog.write(
                '[video] fast $sourceName lookup returned no picture link, using yt-dlp',
              );
              final l = await ytDlp();
              if (l == null) throw InnerTubeFailure('no picture link');
              link = (
                url: l.url,
                headers: l.headers,
                height: maxHeight,
                cap: maxHeight,
                ladder: [InnerTubeVideoLink(url: l.url, height: maxHeight)],
                at: DateTime.now(),
              );
            }
          } else {
            // The fast engine's one lookup first; yt-dlp when it is resting
            // after a block or has nothing for this video.
            try {
              final base = debugPictureBase;
              final ladder = base != null && streamId == _debugPictureId
                  ? [
                      for (final h in _rungs)
                        if (h <= maxHeight)
                          InnerTubeVideoLink(url: '$base/v$h.mp4', height: h),
                    ]
                  : await InnerTubeAudioEngine.videoLinks(
                      streamId,
                      maxHeight: maxHeight,
                    );
              link = (
                url: ladder.first.url,
                headers: InnerTubeAudioEngine.videoHeaders,
                height: ladder.first.height,
                cap: maxHeight,
                ladder: ladder,
                at: DateTime.now(),
              );
            } on InnerTubeFailure catch (e) {
              DebugLog.write(
                '[video] fast lookup said "${e.message}", using yt-dlp',
              );
              final l = await ytDlp();
              if (l == null) throw InnerTubeFailure('no picture link');
              link = (
                url: l.url,
                headers: l.headers,
                height: maxHeight,
                cap: maxHeight,
                ladder: [InnerTubeVideoLink(url: l.url, height: maxHeight)],
                at: DateTime.now(),
              );
            }
          }
          if (token != _token || !_shown) return;
          final now = DateTime.now();
          _links.removeWhere((_, l) => now.difference(l.at) >= _linkLife);
          _links[streamId] = link;
        } else {
          final found = link;
          final r = rung(found)!;
          link = (
            url: r.url,
            headers: found.headers,
            height: r.height,
            cap: found.cap,
            ladder: found.ladder,
            at: found.at,
          );
        }
        _streamHeight = link.height;
        _streamPicture = true;
        if (token != _token || !_shown) return;
        // Through the relay, so the traffic is counted and read in ranges; a
        // refused link is looked up again through yt-dlp, once.
        final local = await VideoRelay.serve(
          link.url,
          headers: link.headers,
          client: isExternal ? ExternalSourceService.createVideoHttpClient() : null,
          relink: () async {
            if (token != _token || !_shown) return null;
            // The cached URL was refused. Do not serve it again on Retry.
            _links.remove(streamId);
            startup.refreshing();
            final fresh = await ytDlp();
            if (token != _token || !_shown) return null;
            startup.refreshed(fresh != null);
            return fresh;
          },
        );
        if (token != _token || !_shown) return;
        final startAt = _player.position ?? Duration.zero;
        media = _streamMedia = Media(
          local.toString(),
          start: startAt > const Duration(seconds: 1) ? startAt : null,
        );
      } else {
        final file = _library.songFile(song);
        if (!await file.exists()) {
          if (token == _token) {
            giveUp('This file is not in the library any more.');
          }
          return;
        }
        media = Media(file.path);
      }
      var video = _video;
      if (video == null) {
        final created = await (_creatingPlayer ??=
            _createPlayer().whenComplete(() => _creatingPlayer = null));
        if (!_shown) {
          // Hidden while the player was starting: dispose cleanly without
          // subscribing or touching shared fields.
          unawaited(created.player.dispose());
          return;
        }
        if (_video == null) {
          // Attach once while still shown so any newer in-flight _load()
          // reuses this live player instead of receiving a disposed handle.
          _video = created.player;
          _controller = created.controller;
          unawaited(_bufferingSub?.cancel());
          _bufferingSub = created.player.stream.buffering.listen(_onBuffering);
        } else if (!identical(_video, created.player)) {
          unawaited(created.player.dispose());
        }
        video = _video!;
      }
      if (token != _token || !_shown) return;
      await video.open(media, play: false);
      if (token != _token || !_shown) return;
      final hasPicture = (video.state.width ?? 0) > 0 ||
          await startup.waitForWidth(video.stream.width, local: streamId == null);
      if (token != _token || !_shown) return;
      if (!hasPicture) {
        if (streamId != null) {
          // A stream always has a picture: it did not arrive.
          DebugLog.write('[video] the picture of ${song.title} did not start');
          giveUp('The video did not start. $sourceName may be refusing right now.');
        } else {
          DebugLog.write('[video] ${song.title} has no video track');
          _recordNoPicture(song.id);
          giveUp(null);
        }
        return;
      }
      final seekAt = _player.position ?? Duration.zero;
      if ((video.state.position - seekAt).abs() > const Duration(milliseconds: 500)) {
        await video.seek(seekAt);
      }
      if (streamId != null) {
        // The sound plays on meanwhile; the picture starts once it has a lead
        // on it, so it does not begin by stalling on a slow link.
        final pre = await _prebuffer(video, token, _streamHeight ?? 360, seekAt);
        if (token != _token || !_shown) return;
        if (!pre.ok) {
          final why = 'too little buffered at ${pre.kbps} kbit/s';
          if (_stepDown(why, kbps: pre.kbps == 0 ? null : pre.kbps)) return;
          _park(song.id, why);
          return;
        }
      }
      // The seek above can outlast a song change; a slow lookup for the next
      // song would otherwise leave this one's picture on show.
      if (token != _token || !_shown) return;
      await video.setRate(_player.speed);
      final target = _player.position ?? Duration.zero;
      if ((video.state.position - target).abs() > const Duration(milliseconds: 250)) {
        await video.seek(target);
        // Wait briefly for mpv to apply the seek so _followAudio does not
        // observe the stale pre-seek position and reopen the stream.
        final settle = Stopwatch()..start();
        while (token == _token &&
            _shown &&
            settle.elapsed < const Duration(milliseconds: 1500) &&
            (video.state.position - target).abs() > const Duration(seconds: 1)) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        if (token != _token || !_shown) return;
      }
      var activeTarget = target;
      final audioNow = _player.position ?? Duration.zero;
      final driftNow = video.state.position - audioNow;
      if (driftNow < -maxDrift &&
          video.state.buffer >= audioNow + const Duration(milliseconds: 500)) {
        activeTarget = audioNow;
        await video.seek(audioNow);
        if (token != _token || !_shown) return;
      }
      final settledAudio = _player.position ?? Duration.zero;
      final seekPending =
          (video.state.position - activeTarget).abs() > const Duration(seconds: 1);
      if (seekPending) {
        _recordPendingSeek(
          audioPos: settledAudio,
          target: activeTarget,
          origin: video.state.position,
          stream: streamId != null,
        );
      } else {
        _clearPendingSeek();
      }
      if (_player.playing) {
        final ahead = video.state.position - settledAudio;
        if (!seekPending && ahead > maxDrift && ahead <= maxHoldAhead) {
          _holdingAhead = true;
          if (video.state.playing) await video.pause();
        } else {
          _holdingAhead = false;
          await video.play();
        }
      } else if (video.state.playing) {
        await video.pause();
      }
      if (token != _token || !_shown) return;
      _ready = true;
      _steadySince = DateTime.now();
      _syncFollowTimer();
      notifyListeners();
      unawaited(_trimBars(token, video));
    } on VideoUnavailable catch (e) {
      DebugLog.write('[video] video is unavailable here: ${e.reason}');
      if (token == _token) giveUp('Video is not available on this device.');
    } catch (e) {
      if (token != _token || !_shown) return;
      DebugLog.write('[video] could not open the video for ${song.title}: $e');
      giveUp('Could not get the video. $sourceName may be refusing right now.');
    } finally {
      if (identical(_startup, startup)) _startup = null;
      startup.dispose();
    }
  }

  /// Waits for the picture to buffer a lead over the sound. `ok` is false
  /// when it could not in time; `kbps` is the speed the picture arrived at.
  Future<({bool ok, int kbps})> _prebuffer(
    Player video,
    int token,
    int height,
    Duration seekAt,
  ) async {
    final waited = Stopwatch()..start();
    var anchor = seekAt;
    // The first second carries the file header in one burst, which would
    // overstate the link; the speed is measured from there on.
    int? from;
    int kbps() {
      final ms = waited.elapsedMilliseconds;
      if (ms < 1000) return 0;
      from ??= VideoRelay.bytesUsed.value;
      final span = ms - 1000;
      return span < 500 ? 0 : (VideoRelay.bytesUsed.value - from!) * 8 ~/ span;
    }

    while (token == _token && _shown) {
      final at = _player.position ?? Duration.zero;
      if (at < anchor - const Duration(seconds: 2) ||
          at > anchor + prerollMax + const Duration(seconds: 4)) {
        anchor = at;
        await video.seek(at);
        if (token != _token || !_shown) return (ok: true, kbps: 0);
        waited
          ..reset()
          ..start();
        from = null;
        continue;
      }
      final speed = kbps();
      final verdict = prerollVerdict(
        buffered: video.state.buffer,
        at: at,
        waited: waited.elapsed,
        total: video.state.duration,
        rate: speed == 0 ? null : speed / rungKbps(height),
      );
      if (verdict != Preroll.waiting) {
        return (ok: verdict == Preroll.ready, kbps: speed);
      }
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    return (ok: true, kbps: 0);
  }

  /// The link cannot keep up with this quality: play the next one down, from
  /// where the sound is. Held for [stepCapLife] so the next songs start there.
  bool _stepDown(String why, {int? kbps}) {
    final low =
        _streamHeight == null ? null : lowerHeight(_streamHeight!, linkKbps: kbps);
    if (low == null) return false;
    _stepCap = (height: low, at: DateTime.now());
    DebugLog.write('[video] link too slow ($why), dropping to ${low}p');
    _stalls.clear();
    _loadedId = null;
    unawaited(_sync());
    return true;
  }

  /// A rebuffering while the picture plays. Two close together, or one that
  /// drags on, mean the link is below the picture's rate.
  void _onBuffering(bool buffering) {
    if (_buffering != buffering) {
      _buffering = buffering;
      if (_ready) notifyListeners();
    }
    _longStall?.cancel();
    if (!buffering ||
        !_ready ||
        !_player.playing ||
        _holdingAhead ||
        _streamMedia == null) {
      return;
    }
    _steadySince = null;
    final expectedSeekBuffer =
        _landing && _sinceSeek.elapsed < const Duration(seconds: 3);
    if (!expectedSeekBuffer && _stalls.record(DateTime.now())) {
      _slower('stalled again within ${StallMeter.window.inSeconds} s');
      return;
    }
    final token = _token;
    _longStall = Timer(longStall, () {
      if (token == _token) _slower('a stall over ${longStall.inSeconds} s');
    });
  }

  /// Steps down, or at the lowest rung shows the cover instead.
  void _slower(String why) {
    if (_stepDown(why)) return;
    final id = _loadedId;
    if (id != null) _park(id, why);
  }

  /// Even the lowest picture cannot keep up: the cover shows for the rest of
  /// this song, the sound plays on, and the next song tries again.
  void _park(String songId, String why) {
    DebugLog.write('[video] link too slow at the lowest picture ($why), '
        'showing the cover for this song');
    _teardown();
    _parkedId = songId;
    notifyListeners();
  }

  /// Between songs: a stepped-down choice whose picture ran steadily lets the
  /// next song start one rung higher (up to the chosen quality).
  void _climbIfSteady() {
    final cap = _stepCap;
    final since = _steadySince;
    // Only a picture still playing when the song ends counts as steady.
    if (cap == null || since == null || !_ready) return;
    if (DateTime.now().difference(since) < steadyToClimb) return;
    final up = higherHeight(cap.height);
    if (up == null) return;
    _stepCap = (height: up, at: DateTime.now());
    DebugLog.write('[video] steady at ${cap.height}p, next song tries ${up}p');
  }

  /// Whether two bar scans found the same area. Bars are only cut once two
  /// frames agree, so one dark fade-in frame cannot crop real content away.
  @visibleForTesting
  static bool cropsAgree(Rect a, Rect b) =>
      (a.left - b.left).abs() < 0.02 &&
      (a.top - b.top).abs() < 0.02 &&
      (a.right - b.right).abs() < 0.02 &&
      (a.bottom - b.bottom).abs() < 0.02;

  Future<void> _trimBars(int token, Player video) async {
    Rect? previous;
    for (final wait in const [
      Duration(milliseconds: 1500),
      Duration(seconds: 3),
      Duration(seconds: 5),
      Duration(seconds: 8),
    ]) {
      await Future<void>.delayed(wait);
      if (token != _token || !_shown) return;
      try {
        // Use fast JPEG encode and decode downscaled to 160 px (~57 KB RGBA vs
        // 8.3 MB full 1080p PNG) so black-bar detection never stutters playback.
        final shot = await video.screenshot(format: 'image/jpeg');
        if (shot == null) continue;
        ui.Codec? codec;
        ui.FrameInfo? frame;
        ({bool conclusive, Rect? crop}) scan = (conclusive: false, crop: null);
        try {
          codec = await ui.instantiateImageCodec(shot, targetWidth: 160);
          frame = await codec.getNextFrame();
          final image = frame.image;
          final data = await image.toByteData(
            format: ui.ImageByteFormat.rawRgba,
          );
          if (data != null) {
            scan = scanBars(
              data.buffer.asUint8List(),
              image.width,
              image.height,
            );
          }
        } finally {
          frame?.image.dispose();
          codec?.dispose();
        }
        if (token != _token) return;
        final found = scan.crop;
        if (found != null) {
          if (previous != null && cropsAgree(previous, found)) {
            _crop = found;
            DebugLog.write('[video] trimmed black bars: $_crop');
            notifyListeners();
            return;
          }
          previous = found;
        } else if (scan.conclusive) {
          // A lit frame with no bars: nothing to cut.
          return;
        }
      } catch (e) {
        DebugLog.write('[video] could not look for black bars: $e');
        return;
      }
    }
  }

  Future<({Player player, VideoController controller})> _createPlayer() async {
    if (!kIsWeb && Platform.isAndroid && !_libraryStarted) {
      // The library's start-up loops forever when the plugin's Java side never
      // hands it the VM (a stale generated registrant did this and froze the
      // app). Start it on a helper first: when that finishes the real call
      // below is instant, when it does not video is unavailable.
      try {
        await Isolate.run(() {
          MediaKit.ensureInitialized();
          return true;
        }).timeout(const Duration(seconds: 10));
      } on TimeoutException {
        throw const VideoUnavailable('the video library did not load in time');
      } catch (e) {
        throw VideoUnavailable('the video library could not be loaded: $e');
      }
      _libraryStarted = true;
    }
    MediaKit.ensureInitialized();
    final player = Player(
      configuration: const PlayerConfiguration(
        title: 'Pear Music video',
        logLevel: MPVLogLevel.error,
        osc: false,
        libass: false,
        // Room for ~25-30 s of 720p/1080p video without ballooning RAM.
        bufferSize: 12 * 1024 * 1024,
      ),
    );
    final platform = player.platform;
    if (platform is NativePlayer) {
      // The audio player owns the sound: no audio or subtitle decoding here.
      await platform.setProperty('aid', 'no');
      // The loopback relay can be waiting for a replacement URL.
      await platform.setProperty('network-timeout', '45');
      await platform.setProperty('sid', 'no');
      await platform.setProperty('sub-auto', 'no');
      // Prefer GPU hardware decoding where available and lightweight lavc paths.
      await platform.setProperty('hwdec', 'auto-safe');
      await platform.setProperty('vd-lavc-fast', 'yes');
      // Keep the cache in memory (media_kit spools to disk by default) and
      // bound it by time as well as bytes.
      await platform.setProperty('cache-on-disk', 'no');
      // Seconds of lead to ride out a slow stretch while bounding RAM usage.
      await platform.setProperty('cache-secs', '18');
      await platform.setProperty('demuxer-readahead-secs', '18');
      await platform.setProperty('demuxer-max-back-bytes', '${2 * 1024 * 1024}');
      await platform.setProperty('cache-pause', 'yes');
      await platform.setProperty('cache-pause-wait', '2.5');
      // The relay answers in windows: ask for the next one at a window's end.
      await platform.setProperty(
        'stream-lavf-o',
        'reconnect=1,reconnect_streamed=1,reconnect_delay_max=2',
      );
    }
    final controller = VideoController(
      player,
      configuration: const VideoControllerConfiguration(
        enableHardwareAcceleration: true,
      ),
    );
    return (player: player, controller: controller);
  }

  void _recordPendingSeek({
    required Duration audioPos,
    required Duration target,
    required Duration origin,
    required bool stream,
  }) {
    _lastSeekTarget = audioPos;
    _seekAim = target;
    _seekOrigin = origin;
    _landing = stream;
    _sinceSeek
      ..reset()
      ..start();
  }

  void _clearPendingSeek() {
    _lastSeekTarget = null;
    _seekAim = null;
    _seekOrigin = null;
    _landing = false;
    _sinceSeek.stop();
  }

  void _followAudio() {
    final video = _video;
    if (!_ready || video == null) return;
    if (WindowOcclusion.covered.value) {
      if (video.state.playing) unawaited(video.pause());
      return;
    }
    final playing = _player.playing;
    final audioPos = _player.position ?? Duration.zero;
    final stream = _streamMedia;
    final plan = planSync(
      video: video.state.position,
      audio: audioPos,
      buffer: video.state.buffer,
      videoPlaying: video.state.playing,
      audioPlaying: playing,
      buffering: video.state.buffering,
      videoRate: video.state.rate,
      audioSpeed: _player.speed,
      stream: stream != null,
      lead: _lead,
      landing: _landing,
      holdingAhead: _holdingAhead,
      lastSeekTarget: _lastSeekTarget,
      seekAim: _seekAim,
      seekOrigin: _seekOrigin,
      sinceSeek: _lastSeekTarget == null ? null : _sinceSeek.elapsed,
    );
    _holdingAhead = plan.holdingAhead;
    _landing = plan.landing;
    _lead = plan.lead;
    if (plan.clearPendingSeek) {
      _lastSeekTarget = null;
      _seekAim = null;
      _seekOrigin = null;
      _sinceSeek.stop();
    }
    if (plan.play != null) {
      unawaited(plan.play! ? video.play() : video.pause());
    }
    if (plan.seekTo != null) {
      final target = plan.seekTo!;
      if (plan.recordSeek) {
        _recordPendingSeek(
          audioPos: audioPos,
          target: target,
          origin: video.state.position,
          stream: stream != null,
        );
      }
      if (plan.reopen && stream != null) {
        unawaited(
          video.open(
            Media(stream.uri, httpHeaders: stream.httpHeaders, start: target),
            play: playing,
          ),
        );
      } else {
        unawaited(video.seek(target));
      }
    }
    if (plan.rate != null) {
      unawaited(video.setRate(plan.rate!));
    }
  }

  /// Clears everything that belongs to the picture of one song.
  void _resetPicture() {
    _startup?.dispose();
    _startup = null;
    _clearPendingSeek();
    _lead = streamLead;
    _holdingAhead = false;
    _streamMedia = null;
    _crop = const Rect.fromLTRB(0, 0, 1, 1);
    _streamHeight = null;
    _streamPicture = false;
    VideoRelay.stop();
  }

  void _teardown() {
    _token++;
    _ready = false;
    _buffering = false;
    _loadedId = null;
    _syncFollowTimer();
    _resetPicture();
    final video = _video;
    _video = null;
    _controller = null;
    _longStall?.cancel();
    unawaited(_bufferingSub?.cancel());
    _bufferingSub = null;
    _stalls.clear();
    if (video != null) unawaited(video.dispose());
  }

  @override
  void dispose() {
    if (_shown) {
      _shown = false;
      WidgetsBinding.instance.removeObserver(this);
      WindowOcclusion.covered.removeListener(_onOcclusionChanged);
    }
    _player.removeListener(_sync);
    _follow?.cancel();
    _teardown();
    super.dispose();
  }
}
