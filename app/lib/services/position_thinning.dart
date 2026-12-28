import 'dart:async';

/// Thins a playback-position stream for read-outs that only show where the
/// song is (progress lines, time labels).
///
/// just_audio's position stream adds a value on every player event on top of
/// its own timer, and on desktop the engine reports events about 15 times a
/// second while playing. Each value rebuilds the read-out and makes the
/// window redraw, for movement nobody can see on a thin line or a seconds
/// label. This passes a position on only when its whole second changes, or on
/// a seek (back, a new song, or forward by more than [jump]), so labels
/// change the moment the second does and seeks show at once. Repeats
/// (paused) are dropped.
///
/// The result is a broadcast stream that listens to [source] only while it
/// has listeners itself.
Stream<Duration> positionSeconds(
  Stream<Duration> source, {
  Duration jump = const Duration(milliseconds: 1500),
}) {
  StreamSubscription<Duration>? subscription;
  Duration? last;
  late final StreamController<Duration> out;
  out = StreamController<Duration>.broadcast(
    onListen: () {
      subscription = source.listen((position) {
        final previous = last;
        if (previous == null ||
            position < previous ||
            position - previous > jump ||
            position.inSeconds != previous.inSeconds) {
          last = position;
          out.add(position);
        }
      }, onError: out.addError);
    },
    onCancel: () {
      subscription?.cancel();
      subscription = null;
      last = null;
    },
  );
  return out.stream;
}

/// A shared Android playback clock. Native events (including seeks, pauses
/// and repeat wraps) always reach listeners without waiting for a timer.
class PlaybackPositionClock {
  PlaybackPositionClock({
    required Stream<Object?> events,
    required this.position,
    required this.playing,
    required this.canCoast,
  }) {
    _events = events.listen(
      (_) => _refresh(),
      onError: _output.addError,
      onDone: dispose,
    );
  }

  final Duration Function() position;
  final bool Function() playing;
  final bool Function(Duration) canCoast;
  final _output = StreamController<Duration>.broadcast();
  late final StreamSubscription<Object?> _events;
  Timer? _timer;
  bool _background = false;

  late final Stream<Duration> stream = _output.stream.distinct();

  set background(bool value) {
    if (value == _background) return;
    _background = value;
    _refresh();
  }

  void _refresh() {
    _timer?.cancel();
    if (_output.isClosed) return;
    final current = position();
    _output.add(current);
    if (!playing()) return;
    final delay = _background && canCoast(current)
        ? const Duration(seconds: 2)
        : const Duration(milliseconds: 250);
    _timer = Timer(delay, _refresh);
  }

  void dispose() {
    if (_output.isClosed) return;
    _timer?.cancel();
    unawaited(_events.cancel());
    unawaited(_output.close());
  }
}
