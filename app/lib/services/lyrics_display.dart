import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// How the current line lights up as it is sung.
enum WordGlowMode {
  /// Word by word: by the lyrics' own word timing when they carry it,
  /// otherwise by an estimate. (Stored as "estimated"; the former "exact"
  /// setting, which lit untimed lines all at once, loads as this.)
  estimated,

  /// The whole line lights up at once.
  off,
}

/// Persisted lyrics display preference shared by the lyrics view and the
/// Lyrics Options sheet.
class LyricsDisplay {
  LyricsDisplay._();

  static const String _keepScreenOnKey = 'peerm_lyrics_keep_screen_on';
  static const String _wordGlowKey = 'peerm_lyrics_word_glow';
  static const String _glowDelayKey = 'peerm_lyrics_glow_delay_ms';
  static const String _textScaleKey = 'peerm_lyrics_text_scale';

  /// The text sizes on offer, as a multiple of the default size.
  static const Map<String, double> textSizes = {
    'S': 0.85,
    'M': 1.0,
    'L': 1.2,
    'XL': 1.4,
  };

  /// Lyric text size, one of [textSizes]. Long lines still shrink to fit.
  static final ValueNotifier<double> textScale = ValueNotifier<double>(1.0);

  /// Updates and persists [textScale].
  static Future<void> setTextScale(double value) async {
    if (!textSizes.containsValue(value) || textScale.value == value) return;
    textScale.value = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_textScaleKey, value);
  }

  /// How far the word glow is held back (positive) or pulled forward
  /// (negative), in milliseconds, for songs where it runs off from the voice.
  /// Only the glow moves; the line changes stay where the lyrics put them.
  static final ValueNotifier<int> glowDelayMs = ValueNotifier<int>(0);
  static const int glowDelayLimitMs = 500;

  /// Updates and persists [glowDelayMs] (kept within +-[glowDelayLimitMs]).
  static Future<void> setGlowDelayMs(int value) async {
    final v = value.clamp(-glowDelayLimitMs, glowDelayLimitMs);
    if (glowDelayMs.value == v) return;
    glowDelayMs.value = v;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_glowDelayKey, v);
  }

  /// How the current line lights up; see [WordGlowMode].
  static final ValueNotifier<WordGlowMode> wordGlow =
      ValueNotifier<WordGlowMode>(WordGlowMode.estimated);

  /// Updates and persists [wordGlow].
  static Future<void> setWordGlow(WordGlowMode value) async {
    if (wordGlow.value == value) return;
    wordGlow.value = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_wordGlowKey, value.name);
  }

  /// Keep the screen awake while the player shows lyrics or the visualizer.
  static final ValueNotifier<bool> keepScreenOn = ValueNotifier<bool>(true);

  /// Loads the persisted preferences. Called once during bootstrap.
  static Future<void> init(SharedPreferences prefs) async {
    keepScreenOn.value = prefs.getBool(_keepScreenOnKey) ?? true;
    glowDelayMs.value = (prefs.getInt(_glowDelayKey) ?? 0).clamp(
      -glowDelayLimitMs,
      glowDelayLimitMs,
    );
    final scale = prefs.getDouble(_textScaleKey);
    textScale.value =
        scale != null && textSizes.containsValue(scale) ? scale : 1.0;
    final glow = prefs.getString(_wordGlowKey);
    wordGlow.value = WordGlowMode.values.firstWhere(
      (m) => m.name == glow,
      orElse: () => WordGlowMode.estimated,
    );
  }

  /// Updates and persists [keepScreenOn].
  static Future<void> setKeepScreenOn(bool value) async {
    if (keepScreenOn.value == value) return;
    keepScreenOn.value = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_keepScreenOnKey, value);
  }
}
