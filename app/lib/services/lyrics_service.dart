import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/song.dart';
import 'http_client_factory.dart';
import 'lyric_timing_borrow.dart';
import 'netease_lyrics.dart';
import 'update_service.dart';
import 'debug_log.dart';

/// A word (or syllable) with the moment it is sung, from enhanced LRC
/// `<mm:ss.xx>` tags.
class LyricWord {
  final Duration start;
  final String text;

  /// When the word stops, when the lyrics say so; otherwise it runs until the
  /// next word starts.
  final Duration? end;

  const LyricWord({required this.start, required this.text, this.end});

  LyricWord endingAt(Duration at) =>
      LyricWord(start: start, text: text, end: at);

  /// The same word moved by [by] (for a line sung again later).
  LyricWord shifted(Duration by) => LyricWord(
    start: start + by,
    text: text,
    end: end == null ? null : end! + by,
  );
}

/// A piece of a line (a word, or one character in Japanese or Chinese) and
/// when it is sung, used to light the line up as it is sung.
class LyricSpan {
  final String text;
  final Duration start;
  final Duration end;

  const LyricSpan(this.text, this.start, this.end);

  /// How far through this piece [position] is, from 0 to 1.
  double progressAt(Duration position) {
    if (position <= start) return 0;
    if (position >= end) return 1;
    return (position - start).inMicroseconds / (end - start).inMicroseconds;
  }
}

/// A single timestamped line of lyrics.
class LyricLine {
  final Duration timestamp;
  final String text;

  /// Per-word timing when the lyrics carry it, otherwise empty.
  final List<LyricWord> words;

  /// False for plain lyrics, whose timestamps are only placeholders.
  final bool timed;

  const LyricLine({
    required this.timestamp,
    required this.text,
    this.words = const [],
    this.timed = true,
  });

  @override
  String toString() =>
      '[${timestamp.inMinutes.toString().padLeft(2, '0')}:${(timestamp.inSeconds % 60).toString().padLeft(2, '0')}.${(timestamp.inMilliseconds % 1000 ~/ 10).toString().padLeft(2, '0')}] $text';

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is LyricLine &&
          runtimeType == other.runtimeType &&
          timestamp == other.timestamp &&
          text == other.text;

  @override
  int get hashCode => timestamp.hashCode ^ text.hashCode;
}

/// A candidate lyrics match from LRCLIB.
class LrcCandidate {
  final int id;
  final String trackName;
  final String artistName;
  final String albumName;
  final double duration;
  final bool hasSyncedLyrics;
  final String? syncedLyrics;
  final String? plainLyrics;

  const LrcCandidate({
    required this.id,
    required this.trackName,
    required this.artistName,
    required this.albumName,
    required this.duration,
    required this.hasSyncedLyrics,
    this.syncedLyrics,
    this.plainLyrics,
  });

  String get lyricsContent =>
      (syncedLyrics != null && syncedLyrics!.trim().isNotEmpty)
      ? syncedLyrics!
      : (plainLyrics ?? '');

  /// Extracts the first non-empty lyric line as a preview snippet.
  String get snippet {
    final content = lyricsContent;
    if (content.isEmpty) return '';
    final lines = content.split(LyricsService._lineSplitRegex);
    for (final line in lines) {
      final text = line
          .replaceAll(LyricsService._bracketContentRegex, '')
          .trim();
      if (text.isNotEmpty) {
        return text;
      }
    }
    return '';
  }
}

/// Service that parses LRC lyrics, checks local files, queries LRCLIB,
/// and caches lyrics on disk for offline playback.
class LyricsService {
  static final RegExp _lineSplitRegex = RegExp(r'\r?\n');
  static final RegExp _bracketContentRegex = RegExp(r'\[.*?\]');
  static final RegExp _tagRegex = RegExp(
    r'\[(\d{1,3}):(\d{2})(?:[.:](\d{1,3}))?\]',
  );
  static final RegExp _wordTagRegex = RegExp(
    r'<(\d{1,3}):(\d{2})(?:[.:](\d{1,3}))?>',
  );

  static int _tagMillis(RegExpMatch match) {
    final minutes = int.parse(match.group(1)!);
    final seconds = int.parse(match.group(2)!);
    final fraction = match.group(3);
    var millis = 0;
    if (fraction != null) {
      millis = switch (fraction.length) {
        1 => int.parse(fraction) * 100,
        2 => int.parse(fraction) * 10,
        _ => int.parse(fraction.substring(0, 3)),
      };
    }
    return minutes * 60000 + seconds * 1000 + millis;
  }

  /// Splits enhanced LRC text (`<00:12.00>Word <00:12.40>word`) into timed
  /// words. Returns the plain text and the words (empty when untagged).
  static (String, List<LyricWord>) _parseWords(String raw, int offsetMs) {
    final tags = _wordTagRegex.allMatches(raw).toList();
    if (tags.isEmpty) return (raw, const []);
    final words = <LyricWord>[];
    // Anything before the first tag is sung with the first tagged word.
    final lead = raw.substring(0, tags.first.start);
    for (var i = 0; i < tags.length; i++) {
      final end = i + 1 < tags.length ? tags[i + 1].start : raw.length;
      var text = raw.substring(tags[i].end, end);
      if (i == 0) text = lead + text;
      final at = Duration(
        milliseconds: math.max(0, _tagMillis(tags[i]) + offsetMs),
      );
      if (text.trim().isEmpty) {
        // A tag with no word after it marks where the previous word stops
        // (the end of a held note, or a pause before the next word). Some
        // sources time the space between two words on its own; the space
        // stays with the word before it, or the words would run together.
        if (words.isNotEmpty) {
          final last = words.last;
          words.last = LyricWord(start: last.start, text: last.text + text, end: at);
        }
        continue;
      }
      words.add(LyricWord(start: at, text: text));
    }
    final plain = raw
        .replaceAll(_wordTagRegex, '')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    return (plain, words);
  }

  static final RegExp _offsetRegex = RegExp(
    r'\[offset:\s*([+-]?\d+)\s*\]',
    caseSensitive: false,
  );
  static final RegExp _titleNoiseRegex = RegExp(
    r'\s*[\(\[](?:official\s+)?(?:music\s+)?(?:video|audio|lyric\s+video|visualizer|hd|4k|remaster(?:ed)?(?:\s+\d+)?|live)[\)\]]',
    caseSensitive: false,
  );
  static final RegExp _topicRegex = RegExp(
    r'\s+-\s+Topic$',
    caseSensitive: false,
  );

  static const int _maxMemoryEntries = 50;
  static final LinkedHashMap<String, List<LyricLine>> _memoryCache =
      LinkedHashMap<String, List<LyricLine>>();
  static final LinkedHashMap<String, String> _rawLrcCache =
      LinkedHashMap<String, String>();

  static void _setRawLrcCache(String key, String content) {
    _rawLrcCache.remove(key);
    _rawLrcCache[key] = content;
    if (_rawLrcCache.length > _maxMemoryEntries) {
      _rawLrcCache.remove(_rawLrcCache.keys.first);
    }
  }

  static void _setMemoryCache(
    String key,
    List<LyricLine> lyrics, {
    String? rawContent,
  }) {
    _memoryCache.remove(key);
    _memoryCache[key] = lyrics;
    if (rawContent != null) {
      _setRawLrcCache(key, rawContent);
    }
    if (_memoryCache.length > _maxMemoryEntries) {
      final oldestKey = _memoryCache.keys.first;
      _memoryCache.remove(oldestKey);
      _rawLrcCache.remove(oldestKey);
    }
  }

  /// Compacts in-memory parsed lyric structures during backgrounding.
  static void compactMemory() {
    _memoryCache.clear();
    _rawLrcCache.clear();
  }

  static Directory? _cacheDir;
  static HttpClient? _httpClient;
  static final Map<String, Future<List<LyricLine>>> _inFlightGetLyrics = {};
  static final Map<String, Future<void>> _atomicWriteLocks = {};
  static int _atomicWriteSeq = 0;

  @visibleForTesting
  static Future<String?> Function(Song, {Duration? duration})?
      fetchLrclibForTesting;

  /// LRCLIB asks clients to identify themselves.
  static const String _userAgent =
      'PearMusic/${UpdateService.currentVersion} '
      '(https://github.com/Boci0/Pear-Music)';

  static HttpClient get _client =>
      _httpClient ??= PearHttpClientFactory.create(
        connectionTimeout: const Duration(seconds: 8),
      );

  /// Closes the shared HTTP client on app shutdown.
  static void dispose() {
    _httpClient?.close(force: true);
    _httpClient = null;
  }

  /// Parse raw LRC or plain-text lyric content into a list of [LyricLine].
  static List<LyricLine> parseLrc(String rawContent) {
    if (rawContent.trim().isEmpty) return const [];

    final lines = rawContent.split(_lineSplitRegex);
    final result = <LyricLine>[];

    int offsetMs = 0;
    for (final line in lines) {
      final offsetMatch = _offsetRegex.firstMatch(line);
      if (offsetMatch != null) {
        offsetMs = int.tryParse(offsetMatch.group(1) ?? '0') ?? 0;
        break;
      }
    }

    bool hasTimestamp = false;

    for (final line in lines) {
      final trimmed = line.trim();
      if (trimmed.isEmpty) continue;

      final matches = _tagRegex.allMatches(trimmed).toList();
      if (matches.isNotEmpty) {
        hasTimestamp = true;
        // Text is everything after the last tag, minus any per-word timing.
        final (text, words) = _parseWords(
          trimmed.substring(matches.last.end).trim(),
          offsetMs,
        );

        final starts = [
          for (final match in matches)
            Duration(milliseconds: math.max(0, _tagMillis(match) + offsetMs)),
        ];
        // A line listed at several times (a repeated chorus) carries word
        // times for just one of them: the latest start at or before its first
        // word. Every other repeat gets those word times moved along with it.
        var wordsFor = starts.first;
        if (words.isNotEmpty) {
          for (final s in starts) {
            if (s <= words.first.start && s > wordsFor) wordsFor = s;
          }
        }
        for (final start in starts) {
          final shift = start - wordsFor;
          result.add(
            LyricLine(
              timestamp: start,
              text: text,
              words: shift == Duration.zero
                  ? words
                  : [for (final w in words) w.shifted(shift)],
            ),
          );
        }
      }
    }

    if (hasTimestamp) {
      // Sorted by time, lines at the same time kept in file order (the sort
      // itself does not promise that).
      final fileOrder = Map<LyricLine, int>.identity();
      for (var i = 0; i < result.length; i++) {
        fileOrder[result[i]] = i;
      }
      result.sort((a, b) {
        final byTime = a.timestamp.compareTo(b.timestamp);
        return byTime != 0 ? byTime : fileOrder[a]!.compareTo(fileOrder[b]!);
      });
      // Files that carry a translation or romanisation put it on its own
      // line at the same time as the original. Only the first (the
      // original) is shown.
      final deduped = <LyricLine>[];
      for (final line in result) {
        if (deduped.isNotEmpty &&
            deduped.last.timestamp == line.timestamp &&
            deduped.last.text.isNotEmpty) {
          continue;
        }
        if (deduped.isNotEmpty &&
            deduped.last.timestamp == line.timestamp &&
            deduped.last.text.isEmpty) {
          deduped.removeLast();
        }
        deduped.add(line);
      }
      return deduped;
    }

    // Fallback for plain-text lyrics without timestamps
    final plainLines = <LyricLine>[];
    for (int i = 0; i < lines.length; i++) {
      final text = lines[i].trim();
      if (text.isNotEmpty &&
          !_markLine.hasMatch(text) &&
          !_metadataLine.hasMatch(text)) {
        // Space them across default intervals
        plainLines.add(
          LyricLine(
            timestamp: Duration(seconds: i * 5),
            text: text,
            timed: false,
          ),
        );
      }
    }
    return plainLines;
  }

  static const String _cjk =
      r'\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}\p{Script=Hangul}';

  /// One CJK character, a word with its trailing space, or a run of space.
  static final RegExp _unitRegex = RegExp(
    '[$_cjk]|[^\\s$_cjk]+\\s*|\\s+',
    unicode: true,
  );
  static final RegExp _letterRegex = RegExp(r'[\p{L}\p{N}]', unicode: true);
  static final RegExp _stretchRegex = RegExp(r'^[ー〜～~]+\s*$');
  static final RegExp _cjkRegex = RegExp('[$_cjk]', unicode: true);

  /// When each piece of line [i] is sung.
  ///
  /// Uses the per-word times when the lyrics carry them. Otherwise it is an
  /// estimate: pieces take a typical singing time each (a CJK character about
  /// 0.22 s, a word 0.3 s plus a little per letter), squeezed to fit before
  /// the next line when the line is sung faster than that.
  ///
  /// With [onsets] (where the level in the song's voice range jumps up, see
  /// LoudnessService.onsetsFor) the estimate is pulled onto the song: each
  /// word starts at the onset nearest its guess, when there is one close by
  /// (within 150 ms, so a wrong snap only moves the glow a little).
  static List<LyricSpan> spansFor(
    List<LyricLine> lyrics,
    int i, {
    List<Duration>? onsets,
  }) {
    final line = lyrics[i];
    final nextStart = i + 1 < lyrics.length ? lyrics[i + 1].timestamp : null;

    if (line.words.isNotEmpty) {
      final words = line.words;
      return [
        for (var w = 0; w < words.length; w++)
          LyricSpan(
            words[w].text,
            words[w].start,
            words[w].end ??
                (w + 1 < words.length
                    ? words[w + 1].start
                    : _capEnd(
                        words[w].start + const Duration(milliseconds: 700),
                        nextStart,
                      )),
          ),
      ];
    }

    final units = [
      for (final m in _unitRegex.allMatches(line.text)) m.group(0)!,
    ];
    final weights = [
      for (final u in units)
        _stretchRegex.hasMatch(u)
            // A written stretch (ー, 〜) is a held note of its own.
            ? 0.44
            : !_letterRegex.hasMatch(u)
            ? 0.0
            : _cjkRegex.hasMatch(u)
            ? 0.22
            : 0.30 + 0.04 * u.trim().length,
    ];
    // The last sung syllable of a line is usually held, so it gets the time a
    // few syllables would.
    final last = weights.lastIndexWhere((w) => w > 0);
    final canHold = last >= 0 && !_stretchRegex.hasMatch(units[last]);
    final held = canHold ? weights[last] * 2.5 : 0.0;
    var natural = weights.fold<double>(0, (a, b) => a + b);
    if (canHold) natural += held - weights[last];
    // A line that does not fit the time at a typical pace (a rap verse) is
    // sung without a pause: no held last syllable, and the sweep fills almost
    // all of the time to the next line, else it runs ahead of the voice.
    final dense =
        nextStart != null &&
        natural > 0 &&
        (nextStart - line.timestamp).inMilliseconds / 1000 * 0.85 < natural;
    if (canHold && !dense) weights[last] = held;
    if (dense) natural = weights.fold<double>(0, (a, b) => a + b);
    // Lines are usually sung across most of the time until the next one, so
    // spread the sweep over about 85% of it: squeezed when that is shorter
    // than a typical pace, stretched when longer, but at most to 1.8x the
    // typical pace so a line before a long instrumental break does not crawl.
    var scale = 1.0;
    if (nextStart != null && natural > 0) {
      final room =
          (nextStart - line.timestamp).inMilliseconds / 1000 * (dense ? 0.95 : 0.85);
      if (room > 0) scale = (room / natural).clamp(0.0, 1.8);
    }
    final spans = <LyricSpan>[];
    var at = line.timestamp;
    for (var u = 0; u < units.length; u++) {
      final end =
          at + Duration(microseconds: (weights[u] * scale * 1e6).round());
      spans.add(LyricSpan(units[u], at, end));
      at = end;
    }
    if (onsets == null || onsets.isEmpty) return spans;
    return _snapToOnsets(spans, [for (final w in weights) w > 0], onsets, nextStart);
  }

  /// Splits [spans] into the smallest pieces that can light up on their own
  /// (letters, with accents and joiners kept on their letter), each with the
  /// moment it is sung. A word's first letter lights exactly when the word
  /// starts and the rest follow quickly (over at most 60% of the word and
  /// 300 ms), because most of a sung word's sound is at its start: spreading
  /// the letters over the whole word made the glow trail the voice. Scripts that join letters
  /// (Arabic, Hebrew, Indic) stay whole so their shaping is not broken.
  static List<({String text, Duration at})> glyphTimes(List<LyricSpan> spans) {
    final result = <({String text, Duration at})>[];
    for (final span in spans) {
      final parts = _joinsLetters(span.text)
          ? [span.text]
          : _glyphs(span.text);
      final n = parts.length;
      var spread = (span.end - span.start) * 0.6;
      if (spread > const Duration(milliseconds: 300)) {
        spread = const Duration(milliseconds: 300);
      }
      for (var k = 0; k < n; k++) {
        var at = span.start + spread * (k / n);
        // Word timings from the source can overlap or arrive out of order;
        // a letter never lights before the one written ahead of it, or the
        // line glows in patches with dim letters left behind.
        if (result.isNotEmpty && at < result.last.at) at = result.last.at;
        result.add((text: parts[k], at: at));
      }
    }
    return result;
  }

  /// Scripts whose letters join or reorder (Hebrew and Arabic, through the
  /// Indic scripts): lit whole, never letter by letter.
  static bool _joinsLetters(String text) {
    for (final r in text.runes) {
      if ((r >= 0x0590 && r <= 0x06FF) ||
          (r >= 0x0750 && r <= 0x077F) ||
          (r >= 0x0900 && r <= 0x0DFF)) {
        return true;
      }
    }
    return false;
  }

  static List<String> _glyphs(String text) {
    final out = <String>[];
    var afterJoiner = false;
    for (final r in text.runes) {
      final joiner = r == 0x200D;
      final attaches =
          joiner ||
          afterJoiner ||
          (r >= 0x300 && r <= 0x36F) ||
          (r >= 0xFE00 && r <= 0xFE0F) ||
          (r >= 0x1F3FB && r <= 0x1F3FF);
      if (out.isNotEmpty && attaches) {
        out[out.length - 1] += String.fromCharCode(r);
      } else {
        out.add(String.fromCharCode(r));
      }
      afterJoiner = joiner;
    }
    return out;
  }

  /// How far a guessed word start may move to meet an onset.
  static const Duration _snapWindow = Duration(milliseconds: 150);

  /// More onsets than this per sung piece and a line is left unsnapped.
  static const double _maxOnsetsPerPiece = 1.5;

  /// The shortest time between two word starts after snapping.
  static const Duration _minWordGap = Duration(milliseconds: 80);

  /// Moves each sung piece of [spans] to the onset nearest its estimated
  /// start. Pieces stay in order, and once one word has moved, the words
  /// after it are looked for with the same shift (a line sung a little late
  /// is late throughout). A piece with no onset nearby keeps its estimate,
  /// shifted the same way. Each piece then runs until the next one starts.
  static List<LyricSpan> _snapToOnsets(
    List<LyricSpan> spans,
    List<bool> sung,
    List<Duration> onsets,
    Duration? nextStart,
  ) {
    final limit = nextStart == null
        ? null
        : nextStart - const Duration(milliseconds: 50);

    // With far more onsets than pieces to sing, most of them are not the
    // voice (a fast, distorted guitar is pitched too) and every guess would
    // find one to snap to. The plain estimate is steadier there.
    final sungCount = sung.where((s) => s).length;
    if (sungCount == 0) return spans;
    final from = spans.first.start - _snapWindow;
    final to = spans.last.end + _snapWindow;
    var inLine = 0;
    for (final o in onsets) {
      if (o >= from && o <= to) inLine++;
    }
    if (inLine > sungCount * _maxOnsetsPerPiece) return spans;

    final starts = List<Duration?>.filled(spans.length, null);
    var shift = Duration.zero;
    Duration? previous;
    for (var u = 0; u < spans.length; u++) {
      if (!sung[u]) continue;
      final raw = spans[u].start;
      final guess = raw + shift;
      final earliest = previous == null ? null : previous + _minWordGap;
      Duration? best;
      // Look around both the plain estimate and the shifted one (the shift
      // helps with a steady lag, but a single word off the other way must
      // still be found), preferring the onset nearest the shifted guess.
      final from = (raw < guess ? raw : guess) - _snapWindow;
      final to = (raw > guess ? raw : guess) + _snapWindow;
      var lo = 0, hi = onsets.length;
      while (lo < hi) {
        final mid = (lo + hi) >> 1;
        if (onsets[mid] < from) {
          lo = mid + 1;
        } else {
          hi = mid;
        }
      }
      for (var k = lo; k < onsets.length; k++) {
        final o = onsets[k];
        if (o > to) break;
        if (earliest != null && o < earliest) continue;
        if (limit != null && o >= limit) break;
        if (best == null || (o - guess).abs() < (best - guess).abs()) best = o;
      }
      var start = best ?? guess;
      if (best != null) shift = best - spans[u].start;
      if (earliest != null && start < earliest) start = earliest;
      if (limit != null && start > limit) start = limit;
      starts[u] = start;
      previous = start;
    }
    if (previous == null) return spans;

    // Clamping to the line's end can pile the last words onto one instant
    // (a shift carried too far). Walk back and give each word room before the
    // one after it, as far as the line's own time allows.
    var following = -1;
    for (var u = spans.length - 1; u >= 0; u--) {
      final s = starts[u];
      if (s == null) continue;
      if (following >= 0) {
        final latest = starts[following]! - _minWordGap;
        if (s > latest) starts[u] = latest;
      }
      following = u;
    }
    // Room ran out at the front: keep the order, never before the window.
    Duration? floor;
    for (var u = 0; u < spans.length; u++) {
      final s = starts[u];
      if (s == null) continue;
      final lower = floor ?? spans[u].start - _snapWindow;
      if (s < lower) starts[u] = lower;
      floor = starts[u]!;
    }

    final lastSung = sung.lastIndexOf(true);
    final result = <LyricSpan>[];
    for (var u = 0; u < spans.length; u++) {
      // A piece that is not sung (spacing, punctuation) sits at the start of
      // the next sung one, or at the end of the last.
      Duration? nextSungStart;
      for (var v = u + 1; v < spans.length; v++) {
        if (starts[v] != null) {
          nextSungStart = starts[v];
          break;
        }
      }
      final start = starts[u];
      if (start == null) {
        final at = nextSungStart ??
            result.lastWhere((r) => true, orElse: () => spans[u]).end;
        result.add(LyricSpan(spans[u].text, at, at));
      } else if (u == lastSung) {
        var end = start + (spans[u].end - spans[u].start);
        if (nextStart != null && end > nextStart) end = nextStart;
        if (end < start) end = start;
        result.add(LyricSpan(spans[u].text, start, end));
      } else {
        result.add(LyricSpan(spans[u].text, start, nextSungStart ?? start));
      }
    }
    return result;
  }

  static Duration _capEnd(Duration end, Duration? nextStart) =>
      nextStart != null && nextStart < end ? nextStart : end;

  /// Binary search to find the active lyric index given [currentPosition].
  static int findActiveIndex(List<LyricLine> lyrics, Duration currentPosition) {
    if (lyrics.isEmpty) return -1;
    if (currentPosition < lyrics.first.timestamp) return 0;
    if (currentPosition >= lyrics.last.timestamp) return lyrics.length - 1;

    int low = 0;
    int high = lyrics.length - 1;
    while (low <= high) {
      final mid = low + ((high - low) >> 1);
      if (lyrics[mid].timestamp <= currentPosition) {
        low = mid + 1;
      } else {
        high = mid - 1;
      }
    }
    return high.clamp(0, lyrics.length - 1);
  }

  /// Cleans titles removing common noise like "(Official Music Video)", "[HD]", etc.
  static String cleanTrackTitle(String rawTitle) {
    var cleaned = rawTitle.replaceAll(_titleNoiseRegex, '');
    cleaned = cleaned.replaceAll(_topicRegex, '');
    return cleaned.trim();
  }

  /// Fetches lyrics for [song].
  /// 1. Checks memory cache.
  /// 2. Checks local companion `.lrc` file if available.
  /// 3. Checks persistent disk cache.
  /// 4. Queries LRCLIB online API (duration-aware).
  ///
  /// [durationLookup] is asked for the song's length only when the lyrics
  /// have to be looked up online (where the length picks the right version),
  /// so cached lyrics show without waiting for the song to load.
  static Future<List<LyricLine>> getLyrics(
    Song song, {
    String? localAudioPath,
    Duration? duration,
    Future<Duration?> Function()? durationLookup,
  }) async {
    final cacheKey = song.id;
    if (_memoryCache.containsKey(cacheKey)) {
      final cached = _memoryCache.remove(cacheKey)!;
      _memoryCache[cacheKey] = cached;
      return cached;
    }

    final inFlight = _inFlightGetLyrics[cacheKey];
    if (inFlight != null) return inFlight;

    final future = _loadLyricsUncached(
      song,
      localAudioPath: localAudioPath,
      duration: duration,
      durationLookup: durationLookup,
    );
    _inFlightGetLyrics[cacheKey] = future;
    try {
      return await future;
    } finally {
      if (identical(_inFlightGetLyrics[cacheKey], future)) {
        _inFlightGetLyrics.remove(cacheKey);
      }
    }
  }

  static Future<List<LyricLine>> _loadLyricsUncached(
    Song song, {
    String? localAudioPath,
    Duration? duration,
    Future<Duration?> Function()? durationLookup,
  }) async {
    final cacheKey = song.id;
    if (_memoryCache.containsKey(cacheKey)) {
      final cached = _memoryCache.remove(cacheKey)!;
      _memoryCache[cacheKey] = cached;
      return cached;
    }

    // 1. Check companion local .lrc file
    if (localAudioPath != null && localAudioPath.isNotEmpty) {
      try {
        final lrcPath = p.setExtension(localAudioPath, '.lrc');
        final lrcFile = File(lrcPath);
        if (await lrcFile.exists()) {
          final content = await lrcFile.readAsString();
          final parsed = parseLrc(content);
          if (parsed.isNotEmpty) {
            _setMemoryCache(cacheKey, parsed, rawContent: content);
            return parsed;
          }
        }
      } catch (e) {
        debugPrint('[LyricsService] Local companion LRC check failed: $e');
      }
    }

    // 2. Check disk cache
    try {
      final cacheDir = await _getCacheDir();
      final cacheFile = File(
        p.join(cacheDir.path, '${_safeFileName(song.id)}.lrc'),
      );
      if (await cacheFile.exists()) {
        final content = await cacheFile.readAsString();
        final parsed = parseLrc(content);
        if (parsed.isNotEmpty) {
          _setMemoryCache(cacheKey, parsed, rawContent: content);
          return parsed;
        }
      }
    } catch (e) {
      debugPrint('[LyricsService] Disk cache read error: $e');
    }

    // 3. Fetch from LRCLIB, then NetEase for word timing (or for lyrics at
    // all when LRCLIB has none).
    try {
      if (duration == null && durationLookup != null) {
        duration = await durationLookup();
      }
      var fetchedLrc = fetchLrclibForTesting != null
          ? await fetchLrclibForTesting!(song, duration: duration)
          : await _fetchFromLrclib(song, duration: duration);
      var source = 'lrclib';
      if (fetchedLrc == null || !hasWordTiming(fetchedLrc)) {
        final netease = await NeteaseLyrics.fetch(
          song,
          duration: duration,
          wordTimingOnly: fetchedLrc != null,
        );
        if (netease != null) {
          fetchedLrc = netease.lrc;
          source = 'netease';
        }
      }
      if (fetchedLrc != null && fetchedLrc.isNotEmpty) {
        final parsed = parseLrc(fetchedLrc);
        if (parsed.isNotEmpty) {
          final saved =
              '$fetchedLrc\n$wordTimingCheckedMark\n${sourceMark(source)}\n$spacingCheckedMark';
          _setMemoryCache(cacheKey, parsed, rawContent: saved);
          await _saveToDiskCache(song.id, saved);
          return parsed;
        }
      }
    } catch (e) {
      debugPrint('[LyricsService] Online fetch error: $e');
    }

    return const [];
  }

  /// Written into saved lyrics once NetEase has been asked for word timing,
  /// so it is asked only once per song. (Also set on lyrics picked by hand,
  /// which are never replaced.)
  static const String wordTimingCheckedMark = '[pear:word-timing-checked-v2]';
  /// Written when word timing was borrowed from NetEase onto lyrics picked
  /// by hand, so the timing report can say so.
  static const String timingBorrowedMark = '[pear:timing-borrowed]';
  static final RegExp _markLine = RegExp(r'^\[pear:[^\]]*\]\s*$');

  /// Written into NetEase lyrics saved once their word spacing has been
  /// checked against NetEase's plain lyrics (earlier saves could hold words
  /// glued together, "I'mgoing").
  static const String spacingCheckedMark = '[pear:spacing-checked]';

  /// Written into saved lyrics to say where they came from (`lrclib`,
  /// `netease` or `lrclib-manual`), for the timing report.
  static String sourceMark(String source) => '[pear:source:$source]';
  static final RegExp _sourceRegex = RegExp(r'\[pear:source:([\w-]+)\]');

  /// The source written by [sourceMark] into [raw], or null for lyrics saved
  /// before sources were recorded.
  static String? sourceOf(String raw) => _sourceRegex.firstMatch(raw)?.group(1);

  /// The lyric timing issue form with the song and artist already filled in.
  /// Only the song is prefilled: the report itself is too long for a link and
  /// is pasted from the clipboard.
  static Uri timingIssueUri(Song song) {
    final artist = song.artist?.trim() ?? '';
    final label = artist.isEmpty ||
            song.title.toLowerCase().contains(artist.toLowerCase())
        ? song.title
        : '${song.title} - $artist';
    return Uri.https('github.com', '/Boci0/Pear-Music/issues/new', {
      'template': 'lyric-timing.yml',
      'song': label,
    });
  }

  /// A plain-text report for diagnosing a lyric timing problem: where the
  /// lyrics came from, the current line against the playback position, and
  /// how its words are timed. Never includes lyric text.
  static String timingReport({
    required Song song,
    required Duration? songLength,
    required Duration position,
    required List<LyricLine> lyrics,
    required int offsetMs,
    int glowDelayMs = 0,
    required String source,
    List<Duration>? onsets,
  }) {
    String t(Duration d) {
      final ms = d.inMilliseconds;
      final sign = ms < 0 ? '-' : '';
      final a = ms.abs();
      return '$sign${a ~/ 60000}:${(a ~/ 1000 % 60).toString().padLeft(2, '0')}'
          '.${(a % 1000).toString().padLeft(3, '0')}';
    }

    final b = StringBuffer()
      ..writeln('Pear Music lyric timing report')
      ..writeln('App version: ${UpdateService.currentVersion}')
      ..writeln('Song id: ${song.id}')
      ..writeln('Title: ${song.title}')
      ..writeln('Song length: ${songLength == null ? 'unknown' : t(songLength)}')
      ..writeln('Lyrics source: $source')
      ..writeln('Timing offset: ${offsetMs}ms')
      ..writeln('Glow delay: ${glowDelayMs}ms')
      ..writeln('Playback position: ${t(position)}');
    final timed = lyrics.any((l) => l.timed);
    if (lyrics.isEmpty || !timed) {
      b.writeln(lyrics.isEmpty ? 'Lyrics: none loaded' : 'Lyrics: plain, not timed');
      return b.toString().trimRight();
    }
    var i = -1;
    for (var k = 0; k < lyrics.length; k++) {
      if (lyrics[k].timestamp <= position) i = k;
    }
    b.writeln('Lines: ${lyrics.length}');
    if (i < 0) {
      b.writeln('Current line: none yet (before the first line at '
          '${t(lyrics.first.timestamp)})');
      return b.toString().trimRight();
    }
    final line = lyrics[i];
    b
      ..writeln('Current line: #${i + 1} at ${t(line.timestamp)} '
          '(${position - line.timestamp >= Duration.zero ? '+' : ''}'
          '${(position - line.timestamp).inMilliseconds}ms into it)')
      ..writeln(i + 1 < lyrics.length
          ? 'Next line at: ${t(lyrics[i + 1].timestamp)}'
          : 'Next line at: none (last line)');
    if (line.words.isNotEmpty) {
      b
        ..writeln('Word timing: real (${line.words.length} words)')
        ..writeln('First word at: ${t(line.words.first.start)}');
    } else {
      final plain = spansFor(lyrics, i);
      final snapped = onsets == null || onsets.isEmpty
          ? plain
          : spansFor(lyrics, i, onsets: onsets);
      var moved = false;
      for (var k = 0; k < plain.length; k++) {
        if (plain[k].start != snapped[k].start) moved = true;
      }
      b.writeln('Word timing: estimated');
      b.writeln(onsets == null
          ? 'Onset snapping: not measured yet'
          : onsets.isEmpty
          ? 'Onset snapping: no onsets found in this song'
          : 'Onset snapping: ${moved ? 'ran for this line' : 'did not move this line'}'
                ' (${onsets.length} onsets in the song)');
    }
    return b.toString().trimRight();
  }

  /// An LRC header line such as `[ar: Artist]` or `[offset: 200]`: not a
  /// lyric, even in lyrics without timestamps.
  static final RegExp _metadataLine = RegExp(
    r'^\[(?:ar|ti|al|au|by|la|id|re|ve|tool|length|offset|#)\s*:[^\]]*\]\s*$',
    caseSensitive: false,
  );

  /// Whether [lrc] carries per-word timing.
  static bool hasWordTiming(String lrc) => _wordTagRegex.hasMatch(lrc);

  /// For lyrics saved before NetEase was added: asks it once for word timing
  /// and, when it has timing that fits, replaces the saved lyrics and returns
  /// them. Returns null when nothing changed. Lyrics files next to the music
  /// and lyrics picked by hand are left alone.
  static Future<List<LyricLine>?> upgradeWordTiming(
    Song song, {
    String? localAudioPath,
    Duration? duration,
  }) async {
    // Without the song's length the timing cannot be checked; try next time.
    if (duration == null || duration.inSeconds <= 0) return null;
    if (localAudioPath != null &&
        localAudioPath.isNotEmpty &&
        await File(p.setExtension(localAudioPath, '.lrc')).exists()) {
      return null;
    }
    final raw = await getRawLrc(song, localAudioPath: localAudioPath);
    // Word-timed lyrics saved before the spacing check get one more look:
    // NetEase's own text puts back spaces the word data left out. Lyrics from
    // LRCLIB, or picked by hand, are left alone.
    if (raw != null &&
        hasWordTiming(raw) &&
        !raw.contains(spacingCheckedMark) &&
        sourceOf(raw) != 'lrclib' &&
        sourceOf(raw) != 'lrclib-manual') {
      final netease = await NeteaseLyrics.fetch(
        song,
        duration: duration,
        wordTimingOnly: true,
      );
      final updated = netease == null
          ? '$raw\n$spacingCheckedMark'
          : '${netease.lrc}\n$wordTimingCheckedMark\n${sourceMark('netease')}\n$spacingCheckedMark';
      final parsed = parseLrc(updated);
      _setMemoryCache(song.id, parsed, rawContent: updated);
      await _saveToDiskCache(song.id, updated);
      return netease == null ? null : parsed;
    }
    if (raw == null ||
        sourceOf(raw) == 'lrclib-manual' ||
        raw.contains(wordTimingCheckedMark) ||
        hasWordTiming(raw)) {
      return null;
    }
    final merged = await _mergeWordTiming(song, duration, raw);
    // A source selection or timing edit may have finished during the lookup.
    if (await getRawLrc(song, localAudioPath: localAudioPath) != raw) return null;
    final updated = merged == null
        ? '$raw\n$wordTimingCheckedMark'
        : '$merged\n$wordTimingCheckedMark\n$timingBorrowedMark\n$spacingCheckedMark';
    final parsed = parseLrc(updated);
    _setMemoryCache(song.id, parsed, rawContent: updated);
    await _saveToDiskCache(song.id, updated);
    return merged == null ? null : parsed;
  }

  // A timed release can still be a different cut. Try the next match
  // before giving up, and keep only the merge that passed the line checks.
  static Future<String?> _mergeWordTiming(
    Song song, Duration duration, String raw,
  ) async {
    final testFetch = neteaseWordTimingForTesting;
    if (testFetch != null) {
      final result = await testFetch(song, duration: duration);
      return result != null && result.hasWordTiming
          ? LyricTimingBorrow.merge(raw, result.lrc)
          : null;
    }
    String? merged;
    await NeteaseLyrics.fetch(
      song,
      duration: duration,
      wordTimingOnly: true,
      acceptsTiming: (lrc) {
        merged = LyricTimingBorrow.merge(raw, lrc);
        return merged != null;
      },
    );
    return merged;
  }

  @visibleForTesting
  static Future<NeteaseResult?> Function(Song, {Duration? duration})?
      neteaseWordTimingForTesting;

  /// Asked for by the user: borrows NetEase's word timing for lyrics that
  /// have none, keeping their text, line times and offset (this is the one
  /// way past the guard on lyrics picked by hand). Returns the new lyrics, or
  /// null when NetEase has no timing that fits and nothing was changed.
  static Future<List<LyricLine>?> tryNeteaseWordTiming(
    Song song, {
    String? localAudioPath,
    Duration? duration,
  }) async {
    if (duration == null || duration.inSeconds <= 0) return null;
    final raw = await getRawLrc(song, localAudioPath: localAudioPath);
    if (raw == null || hasWordTiming(raw)) return null;
    final merged = await _mergeWordTiming(song, duration, raw);
    if (merged == null ||
        await getRawLrc(song, localAudioPath: localAudioPath) != raw) {
      return null;
    }

    final content = StringBuffer(merged);
    if (!merged.contains(wordTimingCheckedMark)) {
      content.write('\n$wordTimingCheckedMark');
    }
    content.write('\n$timingBorrowedMark');
    final saved = content.toString();
    final parsed = parseLrc(saved);
    _setMemoryCache(song.id, parsed, rawContent: saved);

    if (localAudioPath != null && localAudioPath.isNotEmpty) {
      final lrcFile = File(p.setExtension(localAudioPath, '.lrc'));
      try {
        // Lyrics read from the file next to the music are written back to it,
        // without the app's marks.
        if (await lrcFile.exists()) {
          await _writeFileAtomically(lrcFile.path, merged);
        }
      } catch (e) {
        DebugLog.write('[lyrics] could not write the .lrc next to the song: $e');
      }
    }
    await _saveToDiskCache(song.id, saved);
    return parsed;
  }

  static Future<String?> _fetchFromLrclib(
    Song song, {
    Duration? duration,
  }) async {
    final cleaned = cleanTrackTitle(song.title);

    // Try splitting "Artist - Title" or "Title - Artist"
    String? artist;
    String? track;

    if (cleaned.contains(' - ')) {
      final parts = cleaned.split(' - ');
      if (parts.length >= 2) {
        artist = parts[0].trim();
        track = parts[1].trim();
      }
    }

    final queryParams = <String, String>{};
    if (duration != null && duration.inSeconds > 0) {
      queryParams['duration'] = duration.inSeconds.toString();
    }

    // Attempt direct /api/get if artist and track are identified
    if (artist != null &&
        track != null &&
        artist.isNotEmpty &&
        track.isNotEmpty) {
      final direct = await _requestLrclib(
        'https://lrclib.net/api/get',
        queryParameters: {
          ...queryParams,
          'artist_name': artist,
          'track_name': track,
        },
      );
      if (direct != null) return direct;

      // Invert attempt (in case song was formatted Title - Artist)
      final directInverted = await _requestLrclib(
        'https://lrclib.net/api/get',
        queryParameters: {
          ...queryParams,
          'artist_name': track,
          'track_name': artist,
        },
      );
      if (directInverted != null) return directInverted;
    }

    // Fallback: search by the full cleaned title. Only take the top result if
    // it really is this song: no lyrics beats another song's lyrics.
    final candidates = await searchCandidates(song, duration: duration);
    if (candidates.isNotEmpty &&
        isConfidentMatch(candidates.first, cleaned, duration: duration)) {
      return candidates.first.lyricsContent;
    }

    return null;
  }

  static final RegExp _wordRegex = RegExp(r'[\p{L}\p{N}]+', unicode: true);
  static const Set<String> _fillerWords = {
    'feat',
    'ft',
    'featuring',
    'official',
    'lyrics',
    'lyric',
    'audio',
    'video',
    'music',
    'remastered',
    'remaster',
    'version',
    'the',
    'a',
  };

  static Set<String> _words(String text) => {
    for (final m in _wordRegex.allMatches(text.toLowerCase()))
      if (!_fillerWords.contains(m.group(0))) m.group(0)!,
  };

  /// Share of [part]'s words that appear in [whole].
  static double _coverage(Set<String> part, Set<String> whole) {
    if (part.isEmpty) return 0;
    return part.where(whole.contains).length / part.length;
  }

  /// How well [c] fits a song titled [title]. The title words weigh most,
  /// then how close the lengths are, then the artist; synced lyrics only
  /// break near ties.
  ///
  /// Length matters a lot because timing does: several uploads of one song
  /// (album cut, radio edit, music video) carry different timings, and the
  /// one whose length matches the file is the one that lines up. The artist
  /// counts for less, since it is often written in another script ("kessoku
  /// band" in the file, "結束バンド" in the lyrics database).
  static double matchScore(LrcCandidate c, String title, {Duration? duration}) {
    final wanted = _words(title);
    var score =
        _coverage(_words(c.trackName), wanted) * 0.6 +
        _coverage(_words(c.artistName), wanted) * 0.15;
    if (duration != null && duration.inSeconds > 0 && c.duration > 0) {
      final diff = (c.duration - duration.inSeconds).abs();
      if (diff <= 2) {
        score += 0.35;
      } else if (diff <= 10) {
        score += 0.35 * (10 - diff) / 8;
      } else {
        // A longer or shorter recording: its timing will not line up.
        score -= diff > 30 ? 0.5 : 0.2;
      }
    }
    if (c.hasSyncedLyrics) score += 0.05;
    return score;
  }

  /// Whether [c] is safe to apply without asking: its track name is in the
  /// song's title and, when both lengths are known, they roughly agree.
  static bool isConfidentMatch(
    LrcCandidate c,
    String title, {
    Duration? duration,
  }) {
    if (_coverage(_words(c.trackName), _words(title)) < 0.75) return false;
    if (duration != null && duration.inSeconds > 0 && c.duration > 0) {
      return (c.duration - duration.inSeconds).abs() <= 20;
    }
    return true;
  }

  /// Searches LRCLIB for candidate lyrics matching [song] or a custom [query].
  /// If [duration] is supplied, results are prioritized by proximity to track length.
  static Future<List<LrcCandidate>> searchCandidates(
    Song song, {
    String? query,
    Duration? duration,
  }) async {
    final cleaned = (query != null && query.trim().isNotEmpty)
        ? query.trim()
        : cleanTrackTitle(song.title);

    final searchUri = Uri.https('lrclib.net', '/api/search', {'q': cleaned});
    final results = await _requestLrclibJsonArray(searchUri);
    if (results == null || results.isEmpty) return const [];

    final candidates = <LrcCandidate>[];
    for (final item in results) {
      if (item is Map<String, dynamic>) {
        final id = item['id'] as int? ?? 0;
        final trackName = (item['trackName'] as String?)?.trim() ?? '';
        final artistName = (item['artistName'] as String?)?.trim() ?? '';
        final albumName = (item['albumName'] as String?)?.trim() ?? '';
        final dur = (item['duration'] as num?)?.toDouble() ?? 0.0;
        final synced = item['syncedLyrics'] as String?;
        final plain = item['plainLyrics'] as String?;

        if ((synced != null && synced.trim().isNotEmpty) ||
            (plain != null && plain.trim().isNotEmpty)) {
          candidates.add(
            LrcCandidate(
              id: id,
              trackName: trackName,
              artistName: artistName,
              albumName: albumName,
              duration: dur,
              hasSyncedLyrics: synced != null && synced.trim().isNotEmpty,
              syncedLyrics: synced,
              plainLyrics: plain,
            ),
          );
        }
      }
    }

    // Best fit first, judged against what was searched for.
    final scores = {
      for (final c in candidates) c: matchScore(c, cleaned, duration: duration),
    };
    candidates.sort((a, b) => scores[b]!.compareTo(scores[a]!));
    return candidates;
  }

  /// Extracts the offset tag in milliseconds from raw LRC content.
  static int extractOffsetMs(String rawContent) {
    final match = _offsetRegex.firstMatch(rawContent);
    if (match != null) {
      return int.tryParse(match.group(1) ?? '0') ?? 0;
    }
    return 0;
  }

  /// Replaces or adds an `[offset: <ms>]` tag to raw LRC content.
  static String applyOffsetTag(String rawContent, int newOffsetMs) {
    if (_offsetRegex.hasMatch(rawContent)) {
      return rawContent.replaceAll(_offsetRegex, '[offset: $newOffsetMs]');
    } else {
      return '[offset: $newOffsetMs]\n$rawContent';
    }
  }

  /// Retrieves the current raw LRC content for [song], if available.
  static Future<String?> getRawLrc(Song song, {String? localAudioPath}) async {
    final cacheKey = song.id;
    if (_rawLrcCache.containsKey(cacheKey)) {
      return _rawLrcCache[cacheKey];
    }
    // Check companion local .lrc file
    if (localAudioPath != null && localAudioPath.isNotEmpty) {
      try {
        final lrcFile = File(p.setExtension(localAudioPath, '.lrc'));
        if (await lrcFile.exists()) {
          final content = await lrcFile.readAsString();
          _setRawLrcCache(cacheKey, content);
          return content;
        }
      } catch (e) {
        DebugLog.write('[lyrics] could not read the .lrc next to the song: $e');
      }
    }
    // Check disk cache
    try {
      final cacheDir = await _getCacheDir();
      final cacheFile = File(
        p.join(cacheDir.path, '${_safeFileName(song.id)}.lrc'),
      );
      if (await cacheFile.exists()) {
        final content = await cacheFile.readAsString();
        _setRawLrcCache(cacheKey, content);
        return content;
      }
    } catch (e) {
      DebugLog.write('[lyrics] lyrics disk cache read failed: $e');
    }
    return null;
  }

  /// Gets the current timing offset (in milliseconds) applied to [song].
  static Future<int> getOffset(Song song, {String? localAudioPath}) async {
    final raw = await getRawLrc(song, localAudioPath: localAudioPath);
    if (raw == null) return 0;
    return extractOffsetMs(raw);
  }

  /// Sets an explicit timing offset (in milliseconds) on [song], updates caches,
  /// and returns the newly parsed [LyricLine] list.
  static Future<List<LyricLine>> setOffset(
    Song song,
    int newOffsetMs, {
    String? localAudioPath,
  }) async {
    final raw = await getRawLrc(song, localAudioPath: localAudioPath);
    if (raw == null || raw.trim().isEmpty) return const [];

    final updatedRaw = applyOffsetTag(raw, newOffsetMs);
    final parsed = parseLrc(updatedRaw);

    final cacheKey = song.id;
    _setMemoryCache(cacheKey, parsed, rawContent: updatedRaw);

    // Persist to local companion file if present
    if (localAudioPath != null && localAudioPath.isNotEmpty) {
      try {
        final lrcFile = File(p.setExtension(localAudioPath, '.lrc'));
        if (await lrcFile.exists()) {
          await _writeFileAtomically(lrcFile.path, updatedRaw);
        }
      } catch (e) {
        DebugLog.write('[lyrics] could not write the .lrc next to the song: $e');
      }
    }

    // Persist to disk cache
    await _saveToDiskCache(song.id, updatedRaw);

    return parsed;
  }

  static final RegExp _rowTags = RegExp(
    r'^(\s*)((?:\[\d{1,3}:\d{2}(?:[.:]\d{1,3})?\])+)(.*)$',
  );

  static String _stampMs(int ms) {
    final m = ms ~/ 60000;
    final s = (ms % 60000) ~/ 1000;
    return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}'
        '.${(ms % 1000).toString().padLeft(3, '0')}';
  }

  static String _collapse(String s) => s.replaceAll(RegExp(r'\s+'), ' ').trim();

  /// [raw] with the one line [line] moved by [deltaMs] (negative is earlier),
  /// its word timing moving with it, or null when the line is not in [raw].
  /// Every other line, the offset header and the marks stay as they are.
  @visibleForTesting
  static String? nudgeLineInRaw(String raw, LyricLine line, int deltaMs) {
    final offsetMs = extractOffsetMs(raw);
    final rows = raw.split(_lineSplitRegex);
    for (var i = 0; i < rows.length; i++) {
      final m = _rowTags.firstMatch(rows[i]);
      if (m == null) continue;
      final body = m.group(3)!;
      final plain = _collapse(body.replaceAll(_wordTagRegex, ''));
      if (plain != _collapse(line.text)) continue;
      final tags = _tagRegex.allMatches(m.group(2)!).toList();
      final at = tags.indexWhere(
        (t) => math.max(0, _tagMillis(t) + offsetMs) == line.timestamp.inMilliseconds,
      );
      if (at < 0) continue;

      int moved(int ms) => math.max(0, ms + deltaMs);
      final newTag = '[${_stampMs(moved(_tagMillis(tags[at])))}]';
      if (tags.length == 1) {
        rows[i] = '${m.group(1)}$newTag${body.replaceAllMapped(
          _wordTagRegex,
          (w) => '<${_stampMs(moved(_tagMillis(w as RegExpMatch)))}>',
        )}';
        return rows.join('\n');
      }
      // A line listed at several times: only this time moves, as a line of
      // its own, so the repeats stay where they are.
      final rest = [
        for (var t = 0; t < tags.length; t++)
          if (t != at) tags[t].group(0)!,
      ].join();
      final words = StringBuffer();
      for (final w in line.words) {
        words.write('<${_stampMs(moved(w.start.inMilliseconds - offsetMs))}>${w.text}');
        final end = w.end;
        if (end != null) {
          words.write('<${_stampMs(moved(end.inMilliseconds - offsetMs))}>');
        }
      }
      rows[i] = '${m.group(1)}$rest$body';
      rows.insert(i + 1, '$newTag${line.words.isEmpty ? line.text : words}');
      return rows.join('\n');
    }
    return null;
  }

  /// Moves one line of [song]'s lyrics by [deltaMs] and saves them, like
  /// [setOffset] does for the whole song. Returns the new lyrics, or null when
  /// the line could not be found (nothing is changed then).
  static Future<List<LyricLine>?> nudgeLine(
    Song song,
    LyricLine line,
    int deltaMs, {
    String? localAudioPath,
  }) async {
    final raw = await getRawLrc(song, localAudioPath: localAudioPath);
    if (raw == null || raw.trim().isEmpty) return null;
    final updated = nudgeLineInRaw(raw, line, deltaMs);
    if (updated == null) return null;
    final parsed = parseLrc(updated);
    _setMemoryCache(song.id, parsed, rawContent: updated);
    if (localAudioPath != null && localAudioPath.isNotEmpty) {
      try {
        final lrcFile = File(p.setExtension(localAudioPath, '.lrc'));
        if (await lrcFile.exists()) {
          await _writeFileAtomically(lrcFile.path, updated);
        }
      } catch (e) {
        DebugLog.write('[lyrics] could not write the .lrc next to the song: $e');
      }
    }
    await _saveToDiskCache(song.id, updated);
    return parsed;
  }

  /// Nudges the timing offset of [song] by [deltaMs] milliseconds.
  static Future<List<LyricLine>> adjustOffset(
    Song song,
    int deltaMs, {
    String? localAudioPath,
  }) async {
    final current = await getOffset(song, localAudioPath: localAudioPath);
    return setOffset(song, current + deltaMs, localAudioPath: localAudioPath);
  }

  /// Applies a selected candidate's lyrics to [song] and caches them.
  static Future<List<LyricLine>> applyCandidate(
    Song song,
    LrcCandidate candidate, {
    String? localAudioPath,
  }) async {
    // A hand-picked choice is final: marked so word timing from NetEase
    // never replaces it later.
    final content =
        '${candidate.lyricsContent}\n$wordTimingCheckedMark\n'
        '${sourceMark('lrclib-manual')}';
    final parsed = parseLrc(content);
    final cacheKey = song.id;
    _setMemoryCache(cacheKey, parsed, rawContent: content);

    if (localAudioPath != null && localAudioPath.isNotEmpty) {
      try {
        final lrcFile = File(p.setExtension(localAudioPath, '.lrc'));
        // The file next to the music stays plain LRC, without the app's mark.
        await _writeFileAtomically(lrcFile.path, candidate.lyricsContent);
      } catch (e) {
        DebugLog.write('[lyrics] could not write the .lrc next to the song: $e');
      }
    }

    await _saveToDiskCache(song.id, content);
    return parsed;
  }

  static Future<String?> _requestLrclib(
    String baseUrl, {
    required Map<String, String> queryParameters,
  }) async {
    try {
      final uri = Uri.parse(baseUrl).replace(queryParameters: queryParameters);
      final req = await _client.getUrl(uri).timeout(const Duration(seconds: 8));
      req.headers.set('User-Agent', _userAgent);
      final res = await req.close().timeout(const Duration(seconds: 8));
      if (res.statusCode == 200) {
        final body = await res
            .transform(utf8.decoder)
            .join()
            .timeout(const Duration(seconds: 8));
        final data = jsonDecode(body);
        if (data is Map<String, dynamic>) {
          final synced = data['syncedLyrics'] as String?;
          if (synced != null && synced.trim().isNotEmpty) {
            return synced;
          }
          final plain = data['plainLyrics'] as String?;
          if (plain != null && plain.trim().isNotEmpty) {
            return plain;
          }
        }
      } else {
        await res.drain<void>();
      }
    } catch (e) {
      DebugLog.write('[lyrics] LRCLIB request failed: $e');
    }
    return null;
  }

  static Future<List<dynamic>?> _requestLrclibJsonArray(Uri uri) async {
    try {
      final req = await _client.getUrl(uri).timeout(const Duration(seconds: 8));
      req.headers.set('User-Agent', _userAgent);
      final res = await req.close().timeout(const Duration(seconds: 8));
      if (res.statusCode == 200) {
        final body = await res
            .transform(utf8.decoder)
            .join()
            .timeout(const Duration(seconds: 8));
        final data = jsonDecode(body);
        if (data is List) {
          return data;
        }
      } else {
        await res.drain<void>();
      }
    } catch (e) {
      DebugLog.write('[lyrics] LRCLIB list request failed: $e');
    }
    return null;
  }

  static Future<Directory> _getCacheDir() async {
    if (_cacheDir != null) return _cacheDir!;
    final appDir = await getApplicationSupportDirectory();
    final dir = Directory(p.join(appDir.path, 'lyrics_cache'));
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    _cacheDir = dir;
    return dir;
  }

  /// Writes [contents] to a temporary file next to [path] and renames it into
  /// place, so a crash or a kill mid-write leaves the previous lyrics intact
  /// instead of a truncated file. The direct-write fallback keeps Windows
  /// working when a scanner or another process holds the target during the
  /// rename.
  static Future<void> _writeFileAtomically(String path, String contents) {
    final prev = _atomicWriteLocks[path] ?? Future<void>.value();
    final next = prev.catchError((_) {}).then((_) async {
      final seq = ++_atomicWriteSeq;
      final tmp = File('$path.$pid.$seq.tmp');
      try {
        await tmp.writeAsString(contents, flush: true);
        try {
          await tmp.rename(path);
        } catch (_) {
          await File(path).writeAsString(contents, flush: true);
        }
      } finally {
        try {
          if (await tmp.exists()) await tmp.delete();
        } catch (_) {}
      }
    });
    _atomicWriteLocks[path] = next;
    return next.whenComplete(() {
      if (identical(_atomicWriteLocks[path], next)) {
        _atomicWriteLocks.remove(path);
      }
    });
  }

  @visibleForTesting
  static Future<void> writeFileAtomicallyForTesting(
    String path,
    String contents,
  ) => _writeFileAtomically(path, contents);

  static Future<void> _saveToDiskCache(String songId, String lrcContent) async {
    try {
      final cacheDir = await _getCacheDir();
      final cacheFile = File(
        p.join(cacheDir.path, '${_safeFileName(songId)}.lrc'),
      );
      await _writeFileAtomically(cacheFile.path, lrcContent);
    } catch (e) {
      DebugLog.write('[lyrics] lyrics disk cache write failed: $e');
    }
  }

  static String _safeFileName(String input) =>
      input.replaceAll(RegExp(r'[^a-zA-Z0-9_\-]'), '_');

  @visibleForTesting
  static void setLyricsForTesting(String songId, String lrc) =>
      _setMemoryCache(songId, parseLrc(lrc), rawContent: lrc);

  @visibleForTesting
  static void clearMemoryCache() {
    _memoryCache.clear();
    _rawLrcCache.clear();
    _inFlightGetLyrics.clear();
  }
}
