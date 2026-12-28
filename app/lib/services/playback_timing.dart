/// Monotonic, per-request milestones. Missing observations stay absent.
/// Position progression is sampled and cannot establish audible output.
class PlaybackTiming {
  PlaybackTiming(this._clock, this._token);

  final Stopwatch _clock;
  final int _token;
  final Map<String, int> _metrics = {};
  Duration? _origin;

  Map<String, int> get metrics => Map.unmodifiable(_metrics);
  bool get waiting => _origin != null;

  void link() => _metrics['linkMs'] ??= _clock.elapsedMilliseconds;
  void firstData() => _metrics['firstDataMs'] ??= _clock.elapsedMilliseconds;
  void opened() => _metrics['openedMs'] = _clock.elapsedMilliseconds;

  void requestPlay(Duration position) {
    _metrics['playMs'] = _clock.elapsedMilliseconds;
    _origin = position;
  }

  void cancelProgress() => _origin = null;

  bool progress(int token, Duration position) {
    final origin = _origin;
    if (origin == null || token != _token || position <= origin) return false;
    _metrics['progressMs'] = _clock.elapsedMilliseconds;
    cancelProgress();
    return true;
  }
}
