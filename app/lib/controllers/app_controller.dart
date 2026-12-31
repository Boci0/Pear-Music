import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' show AppExitResponse;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:path/path.dart' as p;

import 'music_downloads.dart';
import '../models/playlist.dart';
import '../models/song.dart';
import '../services/artwork_palette.dart';
import '../services/external_source_service.dart';
import '../services/history_service.dart';
import '../services/identity_service.dart';
import '../services/library_profile.dart';
import '../services/library_service.dart';
import '../services/lyrics_service.dart';
import '../services/media_session.dart';
import '../services/player_service.dart';
import '../services/playlist_file.dart';
import '../services/recommendation_service.dart';
import '../services/stream_cache_manager.dart';
import '../services/video_service.dart';
import '../services/youtube_search_service.dart';
import '../services/youtube_service.dart';

/// Central state + orchestration for the whole app.
///
/// Owns the services and translates player / library events into a simple
/// state surface that the widgets render:
///   - the music library and favorites
///   - playlists and queue ordering
///   - playback state and streaming
/// What the import picker offers for audio when it has to list extensions
/// itself (the built-in audio filter is shorter than what the player opens).
const List<String> _audioPickerExtensions = [
  'mp3', 'm4a', 'aac', 'flac', 'wav', 'ogg', 'opus', 'wma', 'aiff', 'mka',
];

class AppController extends ChangeNotifier with WidgetsBindingObserver {
  final IdentityService identity;
  final LibraryService library;
  final PlayerService player;
  final YoutubeService youtube;
  final downloads = MusicDownloads();

  /// Play log backing the History tab. Optional so tests and any host that
  /// does not need history can omit it.
  final HistoryService? history;

  AppController({
    required this.identity,
    required this.library,
    required this.player,
    required this.youtube,
    this.history,
  }) {
    identity.protectedOnlineIds = () => {
          for (final pl in library.playlists) ...pl.songIds,
        };
  }

  List<Song> get songs => library.songs;

  Set<String> get favoriteSongIds => identity.favoriteSongIds;
  bool isFavorite(String songId) => identity.isFavorite(songId);

  /// Played songs, most recent first, resolved against the library and the
  /// known online songs. Entries whose song is gone are skipped, so a deleted
  /// song never leaves a dead row behind, and a song played once as a stream
  /// and once as its downloaded copy occupies a single row (the newest
  /// representation wins), matching how favorites treat video copies.
  List<Song> get historySongs {
    final cached = _cachedHistorySongs;
    if (cached != null) return cached;
    final log = history;
    if (log == null || log.isEmpty) return const [];
    final result = <Song>[];
    final seenIds = <String>{};
    final seenVideoIds = <String>{};
    for (final entry in log.entries) {
      if (seenIds.contains(entry.songId)) continue;
      final song = findSongById(entry.songId);
      if (song == null) continue;
      final videoId = _videoIdOf(song, entry.songId);
      if (videoId != null) {
        if (seenVideoIds.contains(videoId)) continue;
        seenVideoIds.add(videoId);
      }
      result.add(song);
      seenIds.add(entry.songId);
    }
    _cachedHistorySongs = result;
    return result;
  }

  Future<void> clearHistory() async {
    await history?.clear();
    notifyListeners();
  }

  /// Drops history entries whose song is no longer reachable, so the stored
  /// list stays short after library removals.
  void _pruneHistory() {
    history?.prune((id) => findSongById(id) != null);
  }

  List<Song>? _cachedFavoriteSongs;

  /// When each favourite was hearted, as its place in the order favourites
  /// were added (higher is more recent). Built with [favoriteSongs].
  Map<String, int> _favoriteRank = const {};
  List<Song>? _cachedHistorySongs;
  List<Song>? _lastSortInput;
  SortOption? _lastSortOption;
  bool _lastSortFavorites = false;
  List<Song>? _lastSortResult;

  bool _disposed = false;

  @override
  void notifyListeners() {
    if (_disposed) return;
    _cachedFavoriteSongs = null;
    _cachedHistorySongs = null;
    _lastSortInput = null;
    _lastSortResult = null;
    super.notifyListeners();
  }

  /// Player changes (play/pause, buffering, song switches) fire often but
  /// never change the favourite, history or sorted song lists, which only
  /// depend on the library, identity and history. Forwarding them without
  /// dropping those caches keeps the library from re-sorting every song on
  /// each playback event.
  void _onPlayerChanged() {
    if (_disposed) return;
    super.notifyListeners();
  }

  /// YouTube identity of a song, spanning representations: library downloads
  /// carry it in the file name, online entries in the id. Null for plain local
  /// files, which cannot collide with an online copy.
  String? _videoIdOf(Song? song, String songId) {
    if (song != null) {
      final fromFile = LibraryProfile.videoIdOf(song);
      if (fromFile != null) return fromFile;
    }
    if (songId.startsWith('stream_') || songId.startsWith('yt_')) {
      return RecommendationService.extractVideoId(songId) ??
          songId.replaceFirst('stream_', '');
    }
    return null;
  }

  List<Song> get favoriteSongs {
    if (_cachedFavoriteSongs != null) return _cachedFavoriteSongs!;
    final List<Song> result = [];
    final seenIds = <String>{};
    final seenVideoIds = <String>{};
    // Favourites are stored in the order they were hearted. A song hearted
    // as one copy (online or downloaded) has its other copies hearted a
    // moment later, so each song counts from its earliest copy.
    final order = <String, int>{};
    var i = 0;
    for (final id in identity.favoriteSongIds) {
      order[id] = i++;
    }
    final videoRank = <String, int>{};
    for (final id in identity.favoriteSongIds) {
      final videoId = _videoIdOf(findSongById(id), id);
      if (videoId == null) continue;
      final r = order[id]!;
      final known = videoRank[videoId];
      if (known == null || r < known) videoRank[videoId] = r;
    }
    final rank = <String, int>{};
    void add(Song song) {
      if (seenIds.contains(song.id)) return;
      final videoId = _videoIdOf(song, song.id);
      // One entry per video: the library download wins over the online entry,
      // so a favourited song cannot show up twice after downloading it.
      if (videoId != null && seenVideoIds.contains(videoId)) return;
      result.add(song);
      seenIds.add(song.id);
      if (videoId != null) seenVideoIds.add(videoId);
      rank[song.id] =
          (videoId == null ? null : videoRank[videoId]) ?? order[song.id] ?? -1;
    }

    for (final s in library.songs) {
      if (identity.isFavorite(s.id)) add(s);
    }
    for (final s in identity.favoriteOnlineSongs.values) {
      if (identity.isFavorite(s.id)) add(s);
    }
    for (final id in identity.favoriteSongIds) {
      if (id.startsWith('stream_') || id.startsWith('yt_')) {
        final videoId = RecommendationService.extractVideoId(id) ??
            id.replaceFirst('stream_', '');
        add(Song(
          id: id,
          title: 'Online Stream ($videoId)',
          fileName: 'stream_$videoId.m4a',
          size: 0,
          checksum: id,
          sourceDeviceId: 'stream',
          addedAt: DateTime.now(),
        ));
      }
    }
    _cachedFavoriteSongs = result;
    _favoriteRank = rank;
    return result;
  }

  Song? findSongById(String id) {
    return library.findById(id) ?? identity.findOnlineSong(id);
  }

  Future<void> toggleFavorite(String songId, {Song? song}) async {
    final resolvedSong = song ??
        (player.currentSong?.id == songId
            ? player.currentSong
            : findSongById(songId));
    final wasFavorite = identity.isFavorite(songId);
    await identity.toggleFavorite(songId, song: resolvedSong);
    // A video and its downloaded copy are the same song for the user, so the
    // heart state follows every representation. Without this, downloading a
    // favourited online song left two hearts that could only be toggled
    // separately.
    final videoId = _videoIdOf(resolvedSong, songId);
    if (videoId != null) {
      if (wasFavorite) {
        await _removeVideoFavorites(videoId, exceptId: songId);
      } else {
        await _heartVideoCopies(videoId, exceptId: songId);
      }
    }
    notifyListeners();
  }

  /// Hearts the other representations of the same video (library downloads and
  /// known online entries) so every heart icon shows the same state.
  Future<void> _heartVideoCopies(String videoId,
      {required String exceptId}) async {
    for (final s in library.findByVideoId(videoId)) {
      if (s.id == exceptId || identity.isFavorite(s.id)) continue;
      await identity.toggleFavorite(s.id, song: s);
    }
    final streamId = 'stream_$videoId';
    if (streamId != exceptId && !identity.isFavorite(streamId)) {
      final online = identity.findOnlineSong(streamId);
      if (online != null) {
        await identity.toggleFavorite(streamId, song: online);
      }
    }
  }

  /// Clears the other representations of the same video so unfavouriting one
  /// copy cannot leave a stale entry (or a second heart) behind.
  Future<void> _removeVideoFavorites(String videoId,
      {required String exceptId}) async {
    final others = <String>{};
    for (final s in library.findByVideoId(videoId)) {
      if (s.id == exceptId || !identity.isFavorite(s.id)) continue;
      others.add(s.id);
    }
    for (final id in identity.favoriteSongIds) {
      if (id == exceptId) continue;
      if (_videoIdOf(identity.findOnlineSong(id), id) == videoId) {
        others.add(id);
      }
    }
    if (others.isNotEmpty) {
      await identity.removeFavorites(others);
    }
  }

  SortOption get sortOption => identity.sortOption;
  Future<void> setSortOption(SortOption option) async {
    await identity.setSortOption(option);
    notifyListeners();
  }

  /// [songList] in the chosen sort order. For a list of favourites
  /// ([favorites]), "Recent" means most recently favourited first rather
  /// than most recently added to the app (for online songs that is when the
  /// app first came across them).
  List<Song> getSortedSongs(List<Song> songList, {bool favorites = false}) {
    if (identical(songList, _lastSortInput) &&
        identity.sortOption == _lastSortOption &&
        favorites == _lastSortFavorites &&
        _lastSortResult != null) {
      return _lastSortResult!;
    }
    final list = List<Song>.from(songList);
    if (favorites && identity.sortOption == SortOption.dateAdded) {
      favoriteSongs; // builds the ranks
      list.sort((a, b) =>
          (_favoriteRank[b.id] ?? -1).compareTo(_favoriteRank[a.id] ?? -1));
      _lastSortInput = songList;
      _lastSortOption = identity.sortOption;
      _lastSortFavorites = favorites;
      _lastSortResult = list;
      return list;
    }
    switch (identity.sortOption) {
      case SortOption.title:
        list.sort((a, b) => a.lowerTitle.compareTo(b.lowerTitle));
        break;
      case SortOption.size:
        list.sort((a, b) => b.size.compareTo(a.size));
        break;
      case SortOption.dateAdded:
        list.sort((a, b) => b.addedAt.compareTo(a.addedAt));
        break;
    }
    _lastSortInput = songList;
    _lastSortOption = identity.sortOption;
    _lastSortFavorites = favorites;
    _lastSortResult = list;
    return list;
  }

  bool _closing = false;

  final _messages = StreamController<String>.broadcast();
  Stream<String> get messages => _messages.stream;

  final List<StreamSubscription> _subs = [];
  final List<VoidCallback> _removeNotifierListeners = [];

  bool _isLifecycleObserved = false;
  int _lastBackgroundFlushEpoch = 0;

  // ---------- lifecycle ----------

  Future<void> init() async {
    await library.init();
    await initWithLoadedLibrary();
  }

  /// Android overlaps library initialization with media service startup.
  Future<void> initWithLoadedLibrary() async {
    await player.init();

    // Playback failures explain themselves through the same snackbar feed as
    // library actions, so the user always learns why a track stopped.
    _subs.add(player.userMessages.listen(_postMessage));

    _removeNotifierListeners.addAll([
      () => library.removeListener(notifyListeners),
      () => player.removeListener(_onPlayerChanged),
      () => identity.removeListener(notifyListeners),
      if (history != null) () => history!.removeListener(notifyListeners),
    ]);
    library.addListener(notifyListeners);
    player.addListener(_onPlayerChanged);
    identity.addListener(notifyListeners);
    history?.addListener(notifyListeners);

    if (!_isLifecycleObserved) {
      try {
        WidgetsBinding.instance.addObserver(this);
        _isLifecycleObserved = true;
      } catch (_) {}
    }

    notifyListeners();
  }

  Future<int> forceSync() async {
    notifyListeners();
    return 0;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (Platform.isAndroid) {
      player.setPlaybackBackground(
        state == AppLifecycleState.paused ||
            state == AppLifecycleState.hidden ||
            state == AppLifecycleState.detached,
      );
    }
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      final now = DateTime.now().millisecondsSinceEpoch;
      if (now - _lastBackgroundFlushEpoch < 1500) {
        debugPrint('[app] Debouncing rapid background save hook');
        return;
      }
      _lastBackgroundFlushEpoch = now;
      debugPrint('[app] app backgrounded: flushing pending saves');
      library.flushSaveIndex();
      player.flushSavedVolume();
      ArtworkPalette.compactMemory();
      LyricsService.compactMemory();
      final curSongId = player.currentSong?.id;
      StreamCacheManager.compactRamCache(
        keepVideoId: curSongId != null && curSongId.startsWith('stream_')
            ? curSongId.substring(7)
            : null,
      );
      PaintingBinding.instance.imageCache.clearLiveImages();
      PaintingBinding.instance.imageCache.clear();
      LibraryService.killHashWorker();
      if (!player.playing && !player.isLoadingTrack && !player.isAdvancing) {
        YouTubeSearchService.dispose();
      }
    } else if (state == AppLifecycleState.detached) {
      // On Android the activity gets destroyed on every back gesture, but the
      // FlutterEngine can keep running behind the media notification:
      // audio_service pins it in a FlutterEngineCache for as long as its
      // foreground service lives, so this isolate survives the activity and
      // reopening the app lands right back in it. Tearing everything down
      // here left that surviving isolate with disposed services and a
      // controller that never notified again, which is why the reopened app
      // looked frozen. Real process death releases everything anyway, and
      // desktop exits go through didRequestAppExit instead.
      if (defaultTargetPlatform != TargetPlatform.android) {
        debugPrint('[app] app detached: executing full cleanup');
        unawaited(disposeAll());
      }
    }
  }

  @override
  Future<AppExitResponse> didRequestAppExit() async {
    debugPrint('[app] app exit requested: tearing down all resources');
    await disposeAll();
    return AppExitResponse.exit;
  }

  Future<void> disposeAll() async {
    if (_closing) return;
    _closing = true;
    _disposed = true;
    if (_isLifecycleObserved) {
      try {
        WidgetsBinding.instance.removeObserver(this);
        _isLifecycleObserved = false;
      } catch (_) {}
    }
    for (final s in _subs) {
      await s.cancel();
    }
    _subs.clear();
    for (final remove in _removeNotifierListeners) {
      remove();
    }
    _removeNotifierListeners.clear();
    // Persist any queued library index changes before teardown; the debounced
    // saver would otherwise be cancelled with the write still pending.
    await library.flushSaveIndex();
    await player.flushSavedVolume();
    MediaSession.dispose();
    player.dispose();
    library.dispose();
    LibraryService.killHashWorker();
    YouTubeSearchService.dispose();
    ExternalSourceService.dispose();
    LyricsService.dispose();
    RecommendationService.dispose();
    ArtworkPalette.dispose();
    StreamCacheManager.dispose();
    _messages.close();
    super.dispose();
  }

  // ---------- library ----------

  Future<void> addFilesFromPicker() async {
    // Windows can show a song's picture, so video files are importable
    // there; elsewhere the picker stays audio only.
    final files = await FilePicker.pickFiles(
      type: VideoService.canImportVideoFiles ? FileType.custom : FileType.audio,
      allowedExtensions: VideoService.canImportVideoFiles
          ? [..._audioPickerExtensions, ...VideoService.videoExtensions]
          : null,
    );
    if (files.isEmpty) return;
    final picked = files
        .map((f) => File(f.path ?? ''))
        .where((f) => f.existsSync())
        .toList();
    if (picked.isEmpty) return;
    final added = await library.addLocalFiles(picked);
    if (added.isNotEmpty) {
      _postMessage('Added ${added.length} song(s).');
    }
  }

  Future<void> addDroppedFiles(List<File> files) async {
    if (files.isEmpty) return;
    final added = await library.addLocalFiles(files);
    if (added.isNotEmpty) {
      _postMessage('Added ${added.length} dropped song(s).');
    }
  }

  // ---------- playlists ----------

  List<Playlist> get playlists => library.playlists;

  Future<Playlist> createPlaylist(String name) async {
    return await library.createPlaylist(name);
  }

  Future<void> deletePlaylist(String id) async {
    await library.deletePlaylist(id);
  }

  Future<void> renamePlaylist(String id, String name) async {
    await library.renamePlaylist(id, name);
  }

  Future<bool> addSongToPlaylist(String playlistId, String songId,
      {Song? song}) async {
    final resolved = song ?? findSongById(songId);
    if (resolved != null &&
        (resolved.sourceDeviceId == 'stream' ||
            resolved.id.startsWith('stream_'))) {
      await identity.registerOnlineSong(resolved);
    }
    return await library.addSongToPlaylist(playlistId, songId);
  }

  Future<void> removeSongFromPlaylist(String playlistId, String songId) async {
    await library.removeSongFromPlaylist(playlistId, songId);
  }

  Future<void> reorderPlaylist(String playlistId, List<String> songIds) async {
    await library.setPlaylistSongIds(playlistId, songIds);
  }

  Future<void> exportPlaylistToM3u(Playlist playlist) async {
    final entries = <PlaylistFileEntry>[];
    for (final songId in playlist.songIds) {
      final song = findSongById(songId);
      if (song == null) continue;
      final String target;
      if (song.sourceDeviceId == 'stream' || song.id.startsWith('stream_')) {
        final videoId = song.id.replaceFirst('stream_', '');
        target = StreamCacheManager.resolveTargetUrl(videoId);
      } else {
        // Link-added downloads keep their source link so the playlist
        // still resolves on another device; disk files use their portable
        // file name.
        final videoId = LibraryProfile.videoIdOf(song);
        target = videoId != null
            ? StreamCacheManager.resolveTargetUrl(videoId)
            : song.fileName;
      }
      entries.add((title: song.title, target: target));
    }
    if (entries.isEmpty) {
      _postMessage('"${playlist.name}" has no songs to export.');
      return;
    }

    final bytes = Uint8List.fromList(
      utf8.encode(PlaylistFile.build(playlist.name, entries)),
    );
    try {
      final uri = await FilePicker.saveFile(
        dialogTitle: 'Export Playlist',
        fileName: PlaylistFile.safeFileName(playlist.name),
        bytes: bytes,
      );
      if (uri != null) {
        final count = entries.length;
        _postMessage(
          'Exported "${playlist.name}" ($count song${count == 1 ? '' : 's'}).',
        );
      }
    } catch (e) {
      debugPrint('[controller] Error exporting playlist: $e');
      _postMessage('Failed to export playlist.');
    }
  }

  bool _playlistImporting = false;

  /// True while playlist files are being imported.
  bool get isPlaylistImporting => _playlistImporting;

  /// Most songs searched online per playlist file, so a huge list from
  /// another app cannot hammer YouTube search. Entries past it are reported
  /// as not found.
  static const int maxOnlineLookupsPerPlaylist = 200;

  /// Lets the user pick one or more `.m3u` / `.m3u8` files and turns each
  /// into a playlist. Entries resolve in order: YouTube links, library files,
  /// files next to the playlist, then an online search by title.
  ///
  /// Returns null when nothing was picked or another import is running.
  Future<({int playlists, int songs, int missing, bool cancelled})?>
      importPlaylistsFromM3u({
    List<String>? filePaths,
    VoidCallback? onCommitting,
    void Function(String status)? onStatus,
    void Function(int done, int total)? onProgress,
    DownloadCancellation? cancel,
  }) async {
    if (_playlistImporting || _profileImporting) {
      _postMessage('An import is already running.');
      return null;
    }
    _playlistImporting = true;
    var playlistsMade = 0;
    var songsAdded = 0;
    var missing = 0;
    var committing = false;
    final names = <String>[];
    final copies = <Song>[];
    final streams = <String, Song>{};
    final pending = <({String name, List<String> ids})>[];
    try {
      onStatus?.call('Choosing playlist files…');
      final paths = filePaths ?? (await FilePicker.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['m3u', 'm3u8'],
        dialogTitle: 'Import Playlists',
      )).map((f) => f.path).whereType<String>().toList();
      if (paths.isEmpty) return null;

      final index = _PlaylistMatchIndex(this);
      for (final filePath in paths) {
        if (cancel?.isCancelled ?? false) break;
        final file = File(filePath);
        if (!await file.exists()) continue;
        final content = PlaylistFile.decode(await file.readAsBytes());
        if (LibraryProfile.isProfile(content)) {
          _postMessage(
            '${p.basename(filePath)} is a library backup, not a playlist. '
            'Import it from Library > Import & export.',
          );
          continue;
        }
        final parsed = PlaylistFile.parse(content);
        final baseName = parsed.name ?? p.basenameWithoutExtension(filePath);
        if (parsed.entries.isEmpty) {
          _postMessage('No songs found in $baseName.');
          continue;
        }

        final result = await _resolvePlaylistEntries(
          parsed.entries,
          index: index,
          copies: copies,
          streams: streams,
          m3uDir: p.dirname(filePath),
          label: baseName,
          onStatus: onStatus,
          onProgress: onProgress,
          cancel: cancel,
        );
        missing += result.missing;
        if (cancel?.isCancelled ?? false) break;
        if (result.songIds.isNotEmpty) {
          pending.add((name: baseName, ids: result.songIds));
        }
      }

      if (cancel?.isCancelled ?? false) {
        await _undoImport(copies);
        _postMessage('Playlist import cancelled.');
        return (playlists: 0, songs: 0, missing: missing, cancelled: true);
      }
      onCommitting?.call();
      committing = true;
      for (final item in pending) {
        final name = _uniquePlaylistName(item.name);
        final created = await library.createPlaylist(name);
        await library.setPlaylistSongIds(created.id, item.ids);
        playlistsMade++;
        songsAdded += item.ids.length;
        names.add(name);
      }
      if (streams.isNotEmpty) await identity.registerOnlineSongs(streams.values);

      if (playlistsMade == 0) {
        _postMessage(
          'No matching songs found.',
        );
      } else {
        final what = playlistsMade == 1
            ? '"${names.single}"'
            : '$playlistsMade playlists';
        final notFound = missing > 0 ? ', $missing not found' : '';
        _postMessage(
          'Imported $what: $songsAdded song${songsAdded == 1 ? '' : 's'}'
          '$notFound.',
        );
      }
      return (
        playlists: playlistsMade,
        songs: songsAdded,
        missing: missing,
        cancelled: false,
      );
    } catch (e) {
      debugPrint('[controller] Error importing playlist: $e');
      // Once saving starts a playlist may already reference these files.
      if (!committing) await _undoImport(copies);
      _postMessage('Failed to import playlist.');
      return null;
    } finally {
      _playlistImporting = false;
    }
  }

  Future<({List<String> songIds, int missing})>
      _resolvePlaylistEntries(
    List<PlaylistFileEntry> entries, {
    required _PlaylistMatchIndex index,
    required List<Song> copies,
    required Map<String, Song> streams,
    required String m3uDir,
    required String label,
    void Function(String status)? onStatus,
    void Function(int done, int total)? onProgress,
    DownloadCancellation? cancel,
  }) async {
    final songIds = <String>[];
    final seen = <String>{};
    var missing = 0;
    var lookups = 0;
    for (var i = 0; i < entries.length; i++) {
      if (cancel?.isCancelled ?? false) break;
      final entry = entries[i];
      onProgress?.call(i, entries.length);
      final shown = entry.title.isNotEmpty
          ? entry.title
          : p.basenameWithoutExtension(entry.target);
      onStatus?.call('$label: $shown');

      if (cancel?.isCancelled ?? false) break;
      var song = await _matchDirectOrLocalSong(entry, index, copies, m3uDir: m3uDir);
      if (cancel?.isCancelled ?? false) break;
      if (song == null && lookups < maxOnlineLookupsPerPlaylist) {
        final query = _extractSearchQuery(entry);
        if (query.isNotEmpty) {
          // Light throttle between searches so a long list stays polite.
          if (lookups > 0) {
            await Future.delayed(const Duration(milliseconds: 250));
          }
          if (cancel?.isCancelled ?? false) break;
          lookups++;
          song = await _searchAndResolveOnlineTrack(query);
          if (song != null) index.add(song, title: entry.title);
        }
      }
      if (song == null) {
        missing++;
        continue;
      }
      if (song.id.startsWith('stream_') && findSongById(song.id) == null) {
        streams[song.id] = song;
      }
      if (seen.add(song.id)) songIds.add(song.id);
    }
    if (!(cancel?.isCancelled ?? false)) {
      onProgress?.call(entries.length, entries.length);
    }
    return (songIds: songIds, missing: missing);
  }

  /// [name], or "name (2)", "name (3)"... when a playlist already uses it.
  String _uniquePlaylistName(String name) {
    final taken = playlists.map((pl) => pl.name.toLowerCase()).toSet();
    if (!taken.contains(name.toLowerCase())) return name;
    for (var i = 2;; i++) {
      final candidate = '$name ($i)';
      if (!taken.contains(candidate.toLowerCase())) return candidate;
    }
  }

  Future<Song?> _matchDirectOrLocalSong(
    PlaylistFileEntry entry,
    _PlaylistMatchIndex index,
    List<Song> copies, {
    required String m3uDir,
  }) async {
    final target = entry.target;
    // 1. Direct stream URL (no network requests).
    if (target.startsWith('http://') || target.startsWith('https://')) {
      final videoId = RecommendationService.extractVideoId(target);
      if (videoId != null) {
        final existing = index.byVideoId(videoId);
        if (existing != null) return existing;
        final title = entry.title.isNotEmpty ? entry.title : videoId;
        final song = Song(
          id: 'stream_$videoId',
          title: title,
          fileName: '$title [$videoId].m4a',
          size: 200 * 16000,
          checksum: 'stream_$videoId',
          sourceDeviceId: 'stream',
          addedAt: DateTime.now(),
        );
        index.add(song);
        return song;
      }
    } else if (target.isNotEmpty) {
      // 2. A file already in the library (full path or just its name).
      final known = index.byPath(target);
      if (known != null) return known;

      // 3. A file next to the playlist, then an absolute path on disk.
      final candidates = [
        if (!p.isAbsolute(target)) File(p.join(m3uDir, target)),
        File(target),
      ];
      for (final candidate in candidates) {
        try {
          if (!await candidate.exists()) continue;
        } catch (_) {
          continue;
        }
        final added = await library.addLocalFiles([candidate]);
        if (added.isNotEmpty) {
          copies.addAll(added);
          index.add(added.first);
          return added.first;
        }
      }
    }

    // 4. Same title as a library song or a known online song.
    if (entry.title.isNotEmpty) return index.byTitle(entry.title);
    return null;
  }

  String _extractSearchQuery(PlaylistFileEntry entry) {
    if (entry.title.isNotEmpty) return entry.title;
    final target = entry.target;
    if (target.isNotEmpty &&
        !target.startsWith('http://') &&
        !target.startsWith('https://')) {
      return p
          .basenameWithoutExtension(target.replaceAll('\\', '/'))
          .replaceAll(RegExp(r'[_]+'), ' ')
          .trim();
    }
    return '';
  }

  Future<Song?> _searchAndResolveOnlineTrack(String query) async {
    try {
      final results = await YouTubeSearchService.search(query, limit: 1);
      if (results.isNotEmpty) {
        return results.first.toSong();
      }
    } catch (e) {
      debugPrint('[controller] Online track resolve error for "$query": $e');
    }
    return null;
  }

  // ---------- library profile ----------

  bool _profileImporting = false;
  DownloadCancellation? _profileImportCancel;

  /// True while a library profile import is fetching songs.
  bool get isProfileImporting => _profileImporting;

  /// Stops an in-flight library profile import after the current song.
  void cancelLibraryProfileImport() {
    _profileImportCancel?.cancel();
  }

  /// Relaunches the app into a fresh process. Used after bulk imports: the
  /// Dart heap stays grown after heavy work until a restart, so the only way
  /// to fully release that memory is a new process.
  Future<void> restartApp() async {
    try {
      if (kIsWeb) return;
      if (Platform.isWindows) {
        await library.flushSaveIndex();
        // The runner launches the new copy: a Dart-spawned process would sit
        // in the job object that kills every child when this one exits, and
        // it would also give up on the single-instance lock we still hold.
        await const MethodChannel('peerm/windows_updater').invokeMethod('relaunch');
        exit(0);
      } else if (Platform.isAndroid) {
        await library.flushSaveIndex();
        await const MethodChannel('com.peerm.peerm_app/memory')
            .invokeMethod('restartApp');
      }
    } catch (e) {
      debugPrint('[controller] restart failed: $e');
    }
  }

  /// Best-effort foreground-service keep-alive for background imports on
  /// Android, so the OS does not freeze the process mid-batch.
  Future<void> _importWake(String method, [String? text]) async {
    try {
      await const MethodChannel('com.peerm.peerm_app/memory').invokeMethod(
        method,
        text == null ? null : {'text': text},
      );
    } catch (_) {}
  }

  /// What a library backup would hold right now: link-added songs (and how
  /// many are hearted), online-only favorites, and songs added from files,
  /// which stay on this device.
  ({int songs, int favorites, int onlineFavorites, int localOnly})
      get libraryBackupSummary {
    final videoIds = <String>{};
    var favorites = 0;
    var localOnly = 0;
    for (final song in library.songs) {
      final videoId = LibraryProfile.videoIdOf(song);
      if (videoId == null) {
        localOnly++;
      } else if (videoIds.add(videoId) && isFavorite(song.id)) {
        favorites++;
      }
    }
    var onlineFavorites = 0;
    for (final id in identity.favoriteSongIds) {
      if (!id.startsWith('stream_')) continue;
      final videoId = RecommendationService.extractVideoId(id);
      if (videoId != null && !videoIds.contains(videoId)) onlineFavorites++;
    }
    return (
      songs: videoIds.length,
      favorites: favorites,
      onlineFavorites: onlineFavorites,
      localOnly: localOnly,
    );
  }

  /// Writes the portable library profile (link-added songs only) to a file.
  Future<void> exportLibraryProfile() async {
    try {
      final favoriteVideoIds = <String>{};
      final exportedVideoIds = <String>{};
      for (final song in library.songs) {
        final videoId = LibraryProfile.videoIdOf(song);
        if (videoId == null) continue;
        exportedVideoIds.add(videoId);
        if (isFavorite(song.id)) favoriteVideoIds.add(videoId);
      }
      // Online-only favorites transfer as stream references (title + artwork
      // only), never as downloads. Video IDs already present as playlist
      // entries are skipped so the receiving device gets no duplicate.
      final onlineFavorites = <ProfileOnlineFavorite>[];
      for (final id in identity.favoriteSongIds) {
        if (!id.startsWith('stream_')) continue;
        final videoId = RecommendationService.extractVideoId(id);
        if (videoId == null || exportedVideoIds.contains(videoId)) continue;
        final meta = identity.favoriteOnlineSongs[id];
        final artwork = meta?.artwork;
        onlineFavorites.add(ProfileOnlineFavorite(
          videoId: videoId,
          title: meta?.title ?? '',
          artist: meta?.artist,
          artwork: (artwork != null && artwork.startsWith('http'))
              ? artwork
              : null,
        ));
      }
      final content = LibraryProfile.build(
        library.songs,
        favoriteVideoIds: favoriteVideoIds,
        onlineFavorites: onlineFavorites,
      );
      if (content == null) {
        _postMessage(
          'Nothing to export yet: the library has no link-added songs and there are no online favorites.',
        );
        return;
      }
      final now = DateTime.now();
      final date = '${now.year}-${now.month.toString().padLeft(2, '0')}-'
          '${now.day.toString().padLeft(2, '0')}';
      final bytes = Uint8List.fromList(utf8.encode(content));
      final uri = await FilePicker.saveFile(
        dialogTitle: 'Export Library Profile',
        fileName: 'Pear Music Library $date.m3u8',
        bytes: bytes,
      );
      if (uri != null) {
        _postMessage('Exported library profile successfully.');
      }
    } catch (e) {
      debugPrint('[controller] Error exporting library profile: $e');
      _postMessage('Failed to export the library profile.');
    }
  }

  Future<void> _undoImport(List<Song> copies) async {
    // Only the importer's own successful additions, never a library diff.
    if (copies.isEmpty) return;
    final ids = copies.map((song) => song.id).toSet();
    player.removeSongsFromQueue(ids);
    await library.removeSongs(ids);
    _pruneHistory();
    notifyListeners();
  }

  /// Imports a profile file, fetching every listed song into the library one
  /// at a time. Songs already present (same YouTube ID) are skipped so
  /// importing the same profile twice can never duplicate anything.
  Future<({int added, int skipped, int failed, bool cancelled})?>
      importLibraryProfile({
    String? backupPath,
    VoidCallback? onCommitting,
    void Function(String status)? onStatus,
    void Function(int done, int total)? onProgress,
    void Function(int downloadedBytes, int totalBytes)? onBytes,
  }) async {
    if (_profileImporting || _playlistImporting) {
      _postMessage('An import is already running.');
      return null;
    }
    _profileImporting = true;
    final cancel = _profileImportCancel = DownloadCancellation();
    void commit() {
      _profileImportCancel = null;
      onCommitting?.call();
    }
    try {
      onStatus?.call('Choosing a backup file…');
      final filePath = backupPath ?? (await FilePicker.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['m3u', 'm3u8'],
        dialogTitle: 'Import Library Profile',
      )).firstOrNull?.path;
      if (filePath == null) return null;
      final file = File(filePath);
      if (!await file.exists()) return null;

      onStatus?.call('Reading backup…');
      final fileContent = await file.readAsString();
      if (!LibraryProfile.isProfile(fileContent)) {
        _postMessage(
          'That file is a playlist, not a library backup. Use Import playlists instead.',
        );
        return null;
      }
      final entries = LibraryProfile.parse(fileContent);
      final favoriteIds = LibraryProfile.parseFavoriteIds(fileContent);
      final onlineFavorites = LibraryProfile.parseOnlineFavorites(fileContent);
      if (entries.isEmpty && onlineFavorites.isEmpty) {
        _postMessage('No link-based songs found in that profile.');
        return null;
      }

      final knownIds = library.songs
          .map(LibraryProfile.videoIdOf)
          .whereType<String>()
          .toSet();
      final todo = <ProfileEntry>[];
      var skipped = 0;
      for (final entry in entries) {
        if (knownIds.add(entry.videoId)) {
          todo.add(entry);
        } else {
          skipped++;
        }
      }
      if (cancel.isCancelled) {
        _postMessage('Profile import cancelled.');
        return (added: 0, skipped: skipped, failed: 0, cancelled: true);
      }
      if (todo.isEmpty) {
        commit();
        // Everything downloadable is already here, but hearts and online
        // favorites may still be missing.
        final restored = await _restoreProfileFavorites(favoriteIds) +
            await _restoreOnlineFavorites(onlineFavorites);
        final base = entries.isEmpty
            ? 'Profile applied'
            : 'All $skipped song(s) in that profile are already in the library';
        _postMessage(
          restored > 0 ? '$base. Restored $restored favorite(s).' : '$base.',
        );
        return (added: 0, skipped: skipped, failed: 0, cancelled: false);
      }

      final copies = <Song>[];
      final isAndroid = !kIsWeb && Platform.isAndroid;
      // Coalesce index writes: without this every imported song re-encodes the
      // entire library (all base64 artwork) and raises the heap for good.
      library.deferIndexSaves = true;
      if (isAndroid) {
        // Keep the process foregrounded while the import runs so Android does
        // not freeze the app if it is backgrounded mid-import.
        unawaited(_importWake('startImportWake', 'Preparing…'));
      }
      var failed = 0;
      try {
        for (var i = 0; i < todo.length; i++) {
          if (cancel.isCancelled) break;
          final entry = todo[i];
          final label = entry.title.isEmpty ? entry.videoId : entry.title;
          onProgress?.call(i, todo.length);
          onStatus?.call('Fetching ${i + 1} of ${todo.length}: $label');
          if (isAndroid) {
            unawaited(_importWake(
              'updateImportWake',
              'Fetching ${i + 1} of ${todo.length}: $label',
            ));
          }
          if (cancel.isCancelled) break;
          final url = StreamCacheManager.resolveTargetUrl(entry.videoId);
          try {
            final song = await (isAndroid
                ? youtube.scrapeAndAddWithEmbeddedYtDlp(library, url,
                    onStatus: onStatus, onProgress: onBytes, cancel: cancel)
                : youtube.scrapeAndAddWithYtDlp(library, url,
                    onStatus: onStatus, onProgress: onBytes, cancel: cancel));
            // A cancel can arrive while the last file is being copied.
            if (song != null) copies.add(song);
            if (cancel.isCancelled) break;
            if (song == null) skipped++;
          } catch (e) {
            if (cancel.isCancelled) break;
            failed++;
            debugPrint(
                '[controller] Profile import failed for ${entry.videoId}: $e');
          }
        }
      } finally {
        library.deferIndexSaves = false;
        try {
          // Do not persist the partial batch when cancellation is known.
          if (!cancel.isCancelled) await library.flushSaveIndex();
        } finally {
          if (isAndroid) await _importWake('stopImportWake');
        }
      }

      if (cancel.isCancelled) {
        await _undoImport(copies);
        _postMessage('Profile import cancelled.');
        return (added: 0, skipped: skipped, failed: failed, cancelled: true);
      }
      commit();

      // Restore the hearts the profile marked as favorites, and recreate the
      // online-only favorites as stream references. Both also cover songs
      // that were already in the library, so re-importing a profile repairs
      // missing hearts instead of skipping them.
      final favoritesRestored = await _restoreProfileFavorites(favoriteIds) +
          await _restoreOnlineFavorites(onlineFavorites);

      final added = copies.length;
      if (added > 0) {
        // The import decoded a cover for every added song; shed those caches
        // so memory settles near a fresh-launch baseline instead of waiting
        // for the next memory-pressure event.
        ArtworkPalette.compactMemory();
        LyricsService.compactMemory();
        PaintingBinding.instance.imageCache.clearLiveImages();
        PaintingBinding.instance.imageCache.clear();
      }

      onProgress?.call(todo.length, todo.length);
      final favoritesNote = favoritesRestored > 0
          ? ', $favoritesRestored favorite${favoritesRestored == 1 ? '' : 's'} restored'
          : '';
      _postMessage(
        'Profile import finished: $added added, $skipped already had, $failed failed$favoritesNote.',
      );
      notifyListeners();
      return (
        added: added,
        skipped: skipped,
        failed: failed,
        cancelled: false,
      );
    } catch (e) {
      debugPrint('[controller] Error importing library profile: $e');
      _postMessage('Failed to import the library profile.');
      return null;
    } finally {
      _profileImporting = false;
      _profileImportCancel = null;
    }
  }

  /// Hearts every library song whose YouTube ID appears in [favoriteIds] and
  /// returns how many hearts were newly set. Songs that are already favorited
  /// are left untouched.
  Future<int> _restoreProfileFavorites(Set<String> favoriteIds) async {
    var restored = 0;
    if (favoriteIds.isEmpty) return restored;
    for (final song in library.songs) {
      final videoId = LibraryProfile.videoIdOf(song);
      if (videoId == null || !favoriteIds.contains(videoId)) continue;
      if (isFavorite(song.id)) continue;
      await toggleFavorite(song.id, song: song);
      restored++;
    }
    return restored;
  }

  /// Recreates the profile's online-only favorites as stream references and
  /// hearts any matching song that already exists as a local download.
  /// Nothing is downloaded here; returns how many favorites were newly set.
  Future<int> _restoreOnlineFavorites(
    List<ProfileOnlineFavorite> favorites,
  ) async {
    var restored = 0;
    if (favorites.isEmpty) return restored;
    final libraryByVideoId = <String, Song>{};
    for (final song in library.songs) {
      final videoId = LibraryProfile.videoIdOf(song);
      if (videoId != null) libraryByVideoId[videoId] = song;
    }
    for (final fav in favorites) {
      final existing = libraryByVideoId[fav.videoId];
      if (existing != null) {
        // The song is already downloaded here; heart it instead of adding a
        // second stream reference for the same video.
        if (isFavorite(existing.id)) continue;
        await toggleFavorite(existing.id, song: existing);
        restored++;
        continue;
      }
      final streamId = 'stream_${fav.videoId}';
      if (isFavorite(streamId)) continue;
      final title = fav.title.isEmpty ? fav.videoId : fav.title;
      final song = Song(
        id: streamId,
        title: title,
        fileName: '$title [${fav.videoId}].m4a',
        size: 200 * 16000,
        checksum: streamId,
        sourceDeviceId: 'stream',
        artwork: fav.artwork,
        artist: fav.artist,
        addedAt: DateTime.now(),
      );
      await identity.registerOnlineSongs([song]);
      await toggleFavorite(streamId, song: song);
      restored++;
    }
    return restored;
  }

  final _inFlightAddFromLink =
      <String, Future<({Song? song, String? error})>>{};

  Future<String?> addFromLink(
    String url, {
    YoutubeStatusCallback? onStatus,
    YoutubeProgressCallback? onProgress,
    DownloadCancellation? cancel,
    int? videoHeight,
  }) async {
    final result = await _downloadLink(
      url,
      onStatus: onStatus,
      onProgress: onProgress,
      cancel: cancel,
      videoHeight: videoHeight,
    );
    return result.error;
  }

  Future<({Song? song, String? error})> _downloadLink(
    String url, {
    YoutubeStatusCallback? onStatus,
    YoutubeProgressCallback? onProgress,
    DownloadCancellation? cancel,
    int? videoHeight,
  }) async {
    // Audio and video downloads of one link are different jobs.
    final key = '$url#${videoHeight ?? 'audio'}';
    final existing = _inFlightAddFromLink[key];
    if (existing != null) return existing;

    final future = _addFromLinkInternal(
      url,
      onStatus: onStatus,
      onProgress: onProgress,
      cancel: cancel,
      videoHeight: videoHeight,
    );
    _inFlightAddFromLink[key] = future;
    try {
      return await future;
    } finally {
      _inFlightAddFromLink.remove(key);
    }
  }

  Future<({Song? song, String? error})> _addFromLinkInternal(
    String url, {
    YoutubeStatusCallback? onStatus,
    YoutubeProgressCallback? onProgress,
    DownloadCancellation? cancel,
    int? videoHeight,
  }) async {
    // A timeout stops the worker too. Keep that separate from the caller's
    // token so the UI can distinguish a timeout from pressing Cancel.
    final worker = DownloadCancellation();
    final detach = cancel?.onCancel(worker.cancel);
    try {
      worker.throwIfCancelled();
      final download = !kIsWeb && Platform.isAndroid
          ? youtube.scrapeAndAddWithEmbeddedYtDlp(
              library,
              url,
              onStatus: onStatus,
              onProgress: onProgress,
              cancel: worker,
            )
          : youtube.scrapeAndAddWithYtDlp(
              library,
              url,
              onStatus: onStatus,
              onProgress: onProgress,
              cancel: worker,
              videoHeight: videoHeight,
            );
      final song = await download.timeout(
        Duration(minutes: videoHeight == null ? 7 : 20),
        onTimeout: () {
          worker.cancel();
          throw TimeoutException('Download timed out');
        },
      );
      if (song == null) {
        return (song: null, error: 'That track is already in your library.');
      }
      _postMessage('Added "${song.title}".');
      return (song: song, error: null);
    } on DownloadCancelledException {
      return (song: null, error: 'Cancelled.');
    } catch (e) {
      debugPrint('[pearmusic] yt-dlp download failed: $e');
      return (song: null, error: _friendlyDownloadError(e));
    } finally {
      detach?.call();
    }
  }

  Future<List<YouTubeSearchResult>> searchYouTube(String query) {
    return YouTubeSearchService.search(query);
  }

  Future<({Song? song, String? error})> downloadAndGetYouTubeSong(
    YouTubeSearchResult result, {
    YoutubeProgressCallback? onProgress,
    DownloadCancellation? cancel,
    int? videoHeight,
  }) => _downloadLink(
    result.url,
    onProgress: onProgress,
    cancel: cancel,
    videoHeight: videoHeight,
  );

  String _friendlyDownloadError(Object e) {
    if (e is TimeoutException) {
      return 'Download took too long. Try again in a few minutes.';
    }
    final s = e.toString().toLowerCase();
    if (s.contains('not installed')) {
      return 'yt-dlp is not installed on this device. On the PC install it '
          'with: winget install yt-dlp.yt-dlp  (the phone has it built in).';
    }
    if (s.contains('yt-dlp')) {
      return 'yt-dlp could not download this link. Try again, or check your '
          'internet connection.';
    }
    if (s.contains('403') ||
        s.contains('forbidden') ||
        s.contains('sign in to confirm')) {
      return 'The source blocked this request (it may ask for verification). '
          'Wait a while and try again.';
    }
    return 'Download failed: $e';
  }

  Future<void> playPlaylist(
    Playlist playlist, {
    bool shuffle = false,
    math.Random? random,
  }) async {
    final songs = [
      for (final id in playlist.songIds)
        if (findSongById(id) != null) findSongById(id)!,
    ];
    if (songs.isEmpty) {
      _postMessage('This playlist is empty.');
      return;
    }
    await _playCollection(
      songs,
      sourceId: 'playlist:${playlist.id}',
      sourceTitle: playlist.name,
      shuffle: shuffle,
      random: random,
    );
  }

  Future<void> playLikedSongs({bool shuffle = false}) => _playCollection(
    favoriteSongs,
    sourceId: 'favorites',
    sourceTitle: 'Liked songs',
    shuffle: shuffle,
  );

  Future<void> _playCollection(
    List<Song> songs, {
    required String sourceId,
    required String sourceTitle,
    required bool shuffle,
    math.Random? random,
  }) async {
    if (songs.isEmpty) return;
    var startIndex = 0;
    if (shuffle) {
      if (!player.shuffle) {
        player.toggleShuffle();
      }
      if (songs.length > 1) {
        startIndex = (random ?? math.Random()).nextInt(songs.length);
      }
    }
    await player.playSong(
      songs[startIndex],
      queue: songs,
      initialIndex: startIndex,
      sourceId: sourceId,
      sourceTitle: sourceTitle,
    );
  }

  Future<void> removeSong(Song song) async {
    player.removeSongsFromQueue({song.id});
    await identity.removeFavorite(song.id);
    await library.removeSong(song.id);
    _pruneHistory();
    _postMessage('Removed "${song.title}"');
  }

  Future<void> removeSongs(List<Song> songs) async {
    final songIds = songs.map((s) => s.id).toSet();
    player.removeSongsFromQueue(songIds);
    await identity.removeFavorites(songIds);
    await library.removeSongs(songIds);
    _pruneHistory();
    _postMessage('Removed ${songs.length} ${songs.length == 1 ? "song" : "songs"}');
    notifyListeners();
  }

  void playNext(Song song) {
    player.playNext(song);
    _postMessage('Playing "${song.title}" next');
  }

  void addToQueue(Song song) {
    player.addToQueue(song);
    _postMessage('Added "${song.title}" to queue');
  }

  void addSongsToQueue(List<Song> songs, {bool playNext = false}) {
    if (songs.isEmpty) return;
    player.addSongsToQueue(songs, playNext: playNext);
    _postMessage('Added ${songs.length} ${songs.length == 1 ? "song" : "songs"} to queue');
  }

  // ---------- settings ----------

  Future<void> updateSynthesizerBar(bool val) async {
    // Skip the app-wide rebuild when nothing changes.
    if (identity.synthesizerBar == val) return;
    await identity.setSynthesizerBar(val);
    notifyListeners();
  }

  Future<void> updateMiniVisualizer(bool val) async {
    if (identity.miniVisualizer == val) return;
    await identity.setMiniVisualizer(val);
    notifyListeners();
  }

  Future<void> updateColorGrade(int val) async {
    if (identity.colorGrade == val) return;
    await identity.setColorGrade(val);
    notifyListeners();
  }

  Future<void> updateSoftBlur(bool val) async {
    if (identity.softBlur == val) return;
    await identity.setSoftBlur(val);
    notifyListeners();
  }

  Future<void> updateResourceOverlay(bool val) async {
    if (identity.resourceOverlay == val) return;
    await identity.setResourceOverlay(val);
    notifyListeners();
  }

  Future<void> updateBeatSparks(bool val) async {
    if (identity.beatSparks == val) return;
    await identity.setBeatSparks(val);
    notifyListeners();
  }

  Future<void> updateVisualizerGlow(bool val) async {
    await identity.setVisualizerGlow(val);
    notifyListeners();
  }

  Future<void> updateReducedEffects(bool val) async {
    await identity.setReducedEffects(val);
    notifyListeners();
  }

  // ---------- playback (delegated) ----------

  Future<void> playSong(
    Song song, {
    List<Song>? queue,
    String? sourceId,
    String? sourceTitle,
  }) =>
      player.playSong(
        song,
        queue: queue ?? getSortedSongs(library.songs),
        sourceId: sourceId ?? (queue != null ? null : 'library'),
        sourceTitle: sourceTitle,
      );
  Future<void> startRadio(Song song) => player.startRadio(song);
  bool get autoplay => player.autoplay;
  void setAutoplay(bool value) {
    player.setAutoplay(value);
    notifyListeners();
  }
  Future<void> saveStreamToLibrary(Song song) async {
    _postMessage('Downloading "${song.title}" to library…');
    final wasFav = isFavorite(song.id);
    final job = MusicDownload(song);
    downloads.start(job);
    Song? saved;
    try {
      saved = await StreamCacheManager.saveToLibrary(
        song, library, onProgress: job.update,
      );
    } finally {
      downloads.finish(job, error: saved == null ? 'Could not save this song.' : null);
    }
    if (saved != null) {
      if (wasFav && !isFavorite(saved.id)) {
        await toggleFavorite(saved.id, song: saved);
      }
      _postMessage('Added "${saved.title}" to library');
      notifyListeners();
    } else {
      _postMessage('Failed to download "${song.title}"');
    }
  }
  Future<void> togglePlayback() => player.toggle();
  Future<void> nextTrack() => player.next(userAction: true);
  Future<void> previousTrack() => player.previous();
  Future<void> toggleLoop() => player.toggleLoop();
  void toggleShuffle() => player.toggleShuffle();
  void reorderQueue(int oldIndex, int newIndex) =>
      player.reorderQueue(oldIndex, newIndex);
  void removeFromQueue(int index) => player.removeFromQueue(index);
  Future<void> seek(Duration d) => player.seek(d);
  Future<void> setVolume(double v) => player.setVolume(v);
  Future<void> setPlaybackSpeed(double speed) => player.setSpeed(speed);


  void _postMessage(String text) {
    if (!_messages.isClosed) _messages.add(text);
  }

  @override
  void dispose() {
    _disposed = true;
    if (_isLifecycleObserved) {
      try {
        WidgetsBinding.instance.removeObserver(this);
        _isLifecycleObserved = false;
      } catch (_) {}
    }
    for (final remove in _removeNotifierListeners) {
      remove();
    }
    _removeNotifierListeners.clear();
    for (final s in _subs) {
      s.cancel();
    }
    _subs.clear();
    _messages.close();
    super.dispose();
  }
}

/// Lookup tables for matching playlist entries against the library, built
/// once per import instead of scanning every song for every entry.
class _PlaylistMatchIndex {
  final Map<String, Song> _byPath = {};
  final Map<String, Song> _byBaseName = {};
  final Map<String, Song> _byTitle = {};
  final Map<String, Song> _byVideoId = {};

  _PlaylistMatchIndex(AppController controller) {
    for (final song in controller.library.songs) {
      _byPath.putIfAbsent(
        p.normalize(controller.library.songFile(song).path).toLowerCase(),
        () => song,
      );
      _byBaseName.putIfAbsent(song.fileName.toLowerCase(), () => song);
      add(song);
    }
    for (final song in controller.identity.knownOnlineSongs.values) {
      add(song);
    }
  }

  /// Registers [song] under its title (and [title] when the playlist used a
  /// different spelling) and its YouTube ID. Library songs added first win.
  void add(Song song, {String? title}) {
    _byTitle.putIfAbsent(song.lowerTitle, () => song);
    if (title != null && title.isNotEmpty) {
      _byTitle.putIfAbsent(title.toLowerCase(), () => song);
    }
    final videoId = song.id.startsWith('stream_')
        ? song.id.substring('stream_'.length)
        : LibraryProfile.videoIdOf(song);
    if (videoId != null) _byVideoId.putIfAbsent(videoId, () => song);
  }

  Song? byPath(String target) {
    final normalized = p.normalize(target).toLowerCase();
    // Playlists written on Windows use backslashes, which are not
    // separators elsewhere, so take the name after either one.
    final base = normalized.split(RegExp(r'[\\/]')).last;
    return _byPath[normalized] ?? _byBaseName[base];
  }

  Song? byTitle(String title) => _byTitle[title.toLowerCase()];

  Song? byVideoId(String videoId) => _byVideoId[videoId];
}
