import 'package:flutter/material.dart';

import '../../models/song.dart';
import '../../services/loudness_service.dart';
import '../../services/lyrics_display.dart';
import '../../services/lyrics_service.dart';

/// Shared by the player and timing preview. Repaint only at word boundaries.
class LyricHighlight extends ChangeNotifier {
  List<LyricLine>? _lines;
  int _index = -1;
  List<LyricSpan> _words = const [];
  int _sung = 0;

  void update(
    List<LyricLine> lines,
    int index,
    Duration position,
    Song song, {
    bool notify = true,
  }) {
    final changed = !identical(lines, _lines) || index != _index;
    if (changed) {
      _lines = lines;
      _index = index;
      _words = LyricsService.spansFor(
        lines,
        index,
        onsets: LoudnessService.onsetsFor(song),
      );
    }
    final clock =
        position - Duration(milliseconds: LyricsDisplay.glowDelayMs.value);
    final sung = _words.indexWhere((word) => word.start > clock);
    final count = sung < 0 ? _words.length : sung;
    if (!changed && count == _sung) return;
    _sung = count;
    if (notify) notifyListeners();
  }

  TextSpan text(TextStyle lit, TextStyle waiting) => TextSpan(
    children: [
      if (_sung > 0)
        TextSpan(
          text: _words.take(_sung).map((w) => w.text).join(),
          style: lit,
        ),
      if (_sung < _words.length)
        TextSpan(
          text: _words.skip(_sung).map((w) => w.text).join(),
          style: waiting,
        ),
    ],
  );
}
