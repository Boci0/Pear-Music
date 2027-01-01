part of '../player_service.dart';

mixin _PlayerQueueEdit on ChangeNotifier {
  // What the queue edits need from the player they are mixed into.
  abstract Song? currentSong;
  abstract List<Song> _queue;
  abstract int _queueIndex;
  Set<String> get _lockedSongIds;
  Set<String> get _shufflePlayedSongIds;
  // ignore: unused_element_parameter
  void _preloadUpcomingStreams({Duration delay = const Duration(seconds: 2)});
  void _syncQueueIndexWithCurrentSong();
  void _updateActiveQueueCacheProtection();
  Future<void> stop();
  Future<void> playSong(
    Song song, {
    List<Song>? queue,
    String? sourceId,
    String? sourceTitle,
    int? requestToken,
    int? initialIndex,
    bool userInitiated = true,
  });

  /// Inserts [song] immediately after the currently playing track.
  /// If the queue is empty or playback has stopped, starts playback of [song].
  void playNext(Song song) {
    if (_queue.isEmpty || currentSong == null) {
      unawaited(playSong(song, queue: [song]));
      return;
    }
    _shufflePlayedSongIds.remove(song.id);
    _lockedSongIds.add(song.id);

    _syncQueueIndexWithCurrentSong();
    // Keep the active occurrence in place even if this is a request to
    // replay the current song. Keep earlier plays of that song in history.
    final updated = <Song>[];
    final active = _queueIndex;
    final replay = song.id == currentSong!.id;
    for (var i = 0; i < _queue.length; i++) {
      if (i == active) {
        _queueIndex = updated.length;
        updated.add(_queue[i]);
        updated.add(song);
      } else if (_queue[i].id != song.id || (replay && i < active)) {
        updated.add(_queue[i]);
      }
    }
    if (active < 0 || active >= _queue.length) updated.add(song);
    _queue = updated;
    _updateActiveQueueCacheProtection();
    _preloadUpcomingStreams();
    notifyListeners();
  }

  /// Appends [song] to the end of the active queue.
  /// If the queue is empty or playback has stopped, starts playback of [song].
  void addToQueue(Song song) {
    if (_queue.isEmpty || currentSong == null) {
      unawaited(playSong(song, queue: [song]));
      return;
    }
    _shufflePlayedSongIds.remove(song.id);
    _lockedSongIds.add(song.id);
    _queue = [..._queue, song];
    _syncQueueIndexWithCurrentSong();
    _updateActiveQueueCacheProtection();
    _preloadUpcomingStreams();
    notifyListeners();
  }

  /// Batch inserts multiple [songs] into the active queue.
  void addSongsToQueue(List<Song> songs, {bool playNext = false}) {
    if (songs.isEmpty) return;
    if (_queue.isEmpty || currentSong == null) {
      unawaited(playSong(songs.first, queue: songs));
      return;
    }
    for (final s in songs) {
      _shufflePlayedSongIds.remove(s.id);
      if (playNext) {
        _lockedSongIds.add(s.id);
      }
    }
    _syncQueueIndexWithCurrentSong();
    final insertAt = playNext && _queueIndex >= 0 && _queueIndex < _queue.length
        ? _queueIndex + 1
        : _queue.length;
    _queue = [..._queue.take(insertAt), ...songs, ..._queue.skip(insertAt)];
    _updateActiveQueueCacheProtection();
    _preloadUpcomingStreams();
    notifyListeners();
  }

  void reorderQueue(int oldIndex, int newIndex) {
    if (oldIndex < 0 ||
        oldIndex >= _queue.length ||
        newIndex < 0 ||
        newIndex > _queue.length) {
      return;
    }
    if (oldIndex < newIndex) {
      newIndex -= 1;
    }
    if (oldIndex == newIndex) return;
    _syncQueueIndexWithCurrentSong();
    // Index arithmetic also works when the same Song object appears twice.
    if (_queueIndex == oldIndex) {
      _queueIndex = newIndex;
    } else if (oldIndex < _queueIndex && _queueIndex <= newIndex) {
      _queueIndex--;
    } else if (newIndex <= _queueIndex && _queueIndex < oldIndex) {
      _queueIndex++;
    }
    final mutableQueue = List<Song>.from(_queue);
    final item = mutableQueue.removeAt(oldIndex);
    mutableQueue.insert(newIndex, item);
    _queue = mutableQueue;
    _updateActiveQueueCacheProtection();
    _preloadUpcomingStreams();
    notifyListeners();
  }

  void removeFromQueue(int index) {
    if (index < 0 || index >= _queue.length) {
      return;
    }
    if (_queue.length <= 1) {
      unawaited(stop());
      return;
    }
    _syncQueueIndexWithCurrentSong();
    final isRemovingCurrent = index == _queueIndex;
    final removedSong = _queue[index];
    final mutableQueue = List<Song>.from(_queue);
    mutableQueue.removeAt(index);
    _queue = mutableQueue;
    if (index < _queueIndex) _queueIndex--;
    if (!_queue.any((s) => s.id == removedSong.id)) {
      _shufflePlayedSongIds.remove(removedSong.id);
      _lockedSongIds.remove(removedSong.id);
    }

    if (isRemovingCurrent) {
      final nextIdx = index < _queue.length ? index : 0;
      _queueIndex = nextIdx;
      final nextSong = _queue[_queueIndex];
      currentSong = nextSong;
      _updateActiveQueueCacheProtection();
      notifyListeners();
      unawaited(playSong(nextSong, queue: _queue, initialIndex: nextIdx));
    } else {
      _updateActiveQueueCacheProtection();
      _preloadUpcomingStreams();
      notifyListeners();
    }
  }

  void removeSongsFromQueue(Set<String> songIds) {
    if (songIds.isEmpty || _queue.isEmpty) return;
    _syncQueueIndexWithCurrentSong();
    // Count survivors before the cursor while filtering. If the active row
    // is removed, this same slot is occupied by its first surviving successor.
    final remaining = <Song>[];
    var cursor = _queueIndex;
    for (var i = 0; i < _queue.length; i++) {
      if (songIds.contains(_queue[i].id)) {
        if (i < _queueIndex) cursor--;
      } else {
        remaining.add(_queue[i]);
      }
    }
    if (remaining.length == _queue.length) return;
    if (remaining.isEmpty) {
      unawaited(stop());
      return;
    }
    for (final id in songIds) {
      _shufflePlayedSongIds.remove(id);
      _lockedSongIds.remove(id);
    }
    final currentAffected =
        currentSong != null && songIds.contains(currentSong!.id);
    _queue = remaining;
    _queueIndex = cursor >= remaining.length ? 0 : cursor;
    if (currentAffected) {
      if (_queueIndex < 0) _queueIndex = 0;
      final nextSong = _queue[_queueIndex];
      currentSong = nextSong;
      _updateActiveQueueCacheProtection();
      notifyListeners();
      unawaited(playSong(nextSong, queue: _queue, initialIndex: _queueIndex));
    } else {
      _updateActiveQueueCacheProtection();
      _preloadUpcomingStreams();
      notifyListeners();
    }
  }
}
