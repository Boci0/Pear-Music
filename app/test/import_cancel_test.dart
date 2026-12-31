import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:peerm_app/controllers/app_controller.dart';
import 'package:peerm_app/models/song.dart';
import 'package:peerm_app/services/identity_service.dart';
import 'package:peerm_app/services/library_service.dart';
import 'package:peerm_app/services/player_service.dart';
import 'package:peerm_app/services/youtube_search_service.dart';
import 'package:peerm_app/services/youtube_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _LocalDownloads extends YoutubeService {
  _LocalDownloads(this.dir);
  final Directory dir;
  int count = 0;
  bool cancelLast = true;

  @override
  Future<Song?> scrapeAndAddWithYtDlp(
    LibraryService library,
    String url, {
    String? preferredArtwork,
    String? artist,
    YoutubeStatusCallback? onStatus,
    YoutubeProgressCallback? onProgress,
    DownloadCancellation? cancel,
    int? videoHeight,
  }) async {
    count++;
    final id = Uri.parse(url).queryParameters['v']!;
    final source = File('${dir.path}/[$id].mp3')..writeAsStringSync('song $id');
    final song = await library.addScrapedFile(source, title: id);
    if (count == 2 && cancelLast) {
      await library.addLocalFiles([
        File('${dir.path}/other.mp3')..writeAsStringSync('unrelated'),
      ]);
      cancel!.cancel();
    }
    return song;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late LibraryService library;
  late AppController app;
  late _LocalDownloads youtube;
  late Song existing;
  late File backup;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('pear_cancel');
    SharedPreferences.setMockInitialValues({});
    final identity = IdentityService(await SharedPreferences.getInstance());
    library = LibraryService()..debugBaseDirectory = dir;
    await library.init();
    youtube = _LocalDownloads(dir);
    app = AppController(
      identity: identity,
      library: library,
      player: PlayerService(library, identity: identity),
      youtube: youtube,
    );
    existing = (await library.addLocalFiles([
      File('${dir.path}/existing.mp3')..writeAsStringSync('existing'),
    ])).single;
    final list = await library.createPlaylist('Keep');
    await library.addSongToPlaylist(list.id, existing.id);
    backup = File('${dir.path}/profile.m3u')
      ..writeAsStringSync('''#EXTM3U
#PEARMUSIC-LIBRARY-PROFILE
#EXTINF:-1,First
https://www.youtube.com/watch?v=aaaaaaaaaaa
#FAVORITE aaaaaaaaaaa
#EXTINF:-1,Second
https://www.youtube.com/watch?v=bbbbbbbbbbb
#PEARMUSIC-ONLINE-FAVORITES
#EXTINF:-1,Online
https://www.youtube.com/watch?v=ccccccccccc
''');
  });
  tearDown(() async {
    await library.flushSaveIndex();
    await dir.delete(recursive: true);
  });

  test('pre-cancelled link never starts a worker or blocks a retry', () async {
    final token = DownloadCancellation()..cancel();
    const url = 'https://example.invalid/watch?v=aaaaaaaaaaa';
    expect(await app.addFromLink(url, cancel: token), 'Cancelled.');
    expect(youtube.count, 0);
    expect(await app.addFromLink(url), isNull);
    expect(youtube.count, 1);
  });

  test(
    'shared downloads return the exact song and never guess duplicates',
    () async {
      final track = YouTubeSearchResult(
        videoId: 'aaaaaaaaaaa',
        title: 'existing',
        author: 'Sample',
      );
      final first = app.downloadAndGetYouTubeSong(track);
      final second = app.addFromLink(track.url);
      final result = await first;
      expect(await second, isNull);
      expect(youtube.count, 1);
      expect(result.song?.title, track.videoId);
      expect(result.error, isNull);

      youtube.cancelLast = false;
      final duplicate = await app.downloadAndGetYouTubeSong(track);
      expect(duplicate.song, isNull);
      expect(duplicate.error, contains('already in your library'));
      expect(library.songs, hasLength(2));
    },
  );

  test('cancellation only stops live workers and is idempotent', () {
    final token = DownloadCancellation();
    final stopped = <String>[];
    final detach = token.onCancel(() => stopped.add('completed'));
    detach();
    token.onCancel(() => stopped.add('running'));
    token.cancel();
    token.cancel();
    // Startup finished after the user pressed Cancel.
    token.onCancel(() => stopped.add('starting'))();
    expect(stopped, ['running', 'starting']);
    expect(token.throwIfCancelled, throwsA(isA<DownloadCancelledException>()));
  });

  test('pre-cancelled downloads skip tool setup and file copies', () async {
    final token = DownloadCancellation()..cancel();
    await expectLater(
      YoutubeService().scrapeAndAddWithYtDlp(
        library,
        'https://example.invalid',
        cancel: token,
      ),
      throwsA(isA<DownloadCancelledException>()),
    );
    expect(library.songs.single.id, existing.id);
  });

  test('a failed playlist scan rolls back copies before commit', () async {
    final source = File('${dir.path}/scan.mp3')..writeAsStringSync('scan');
    final list = File('${dir.path}/scan.m3u')
      ..writeAsStringSync('#EXTM3U\nscan.mp3\nsecond.mp3\n');
    var copied = false;
    final result = await app.importPlaylistsFromM3u(
      filePaths: [list.path],
      onProgress: (done, total) {
        if (done == 1) {
          copied = library.songs.length == 2;
          throw const FileSystemException('Interrupted scan');
        }
      },
    );
    expect(copied, isTrue);
    expect(result, isNull);
    expect(app.isPlaylistImporting, isFalse);
    expect(library.songs.single.id, existing.id);
    expect(library.playlists.single.songIds, [existing.id]);
    expect(source.readAsStringSync(), 'scan');
  });

  test(
    'cancel during the final backup copy rolls back only its own songs',
    () async {
      final result = await app.importLibraryProfile(backupPath: backup.path);
      expect(result?.cancelled, isTrue);
      expect(result?.added, 0);
      expect(youtube.count, 2);
      expect(
        library.songs.map((s) => s.title),
        unorderedEquals(['existing', 'other']),
      );
      expect(library.playlists.single.songIds, [existing.id]);
      expect(app.identity.knownOnlineSongs, isEmpty);
      expect(library.deferIndexSaves, isFalse);
      expect(app.isProfileImporting, isFalse);
      expect(
        library.libraryDir.listSync().whereType<File>().where(
          (f) => f.path.endsWith('.mp3'),
        ),
        hasLength(2),
      );
      final reopened = LibraryService()..debugBaseDirectory = dir;
      await reopened.init();
      expect(
        reopened.songs.map((s) => s.title),
        unorderedEquals(['existing', 'other']),
      );
    },
  );

  test(
    'cancel before reading backup does no work and a retry succeeds',
    () async {
      final cancelled = await app.importLibraryProfile(
        backupPath: backup.path,
        onStatus: (_) => app.cancelLibraryProfileImport(),
      );
      expect(cancelled?.cancelled, isTrue);
      expect(youtube.count, 0);
      youtube.cancelLast = false;
      final result = await app.importLibraryProfile(backupPath: backup.path);
      expect(result?.added, 2);
      expect(result?.cancelled, isFalse);
      expect(
        app.isFavorite(
          library.songs.firstWhere((s) => s.title == 'aaaaaaaaaaa').id,
        ),
        isTrue,
      );
    },
  );

  test(
    'late playlist cancellation removes new copies and no source files',
    () async {
      final source = File('${dir.path}/source.mp3')
        ..writeAsStringSync('new copy');
      final first = File('${dir.path}/one.m3u')
        ..writeAsStringSync(
          '#EXTM3U\nsource.mp3\nhttps://www.youtube.com/watch?v=ccccccccccc\n',
        );
      final second = File('${dir.path}/two.m3u')
        ..writeAsStringSync('#EXTM3U\n${existing.fileName}\n');
      final token = DownloadCancellation();
      final paths = [first.path, second.path];
      final result = await app.importPlaylistsFromM3u(
        filePaths: paths,
        cancel: token,
        onProgress: (done, total) {
          if (done == 1 && total == 1) token.cancel();
        },
      );
      expect(result?.cancelled, isTrue);
      expect(result?.songs, 0);
      expect(library.songs.single.id, existing.id);
      expect(source.readAsStringSync(), 'new copy');
      expect(library.playlists.single.songIds, [existing.id]);
      expect(app.identity.knownOnlineSongs, isEmpty);
      final retry = await app.importPlaylistsFromM3u(filePaths: paths);
      expect(retry?.playlists, 2);
      expect(retry?.songs, 3);
      expect(library.songs, hasLength(2));
      expect(app.identity.knownOnlineSongs, contains('stream_ccccccccccc'));
    },
  );
}
