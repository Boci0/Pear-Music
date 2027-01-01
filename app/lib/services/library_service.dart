import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import '../models/playlist.dart';
import '../models/song.dart';
import 'debug_log.dart';
import 'recommendation_service.dart';
import 'youtube_service.dart';

/// Owns the on-disk music library and its index.
///
/// Layout (under the app support directory):
///   `library/<songId>.<ext>` -> the audio files
///   `index.json`             -> metadata for every song
///   `playlists.json`         -> user playlists (ordered song IDs)
///   `_incoming/`             -> partial downloads, cleaned up on failure
class LibraryService extends ChangeNotifier {
  final List<Song> _songs = [];
  final Map<String, Song> _songsById = {};
  final Map<String, Song> _songsByChecksum = {};
  final Map<String, List<Song>> _songsByVideoId = {};

  /// Song IDs whose audio file is known to exist on disk. Cached so that
  /// hot paths (manifest matching during sync) avoid per-song `existsSync()`
  /// syscalls, which caused severe UI lag with large libraries.
  final Set<String> _filesOnDisk = {};
  List<Song>? _cachedUnmodifiableSongs;
  List<Song> get songs => _cachedUnmodifiableSongs ??= List.unmodifiable(_songs);

  @override
  void notifyListeners() {
    _cachedUnmodifiableSongs = null;
    super.notifyListeners();
  }

  @visibleForTesting
  void setSongsForTesting(List<Song> songs) {
    _cachedUnmodifiableSongs = null;
    _songs.clear();
    _songs.addAll(songs);
    _rebuildIndexMaps();
  }

  @visibleForTesting
  void debugMarkFilesOnDisk(Iterable<String> ids) => _filesOnDisk.addAll(ids);

  void _rebuildIndexMaps() {
    _songsById.clear();
    _songsByChecksum.clear();
    _songsByVideoId.clear();
    for (final s in _songs) {
      _indexSong(s);
    }
  }

  static String? _cleanArtist(String? artist) {
    final a = artist?.trim();
    return a == null || a.isEmpty ? null : a;
  }

  static final RegExp _extTrackIdPattern =
      RegExp(r'^ext_[a-z]+_[a-f0-9]{8,}$');
  static final RegExp _bracketExtTrackId =
      RegExp(r'\[(ext_[a-z]+_[a-f0-9]{8,})\]');

  static String? _extractExternalTrackId(String text) {
    final m = _bracketExtTrackId.firstMatch(text);
    if (m != null) return m.group(1);
    if (text.startsWith('stream_ext_')) {
      final sub = text.substring(7);
      if (_extTrackIdPattern.hasMatch(sub)) return sub;
    }
    if (_extTrackIdPattern.hasMatch(text)) return text;
    return null;
  }

  static Iterable<String> _videoIdsFor(Song s) {
    final fromFile = RecommendationService.extractVideoId(s.fileName) ??
        _extractExternalTrackId(s.fileName);
    final fromId = RecommendationService.extractVideoId(s.id) ??
        _extractExternalTrackId(s.id);
    if (fromFile != null && fromId != null && fromFile != fromId) {
      return [fromFile, fromId];
    }
    if (fromFile != null) return [fromFile];
    if (fromId != null) return [fromId];
    return const [];
  }

  void _indexSong(Song s) {
    _songsById[s.id] = s;
    // An empty checksum is a missing value, not an identity: it must not
    // make every checksum-less song look like the same audio.
    if (s.checksum.isNotEmpty) {
      _songsByChecksum[s.checksum] = s;
    }
    for (final vId in _videoIdsFor(s)) {
      final list = _songsByVideoId.putIfAbsent(vId, () => <Song>[]);
      list.removeWhere((existing) => existing.id == s.id);
      list.add(s);
    }
  }

  void _unindexSong(Song s) {
    _songsById.remove(s.id);
    if (s.checksum.isNotEmpty &&
        _songsByChecksum[s.checksum]?.id == s.id) {
      _songsByChecksum.remove(s.checksum);
    }
    for (final vId in _videoIdsFor(s)) {
      final list = _songsByVideoId[vId];
      if (list != null) {
        list.removeWhere((existing) => existing.id == s.id);
        if (list.isEmpty) _songsByVideoId.remove(vId);
      }
    }
  }

  final List<Playlist> _playlists = [];
  List<Playlist> get playlists => List.unmodifiable(_playlists);

  /// Playlists deleted on this device (id -> deletion time).
  final Map<String, DateTime> _deletedPlaylistsAt = {};
  Map<String, DateTime> get deletedPlaylistsAt =>
      Map.unmodifiable(_deletedPlaylistsAt);

  Directory? _libraryDir;
  File? _indexFile;
  File? _playlistsFile;

  /// Test hook: override the base directory instead of using path_provider.
  @visibleForTesting
  Directory? debugBaseDirectory;

  Future<void> init() async {
    final support = debugBaseDirectory ?? await getApplicationSupportDirectory();
    _libraryDir = Directory(p.join(support.path, 'library'));
    final incomingDir = Directory(p.join(_libraryDir!.path, '_incoming'));
    // Recursive creation includes the library itself.
    await incomingDir.create(recursive: true);
    _indexFile = File(p.join(support.path, 'index.json'));
    _playlistsFile = File(p.join(support.path, 'playlists.json'));
    // Windows and Android can enumerate the audio files while the index worker decodes
    // embedded covers. Join all reads before reconciling songs and playlists.
    final (Set<String>, bool) scan;
    if (Platform.isWindows || Platform.isAndroid) {
      final results = await (
        _scanLibraryFiles(),
        _loadIndex(),
        _loadPlaylists(),
        _cleanIncoming(incomingDir),
      ).wait;
      scan = results.$1;
    } else {
      await _cleanIncoming(incomingDir);
      await _loadIndex();
      await _loadPlaylists();
      scan = await _scanLibraryFiles();
    }
    final (existingFileNames, listedAll) = scan;

    final missingSongIds = <String>[];
    for (final s in _songs) {
      if (existingFileNames.contains(s.fileName)) {
        _filesOnDisk.add(s.id);
      } else {
        missingSongIds.add(s.id);
      }
    }

    // Only a complete listing may drop songs: a listing that failed partway
    // would otherwise erase every song it had not reached yet (and strip
    // them from every playlist) for good.
    if (missingSongIds.isNotEmpty && listedAll) {
      final missingIdSet = missingSongIds.toSet();
      final removed = <Song>[];
      for (final id in missingIdSet) {
        final song = findById(id);
        if (song != null) removed.add(song);
      }
      // One pass over the library and one rebuild per playlist instead of a
      // linear List.remove and a playlist rescan per missing song.
      _songs.removeWhere((s) => missingIdSet.contains(s.id));
      for (final s in removed) {
        _unindexSong(s);
        _filesOnDisk.remove(s.id);
      }
      _stripSongsFromPlaylists(missingIdSet);
      unawaited(_saveIndex());
      unawaited(_savePlaylists());
    }
    notifyListeners();
  }

  Future<void> _cleanIncoming(Directory incomingDir) async {
    try {
      if (await incomingDir.exists()) {
        await for (final entity in incomingDir.list(followLinks: false)) {
          if (entity is File && entity.path.endsWith('.part')) {
            try {
              await entity.delete();
            } catch (_) {}
          }
        }
      }
    } catch (_) {}
  }

  Future<(Set<String>, bool)> _scanLibraryFiles() {
    final path = _libraryDir!.path;
    // Windows can check each directory batch in a worker without sending
    // an asynchronous metadata request through the UI isolate for every file.
    if (Platform.isWindows) return compute(_scanDirectory, path);
    return _scanDirectory(path);
  }

  static Future<(Set<String>, bool)> _scanDirectory(String path) async {
    final names = <String>{};
    var complete = true;
    try {
      await for (final entity in Directory(path).list(followLinks: false)) {
        if (entity is! File) continue;
        try {
          final size = Platform.isWindows
              ? entity.lengthSync()
              : await entity.length();
          if (size > 0) names.add(p.basename(entity.path));
        } on FileSystemException {
          // Keep checking other files, but never prune after a sharing error.
          complete = false;
        }
      }
    } catch (e) {
      debugPrint('[library] could not list the library folder: $e');
      complete = false;
    }
    return (names, complete);
  }

  /// Scans for and removes any songs whose audio files have been deleted from disk outside the app.
  Future<int> pruneMissingSongs() async {
    if (_libraryDir == null || _songs.isEmpty) return 0;
    // A download may finish while the worker is listing files. Only prune
    // entries that were already present and have not since been replaced.
    final candidates = List<Song>.of(_songs, growable: false);
    final (nonEmptyFiles, complete) = await _scanLibraryFiles();
    if (!complete) return 0;
    final missingIds = <String>[
      for (final song in candidates)
        if (!nonEmptyFiles.contains(song.fileName) &&
            identical(findById(song.id), song))
          song.id,
    ];
    if (missingIds.isNotEmpty) {
      await removeSongs(missingIds);
    }
    return missingIds.length;
  }

  Directory get libraryDir => _libraryDir!;

  /// Records a song's play length the first time it is known, for the
  /// length column. Saved with the next debounced index write.
  void setSongLength(String id, Duration length) {
    final song = _songsById[id];
    final ms = length.inMilliseconds;
    if (song == null || song.isLive || song.durationMs != null || ms <= 0) {
      return;
    }
    final i = _songs.indexWhere((s) => identical(s, song));
    if (i < 0) return;
    final updated = song.withDuration(ms);
    _songs[i] = updated;
    _indexSong(updated);
    _scheduleSaveIndex();
    _scheduleNotify();
  }

  File songFile(Song song) => File(p.join(_libraryDir!.path, song.fileName));

  /// Track details can open before initialization, or before the disk
  /// index has caught up with an import. Resolving a path needs only the root.
  File? songFileIfReady(Song song) =>
      _libraryDir == null ? null : songFile(song);

  bool hasSongFile(Song song) => _filesOnDisk.contains(song.id);

  /// Force a real disk check for [song] and refresh the cache.
  Future<bool> verifySongFile(Song song) async {
    try {
      final file = songFile(song);
      final ok = await file.exists() && await file.length() > 0;
      if (ok) {
        _filesOnDisk.add(song.id);
      } else {
        _filesOnDisk.remove(song.id);
      }
      return ok;
    } catch (e) {
      DebugLog.write('[library] song file check failed: $e');
      return false;
    }
  }

  File incomingFile(String songId) =>
      File(p.join(_libraryDir!.path, '_incoming', '$songId.part'));

  Future<void> _loadIndex() async {
    _songs.clear();
    _rebuildIndexMaps();
    if (_indexFile == null || !await _indexFile!.exists()) return;
    try {
      final file = _indexFile!;
      // Embedded covers can make the index tens of MB. Decode large files
      // incrementally in the worker so the UI never retains the raw JSON.
      final decoded = await file.length() > 32768
          ? await compute(_readIndex, file.path)
          : _indexDecoder().convert(await file.readAsString());
      if (decoded is List) {
        final seenIds = <String>{};
        final seenChecksums = <String>{};
        var hadDuplicates = false;
        var hadBadEntries = false;
        var hadGarbledTitles = false;
        for (final item in decoded) {
          if (item is Map<String, dynamic>) {
            final Song s;
            try {
              s = Song.fromJson(item);
            } catch (e) {
              // One bad entry must not cost the rest of the library.
              debugPrint('[library] skipping an unreadable index entry: $e');
              hadBadEntries = true;
              continue;
            }
            // Song repairs code-page decoding mistakes, so a title that came
            // back different was stored garbled (by an older build or a file
            // made elsewhere). Save once to heal the index.
            hadGarbledTitles |= s.title != item['title'] ||
                s.artist != item['artist'];
            if (seenIds.contains(s.id) ||
                (s.checksum.isNotEmpty &&
                    seenChecksums.contains(s.checksum))) {
              hadDuplicates = true;
              continue;
            }
            seenIds.add(s.id);
            if (s.checksum.isNotEmpty) seenChecksums.add(s.checksum);
            _songs.add(s);
            _indexSong(s);
          }
        }
        if (hadBadEntries) await _keepCorruptCopy(_indexFile!);
        if (hadDuplicates || hadBadEntries || hadGarbledTitles) {
          await _saveIndex();
        }
        _retroactiveRepairHttpArtworks();
      } else {
        // Readable JSON with an unexpected shape (a map, a string, ...): keep
        // it aside before any later save replaces it, and start empty.
        debugPrint(
            '[library] index.json has an unexpected shape, starting empty');
        await _keepCorruptCopy(_indexFile!);
      }
    } catch (e) {
      // Corrupt index: start fresh but keep any orphaned files, and keep the
      // unreadable index aside, since the next save replaces index.json.
      debugPrint('[library] index.json is unreadable, starting empty: $e');
      _songs.clear();
      _rebuildIndexMaps();
      await _keepCorruptCopy(_indexFile!);
    }
  }

  /// Copies an unreadable data file to `<name>.corrupt` so the next save
  /// does not destroy what might still be recovered from it by hand.
  static Future<void> _keepCorruptCopy(File file) async {
    try {
      await file.copy('${file.path}.corrupt');
    } catch (e) {
      DebugLog.write('[library] corrupt data file could not be copied aside: $e');
    }
  }

  Future<void> _loadPlaylists() async {
    _playlists.clear();
    _deletedPlaylistsAt.clear();
    final file = _playlistsFile;
    if (file == null || !await file.exists()) return;
    final dynamic decoded;
    try {
      decoded = jsonDecode(await file.readAsString());
    } catch (e) {
      // Corrupt playlists file: start fresh, keeping the old one aside.
      debugPrint('[library] playlists.json is unreadable, starting empty: $e');
      _playlists.clear();
      _deletedPlaylistsAt.clear();
      await _keepCorruptCopy(file);
      return;
    }
    var hadBadEntries = false;
    if (decoded is Map<String, dynamic>) {
      final deleted = decoded['deleted'];
      if (deleted is Map) {
        deleted.forEach((key, value) {
          final at = DateTime.tryParse(value.toString());
          if (at != null) _deletedPlaylistsAt[key.toString()] = at;
        });
      }
    }
    // A bare array is the legacy format; a map holds the playlists under
    // "playlists". Anything else is a file this build cannot read.
    final dynamic rawList = decoded is List
        ? decoded
        : decoded is Map<String, dynamic>
        ? decoded['playlists']
        : null;
    if (rawList is List) {
      for (final item in rawList) {
        if (item is! Map<String, dynamic>) {
          hadBadEntries = true;
          debugPrint('[library] skipping a malformed playlist entry');
          continue;
        }
        try {
          _playlists.add(Playlist.fromJson(item));
        } catch (e) {
          // One bad entry must not cost the rest of the playlists.
          debugPrint('[library] skipping an unreadable playlist entry: $e');
          hadBadEntries = true;
        }
      }
    } else if (rawList != null) {
      // A "playlists" value that is not a list is a broken file, not an
      // empty one.
      debugPrint('[library] playlists.json has a malformed playlists section');
      hadBadEntries = true;
    } else if (decoded is! List && decoded is! Map<String, dynamic>) {
      debugPrint('[library] playlists.json has an unexpected top-level type');
      hadBadEntries = true;
    }
    if (hadBadEntries) {
      // Keep the original aside, then write the entries that could be read so
      // the next save does not start from a file that is still bad.
      await _keepCorruptCopy(file);
      await _savePlaylists();
    }
  }

  Timer? _saveIndexDebounce;
  Timer? _notifyDebounce;

  /// When true, scheduled index saves are POSTPONED (re-checked every few
  /// seconds) instead of written. SyncService sets this while a transfer
  /// batch is active: without it, every received song schedules a debounced
  /// save that jsonEncodes the ENTIRE song index — including all base64
  /// artwork — producing tens of MB of transient garbage per batch on both
  /// Windows and Android. That garbage balloons the old-gen heap and keeps
  /// the GC burning CPU long after the transfer ends (only a restart resets
  /// it). One save at batch completion ([flushSaveIndex]) is enough.
  bool deferIndexSaves = false;

  /// Runs in a worker. Encode one song at a time, keeping the existing
  /// JSON array format without a library-sized string and UTF-8 copy.
  static Future<void> _encodeAndWriteSongsJson(
    (String, List<Song>) args,
  ) async {
    final (path, songs) = args;
    final tmp = File('$path.tmp');
    final out = tmp.openSync(mode: FileMode.write);
    try {
      final encoder = JsonUtf8Encoder();
      out.writeStringSync('[');
      for (var i = 0; i < songs.length; i++) {
        if (i != 0) out.writeStringSync(',');
        out.writeFromSync(encoder.convert(songs[i].toJson()));
      }
      out.writeStringSync(']');
      out.flushSync();
    } finally {
      out.closeSync();
    }
    await _replaceFile(tmp, path);
  }

  /// Writes [contents] to a temporary file next to [path] and renames it
  /// into place, so a crash or a kill mid-write leaves the previous file
  /// intact instead of a truncated one that fails to load.
  static Future<void> writeFileAtomically(String path, String contents) async {
    final tmp = File('$path.tmp');
    await tmp.writeAsString(contents, flush: true);
    await _replaceFile(tmp, path);
  }

  static Future<void> _replaceFile(File tmp, String path) async {
    try {
      await tmp.rename(path);
    } catch (_) {
      // Rename can fail on Windows while another process (an antivirus
      // scan, a backup tool) holds the target; fall back to a direct write.
      await tmp.copy(path);
      try {
        await tmp.delete();
      } catch (_) {}
    }
  }

  bool _isSavingIndex = false;
  bool _indexDirty = false;
  Completer<void>? _saveIndexCompleter;

  @visibleForTesting
  Future<void>? get pendingIndexSave => _saveIndexCompleter?.future;

  /// Saves the song index. A call made while a save is already running
  /// waits for it and then saves once more, so changes made during the
  /// first write are never dropped.
  Future<void> _saveIndex() {
    _saveIndexDebounce?.cancel();
    _saveIndexDebounce = null;
    final indexFile = _indexFile;
    if (indexFile == null) return Future.value();
    final running = _saveIndexCompleter;
    if (_isSavingIndex && running != null) {
      _indexDirty = true;
      return running.future;
    }
    _isSavingIndex = true;
    final completer = Completer<void>();
    _saveIndexCompleter = completer;
    () async {
      try {
        do {
          _indexDirty = false;
          try {
            if (!await indexFile.parent.exists()) {
              await indexFile.parent.create(recursive: true);
            }
            await compute(
              _encodeAndWriteSongsJson,
              (indexFile.path, List<Song>.of(_songs)),
            );
          } catch (e) {
            debugPrint('[library] error saving index: $e');
          }
        } while (_indexDirty);
      } finally {
        _isSavingIndex = false;
        _saveIndexCompleter = null;
        if (!completer.isCompleted) completer.complete();
      }
    }();
    return completer.future;
  }

  void _scheduleSaveIndex() {
    _saveIndexDebounce?.cancel();
    if (deferIndexSaves) {
      // Batch in progress: re-check shortly instead of encoding the whole
      // index now; the batch-completion path calls flushSaveIndex().
      _saveIndexDebounce = Timer(const Duration(seconds: 2), () {
        _saveIndexDebounce = null;
        if (deferIndexSaves) {
          _scheduleSaveIndex();
        } else {
          _saveIndex();
        }
      });
      return;
    }
    // Idle debounce of 4s coalesces bursts of single-song changes
    // (scrape/add/delete) into one encode.
    _saveIndexDebounce = Timer(const Duration(milliseconds: 4000), () {
      _saveIndexDebounce = null;
      _saveIndex();
    });
  }

  Future<void> flushSaveIndex() async {
    if (_saveIndexDebounce != null || _isSavingIndex) {
      await _saveIndex();
    }
  }

  void _scheduleNotify() {
    if (_notifyDebounce?.isActive ?? false) return;
    _notifyDebounce = Timer(const Duration(milliseconds: 250), () {
      _notifyDebounce = null;
      notifyListeners();
    });
  }

  void flushNotify() {
    _notifyDebounce?.cancel();
    _notifyDebounce = null;
    notifyListeners();
  }

  Future<void>? _playlistSave;
  bool _playlistsDirty = false;

  /// Saves the playlists file. Writes never overlap: a call made during a
  /// save waits for it and triggers one more write with the latest state.
  Future<void> _savePlaylists() {
    if (_playlistsFile == null) return Future.value();
    final running = _playlistSave;
    if (running != null) {
      _playlistsDirty = true;
      return running;
    }
    final save = () async {
      try {
        do {
          _playlistsDirty = false;
          await _writePlaylists();
        } while (_playlistsDirty);
      } finally {
        _playlistSave = null;
      }
    }();
    _playlistSave = save;
    return save;
  }

  Future<void> _writePlaylists() async {
    final file = _playlistsFile;
    if (file == null) return;
    try {
      if (!await file.parent.exists()) {
        await file.parent.create(recursive: true);
      }
      await writeFileAtomically(
        file.path,
        jsonEncode({
          'playlists': _playlists.map((pl) => pl.toJson()).toList(),
          'deleted': {
            for (final e in _deletedPlaylistsAt.entries)
              e.key: e.value.toIso8601String(),
          },
        }),
      );
    } catch (e) {
      debugPrint('[library] error saving playlists: $e');
    }
  }

  /// Synchronously computes MD5 hash from disk in a background isolate.
  static String checksumPath(String filePath) {
    final file = File(filePath);
    if (!file.existsSync()) return '';
    final sink = _DigestCapture();
    final checksum = crypto.md5.startChunkedConversion(sink);
    final raf = file.openSync(mode: FileMode.read);
    try {
      while (true) {
        final chunk = raf.readSync(64 * 1024);
        if (chunk.isEmpty) break;
        checksum.add(chunk);
      }
    } finally {
      raf.closeSync();
    }
    checksum.close();
    return sink.value?.toString() ?? '';
  }

  // ---- Long-lived hash worker ----
  //
  // Verification MD5s used to spawn a FRESH isolate per song (compute). With
  // several songs finishing back-to-back after a transfer, the repeated
  // isolate spawns plus sustained hashing saturated a core on phones and
  // starved the UI/raster threads — the "lag that persists after transfer".
  // One persistent worker processes the queue serially and yields briefly
  // between songs so the UI keeps core time.
  //
  // Lifecycle: once the job queue has drained, an idle timer tears the
  // worker down completely (isolate killed, ports closed) so an idle app
  // returns to a true zero-CPU baseline instead of keeping a parked isolate
  // alive until process exit.
  static Isolate? _hashIsolate;
  static SendPort? _hashSendPort;
  static ReceivePort? _hashReplyPort;
  static Timer? _hashIdleTimer;
  static Completer<void>? _hashWorkerStarting;
  static final Map<int, Completer<String>> _hashJobs = {};
  static int _hashJobSeq = 0;

  /// How long the worker stays alive after the last queued job finished.
  /// Long enough to amortise spawn cost across a batch of verifications,
  /// short enough that post-transfer idle CPU drops within ~30 seconds.
  static const Duration _hashIdleTimeout = Duration(seconds: 30);

  /// Offloaded to a background worker to ensure zero UI blockage even for
  /// large multi-megabyte audio files.
  static Future<String> checksum(File file) async {
    try {
      return await _checksumViaWorker(file.path);
    } catch (_) {
      // Worker unavailable (e.g. test env) — fall back to a one-shot isolate.
      return await compute(checksumPath, file.path);
    }
  }

  static Future<String> _checksumViaWorker(String path) async {
    await _ensureHashWorker();
    final seq = _hashJobSeq++;
    final completer = Completer<String>();
    _hashJobs[seq] = completer;
    _hashSendPort!.send([seq, path]);
    return completer.future;
  }

  static Future<void> _ensureHashWorker() async {
    if (_hashSendPort != null) return;
    // Concurrency guard: two callers may reach this before either handshake
    // completes; only one of them may spawn the worker.
    final starting = _hashWorkerStarting;
    if (starting != null) {
      await starting.future;
      return;
    }
    final start = Completer<void>();
    _hashWorkerStarting = start;
    try {
      await _spawnHashWorker();
      start.complete();
    } catch (e) {
      start.completeError(e);
      rethrow;
    } finally {
      _hashWorkerStarting = null;
    }
  }

  static Future<void> _spawnHashWorker() async {
    final ready = Completer<SendPort>();
    // One port handles BOTH the worker handshake (first message = its
    // reply SendPort) and all subsequent [seq, result] job replies. Keep a
    // reference so idle teardown can close it deterministically.
    final replyPort = ReceivePort();
    _hashReplyPort = replyPort;
    try {
      _hashIsolate = await Isolate.spawn(_hashWorkerMain, replyPort.sendPort);
      replyPort.listen((msg) {
        if (msg is SendPort) {
          if (!ready.isCompleted) ready.complete(msg);
          return;
        }
        if (msg is List && msg.length == 2) {
          final seq = msg[0] as int;
          final completer = _hashJobs.remove(seq);
          if (completer != null) {
            final value = msg[1];
            if (value is String) {
              completer.complete(value);
            } else {
              completer.completeError(value as Object);
            }
          }
          // The result has now been emitted strictly to THIS main-isolate
          // reply port (never the worker's internal job port). If the queue is
          // empty, start counting down to full teardown.
          _armHashIdleTeardown();
        }
      });
      _hashSendPort = await ready.future;
    } catch (e) {
      replyPort.close();
      if (identical(_hashReplyPort, replyPort)) _hashReplyPort = null;
      _hashIsolate?.kill(priority: Isolate.immediate);
      _hashIsolate = null;
      _hashSendPort = null;
      rethrow;
    }
  }

  /// If no checksum jobs are pending, schedule the worker to be killed after
  /// [_hashIdleTimeout]. Any newly dispatched job cancels the timer first.
  static void _armHashIdleTeardown() {
    _hashIdleTimer?.cancel();
    _hashIdleTimer = null;
    if (_hashJobs.isNotEmpty) return;
    _hashIdleTimer = Timer(_hashIdleTimeout, () {
      _hashIdleTimer = null;
      if (_hashJobs.isNotEmpty) return; // new jobs arrived meanwhile
      debugPrint('[library] hash worker idle '
          '${_hashIdleTimeout.inSeconds}s; tearing down isolate');
      killHashWorker();
    });
  }

  /// Explicitly tear down the long-lived hash worker (kill isolate, close
  /// ports). Safe to call any time; called from [dispose] and by the idle
  /// timer so the app never keeps a parked isolate after transfers finish.
  static void killHashWorker({bool force = false}) {
    if (!force && _hashJobs.isNotEmpty) return;
    _hashIdleTimer?.cancel();
    _hashIdleTimer = null;
    _hashIsolate?.kill(priority: Isolate.beforeNextEvent);
    _hashIsolate = null;
    _hashSendPort = null;
    _hashReplyPort?.close();
    _hashReplyPort = null;
    if (force && _hashJobs.isNotEmpty) {
      final pending = List<Completer<String>>.from(_hashJobs.values);
      _hashJobs.clear();
      for (final completer in pending) {
        if (!completer.isCompleted) {
          completer.completeError(StateError('hash worker terminated'));
        }
      }
    }
  }

  /// Worker entry point: receives [seq, path] jobs, replies [seq, md5].
  /// Yields ~16ms between jobs so UI/raster threads keep core time.
  ///
  /// Concurrency guarantee: jobs are processed STRICTLY one at a time. The
  /// listener must NOT be an `async` closure — Dart would interleave every
  /// incoming job at its first `await`, running many hashes concurrently and
  /// re-saturating the core. Instead each job is chained onto a serial
  /// future tail; the next job's result is only emitted after the previous
  /// result has been sent back to the main isolate.
  static void _hashWorkerMain(SendPort ready) {
    // [ready] points back at the main isolate's reply port; results MUST be
    // sent there (sending on our own job port would loop back to ourselves).
    final port = ReceivePort();
    ready.send(port.sendPort);
    var tail = Future<void>.value();
    var pending = 0;
    port.listen((job) {
      final seq = job[0] as int;
      final path = job[1] as String;
      pending++;
      tail = tail.then((_) async {
        Object result;
        try {
          result = checksumPath(path);
        } catch (e) {
          result = e;
        }
        // Yield between songs: lets the UI thread schedule frames even when a
        // batch of verifications is queued back-to-back.
        await Future<void>.delayed(const Duration(milliseconds: 16));
        ready.send([seq, result]);
        pending--;
        if (pending <= 0) {
          pending = 0;
          tail = Future<void>.value();
        }
      });
    });
  }

  Song? findById(String id) => _songsById[id];

  bool hasChecksum(String checksum) =>
      checksum.isNotEmpty && _songsByChecksum.containsKey(checksum);

  /// The library song whose audio has [checksum], if any (O(1)).
  Song? findByChecksum(String checksum) =>
      checksum.isEmpty ? null : _songsByChecksum[checksum];

  /// All library songs associated with YouTube [videoId] (O(1)).
  List<Song> findByVideoId(String videoId) =>
      _songsByVideoId[videoId] ?? const [];

  /// First library song for [videoId] whose file is known to exist on disk (O(1)).
  Song? findLocalByVideoId(String videoId) {
    final matches = _songsByVideoId[videoId];
    if (matches == null) return null;
    for (final s in matches) {
      if (hasSongFile(s)) return s;
    }
    return null;
  }

  /// Copy externally picked files into the library. Deduplicates by checksum.
  /// Returns the songs that were actually added.
  Future<List<Song>> addLocalFiles(List<File> files) async {
    final added = <Song>[];
    for (final file in files) {
      if (!await file.exists()) continue;
      final sum = await checksum(file);
      if (hasChecksum(sum)) continue; // already have it

      final id = const Uuid().v4();
      final ext = p.extension(file.path).isEmpty ? '.mp3' : p.extension(file.path);
      final fileName = '$id$ext';
      await file.copy(p.join(_libraryDir!.path, fileName));

      final song = Song(
        id: id,
        title: _titleFromName(p.basenameWithoutExtension(file.path)),
        fileName: fileName,
        size: await file.length(),
        checksum: sum,
        sourceDeviceId: null,
        addedAt: DateTime.now(),
      );
      _songs.add(song);
      _indexSong(song);
      _filesOnDisk.add(id);
      added.add(song);
    }
    if (added.isNotEmpty) {
      await _saveIndex();
      notifyListeners();
    }
    return added;
  }

  /// Called when a file arrives from a peer. Moves the fully-downloaded temp
  /// file into the library and records it with the peer as [sourceDeviceId].
  Future<Song> addReceivedSong({
    required String id,
    required String title,
    required String fileName,
    required int size,
    required String checksum,
    required String sourceDeviceId,
    String? artwork,
  }) async {
    final tmp = incomingFile(id);
    final ext = p.extension(fileName);
    final finalName = '$id$ext';
    final targetPath = p.join(_libraryDir!.path, finalName);
    final targetFile = File(targetPath);
    var fileOnDisk = false;
    if (await tmp.exists()) {
      try {
        if (await targetFile.exists()) {
          await targetFile.delete();
        }
        await tmp.rename(targetPath);
        fileOnDisk = true;
      } catch (e) {
        DebugLog.write('[library] rename into the library failed, copying instead: $e');
        // Fallback for cross-device/partition moves (EXDEV) or Windows locks
        try {
          await tmp.copy(targetPath);
          if (await tmp.exists()) await tmp.delete();
          fileOnDisk = true;
        } catch (e) {
          DebugLog.write('[library] copy into the library failed, file not stored: $e');
        }
      }
    }

    final song = Song(
      id: id,
      title: title.isEmpty ? _titleFromName(fileName) : title,
      fileName: finalName,
      size: size,
      checksum: checksum,
      sourceDeviceId: sourceDeviceId,
      artwork: artwork,
      addedAt: DateTime.now(),
    );
    final existingIdx = _songs.indexWhere(
        (s) => s.id == id || (checksum.isNotEmpty && s.checksum == checksum));
    if (existingIdx >= 0) {
      final existing = _songs[existingIdx];
      _unindexSong(existing);
      _songs[existingIdx] = song;
    } else {
      _songs.add(song);
    }
    _indexSong(song);
    // Only mark the file as present if it actually landed on disk — callers
    // may register metadata for a file that is still missing (recovery path).
    if (fileOnDisk || await targetFile.exists()) {
      _filesOnDisk.add(song.id);
    } else {
      _filesOnDisk.remove(song.id);
    }
    _scheduleSaveIndex();
    _scheduleNotify();
    return song;
  }

  /// Add a single externally-downloaded audio file (e.g. scraped from YouTube)
  /// with an explicit [title] and optional base64 [artwork]. Deduplicates by
  /// checksum. Returns the added song, or `null` if it is already in the
  /// library. The caller is responsible for broadcasting the song to peers.
  Future<Song?> addScrapedFile(
    File file, {
    required String title,
    String? externalTrackId,
    String? artwork,
    String? artist,
  }) async {
    if (!await file.exists()) return null;
    final sum = await checksum(file);
    if (hasChecksum(sum)) return null; // already have it

    final id = const Uuid().v4();
    final ext =
        p.extension(file.path).isEmpty ? '.mp3' : p.extension(file.path);
    final m = RegExp(r'\[([a-zA-Z0-9_-]{11})\]').firstMatch(file.path);
    final rawBase = p.basenameWithoutExtension(file.path);
    final videoId = _extractExternalTrackId(externalTrackId ?? '') ??
        m?.group(1) ??
        (rawBase.length == 11 && RegExp(r'^[a-zA-Z0-9_-]{11}$').hasMatch(rawBase)
            ? rawBase
            : _extractExternalTrackId(rawBase) ??
                _extractExternalTrackId(file.path));
    final fileName = videoId != null ? '$id [$videoId]$ext' : '$id$ext';
    await file.copy(p.join(_libraryDir!.path, fileName));

    String? effectiveArtwork = await YoutubeService.downloadArtworkAsBase64(artwork);

    final song = Song(
      id: id,
      title: title.trim().isEmpty
          ? _titleFromName(p.basenameWithoutExtension(file.path))
          : title.trim(),
      fileName: fileName,
      size: await file.length(),
      checksum: sum,
      sourceDeviceId: null,
      artwork: effectiveArtwork ?? artwork,
      artist: _cleanArtist(artist),
      addedAt: DateTime.now(),
    );
    _songs.add(song);
    _indexSong(song);
    _filesOnDisk.add(id);
    if (deferIndexSaves) {
      // Batch in progress: one save at completion (flushSaveIndex) instead of
      // re-encoding the whole index for every song.
      _scheduleSaveIndex();
    } else {
      await _saveIndex();
    }
    notifyListeners();
    return song;
  }

  /// Automatically fetches and embeds missing/online artwork for existing local library songs.
  void _retroactiveRepairHttpArtworks() {
    unawaited(() async {
      bool changed = false;
      final pending = [
        for (final s in _songs)
          if (s.sourceDeviceId == null &&
              s.artwork != null &&
              s.artwork!.startsWith('http'))
            s,
      ];
      for (final s in pending) {
        final base64Art = await YoutubeService.downloadArtworkAsBase64(s.artwork);
        if (base64Art != null && base64Art.isNotEmpty) {
          // The library may have changed during the download: find the song
          // again rather than trusting an index taken before it.
          final i = _songs.indexWhere((x) => identical(x, s));
          if (i >= 0) {
            final repaired = Song(
              id: s.id,
              title: s.title,
              fileName: s.fileName,
              size: s.size,
              checksum: s.checksum,
              sourceDeviceId: s.sourceDeviceId,
              artwork: base64Art,
              artist: s.artist,
              durationMs: s.durationMs,
              addedAt: s.addedAt,
            );
            _songs[i] = repaired;
            _indexSong(repaired);
            changed = true;
          }
        }
      }
      if (changed) {
        await _saveIndex();
        notifyListeners();
      }
    }());
  }

  Future<void> removeSong(String id) async {
    final song = findById(id);
    if (song == null) return;
    _songs.remove(song);
    _unindexSong(song);
    _filesOnDisk.remove(id);
    await _deleteSongFile(song);
    _stripSongsFromPlaylists({id});
    await _saveIndex();
    await _savePlaylists();
    notifyListeners();
  }

  /// Deletes the audio file for [song], logging a failure instead of throwing:
  /// a locked file (Windows, a playing track) must not leave the library, the
  /// index and the playlists disagreeing about whether the song exists.
  Future<void> _deleteSongFile(Song song) async {
    try {
      final f = songFile(song);
      if (await f.exists()) await f.delete();
    } catch (e) {
      DebugLog.write(
          '[library] could not delete the file for "${song.id}": $e');
    }
  }

  /// Batch removes multiple songs in a single disk save pass.
  Future<void> removeSongs(Iterable<String> ids) async {
    final idSet = ids.toSet();
    final toRemove = _songs.where((s) => idSet.contains(s.id)).toList();
    if (toRemove.isEmpty) return;
    // One pass instead of a linear List.remove per song.
    _songs.removeWhere((s) => idSet.contains(s.id));
    for (final song in toRemove) {
      _unindexSong(song);
      _filesOnDisk.remove(song.id);
      await _deleteSongFile(song);
    }
    _stripSongsFromPlaylists(idSet);
    await _saveIndex();
    await _savePlaylists();
    notifyListeners();
  }

  /// The heart of the "un-pair removes shared songs" rule:
  /// deletes every song that was received from [sourceDeviceId].
  Future<int> removeAllFromSource(String sourceDeviceId) async {
    final toRemove = _songs.where((s) => s.sourceDeviceId == sourceDeviceId).toList();
    if (toRemove.isEmpty) return 0;
    final ids = <String>{for (final song in toRemove) song.id};
    // One pass over the library and one rebuild per playlist, so unpairing a
    // peer with a large shared library is not O(n^2).
    _songs.removeWhere((s) => ids.contains(s.id));
    for (final song in toRemove) {
      _unindexSong(song);
      _filesOnDisk.remove(song.id);
      await _deleteSongFile(song);
    }
    _stripSongsFromPlaylists(ids);
    await _saveIndex();
    await _savePlaylists();
    notifyListeners();
    return toRemove.length;
  }

  // ---------- playlists ----------

  Playlist? findPlaylist(String id) {
    for (final pl in _playlists) {
      if (pl.id == id) return pl;
    }
    return null;
  }

  Future<Playlist> createPlaylist(String name) async {
    final pl = Playlist(
      id: const Uuid().v4(),
      name: name.trim().isEmpty ? 'Playlist' : name.trim(),
      songIds: [],
      createdAt: DateTime.now(),
    );
    _playlists.add(pl);
    await _savePlaylists();
    notifyListeners();
    return pl;
  }

  /// Delete playlist [id]. Returns the deletion time, or null if the playlist
  /// did not exist.
  Future<DateTime?> deletePlaylist(String id) async {
    if (!_playlists.any((pl) => pl.id == id)) return null;
    _playlists.removeWhere((pl) => pl.id == id);
    final at = DateTime.now();
    _deletedPlaylistsAt[id] = at;
    _pruneTombstones();
    await _savePlaylists();
    notifyListeners();
    return at;
  }

  /// Cap the tombstone list (drop the oldest entries) so it cannot grow
  /// unbounded across a long-lived library.
  void _pruneTombstones() {
    if (_deletedPlaylistsAt.length <= 200) return;
    final sorted = _deletedPlaylistsAt.entries.toList()
      ..sort((a, b) => a.value.compareTo(b.value));
    for (final e in sorted.take(_deletedPlaylistsAt.length - 200)) {
      _deletedPlaylistsAt.remove(e.key);
    }
  }

  Future<void> renamePlaylist(String id, String name) async {
    final idx = _playlists.indexWhere((pl) => pl.id == id);
    if (idx == -1) return;
    final cleaned = name.trim();
    if (cleaned.isEmpty) return;
    _playlists[idx] =
        _playlists[idx].copyWith(name: cleaned, updatedAt: DateTime.now());
    await _savePlaylists();
    notifyListeners();
  }

  /// Add [songId] to [playlistId] (no duplicates). Returns true if added.
  Future<bool> addSongToPlaylist(String playlistId, String songId) async {
    final idx = _playlists.indexWhere((pl) => pl.id == playlistId);
    if (idx == -1) return false;
    if (_playlists[idx].songIds.contains(songId)) return false;
    final ids = [..._playlists[idx].songIds, songId];
    _playlists[idx] =
        _playlists[idx].copyWith(songIds: ids, updatedAt: DateTime.now());
    await _savePlaylists();
    notifyListeners();
    return true;
  }

  Future<void> removeSongFromPlaylist(String playlistId, String songId) async {
    final idx = _playlists.indexWhere((pl) => pl.id == playlistId);
    if (idx == -1) return;
    final ids = _playlists[idx].songIds.where((id) => id != songId).toList();
    _playlists[idx] =
        _playlists[idx].copyWith(songIds: ids, updatedAt: DateTime.now());
    await _savePlaylists();
    notifyListeners();
  }

  /// Replace a playlist's ordered song list wholesale (used for reordering).
  Future<void> setPlaylistSongIds(
      String playlistId, List<String> songIds) async {
    final idx = _playlists.indexWhere((pl) => pl.id == playlistId);
    if (idx == -1) return;
    _playlists[idx] = _playlists[idx]
        .copyWith(songIds: List.of(songIds), updatedAt: DateTime.now());
    notifyListeners();
    await _savePlaylists();
  }

  /// Drops every id in [ids] from every playlist in memory, rebuilding each
  /// playlist at most once. Callers save the playlists afterwards, once per
  /// batch, instead of once per song.
  void _stripSongsFromPlaylists(Set<String> ids) {
    if (ids.isEmpty) return;
    for (var i = 0; i < _playlists.length; i++) {
      final current = _playlists[i].songIds;
      if (!current.any(ids.contains)) continue;
      _playlists[i] = _playlists[i].copyWith(
        songIds: current.where((id) => !ids.contains(id)).toList(),
      );
    }
  }

  String _titleFromName(String base) {
    // "Song - Artist" -> keep as is; otherwise title-case the filename.
    final cleaned = base.replaceAll(RegExp(r'[_]+'), ' ').trim();
    return cleaned.isEmpty ? 'Unknown Track' : cleaned;
  }

  @override
  void dispose() {
    if (_saveIndexDebounce != null) {
      _saveIndexDebounce!.cancel();
      _saveIndexDebounce = null;
      unawaited(_saveIndex());
    }
    _notifyDebounce?.cancel();
    // Lifecycle teardown: never leave the hash isolate parked forever.
    killHashWorker(force: true);
    super.dispose();
  }
}

/// Captures the digest produced by a chunked hash conversion.
class _DigestCapture implements Sink<crypto.Digest> {
  crypto.Digest? value;

  @override
  void add(crypto.Digest data) => value = data;

  @override
  void close() {}
}

// Many tracks in one album carry an identical embedded thumbnail. Share
// the immutable string while parsing, without keeping a permanent registry.
JsonDecoder _indexDecoder() {
  final covers = <String>{};
  return JsonDecoder((key, value) {
    if (key != 'artwork' || value is! String) return value;
    if (covers.add(value)) return value;
    return covers.lookup(value);
  });
}

Future<dynamic> _readIndex(String path) =>
    File(path).openRead().transform(utf8.decoder).transform(_indexDecoder()).single;
