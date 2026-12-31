import 'package:flutter/foundation.dart';

import '../models/song.dart';
import '../services/youtube_service.dart';

/// Transfers outlive recycled search rows. Only membership changes notify the
/// registry. Byte updates go straight to observers of the individual transfer.
class MusicDownloads extends ChangeNotifier {
  final _active = <MusicDownload>[];
  Iterable<MusicDownload> get active => _active;
  MusicDownload? forSong(String id) {
    for (final job in _active) {
      if (job.song.id == id) return job;
    }
    return null;
  }

  void start(MusicDownload job) {
    _active.add(job);
    notifyListeners();
  }

  void finish(MusicDownload job, {String? error}) {
    if (!_active.remove(job)) return;
    job._finish(error);
    notifyListeners();
  }
}

class MusicDownload extends ChangeNotifier {
  MusicDownload(this.song, {String? title, this.videoHeight, this.cancelToken})
    : title = title ?? song.title;
  final Song song;
  final String title;
  final int? videoHeight;
  final DownloadCancellation? cancelToken;
  int received = 0, total = 0;
  double speed = 0;
  bool finished = false;
  String? error;
  final _clock = Stopwatch()..start();
  int _lastMs = 0;
  int _sampleMs = 0, _sampleBytes = 0;
  double? get fraction => total > 0 ? (received / total).clamp(0.0, 1.0) : null;
  bool get cancelling => cancelToken?.isCancelled ?? false;

  void update(int bytes, int length) {
    if (finished || cancelling) return;
    final now = _clock.elapsedMilliseconds;
    final reset = bytes < received;
    if (!reset &&
        received > 0 &&
        now - _lastMs < 130 &&
        length == total &&
        (length <= 0 || bytes < length)) {
      return;
    }
    if (reset || received == 0) {
      _sampleMs = now;
      _sampleBytes = bytes;
      speed = 0;
    } else if (now - _sampleMs >= 500) {
      final rate = (bytes - _sampleBytes) * 1000 / (now - _sampleMs);
      speed = speed == 0 ? rate : .7 * speed + .3 * rate;
      _sampleMs = now;
      _sampleBytes = bytes;
    }
    _lastMs = now;
    received = bytes;
    total = length;
    notifyListeners();
  }

  void cancel() {
    if (finished || cancelling || cancelToken == null) return;
    cancelToken!.cancel();
    notifyListeners();
  }

  void _finish(String? message) {
    _clock.stop();
    finished = true;
    error = message;
    notifyListeners();
  }
}
