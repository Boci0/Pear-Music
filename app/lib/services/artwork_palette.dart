import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' show Color;
import 'dart:ui' as ui show Codec, FrameInfo, ImageByteFormat, instantiateImageCodec;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart' show HSLColor;
import 'package:image/image.dart' as img;

import '../models/song.dart';
import 'artwork_service.dart';
import 'debug_log.dart';
import 'http_client_factory.dart';

typedef _CoverPixels = ({Uint8List rgba, int width, int height});

/// Extracts a dominant, vibrant colour from a song's artwork and caches it per
/// song. Used to theme the player (background tint, artwork glow, controls)
/// around the album art, like Spotify / YouTube Music do.
///
/// The extraction runs in a background isolate ([compute]) so the UI thread is
/// never blocked, and the result is cached by song id so it only runs once per
/// song. Decoded artwork bytes are cached too, so the player's large artwork
/// isn't re-decoded from base64 on every rebuild.
class ArtworkPalette {
  /// Theme seed colour — the fallback for songs with no artwork (Emerald Green).
  static const Color fallback = Color(0xFF10B981);

  // Bounded LRU caches tuned for snappy scrolling with minimal resident RAM.
  static const int _maxBytesEntries = 32;
  static const int _maxEncodedBytes = 2 * 1024 * 1024;
  static int _cachedByteCount = 0;
  static const int _maxColorEntries = 64;
  static const int _maxHalftoneEntries = 8;
  static const int halftoneGridSize = 48;
  static final LinkedHashMap<String, Future<Color>> _cache =
      LinkedHashMap<String, Future<Color>>();
  static final LinkedHashMap<String, Uint8List> _bytesCache =
      LinkedHashMap<String, Uint8List>();
  // Tracks ONLY in-flight async base64 decodes so completed byte buffers are
  // never pinned past [_bytesCache]'s LRU cap.
  static final Map<String, Future<Uint8List?>> _asyncBytesInFlight = {};
  static final LinkedHashMap<String, Uint8List> _halftoneCache =
      LinkedHashMap<String, Uint8List>();
  static final LinkedHashMap<String, Future<Uint8List?>> _halftoneInFlight =
      LinkedHashMap<String, Future<Uint8List?>>();
  static const int _maxMicroBytesEntries = 4;
  static final LinkedHashMap<String, Uint8List> _microBytesCache =
      LinkedHashMap<String, Uint8List>();
  static final Map<String, Future<Uint8List?>> _microDownloadInFlight = {};

  static final LinkedHashMap<String, Color> _resolvedColors =
      LinkedHashMap<String, Color>();
  static final LinkedHashMap<String, double> _resolvedLuminance =
      LinkedHashMap<String, double>();

  /// Aggressively compacts in-memory decoded byte caches during backgrounding.
  static void compactMemory() {
    _bytesCache.clear();
    _cachedByteCount = 0;
    _asyncBytesInFlight.clear();
    _cache.clear();
    _halftoneCache.clear();
    _halftoneInFlight.clear();
    _microBytesCache.clear();
    _microDownloadInFlight.clear();
  }

  /// Notifier bumped whenever an artwork dominant color successfully resolves.
  static final ValueNotifier<int> paletteNotifier = ValueNotifier<int>(0);

  /// Checks whether a song's dominant color has been successfully resolved from its artwork.
  static bool hasResolved(Song song) => _resolvedColors.containsKey(song.id);

  /// Checks whether an artwork is considered light based on average pixel luminance
  /// or dominant color luminance (threshold > 0.46).
  static bool isLightArtwork(Song? song) {
    if (song == null) return false;
    final lum = _resolvedLuminance[song.id];
    if (lum != null) {
      return lum > 0.46;
    }
    final dominant = _resolvedColors[song.id];
    if (dominant != null) {
      return dominant.computeLuminance() > 0.46;
    }
    return false;
  }

  /// Picks the text colour polarity that maximizes readability over the
  /// artwork. Unlike [isLightArtwork] (built for decorative tinting), this
  /// uses a lower luminance threshold so saturated bright covers (red, pink,
  /// orange) get dark text instead of hard-to-read white.
  ///
  /// The stored luminance factors in the darkest tenth of the central band,
  /// so a cover that is bright overall but has a dark patch right behind the
  /// lyrics still prefers white text.
  static bool prefersDarkText(Song? song) {
    if (song == null) return false;
    final lum = _resolvedLuminance[song.id];
    if (lum != null) return lum > 0.20;
    final dominant = _resolvedColors[song.id];
    if (dominant != null) return dominant.computeLuminance() > 0.20;
    return false;
  }

  /// Last resolved accent colour. Kept across cache clears so the UI never
  /// flashes back to fallback while colours re-resolve.
  static Color? _lastAccent;

  static HttpClient? _httpClient;
  static HttpClient get _client =>
      _httpClient ??= PearHttpClientFactory.create(
        connectionTimeout: const Duration(seconds: 10),
        idleTimeout: const Duration(seconds: 15),
        maxConnectionsPerHost: 6,
      );

  /// Closes the shared HTTP client on app shutdown.
  static void dispose() {
    _httpClient?.close(force: true);
    _httpClient = null;
  }

  /// Synchronous cached color extraction for zero-latency widget rendering.
  static Color dominantSync(Song song, {Color? fallbackColor}) {
    final id = song.id;
    final cached = _resolvedColors[id];
    if (cached != null) return cached;
    return fallbackColor ?? _lastAccent ?? fallback;
  }

  /// Theme accent colour for [song]. Cached per song id: runs [compute] once,
  /// then returns the resolved colour instantly on every subsequent build.
  static Future<Color> dominant(Song song, {Color? fallbackColor}) {
    final id = song.id;
    final cached = _resolvedColors[id];
    if (cached != null) return Future.value(cached);

    final inFlight = _cache[id];
    if (inFlight != null) return inFlight;

    final art = song.artwork;
    if (art == null || art.isEmpty) {
      return Future.value(fallbackColor ?? _lastAccent ?? fallback);
    }

    final future = _extract(song, art).then((result) {
      final color = result.$1;
      final lum = result.$2;
      if (color != null && color != fallback) {
        _resolvedColors[id] = color;
        _trim(_resolvedColors, _maxColorEntries);
        if (lum != null) {
          _resolvedLuminance[id] = lum;
          _trim(_resolvedLuminance, _maxColorEntries);
        }
        _lastAccent = color;
        paletteNotifier.value++;
        return color;
      } else {
        // Extraction failed (e.g. timeout on slow internet).
        // Evict in-flight cache so a subsequent retry or image-load callback can succeed!
        _cache.remove(id);
        return fallbackColor ?? _lastAccent ?? fallback;
      }
    }).catchError((_) {
      _cache.remove(id);
      return fallbackColor ?? _lastAccent ?? fallback;
    });

    _cache[id] = future;
    _trim(_cache, _maxColorEntries);
    return future;
  }

  // Key by the actual embedded cover. MemoryImage compares byte lists by
  // identity, so the same album can now share Flutter's decoded image too.
  static Uint8List? _lookup(String art) {
    final bytes = _bytesCache.remove(art);
    if (bytes != null) _bytesCache[art] = bytes;
    return bytes;
  }

  static Uint8List? _store(String art, Uint8List? bytes) {
    if (bytes == null) return null;
    final existing = _lookup(art);
    if (existing != null) return existing;
    if (bytes.length > _maxEncodedBytes) return bytes;
    final shared = bytes.asUnmodifiableView();
    _bytesCache[art] = shared;
    _cachedByteCount += shared.length;
    while (_bytesCache.length > _maxBytesEntries ||
        _cachedByteCount > _maxEncodedBytes) {
      _cachedByteCount -= _bytesCache.remove(_bytesCache.keys.first)!.length;
    }
    return shared;
  }

  static Uint8List? bytes(Song song) {
    final art = song.artwork;
    if (art == null || art.isEmpty || art.startsWith('http')) return null;
    return _lookup(art) ?? _store(art, _decodeArtwork(art));
  }

  static Uint8List? cachedBytes(Song song) {
    final art = song.artwork;
    return art == null ? null : _lookup(art);
  }

  static Uint8List? _decodeArtwork(String base64Art) {
    try {
      return base64Decode(base64Art);
    } catch (_) {
      return null;
    }
  }

  /// Keep small covers synchronous and share larger decodes across rows.
  static Future<Uint8List?> bytesAsync(Song song) {
    final art = song.artwork;
    if (art == null || art.isEmpty || art.startsWith('http')) {
      return Future.value(null);
    }
    if (art.length < 65536) return Future.value(bytes(song));
    final cached = _lookup(art);
    if (cached != null) return Future.value(cached);
    final pending = _asyncBytesInFlight[art];
    if (pending != null) return pending;
    late final Future<Uint8List?> future;
    future = compute(_decodeArtwork, art).then((decoded) {
      // Clearing caches during a decode must not revive evicted entries.
      if (!identical(_asyncBytesInFlight[art], future)) return decoded;
      return _store(art, decoded);
    }).whenComplete(() {
      if (identical(_asyncBytesInFlight[art], future)) {
        _asyncBytesInFlight.remove(art);
      }
    });
    _asyncBytesInFlight[art] = future;
    return future;
  }

  /// Frees the decoded-bytes cache only (the largest consumer of RAM).
  /// Colour futures and resolved colours are kept so themes survive a
  /// background/foreground cycle without flashing to the fallback colour.
  /// Called when the app is backgrounded to reclaim RAM.
  static void clearMemoryCaches() {
    _bytesCache.clear();
    _cachedByteCount = 0;
    _asyncBytesInFlight.clear();
  }

  static void _trim<K, V>(LinkedHashMap<K, V> map, int max) {
    while (map.length > max) {
      map.remove(map.keys.first);
    }
  }

  static final Map<String, Future<(Color?, double?)>> _inFlightHttpExtracts = {};

  // The palette and halftone consumers often request the same thumbnail
  // together. Share the codec and readback, never retain completed pixels.
  static final _pixelJobs = Map<Uint8List, Future<_CoverPixels?>>.identity();

  @visibleForTesting
  static int debugPixelDecodes = 0;

  static Future<_CoverPixels?> _decodeSmallRgbaNative(Uint8List bytes) {
    return _pixelJobs.putIfAbsent(bytes, () {
      assert(() {
        debugPixelDecodes++;
        return true;
      }());
      return _readPixels(bytes).whenComplete(() {
        _pixelJobs.remove(bytes);
      });
    });
  }

  /// Decodes raw image bytes using the engine's native C++ codec directly at a
  /// small bounded width (~96 px -> ~36 KB RGBA), avoiding multi-MB pure-Dart
  /// isolate image decode allocations. Returns null if the native codec cannot
  /// decode (caller falls back to pure-Dart `compute`).
  static Future<_CoverPixels?> _readPixels(Uint8List bytes) async {
    ui.Codec? codec;
    ui.FrameInfo? frame;
    try {
      codec = await ui.instantiateImageCodec(bytes, targetWidth: 96);
      frame = await codec.getNextFrame();
      final image = frame.image;
      final byteData = await image.toByteData(
        format: ui.ImageByteFormat.rawRgba,
      );
      if (byteData == null) return null;
      return (
        rgba: byteData.buffer.asUint8List(
          byteData.offsetInBytes,
          byteData.lengthInBytes,
        ),
        width: image.width,
        height: image.height,
      );
    } catch (_) {
      return null;
    } finally {
      frame?.image.dispose();
      codec?.dispose();
    }
  }

  static (Color, double) _paletteFromRgba(Uint8List rgba, int w, int h) {
    if (w <= 0 || h <= 0 || rgba.length < w * h * 4) return (fallback, 0.0);
    final counts = <int, int>{};
    double totalLum = 0.0;
    double totalWeight = 0.0;
    final centerLums = <double>[];
    const grid = 32;
    for (var gy = 0; gy < grid; gy++) {
      final sy = ((gy + 0.5) * h / grid).floor().clamp(0, h - 1);
      final dy = (gy - 15.5).abs() / 15.5;
      for (var gx = 0; gx < grid; gx++) {
        final sx = ((gx + 0.5) * w / grid).floor().clamp(0, w - 1);
        final off = (sy * w + sx) * 4;
        final r = rgba[off];
        final g = rgba[off + 1];
        final b = rgba[off + 2];
        final lum = (0.2126 * r + 0.7152 * g + 0.0722 * b) / 255.0;
        final dx = (gx - 15.5).abs() / 15.5;
        final d = math.max(dx, dy).clamp(0.0, 1.0);
        final weight = d <= 0.55 ? 1.0 : 1.0 - ((d - 0.55) / 0.45) * 0.75;
        totalLum += lum * weight;
        totalWeight += weight;
        if (d <= 0.55) centerLums.add(lum);

        final key = ((r & 0xF0) << 16) | ((g & 0xF0) << 8) | (b & 0xF0);
        counts[key] = (counts[key] ?? 0) + 1;
      }
    }
    final meanLum = totalWeight > 0 ? (totalLum / totalWeight) : 0.0;
    var avgLum = meanLum;
    if (centerLums.length >= 10) {
      centerLums.sort();
      final p10 = centerLums[((centerLums.length - 1) * 0.10).floor()];
      avgLum = math.min(meanLum, p10);
    }
    int? best;
    double bestScore = -1;
    for (final entry in counts.entries) {
      final key = entry.key;
      final r = (key >> 16) & 0xFF;
      final g = (key >> 8) & 0xFF;
      final b = key & 0xFF;
      final maxC = math.max(r, math.max(g, b));
      final minC = math.min(r, math.min(g, b));
      final sat = (maxC - minC) / 255.0;
      final lum = (maxC + minC) / 510.0;
      var score = entry.value * (1 + sat * 2.5);
      if (lum < 0.15 || lum > 0.88) score *= 0.3;
      if (sat < 0.15) score *= 0.4;
      if (score > bestScore) {
        bestScore = score;
        best = key;
      }
    }
    if (best == null) return (fallback, avgLum);
    return (readableAccent(Color(0xFF000000 | best)), avgLum);
  }

  static Uint8List? _halftoneGridFromRgba(Uint8List rgba, int w, int h) {
    if (w <= 0 || h <= 0 || rgba.length < w * h * 4) return null;
    var top = 0;
    var cropH = h;
    if (w > h && h >= 24) {
      final maxTrim = (h * 0.18).round();
      double rowAvgLum(int y) {
        var sum = 0.0;
        var count = 0;
        for (var x = 0; x < w; x += 2) {
          final off = (y * w + x) * 4;
          sum += 0.2126 * rgba[off] + 0.7152 * rgba[off + 1] + 0.0722 * rgba[off + 2];
          count++;
        }
        return count > 0 ? sum / count : 255.0;
      }

      var t = 0;
      while (t < maxTrim && rowAvgLum(t) < 16.0) {
        t++;
      }
      var b = 0;
      while (b < maxTrim && rowAvgLum(h - 1 - b) < 16.0) {
        b++;
      }
      final trim = math.min(t, b);
      if (trim >= 2 && h - trim * 2 >= 16) {
        top = trim;
        cropH = h - trim * 2;
      }
    }
    final side = math.min(w, cropH);
    final ox = (w - side) ~/ 2;
    final oy = top + (cropH - side) ~/ 2;
    final out = Uint8List(halftoneGridSize * halftoneGridSize * 3);
    var o = 0;
    final scale = side / halftoneGridSize;
    for (var gy = 0; gy < halftoneGridSize; gy++) {
      final y0 = oy + (gy * scale).floor();
      final y1 = math.max(y0 + 1, oy + ((gy + 1) * scale).ceil()).clamp(oy + 1, oy + side);
      for (var gx = 0; gx < halftoneGridSize; gx++) {
        final x0 = ox + (gx * scale).floor();
        final x1 = math.max(x0 + 1, ox + ((gx + 1) * scale).ceil()).clamp(ox + 1, ox + side);
        var sr = 0;
        var sg = 0;
        var sb = 0;
        var cnt = 0;
        for (var sy = y0; sy < y1; sy++) {
          for (var sx = x0; sx < x1; sx++) {
            final off = (sy * w + sx) * 4;
            sr += rgba[off];
            sg += rgba[off + 1];
            sb += rgba[off + 2];
            cnt++;
          }
        }
        if (cnt > 0) {
          out[o++] = (sr ~/ cnt).clamp(0, 255);
          out[o++] = (sg ~/ cnt).clamp(0, 255);
          out[o++] = (sb ~/ cnt).clamp(0, 255);
        } else {
          out[o++] = 0;
          out[o++] = 0;
          out[o++] = 0;
        }
      }
    }
    return out;
  }

  static Future<(Color?, double?)> _extract(Song song, String art) async {
    try {
      if (art.startsWith('http')) {
        final existing = _inFlightHttpExtracts[art];
        if (existing != null) return await existing;
        final future = _fetchAndComputeDominant(art);
        _inFlightHttpExtracts[art] = future;
        try {
          return await future;
        } finally {
          _inFlightHttpExtracts.remove(art);
        }
      } else {
        final bytes = await bytesAsync(song);
        if (bytes != null && bytes.isNotEmpty) {
          final native = await _decodeSmallRgbaNative(bytes);
          if (native != null) {
            return _paletteFromRgba(native.rgba, native.width, native.height);
          }
          return await compute(computePaletteDataFromBytes, bytes);
        }
        return await compute(computePaletteData, art);
      }
    } catch (e) {
      DebugLog.write('[palette] palette extraction failed: $e');
      return (null, null);
    }
  }

  /// Converts heavy image URLs to lightweight micro-thumbnails (~1-3 KB) for
  /// near-instant download even on congested or slow mobile connections.
  static String microThumbnailUrl(String url) {
    if (url.isEmpty) return url;
    final normalized = ArtworkService.optimizeArtworkUrl(url);
    final lower = normalized.toLowerCase();
    if (lower.contains('hdslb.com/bfs/')) {
      final base = normalized.split('@').first.split('?').first;
      return '$base@120w_120h_1c.webp';
    }
    if (lower.contains('sndcdn.com')) {
      return normalized.replaceAll(
        RegExp(r'-(original|t500x500|large)\.(png|jpe?g)$', caseSensitive: false),
        '-t120x120.jpg',
      );
    }
    if (normalized.contains('googleusercontent.com') ||
        normalized.contains('ggpht.com')) {
      return normalized
          .replaceAll(RegExp(r'=w\d+-h\d+.*$'), '=w96-h96-c')
          .replaceAll(RegExp(r'=s\d+.*$'), '=s96-c');
    }
    if (normalized.contains('i.ytimg.com/') ||
        normalized.contains('img.youtube.com/')) {
      return normalized
          .replaceAll('sddefault.jpg', 'default.jpg')
          .replaceAll('hqdefault.jpg', 'default.jpg')
          .replaceAll('mqdefault.jpg', 'default.jpg')
          .replaceAll('maxresdefault.jpg', 'default.jpg')
          .replaceAll('sddefault.webp', 'default.jpg')
          .replaceAll('hqdefault.webp', 'default.jpg')
          .replaceAll('mqdefault.webp', 'default.jpg');
    }
    return normalized;
  }

  /// Downloads artwork bytes from [url] (null on failure or timeout).
  static Future<Uint8List?> networkBytes(String url) => _downloadBytes(url);

  static Future<Uint8List?> _downloadBytes(String url) async {
    try {
      final req = await _client
          .getUrl(Uri.parse(url))
          .timeout(const Duration(seconds: 10));
      final headers = ArtworkService.imageHeadersForUrl(url);
      headers?.forEach(
        (k, v) => req.headers.set(k, v, preserveHeaderCase: true),
      );
      final resp = await req.close().timeout(const Duration(seconds: 12));
      if (resp.statusCode == 200) {
        return await consolidateHttpClientResponseBytes(resp)
            .timeout(const Duration(seconds: 15));
      }
      await resp.drain<void>();
    } catch (e) {
      DebugLog.write('[palette] artwork download failed: $e');
    }
    return null;
  }

  /// Downloads and briefly caches micro-thumbnails (~1-3 KB) so [dominant] and
  /// [halftoneGrid] share a single HTTP request per track.
  static Future<Uint8List?> _downloadMicroBytes(String url) {
    final cached = _microBytesCache.remove(url);
    if (cached != null) {
      _microBytesCache[url] = cached;
      return Future.value(cached);
    }
    final inFlight = _microDownloadInFlight[url];
    if (inFlight != null) return inFlight;
    final future = _downloadBytes(url).then((bytes) {
      if (bytes != null && bytes.isNotEmpty) {
        _microBytesCache[url] = bytes;
        _trim(_microBytesCache, _maxMicroBytesEntries);
      }
      return bytes;
    }).whenComplete(() {
      _microDownloadInFlight.remove(url);
    });
    _microDownloadInFlight[url] = future;
    return future;
  }

  static Future<(Color?, double?)> _fetchAndComputeDominant(String url) async {
    // 1. Try micro-thumbnail first (1-3 KB) for instantaneous download on slow internet
    final microUrl = microThumbnailUrl(url);
    final microBytes = await _downloadMicroBytes(microUrl);
    if (microBytes != null && microBytes.isNotEmpty) {
      final native = await _decodeSmallRgbaNative(microBytes);
      final res = native != null
          ? _paletteFromRgba(native.rgba, native.width, native.height)
          : await compute(computePaletteDataFromBytes, microBytes);
      if (res.$1 != fallback) return res;
    }

    // 2. Fallback to original URL if micro-thumbnail returned fallback or failed
    if (microUrl != url) {
      final originalBytes = await _downloadBytes(url);
      if (originalBytes != null && originalBytes.isNotEmpty) {
        final native = await _decodeSmallRgbaNative(originalBytes);
        final res = native != null
            ? _paletteFromRgba(native.rgba, native.width, native.height)
            : await compute(computePaletteDataFromBytes, originalBytes);
        if (res.$1 != fallback) return res;
      }
    }
    return (null, null);
  }

  /// [accent] as a signal colour: full saturation and a fixed mid-high
  /// lightness, so a dull or dark cover still gives a mark that reads on
  /// graphite. Greys (no real hue) fall back to a warm yellow.
  static Color vivid(Color accent) {
    final hsl = HSLColor.fromColor(accent);
    if (hsl.saturation < 0.12) return const Color(0xFFF5C518);
    // Same lightness reads very differently by hue (violet looks dark,
    // yellow bright), so lift it until the colour is bright enough for small
    // text on graphite.
    var out = hsl.withSaturation(hsl.saturation.clamp(0.80, 1.0));
    var lightness = 0.58;
    var color = out.withLightness(lightness).toColor();
    while (color.computeLuminance() < 0.30 && lightness < 0.78) {
      lightness += 0.02;
      color = out.withLightness(lightness).toColor();
    }
    return color;
  }

  /// The accent for controls (play button, sliders, active highlights): the
  /// song colour pushed to a bright signal colour, see [vivid].
  static Color controlAccent(Color accent) => vivid(accent);

  /// The accent as text, icons and highlights on the dark panels: the same
  /// signal colour as [controlAccent].
  static Color readableAccent(Color accent) => vivid(accent);

  /// A dark, low-key tint of [accent] used to subtly wash a surface (e.g. the
  /// player background or the mini-player bar) with the artwork's colour
  /// without overpowering it. Lower [lightness] = more subtle.
  static Color wash(Color accent, {double lightness = 0.10}) =>
      HSLColor.fromColor(accent).withLightness(lightness).toColor();

  /// Computes both dominant color and overall relative luminance from a base64 string.
  static (Color, double) computePaletteData(String base64Art) {
    try {
      final bytes = base64Decode(base64Art);
      return computePaletteDataFromBytes(Uint8List.fromList(bytes));
    } catch (_) {
      return (fallback, 0.0);
    }
  }

  /// Runs in a background isolate: decodes, downsamples, and picks the most
  /// "vibrant" frequent colour while calculating a center-weighted relative
  /// luminance.
  ///
  /// The luminance is weighted towards the middle of the cover because the
  /// lyric text and overlays sit there: a cover can be bright overall yet have
  /// a dark patch exactly behind the text, and the middle is what the text
  /// colour decision has to match.
  static (Color, double) computePaletteDataFromBytes(Uint8List bytes) {
    try {
      final decoded = img.decodeImage(bytes);
      if (decoded == null) return (fallback, 0.0);
      final small = img.copyResize(decoded, width: 32, height: 32);

      final counts = <int, int>{};
      double totalLum = 0.0;
      double totalWeight = 0.0;
      final centerLums = <double>[];

      for (final p in small) {
        final r = p.r.toInt();
        final g = p.g.toInt();
        final b = p.b.toInt();
        final lum = (0.2126 * r + 0.7152 * g + 0.0722 * b) / 255.0;
        // Full weight inside the central ~55% box, tapering to a quarter at
        // the very edges so vignettes and dark frames matter less.
        final dx = (p.x - 15.5).abs() / 15.5;
        final dy = (p.y - 15.5).abs() / 15.5;
        final d = math.max(dx, dy).clamp(0.0, 1.0);
        final weight = d <= 0.55 ? 1.0 : 1.0 - ((d - 0.55) / 0.45) * 0.75;
        totalLum += lum * weight;
        totalWeight += weight;
        if (d <= 0.55) centerLums.add(lum);

        final r16 = (r ~/ 16) * 16;
        final g16 = (g ~/ 16) * 16;
        final b16 = (b ~/ 16) * 16;
        final key = (r16 << 16) | (g16 << 8) | b16;
        counts[key] = (counts[key] ?? 0) + 1;
      }

      // The reported luminance blends the center-weighted mean with the 10th
      // percentile of the central band: lyrics need the middle to be bright
      // nearly everywhere, not just on average, so a dark patch right behind
      // the text still flips it to white.
      final meanLum = totalWeight > 0 ? (totalLum / totalWeight) : 0.0;
      var avgLum = meanLum;
      if (centerLums.length >= 10) {
        centerLums.sort();
        final p10 = centerLums[((centerLums.length - 1) * 0.10).floor()];
        avgLum = math.min(meanLum, p10);
      }

      int? best;
      double bestScore = -1;
      for (final entry in counts.entries) {
        final key = entry.key;
        final r = (key >> 16) & 0xFF;
        final g = (key >> 8) & 0xFF;
        final b = key & 0xFF;
        final maxC = math.max(r, math.max(g, b));
        final minC = math.min(r, math.min(g, b));
        final sat = (maxC - minC) / 255.0;
        final lum = (maxC + minC) / 510.0;
        var score = entry.value * (1 + sat * 2.5);
        if (lum < 0.15 || lum > 0.88) score *= 0.3; // near black / white
        if (sat < 0.15) score *= 0.4; // gray
        if (score > bestScore) {
          bestScore = score;
          best = key;
        }
      }

      if (best == null) return (fallback, avgLum);
      final raw = Color(0xFF000000 | best);
      return (readableAccent(raw), avgLum);
    } catch (_) {
      return (fallback, 0.0);
    }
  }

  /// Synchronous cached 48x48 RGB halftone grid (`48 * 48 * 3` bytes) if ready.
  static Uint8List? halftoneGridSync(Song song) {
    final id = song.id;
    final cached = _halftoneCache.remove(id);
    if (cached != null) {
      _halftoneCache[id] = cached;
      return cached;
    }
    return null;
  }

  /// Decodes and downsamples [song]'s artwork into a compact 48x48 RGB grid
  /// (`halftoneGridSize * halftoneGridSize * 3` bytes) in a background isolate.
  /// Automatically strips black letterbox bars on 4:3 thumbnails and caches up
  /// to [_maxHalftoneEntries] songs in RAM (~165 KB max).
  static Future<Uint8List?> halftoneGrid(Song song) {
    final art = song.artwork;
    if (art == null || art.isEmpty) return Future.value(null);
    final id = song.id;
    final cached = halftoneGridSync(song);
    if (cached != null) return Future.value(cached);
    final inFlight = _halftoneInFlight[id];
    if (inFlight != null) return inFlight;

    final future = _extractHalftoneGrid(song, art).then((grid) {
      _halftoneInFlight.remove(id);
      if (grid != null) {
        _halftoneCache.remove(id);
        _halftoneCache[id] = grid;
        _trim(_halftoneCache, _maxHalftoneEntries);
      }
      return grid;
    }).catchError((_) {
      _halftoneInFlight.remove(id);
      return null;
    });
    _halftoneInFlight[id] = future;
    return future;
  }

  static Future<Uint8List?> _extractHalftoneGrid(Song song, String art) async {
    try {
      Uint8List? data;
      if (art.startsWith('http')) {
        final microUrl = microThumbnailUrl(art);
        data = await _downloadMicroBytes(microUrl);
        if ((data == null || data.isEmpty) && microUrl != art) {
          data = await _downloadBytes(art);
        }
      } else {
        data = await bytesAsync(song);
      }
      if (data == null || data.isEmpty) return null;
      final native = await _decodeSmallRgbaNative(data);
      if (native != null) {
        final grid = _halftoneGridFromRgba(
          native.rgba,
          native.width,
          native.height,
        );
        if (grid != null) return grid;
      }
      return await compute(computeHalftoneGridFromBytes, data);
    } catch (_) {
      return null;
    }
  }

  /// Runs in a background isolate: decodes raw image bytes, strips black
  /// letterbox bars if present, center-crops to square, and downsamples to a
  /// packed RGB [Uint8List] of size `halftoneGridSize * halftoneGridSize * 3`.
  static Uint8List? computeHalftoneGridFromBytes(Uint8List bytes) {
    try {
      final decoded = img.decodeImage(bytes);
      if (decoded == null || decoded.width <= 0 || decoded.height <= 0) {
        return null;
      }
      var src = decoded;

      // Trim symmetric black letterbox bars common on 4:3 video thumbnails.
      if (src.width > src.height && src.height >= 24) {
        final maxTrim = (src.height * 0.18).round();
        double rowAvgLum(int y) {
          var sum = 0.0;
          var count = 0;
          for (var x = 0; x < src.width; x += 2) {
            final p = src.getPixel(x, y);
            sum += 0.2126 * p.r + 0.7152 * p.g + 0.0722 * p.b;
            count++;
          }
          return count > 0 ? sum / count : 255.0;
        }

        var top = 0;
        while (top < maxTrim && rowAvgLum(top) < 16.0) {
          top++;
        }
        var bottom = 0;
        while (bottom < maxTrim && rowAvgLum(src.height - 1 - bottom) < 16.0) {
          bottom++;
        }
        final trim = math.min(top, bottom);
        if (trim >= 2 && src.height - trim * 2 >= 16) {
          src = img.copyCrop(
            src,
            x: 0,
            y: trim,
            width: src.width,
            height: src.height - trim * 2,
          );
        }
      }

      // Center-crop to square so cover art never stretches.
      if (src.width != src.height) {
        final side = math.min(src.width, src.height);
        final ox = (src.width - side) ~/ 2;
        final oy = (src.height - side) ~/ 2;
        src = img.copyCrop(src, x: ox, y: oy, width: side, height: side);
      }

      final small = img.copyResize(
        src,
        width: halftoneGridSize,
        height: halftoneGridSize,
        interpolation: img.Interpolation.average,
      );
      final out = Uint8List(halftoneGridSize * halftoneGridSize * 3);
      var o = 0;
      for (var y = 0; y < halftoneGridSize; y++) {
        for (var x = 0; x < halftoneGridSize; x++) {
          final p = small.getPixel(x, y);
          out[o++] = p.r.toInt().clamp(0, 255);
          out[o++] = p.g.toInt().clamp(0, 255);
          out[o++] = p.b.toInt().clamp(0, 255);
        }
      }
      return out;
    } catch (_) {
      return null;
    }
  }

  /// Runs in a background isolate: decodes, downsamples, and picks the most
  /// vibrant frequent colour.
  static Color computeDominant(String base64Art) =>
      computePaletteData(base64Art).$1;

  /// Runs in a background isolate on raw image bytes.
  static Color computeDominantFromBytes(Uint8List bytes) =>
      computePaletteDataFromBytes(bytes).$1;
}
