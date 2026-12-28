import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:peerm_app/services/library_service.dart';

Map<String, dynamic> _songJson(String id) => {
      'id': id,
      'title': 'Song $id',
      'fileName': '$id.mp3',
      'size': 4,
      'checksum': 'sum_$id',
      'addedAt': DateTime(2026, 9, 29).toIso8601String(),
    };

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('peerm-library-persist');
    Directory(p.join(tempDir.path, 'library')).createSync(recursive: true);
  });

  tearDown(() async {
    try {
      await tempDir.delete(recursive: true);
    } catch (_) {}
  });

  void writeAudio(String id) =>
      File(p.join(tempDir.path, 'library', '$id.mp3')).writeAsBytesSync([1, 2, 3, 4]);

  test('startup joins disk checks and playlist reads before pruning', () async {
    writeAudio('a');
    writeAudio('b');
    final incoming = Directory(p.join(tempDir.path, 'library', '_incoming'))
      ..createSync();
    final partial = File(p.join(incoming.path, 'unfinished.part'))..createSync();
    final complete = File(p.join(incoming.path, 'complete.mp3'))..createSync();
    File(p.join(tempDir.path, 'index.json')).writeAsStringSync(jsonEncode([
      {..._songJson('a'), 'artwork': 'a' * 90000},
      _songJson('missing'),
      _songJson('b'),
    ]));
    File(p.join(tempDir.path, 'playlists.json')).writeAsStringSync(jsonEncode([
      {'id': 'p', 'name': 'Test', 'songIds': ['b', 'missing', 'a']},
    ]));
    final library = LibraryService()..debugBaseDirectory = tempDir;
    await library.init();
    expect(library.playlists.single.songIds, ['b', 'a']);
    expect(library.songs.every(library.hasSongFile), isTrue);
    expect(partial.existsSync(), isFalse);
    expect(complete.existsSync(), isTrue);
    await library.flushSaveIndex();
    library.dispose();
  });

  test('rescan skips replacements and prunes empty files on the next scan',
      () async {
    writeAudio('a');
    writeAudio('b');
    File(p.join(tempDir.path, 'index.json')).writeAsStringSync(
      jsonEncode([_songJson('a'), _songJson('b')]),
    );
    final library = LibraryService()..debugBaseDirectory = tempDir;
    addTearDown(library.dispose);
    await library.init();
    final original = library.findById('a')!;
    library.songFile(original).writeAsBytesSync([]);
    final pending = library.pruneMissingSongs();
    final replacement = original.withDuration(1000);
    library.setSongsForTesting([replacement, library.findById('b')!]);
    expect(await pending, 0);
    expect(library.findById('a'), same(replacement));
    expect(await library.pruneMissingSongs(), 1);
    expect(library.songs.single.id, 'b');
  });

  test('failed directory enumeration preserves the index and playlist',
      () async {
    writeAudio('a');
    final index = File(p.join(tempDir.path, 'index.json'))
      ..writeAsStringSync(jsonEncode([_songJson('a')]));
    File(p.join(tempDir.path, 'playlists.json')).writeAsStringSync(jsonEncode([
      {'id': 'p', 'name': 'Test', 'songIds': ['a']},
    ]));
    final library = LibraryService()..debugBaseDirectory = tempDir;
    addTearDown(library.dispose);
    await library.init();
    library.libraryDir.renameSync(p.join(tempDir.path, 'offline'));
    expect(await library.pruneMissingSongs(), 0);
    expect(library.songs.single.id, 'a');
    expect(library.playlists.single.songIds, ['a']);
    expect(jsonDecode(index.readAsStringSync()), [_songJson('a')]);
  });

  test('an unreadable index is kept aside instead of being overwritten',
      () async {
    final index = File(p.join(tempDir.path, 'index.json'))
      ..writeAsStringSync('[{"id": "a", "title": "trunc');

    final lib = LibraryService()..debugBaseDirectory = tempDir;
    await lib.init();

    expect(lib.songs, isEmpty);
    final kept = File('${index.path}.corrupt');
    expect(kept.existsSync(), isTrue);
    expect(kept.readAsStringSync(), '[{"id": "a", "title": "trunc');
  });

  test('large index keeps Unicode and covers across a streamed rewrite', () async {
    final index = File(p.join(tempDir.path, 'index.json'));
    final cover = 'a' * 90000;
    writeAudio('a');
    writeAudio('b');
    await index.writeAsString(jsonEncode([
      {..._songJson('a'), 'title': '夜空', 'artwork': cover},
      _songJson('missing'),
      {..._songJson('b'), 'artist': 'Étoile', 'artwork': cover},
    ]));

    final library = LibraryService()..debugBaseDirectory = tempDir;
    await library.init();
    expect(library.songs.first.artwork, same(library.songs.last.artwork));
    await library.flushSaveIndex();
    final saved = jsonDecode(await index.readAsString()) as List;
    expect(saved.map((item) => item['id']), ['a', 'b']);
    expect(saved.first['title'], '夜空');
    expect(saved.last['artist'], 'Étoile');
    expect(saved.last['artwork'], cover);
    expect(File('${index.path}.tmp').existsSync(), isFalse);
    library.dispose();
  });

  test('one malformed entry does not cost the rest of the library', () async {
    writeAudio('a');
    writeAudio('b');
    File(p.join(tempDir.path, 'index.json')).writeAsStringSync(jsonEncode([
      _songJson('a'),
      {'id': 'broken', 'title': 42},
      _songJson('b'),
    ]));

    final lib = LibraryService()..debugBaseDirectory = tempDir;
    await lib.init();

    expect(lib.songs.map((s) => s.id), ['a', 'b']);
    expect(File(p.join(tempDir.path, 'index.json.corrupt')).existsSync(), isTrue);
  });

  test('songs whose files are gone are still dropped at startup', () async {
    writeAudio('a');
    File(p.join(tempDir.path, 'index.json'))
        .writeAsStringSync(jsonEncode([_songJson('a'), _songJson('gone')]));

    final lib = LibraryService()..debugBaseDirectory = tempDir;
    await lib.init();

    expect(lib.songs.map((s) => s.id), ['a']);
  });

  test('a saved online song keeps its artist across a restart', () async {
    final lib = LibraryService()..debugBaseDirectory = tempDir;
    await lib.init();
    final src = File(p.join(tempDir.path, 'src.mp3'))
      ..writeAsBytesSync([9, 8, 7, 6]);

    final added = await lib.addScrapedFile(
      src,
      title: 'Track - Someone',
      artist: '  Someone ',
    );
    expect(added?.artist, 'Someone');
    await lib.flushSaveIndex();

    final reloaded = LibraryService()..debugBaseDirectory = tempDir;
    await reloaded.init();
    expect(reloaded.songs.single.artist, 'Someone');
    expect(reloaded.songs.single.lowerArtist, 'someone');
  });
}
