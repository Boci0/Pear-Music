import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../models/song.dart';
import 'http_client_factory.dart';
import 'lyrics_service.dart';

/// Lyrics from NetEase Cloud Music, used next to LRCLIB mainly for its
/// word-by-word timing (its "yrc" lyrics), which LRCLIB almost never has.
///
/// This is an unofficial source: every failure (no network, a changed API,
/// no match) simply returns null and the app carries on with what it has.
class NeteaseLyrics {
  NeteaseLyrics._();

  /// Word timing is only trusted when the NetEase recording is within this
  /// of the file's length; otherwise its timing would not line up.
  static const Duration wordTimingTolerance = Duration(seconds: 3);

  static HttpClient? _httpClient;
  static HttpClient get _client =>
      _httpClient ??= PearHttpClientFactory.create(
        connectionTimeout: const Duration(seconds: 8),
      );

  /// A translated title in brackets can hide the original release.
  /// Keep the complete title for scoring, even when searching by its prefix.
  @visibleForTesting
  static Set<String> searchTitles(String title) {
    final first = title.split(' - ').first.trim();
    final bare = first.split(RegExp(r'[（(]')).first.trim();
    return {
      if (title.isNotEmpty) title,
      if (first.isNotEmpty) first,
      if (bare.runes.length >= 3) bare,
    };
  }

  /// Lyrics for [song] as LRC text (enhanced with word tags when NetEase has
  /// word timing that fits [duration]), or null. With [wordTimingOnly] a
  /// match without usable word timing also returns null.
  static Future<NeteaseResult?> fetch(
    Song song, {
    Duration? duration,
    bool wordTimingOnly = false,
    bool Function(String lrc)? acceptsTiming,
  }) async {
    try {
      final title = LyricsService.cleanTrackTitle(song.title);
      final found = <NeteaseSong>[];
      for (final q in searchTitles(title)) {
        found.addAll(await _search(q));
      }
      if (wordTimingOnly) {
        if (duration == null) return null;
        return await findWordTiming(
          found, title, duration, (pick) => _lyricsFor(pick, duration, true),
          acceptsTiming: acceptsTiming,
        );
      }
      final pick = pickSong(found, title, duration: duration);
      if (pick == null) return null;
      return await _lyricsFor(pick, duration, false);
    } catch (e) {
      debugPrint('[NeteaseLyrics] lookup failed: $e');
    }
    return null;
  }

  /// Duplicate releases can carry different lyrics. Keep the original
  /// confidence checks and only try distinct recordings within tolerance.
  @visibleForTesting
  static Future<NeteaseResult?> findWordTiming(
    List<NeteaseSong> found,
    String title,
    Duration duration,
    Future<NeteaseResult?> Function(NeteaseSong) load, {
    bool Function(String lrc)? acceptsTiming,
  }) async {
    final remaining = found.where((song) =>
        (song.duration - duration).abs() <= wordTimingTolerance).toList();
    for (var attempt = 0; attempt < 3; attempt++) {
      final pick = pickSong(remaining, title, duration: duration);
      if (pick == null) break;
      remaining.removeWhere((song) => song.id == pick.id);
      final result = await load(pick).timeout(const Duration(seconds: 4));
      if (result != null &&
          result.hasWordTiming &&
          (acceptsTiming == null || acceptsTiming(result.lrc))) {
        return result;
      }
    }
    return null;
  }

  static Future<NeteaseResult?> _lyricsFor(
    NeteaseSong pick, Duration? duration, bool wordTimingOnly,
  ) async {
    final lyric = await _getJson(
      Uri.https('music.163.com', '/api/song/lyric', {
        'id': '${pick.id}',
        'lv': '1',
        'yv': '1',
        'tv': '-1',
      }),
    );
    if (lyric is! Map) return null;
    final yrc = (lyric['yrc'] as Map?)?['lyric'] as String?;
    final lrc = (lyric['lrc'] as Map?)?['lyric'] as String?;

    final lengthFits = duration != null &&
        (pick.duration - duration).abs() <= wordTimingTolerance;
    if (yrc != null && yrc.trim().isNotEmpty && lengthFits) {
      final converted = yrcToEnhancedLrc(yrc, plainLrc: lrc);
      if (converted.isNotEmpty) {
        return NeteaseResult(converted, hasWordTiming: true);
      }
    }
    if (wordTimingOnly) return null;
    if (lrc != null && lrc.trim().isNotEmpty) {
      final cleaned = dropCredits(lrc);
      if (cleaned.trim().isNotEmpty) {
        return NeteaseResult(cleaned, hasWordTiming: false);
      }
    }
    return null;
  }

  static Future<List<NeteaseSong>> _search(String query) async {
    final data = await _getJson(
      Uri.https('music.163.com', '/api/cloudsearch/pc', {
        's': query,
        'type': '1',
        'limit': '10',
      }),
    );
    if (data is! Map) return const [];
    final songs = (data['result'] as Map?)?['songs'];
    if (songs is! List) return const [];
    return [
      for (final s in songs)
        if (s is Map && s['id'] is int)
          NeteaseSong(
            id: s['id'] as int,
            name: (s['name'] as String?) ?? '',
            artists: [
              for (final a in (s['ar'] as List? ?? const []))
                if (a is Map && a['name'] is String) a['name'] as String,
            ].join(', '),
            duration: Duration(milliseconds: (s['dt'] as num?)?.toInt() ?? 0),
          ),
    ];
  }

  static Future<Object?> _getJson(Uri uri) async {
    final req = await _client.getUrl(uri).timeout(const Duration(seconds: 8));
    req.headers
      ..set('User-Agent', 'Mozilla/5.0')
      ..set('Referer', 'https://music.163.com/');
    final res = await req.close().timeout(const Duration(seconds: 8));
    if (res.statusCode != 200) {
      await res.drain<void>();
      return null;
    }
    final body = await res
        .transform(utf8.decoder)
        .join()
        .timeout(const Duration(seconds: 8));
    return jsonDecode(body);
  }

  /// The search result that is this song, judged like LRCLIB results (title
  /// first, then length, then artist), or null when none is a safe match.
  @visibleForTesting
  static NeteaseSong? pickSong(
    List<NeteaseSong> found,
    String title, {
    Duration? duration,
  }) {
    NeteaseSong? best;
    var bestScore = double.negativeInfinity;
    for (final s in found) {
      final c = s.asCandidate();
      if (!LyricsService.isConfidentMatch(c, title, duration: duration)) continue;
      final score = LyricsService.matchScore(c, title, duration: duration);
      if (score > bestScore) {
        best = s;
        bestScore = score;
      }
    }
    return best;
  }

  static final RegExp _yrcLine = RegExp(r'^\[(\d+),(\d+)\](.*)$');
  /// A word runs up to the next timing mark, so words with brackets in them
  /// ("(Cover us)") stay whole.
  static final RegExp _yrcWord = RegExp(
    r'\((\d+),(\d+),\d+\)(.*?)(?=\(\d+,\d+,\d+\)|$)',
  );

  /// Credit lines NetEase puts at the top ("作词 : …", "Composer: …").
  static final RegExp _credit = RegExp(
    r'^\s*(作词|作曲|编曲|作詞|編曲|制作人|混音|母带|和声|录音|监制|出品|策划|统筹|'
    r'lyrics|lyricist|composer|arranger|producer|vocal|mix|master)\w*\s*[:：]',
    caseSensitive: false,
  );

  /// Converts NetEase word-timed lyrics (`[lineStart,lineLength](wordStart,
  /// wordLength,0)word…`, all in milliseconds) into LRC with `<mm:ss.xxx>`
  /// word tags, which the app already reads. A word that stops before the
  /// next one begins gets an end mark, so held notes and pauses keep their
  /// real length.
  ///
  /// Word data sometimes leaves out the space between two words ("I'm" and
  /// "going" glued together). With [plainLrc], NetEase's plain version of the
  /// same lyrics, a line whose letters match the plain line exactly gets its
  /// spaces back from it.
  @visibleForTesting
  static String yrcToEnhancedLrc(String yrc, {String? plainLrc}) {
    final plain = plainLrc == null ? const <int, String>{} : _plainLines(plainLrc);
    final out = StringBuffer();
    for (final raw in const LineSplitter().convert(yrc)) {
      final line = raw.trim();
      final m = _yrcLine.firstMatch(line);
      if (m == null) continue; // JSON credit blocks and blank lines
      final words = _yrcWord.allMatches(m.group(3)!).toList();
      if (words.isEmpty) continue;
      final text = words.map((w) => w.group(3)!).join();
      if (text.trim().isEmpty || _credit.hasMatch(text)) continue;
      final lineStart = int.parse(m.group(1)!);
      final texts = _respaced(
        [for (final w in words) w.group(3)!],
        _plainNear(plain, lineStart),
      );

      out.write('[${_stamp(int.parse(m.group(1)!))}]');
      for (var i = 0; i < words.length; i++) {
        final start = int.parse(words[i].group(1)!);
        final end = start + int.parse(words[i].group(2)!);
        out.write('<${_stamp(start)}>${texts[i]}');
        final nextStart =
            i + 1 < words.length ? int.parse(words[i + 1].group(1)!) : null;
        // Mark the end when the word stops short of the next one (or is the
        // last), so the glow holds for exactly as long as it is sung.
        if (nextStart == null || nextStart - end > 50) {
          out.write('<${_stamp(end)}>');
        }
      }
      out.writeln();
    }
    return out.toString();
  }

  /// Plain LRC lines by start time in milliseconds.
  static Map<int, String> _plainLines(String lrc) {
    final result = <int, String>{};
    final re = RegExp(r'^\[(\d+):(\d+)(?:[.:](\d+))?\](.*)$');
    for (final line in const LineSplitter().convert(lrc)) {
      final m = re.firstMatch(line.trim());
      if (m == null) continue;
      final frac = m.group(3) ?? '0';
      final ms = int.parse(m.group(1)!) * 60000 +
          int.parse(m.group(2)!) * 1000 +
          int.parse(frac.padRight(3, '0').substring(0, 3));
      result[ms] = m.group(4)!.trim();
    }
    return result;
  }

  static String? _plainNear(Map<int, String> plain, int ms) {
    String? best;
    var bestGap = 600;
    plain.forEach((at, text) {
      final gap = (at - ms).abs();
      if (gap < bestGap) {
        bestGap = gap;
        best = text;
      }
    });
    return best;
  }

  /// [words] with a space added after each word that [plain] has one after.
  /// Returns [words] untouched unless the two hold exactly the same letters.
  @visibleForTesting
  static List<String> respaced(List<String> words, String? plain) =>
      _respaced(words, plain);

  static List<String> _respaced(List<String> words, String? plain) {
    if (plain == null || plain.isEmpty) return words;
    String strip(String s) => s.replaceAll(RegExp(r'\s+'), '');
    if (strip(words.join()) != strip(plain)) return words;
    // For each letter of the plain line, whether a space follows it.
    final spaceAfter = <bool>[];
    for (final r in plain.runes) {
      final isSpace = String.fromCharCode(r).trim().isEmpty;
      if (isSpace) {
        if (spaceAfter.isNotEmpty) spaceAfter[spaceAfter.length - 1] = true;
      } else {
        spaceAfter.add(false);
      }
    }
    final result = <String>[];
    var at = 0;
    for (var wi = 0; wi < words.length; wi++) {
      final w = words[wi];
      final nextHasSpace =
          wi + 1 < words.length &&
          words[wi + 1].isNotEmpty &&
          words[wi + 1].substring(0, 1).trim().isEmpty;
      final letters = strip(w).runes.length;
      at += letters;
      final needs =
          at > 0 &&
          at <= spaceAfter.length &&
          spaceAfter[at - 1] &&
          !nextHasSpace &&
          !(w.isNotEmpty && w.substring(w.length - 1).trim().isEmpty);
      result.add(needs ? '$w ' : w);
    }
    return result;
  }

  /// Plain NetEase LRC without its credit lines.
  @visibleForTesting
  static String dropCredits(String lrc) => const LineSplitter()
      .convert(lrc)
      .where((l) {
        final text = l.replaceAll(RegExp(r'^(\[[^\]]*\])+'), '');
        return !_credit.hasMatch(text);
      })
      .join('\n');

  static String _stamp(int ms) {
    final m = ms ~/ 60000;
    final s = (ms % 60000) ~/ 1000;
    final f = ms % 1000;
    return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}'
        '.${f.toString().padLeft(3, '0')}';
  }
}

class NeteaseResult {
  final String lrc;
  final bool hasWordTiming;
  const NeteaseResult(this.lrc, {required this.hasWordTiming});
}

@visibleForTesting
class NeteaseSong {
  final int id;
  final String name;
  final String artists;
  final Duration duration;

  const NeteaseSong({
    required this.id,
    required this.name,
    required this.artists,
    required this.duration,
  });

  LrcCandidate asCandidate() => LrcCandidate(
    id: id,
    trackName: name,
    artistName: artists,
    albumName: '',
    duration: duration.inMilliseconds / 1000,
    hasSyncedLyrics: true,
  );
}
