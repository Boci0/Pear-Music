// StreamAudioSource is marked experimental in just_audio, but it has been
// stable across releases and is the supported way to feed bytes the app
// produces itself.
// ignore_for_file: experimental_member_use

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:just_audio/just_audio.dart';

/// Holds an audio track's bytes in RAM while it downloads (and while it sits in
/// the ephemeral RAM cache before being promoted or flushed to disk).
///
/// Chunks are stored as defensive copies as they arrive so a caller reusing its
/// read buffer cannot corrupt stored audio, and readers waiting past the
/// current end of the buffer wake up as soon as more bytes arrive or the
/// transfer ends.
class RamAudioBuffer {
  RamAudioBuffer({
    required this.videoId,
    required this.ext,
    this.expectedLength,
    this.manifestDuration,
  });

  final String videoId;
  final String ext;
  final int? expectedLength;
  final Duration? manifestDuration;

  final List<Uint8List> _chunks = [];
  // Coalesce small packets as they arrive, exposing every byte immediately.
  // The final page may be partial. Readers and disk writes use _length.
  static const _pageBytes = 128 * 1024;
  int _length = 0;
  bool _done = false;
  String? _error;
  Completer<void>? _waiter;

  int get length => _length;
  bool get isFinished => _done;
  bool get isComplete => _done && _error == null;
  String? get error => _error;

  void _wakeReaders() {
    final waiter = _waiter;
    _waiter = null;
    if (waiter != null && !waiter.isCompleted) {
      waiter.complete();
    }
  }

  /// Appends [chunk] to the buffer and wakes any waiting readers.
  void append(List<int> chunk) {
    if (_done || chunk.isEmpty) return;
    var from = 0;
    while (from < chunk.length) {
      final offset = _length % _pageBytes;
      if (offset == 0) _chunks.add(Uint8List(_pageBytes));
      final n = math.min(_pageBytes - offset, chunk.length - from);
      _chunks.last.setRange(offset, offset + n, chunk, from);
      from += n;
      _length += n;
    }
    _wakeReaders();
  }

  /// Marks the buffer complete so readers stop at EOF once caught up.
  void markComplete() {
    if (_done) return;
    _done = true;
    _wakeReaders();
  }

  /// Marks the buffer failed, drops partial chunks, and wakes waiting readers.
  void markFailed(String error) {
    if (_done) return;
    _done = true;
    _error = error;
    _chunks.clear();
    _length = 0;
    _wakeReaders();
  }

  /// Reads up to [count] bytes starting at [offset] without allocating the
  /// whole buffer.
  Uint8List readSlice(int offset, int count) =>
      _slice(offset, count, share: false);

  Uint8List _slice(int offset, int count, {required bool share}) {
    if (offset < 0 || offset >= _length || count <= 0 || _chunks.isEmpty) {
      return Uint8List(0);
    }
    final want = math.min(count, _length - offset);

    final lo = offset ~/ _pageBytes;
    final start = offset % _pageBytes;
    if (share && start + want <= _chunks[lo].length) {
      return Uint8List.sublistView(
        _chunks[lo],
        start,
        start + want,
      ).asUnmodifiableView();
    }
    final out = Uint8List(want);
    var written = 0;
    for (var i = lo; i < _chunks.length && written < want; i++) {
      final chunk = _chunks[i];
      final chunkStart = i * _pageBytes;
      final copyStart = offset > chunkStart ? offset - chunkStart : 0;
      final remaining = want - written;
      final copyCount = math.min(remaining, chunk.length - copyStart);
      if (copyCount > 0) {
        out.setRange(written, written + copyCount, chunk, copyStart);
        written += copyCount;
      }
    }
    return out;
  }

  /// Waits until the buffer grows past [currentOffset], finishes, or times out.
  Future<void> waitForMore(int currentOffset, Duration timeout) =>
      _waitForMore(currentOffset, timeout, null);

  Future<void> _waitForMore(
    int currentOffset,
    Duration timeout,
    RamAudioSource? source,
  ) async {
    while (!_done && _length <= currentOffset && source?._closed != true) {
      final waiter = _waiter ??= Completer<void>();
      await waiter.future.timeout(timeout);
    }
  }

  /// Writes the buffered bytes to [file] in asynchronous 128 KB blocks.
  ///
  /// Uses `RandomAccessFile.writeFrom` per block rather than dumping every
  /// chunk synchronously into an `IOSink` so flushing a large track to flash
  /// storage yields to the UI event loop and cannot starve `_ProxyHttpServer`
  /// while the track is still playing from RAM.
  Future<void> writeTo(File file) async {
    final raf = await file.open(mode: FileMode.write);
    try {
      final size = _length;
      for (var pos = 0; pos < size; pos += _pageBytes) {
        await raf.writeFrom(
          _chunks[pos ~/ _pageBytes],
          0,
          math.min(_pageBytes, size - pos),
        );
      }
    } finally {
      await raf.close();
    }
  }

  /// Returns a contiguous copy of all buffered bytes.
  Uint8List toBytes() => readSlice(0, _length);
}

/// Plays audio directly from an in-memory [RamAudioBuffer], either while it is
/// still growing or once it is complete.
class RamAudioSource extends StreamAudioSource {
  RamAudioSource({
    required this.buffer,
    this.contentType = 'audio/mp4',
    this.stallTimeout = const Duration(seconds: 20),
    super.tag,
  });

  final RamAudioBuffer buffer;
  final String contentType;
  final Duration stallTimeout;

  // An open response cannot acquire byte-range support retroactively when
  // the last segment arrives. A later seek needs a fresh source in this case.
  bool _openedWithoutRanges = false;
  bool get openedWithoutRanges => _openedWithoutRanges;

  bool _closed = false;

  /// Marks this source closed so any open stream stops reading at once.
  void close() {
    _closed = true;
    // Wake the shared waiter instead of retaining a Future.any listener on
    // a long-lived close signal for every network chunk. Other readers retry.
    buffer._wakeReaders();
  }

  @override
  Future<StreamAudioResponse> request([int? start, int? end]) async {
    if (_closed) throw StateError('source closed');
    final total = buffer.isComplete ? buffer.length : buffer.expectedLength;
    if (total == null) _openedWithoutRanges = true;
    final from = start ?? 0;
    final rawTo = end ?? total;
    final to = (rawTo != null && total != null && rawTo > total)
        ? total
        : rawTo;
    if (buffer.isFinished &&
        !buffer.isComplete &&
        to != null &&
        from < to &&
        from >= buffer.length) {
      throw StateError('download failed: ${buffer.error}');
    }
    return StreamAudioResponse(
      rangeRequestsSupported: total != null,
      sourceLength: total,
      contentLength: to == null ? null : to - from,
      offset: (start == null || to == null) ? null : from,
      contentType: contentType,
      stream: _read(from, to),
    );
  }

  Stream<List<int>> _read(int from, int? to) async* {
    const chunkSize = 64 * 1024;
    var position = from;
    while (!_closed && (to == null || position < to)) {
      if (position < buffer.length) {
        var count = buffer.length - position;
        if (to != null && to - position < count) count = to - position;
        if (count > chunkSize) count = chunkSize;
        final slice = buffer._slice(position, count, share: true);
        if (slice.isEmpty) continue;
        position += slice.length;
        yield slice;
      } else if (buffer.isFinished) {
        if (!buffer.isComplete && (to == null || position < to)) {
          throw StateError('download failed: ${buffer.error}');
        }
        break;
      } else {
        try {
          await buffer._waitForMore(position, stallTimeout, this);
        } on TimeoutException {
          throw StateError(
            'download stalled for ${stallTimeout.inSeconds}s at $position bytes',
          );
        }
      }
    }
    if (_closed && to != null && position < to) yield* holdUntilHungUp();
  }
}

/// What a source closed mid-range sends instead of ending. just_audio's proxy
/// promised the player the whole range, and a stream that ends short makes
/// the proxy's response close throw an uncaught error. The paused player
/// still holds the old song until the next one opens, then hangs up, which
/// cancels this; the cap ends it if it never does.
Stream<List<int>> holdUntilHungUp() {
  Timer? cap;
  late final StreamController<List<int>> held;
  held = StreamController<List<int>>(
    onListen: () => cap = Timer(const Duration(minutes: 2), held.close),
    onCancel: () => cap?.cancel(),
  );
  return held.stream;
}
