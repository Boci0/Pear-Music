import 'dart:io';

import '../../theme/glass.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:url_launcher/url_launcher.dart';

import '../../models/song.dart';
import '../../services/lyrics_display.dart';
import '../../services/loudness_service.dart';
import '../../services/lyrics_service.dart';
import '../../services/player_service.dart';
import '../action_panel.dart';
import '../../services/artwork_palette.dart';
import 'player_preview.dart';
import 'lyric_highlight.dart';
import 'playback_tool.dart';
import '../playlist_artwork.dart';

/// Modal bottom sheet allowing users to fine-tune lyrics synchronization timing
/// or search and select alternate lyrics from LRCLIB.
Future<void> showLyricSyncSheet(
  BuildContext context, {
  required Song song,
  required PlayerService player,
  bool initialSearchOpen = false,
  VoidCallback? onLyricsUpdated,
}) async {
  await showActionPanel<void>(
    context,
    width: 840,
    builder: (desktop) => _LyricSyncSheetContent(
      song: song,
      player: player,
      initialSearchOpen: initialSearchOpen,
      onLyricsUpdated: onLyricsUpdated,
    ),
  );
}

class _LyricSyncSheetContent extends StatefulWidget {
  final Song song;
  final PlayerService player;
  final bool initialSearchOpen;
  final VoidCallback? onLyricsUpdated;

  const _LyricSyncSheetContent({
    required this.song,
    required this.player,
    this.initialSearchOpen = false,
    this.onLyricsUpdated,
  });

  @override
  State<_LyricSyncSheetContent> createState() => _LyricSyncSheetContentState();
}

class _LyricSyncSheetContentState extends State<_LyricSyncSheetContent> {
  List<LyricLine> _lines = const [];
  bool get _preview => PlayerPreview.of(context) != null;
  int _loadedOffset = 0;
  int _currentOffsetMs = 0;
  bool _isLoadingOffset = true;

  late final TextEditingController _searchController;
  bool _isSearching = false;
  List<LrcCandidate> _candidates = const [];
  bool _hasSearched = false;
  late int _page;
  String? _help;

  String? _localAudioPath;
  String? _currentRawLrc;
  int? _selectedCandidateId;

  static String _normalizeLrc(String content) {
    return content
        .replaceAll(
          RegExp(r'\[offset:\s*[+-]?\d+\s*\]', caseSensitive: false),
          '',
        )
        .replaceAll('\r\n', '\n')
        .trim();
  }

  @override
  void initState() {
    super.initState();
    _page = widget.initialSearchOpen ? 2 : 0;
    final library = widget.player.library;
    if (library.hasSongFile(widget.song)) {
      _localAudioPath = library.songFile(widget.song).path;
    }

    _searchController = TextEditingController(
      text: LyricsService.cleanTrackTitle(widget.song.title),
    );

    if (_preview) {
      final lines = PlayerPreview.of(context)!.lines;
      _lines = [
        for (final (i, text) in lines.indexed)
          LyricLine(
            timestamp: Duration(seconds: i * 4),
            text: text,
          ),
      ];
      _currentRawLrc = lines.map((s) => '[00:00.00]$s').join('\n');
      _nudgeTarget = _lines.firstOrNull;
      _isLoadingOffset = false;
      return;
    }
    _loadCurrentOffset();
    _pickPlayingLine();
    if (widget.initialSearchOpen) {
      _performSearch();
    }
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _loadCurrentOffset() async {
    final offset = await LyricsService.getOffset(
      widget.song,
      localAudioPath: _localAudioPath,
    );
    final raw = await LyricsService.getRawLrc(
      widget.song,
      localAudioPath: _localAudioPath,
    );
    if (!mounted) return;
    setState(() {
      _loadedOffset = _currentOffsetMs = offset;
      _currentRawLrc = raw;
      _isLoadingOffset = false;
    });
  }

  Future<void> _adjustOffset(int deltaMs) async {
    if (_isLoadingOffset) return;
    final newOffset = _currentOffsetMs + deltaMs;
    setState(() {
      _currentOffsetMs = newOffset;
    });
    if (_preview) return;
    final lines = await LyricsService.setOffset(
      widget.song,
      newOffset,
      localAudioPath: _localAudioPath,
    );
    if (mounted && newOffset == _currentOffsetMs && lines.isNotEmpty) {
      // A global shift preserves line order. Keep the selected occurrence
      // even when the same text appears in several choruses.
      final selected = _nudgeTarget == null
          ? -1
          : _lines.indexOf(_nudgeTarget!);
      setState(() {
        _loadedOffset = newOffset;
        _lines = lines;
        _nudgeTarget = selected < 0 || selected >= lines.length
            ? null
            : lines[selected];
        if (_currentRawLrc != null) {
          _currentRawLrc = LyricsService.applyOffsetTag(
            _currentRawLrc!,
            newOffset,
          );
        }
      });
    }
    widget.onLyricsUpdated?.call();
  }

  Future<void> _resetOffset() => _adjustOffset(-_currentOffsetMs);

  /// Copies what is needed to diagnose a lyric timing report (never the
  /// lyric text itself).
  Future<void> _copyTimingReport() async {
    if (_preview) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        const SnackBar(content: Text('Sample lyrics in Pear Gallery')),
      );
      return;
    }
    final path = _localAudioPath;
    final raw = _currentRawLrc;
    final hasLocalLrc =
        path != null && await File(p.setExtension(path, '.lrc')).exists();
    final lyrics = await LyricsService.getLyrics(
      widget.song,
      localAudioPath: path,
    );
    final source = hasLocalLrc
        ? 'local .lrc file'
        : raw == null
        ? 'none'
        : switch (LyricsService.sourceOf(raw)) {
            'lrclib' => 'LRCLIB',
            'netease' => 'NetEase',
            'lrclib-manual' => 'LRCLIB (picked by hand)',
            _ => 'unknown (saved before sources were recorded)',
          };
    final borrowed = raw?.contains(LyricsService.timingBorrowedMark) ?? false;
    final report = LyricsService.timingReport(
      song: widget.song,
      songLength: widget.player.duration,
      position: widget.player.position ?? Duration.zero,
      lyrics: lyrics,
      offsetMs: _currentOffsetMs,
      glowDelayMs: LyricsDisplay.glowDelayMs.value,
      source: borrowed ? '$source + word timing from NetEase' : source,
      onsets: LoudnessService.onsetsFor(widget.song),
    );
    await Clipboard.setData(ClipboardData(text: report));
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(
        content: const Text('Timing report copied'),
        action: SnackBarAction(
          label: 'Open issue form',
          onPressed: () => launchUrl(
            LyricsService.timingIssueUri(widget.song),
            mode: LaunchMode.externalApplication,
          ),
        ),
      ),
    );
  }

  bool _isBorrowing = false;

  // The line being nudged on its own (see [LyricsService.nudgeLine]) and how
  // far it has been moved since it was picked.
  LyricLine? _nudgeTarget;
  int _nudgedMs = 0;

  /// Picks the line being sung now as the one to nudge.
  Future<void> _pickPlayingLine() async {
    if (_preview) {
      setState(() {
        _nudgeTarget = _lines.firstOrNull;
        _nudgedMs = 0;
      });
      return;
    }
    final lines = await LyricsService.getLyrics(
      widget.song,
      localAudioPath: _localAudioPath,
    );
    if (!mounted) return;
    final position = widget.player.position ?? Duration.zero;
    LyricLine? playing;
    for (final line in lines) {
      if (!line.timed || line.text.isEmpty) continue;
      if (line.timestamp > position) break;
      playing = line;
    }
    setState(() {
      _lines = lines;
      _loadedOffset = _currentOffsetMs;
      _nudgeTarget = playing;
      _nudgedMs = 0;
    });
  }

  Future<void> _nudgePickedLine(int deltaMs) async {
    final target = _nudgeTarget;
    if (target == null) return;
    if (_preview) {
      setState(() => _nudgedMs += deltaMs);
      return;
    }
    final lines = await LyricsService.nudgeLine(
      widget.song,
      target,
      deltaMs,
      localAudioPath: _localAudioPath,
    );
    if (!mounted) return;
    if (lines == null) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        const SnackBar(content: Text('Could not find this line to move it')),
      );
      return;
    }
    // Follow the line to its new time.
    final wanted = target.timestamp + Duration(milliseconds: deltaMs);
    LyricLine? moved;
    for (final line in lines) {
      if (line.text != target.text) continue;
      if (moved == null ||
          (line.timestamp - wanted).abs() < (moved.timestamp - wanted).abs()) {
        moved = line;
      }
    }
    final raw = await LyricsService.getRawLrc(
      widget.song,
      localAudioPath: _localAudioPath,
    );
    if (!mounted) return;
    setState(() {
      _lines = lines;
      _loadedOffset = _currentOffsetMs;
      _nudgeTarget = moved ?? target;
      _nudgedMs += deltaMs;
      _currentRawLrc = raw;
    });
    widget.onLyricsUpdated?.call();
  }

  Widget _buildLineNudgeCard(ColorScheme scheme) {
    final target = _nudgeTarget;
    return Column(
      key: const ValueKey('lyrics_line_nudge'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _settingRow(
          'One line',
          'Only one line is early or late? Pick the playing line, then nudge '
              'it. The rest of the lyrics stay put.',
          Text(
            _nudgedMs == 0
                ? ''
                : 'Moved ${_nudgedMs > 0 ? '+' : ''}$_nudgedMs ms',
            style: Theme.of(
              context,
            ).textTheme.labelLarge?.copyWith(color: scheme.primary),
          ),
        ),
        Text(
          target?.text ?? 'No line is playing yet',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: Theme.of(context).textTheme.bodySmall?.copyWith(
            color: target == null ? scheme.onSurfaceVariant : scheme.onSurface,
          ),
        ),
        const SizedBox(height: 6),
        _nudgeRow(
          onNudge: target == null ? null : _nudgePickedLine,
          middle: OutlinedButton(
            key: const ValueKey('lyrics_line_nudge_pick'),
            onPressed: _pickPlayingLine,
            style: _smallButtonStyle(outlined: true),
            child: const Text('Playing line'),
          ),
        ),
      ],
    );
  }

  TextStyle? _rowLabel(ColorScheme scheme) =>
      Theme.of(context).textTheme.bodyMedium?.copyWith(
        fontSize: 14,
        fontWeight: FontWeight.w600,
        color: scheme.onSurface,
      );

  Widget _settingRow(String label, String help, Widget control) {
    final scheme = Theme.of(context).colorScheme;
    final open = _help == label;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(label, style: _rowLabel(scheme)),
                  IconButton(
                    key: ValueKey('help_$label'),
                    tooltip: open ? 'Hide help for $label' : 'About $label',
                    onPressed: () =>
                        setState(() => _help = open ? null : label),
                    icon: Icon(
                      open ? Icons.info_rounded : Icons.info_outline_rounded,
                      size: 18,
                      color: open ? scheme.primary : scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
              control,
            ],
          ),
          if (open)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(
                help,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                  height: 1.4,
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// A compact single-choice row of square segments.
  Widget _segments<T>({
    Key? key,
    required List<T> values,
    required List<String> labels,
    required T selected,
    required Future<void> Function(T) onSelected,
  }) {
    return SegmentedButton<T>(
      key: key,
      segments: [
        for (var i = 0; i < values.length; i++)
          ButtonSegment(
            value: values[i],
            label: Text(
              labels[i],
              style: TextStyle(
                fontFamily: Theme.of(context).platform == TargetPlatform.windows
                    ? "Segoe UI"
                    : "Roboto",
                fontSize: 13,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
      ],
      selected: {selected},
      onSelectionChanged: (selection) {
        onSelected(selection.first);
        setState(() {});
      },
      showSelectedIcon: false,
      style: ButtonStyle(
        side: const WidgetStatePropertyAll(BorderSide.none),
        visualDensity: VisualDensity.compact,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        shape: WidgetStatePropertyAll(
          RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(PearGlassTokens.r(14)),
          ),
        ),
      ),
    );
  }

  /// -0.5s, -0.1s, [middle], +0.1s, +0.5s across the sheet's width.
  Widget _nudgeRow({
    required void Function(int ms)? onNudge,
    required Widget middle,
  }) {
    Widget step(int ms) => _buildOffsetButton(
      '${ms > 0 ? '+' : '-'}${(ms.abs() / 1000).toStringAsFixed(1)}s',
      onNudge == null ? null : () => onNudge(ms),
    );
    return Row(
      children: [
        Expanded(child: step(-500)),
        const SizedBox(width: 4),
        Expanded(child: step(-100)),
        const SizedBox(width: 4),
        Expanded(flex: 2, child: middle),
        const SizedBox(width: 4),
        Expanded(child: step(100)),
        const SizedBox(width: 4),
        Expanded(child: step(500)),
      ],
    );
  }

  ButtonStyle _smallButtonStyle({bool outlined = false}) {
    final shape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(PearGlassTokens.r(16)),
    );
    final text = Theme.of(
      context,
    ).textTheme.labelSmall?.copyWith(fontSize: 11.5);
    return outlined
        ? OutlinedButton.styleFrom(
            visualDensity: VisualDensity.compact,
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            minimumSize: const Size(0, 32),
            padding: const EdgeInsets.symmetric(horizontal: 8),
            shape: shape,
            textStyle: text,
          )
        : TextButton.styleFrom(
            visualDensity: VisualDensity.compact,
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            shape: shape,
          );
  }

  Future<void> _borrowWordTiming() async {
    if (_preview) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        const SnackBar(content: Text('Sample lyrics in Pear Gallery')),
      );
      return;
    }
    if (_isBorrowing) return;
    setState(() => _isBorrowing = true);
    List<LyricLine>? result;
    try {
      result = await LyricsService.tryNeteaseWordTiming(
        widget.song,
        localAudioPath: _localAudioPath,
        duration: widget.player.duration,
      );
    } finally {
      if (mounted) setState(() => _isBorrowing = false);
    }
    if (!mounted) return;
    if (result != null) {
      final raw = await LyricsService.getRawLrc(
        widget.song,
        localAudioPath: _localAudioPath,
      );
      if (!mounted) return;
      setState(() {
        _currentRawLrc = raw;
        _lines = result!;
        _nudgeTarget = null;
        _nudgedMs = 0;
        _loadedOffset = _currentOffsetMs;
      });
      widget.onLyricsUpdated?.call();
    }
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(
        content: Text(
          result != null
              ? 'Word timing added from NetEase'
              : 'NetEase has no word timing that fits this song',
        ),
      ),
    );
  }

  Future<void> _performSearch() async {
    if (_preview) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        const SnackBar(content: Text('Sample lyrics in Pear Gallery')),
      );
      return;
    }
    final query = _searchController.text.trim();
    if (query.isEmpty || _isSearching) return;

    setState(() {
      _isSearching = true;
      _hasSearched = true;
    });

    try {
      final results = await LyricsService.searchCandidates(
        widget.song,
        query: query,
        duration: widget.player.duration,
      );
      if (!mounted) return;
      setState(() {
        _candidates = results;
        _isSearching = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _candidates = const [];
        _isSearching = false;
      });
    }
  }

  Future<void> _applyCandidate(LrcCandidate candidate) async {
    await LyricsService.applyCandidate(
      widget.song,
      candidate,
      localAudioPath: _localAudioPath,
    );
    if (mounted) {
      setState(() {
        _currentRawLrc = candidate.lyricsContent;
        _currentOffsetMs = LyricsService.extractOffsetMs(
          candidate.lyricsContent,
        );
        _selectedCandidateId = candidate.id;
        _loadedOffset = _currentOffsetMs;
        _lines = LyricsService.parseLrc(candidate.lyricsContent);
        _nudgeTarget = null;
        _nudgedMs = 0;
      });
    }
    widget.onLyricsUpdated?.call();
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            candidate.hasSyncedLyrics
                ? 'Applied synchronized lyrics from ${candidate.artistName}'
                : 'Applied lyrics from ${candidate.artistName}',
          ),
          duration: const Duration(seconds: 2),
        ),
      );
    }
  }

  String _formatDuration(double seconds) {
    final totalSec = seconds.round();
    final m = totalSec ~/ 60;
    final s = totalSec % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final desktop = Theme.of(context).platform == TargetPlatform.windows;
    final media = MediaQuery.of(context);
    final wide = desktop && media.size.width >= 760;
    final accent = ArtworkPalette.dominantSync(
      widget.song,
      fallbackColor: const Color(0xff665390),
    );
    const ink = Colors.white;
    final preview = Padding(
      padding: const EdgeInsets.symmetric(vertical: 12),
      child: StreamBuilder<Duration>(
        stream: widget.player.positionStream,
        builder: (context, _) => _LyricPreview(
          player: widget.player,
          song: widget.song,
          lines: _lines,
          offset: _loadedOffset - _currentOffsetMs,
          ink: ink,
          builder: (span) => Text.rich(
            span,
            maxLines: wide && media.size.height > 650 ? 4 : 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: (wide ? 28 : 22) * LyricsDisplay.textScale.value,
              height: 1.17,
              letterSpacing: -.6,
              fontWeight: FontWeight.w700,
            ),
          ),
        ),
      ),
    );
    final banner = Stack(
      children: [
        Positioned.fill(
          child: DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [
                  Color.lerp(accent, const Color(0xff301946), .58)!,
                  const Color(0xff151322),
                ],
              ),
            ),
            child: ToolDots(widget.player),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 12, 12, 10),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      'Lyric timing',
                      style: TextStyle(
                        color: ink,
                        fontSize: 18,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  IconButton(
                    key: const ValueKey('lyrics_options_close'),
                    tooltip: 'Close',
                    onPressed: () => Navigator.pop(context),
                    icon: Icon(Icons.close_rounded, color: ink),
                  ),
                ],
              ),
              if (wide)
                Expanded(
                  child: Center(
                    child: LayoutBuilder(
                      builder: (context, bounds) {
                        final size = bounds.maxHeight.clamp(0.0, 204.0);
                        return size < 54
                            ? const SizedBox.shrink()
                            : PlaylistArtwork(
                                firstSong: widget.song,
                                size: size,
                              );
                      },
                    ),
                  ),
                ),
              preview,
              Text(
                widget.song.title,
                style: TextStyle(color: ink.withValues(alpha: .8)),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              const SizedBox(height: 8),
            ],
          ),
        ),
      ],
    );
    final controls = Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 4),
          child: SizedBox(
            width: double.infinity,
            child: _segments<int>(
              values: const [0, 1, 2],
              labels: const ['Display', 'Timing', 'Sources'],
              selected: _page,
              onSelected: (page) async {
                _page = page;
                _help = null;
              },
            ),
          ),
        ),
        Expanded(
          child: SingleChildScrollView(
            key: ValueKey(_page),
            primary: false,
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (_page == 0) ...[
                  _settingRow(
                    'Text size',
                    'How big the lyrics are. Long lines still shrink to fit.',
                    _segments<double>(
                      key: const ValueKey('lyrics_text_size'),
                      values: LyricsDisplay.textSizes.values.toList(),
                      labels: LyricsDisplay.textSizes.keys.toList(),
                      selected: LyricsDisplay.textScale.value,
                      onSelected: LyricsDisplay.setTextScale,
                    ),
                  ),
                  _settingRow(
                    'Word glow',
                    'Words light up at their timestamps. When only line times are available, Pear estimates the words. Off lights the whole line.',
                    _segments<WordGlowMode>(
                      key: const ValueKey('lyrics_word_glow'),
                      values: const [WordGlowMode.estimated, WordGlowMode.off],
                      labels: const ['Word by word', 'Off'],
                      selected: LyricsDisplay.wordGlow.value,
                      onSelected: LyricsDisplay.setWordGlow,
                    ),
                  ),
                  // Its own transparent surface: the tile's tap ripple needs one.
                  Material(
                    type: MaterialType.transparency,
                    child: SwitchListTile(
                      key: const ValueKey('lyrics_keep_screen_on'),
                      contentPadding: EdgeInsets.zero,
                      dense: true,
                      title: Text('Keep screen on', style: _rowLabel(scheme)),
                      subtitle: const Text(
                        'While lyrics or the visualizer are showing.',
                      ),
                      value: LyricsDisplay.keepScreenOn.value,
                      onChanged: (value) {
                        LyricsDisplay.setKeepScreenOn(value);
                        setState(() {});
                      },
                    ),
                  ),
                ] else if (_page == 1) ...[
                  _settingRow(
                    'Whole song',
                    'Whole song early or late? Shift every line together. '
                        'Negative shows lyrics earlier; positive delays them.',
                    Text(
                      _isLoadingOffset
                          ? '···'
                          : _currentOffsetMs == 0
                          ? 'In sync'
                          : '${_currentOffsetMs > 0 ? '+' : ''}'
                                '${(_currentOffsetMs / 1000.0).toStringAsFixed(1)}s',
                      style: Theme.of(context).textTheme.labelLarge?.copyWith(
                        fontWeight: FontWeight.w600,
                        color: _currentOffsetMs == 0
                            ? scheme.onSurfaceVariant
                            : scheme.primary,
                      ),
                    ),
                  ),
                  _nudgeRow(
                    onNudge: _adjustOffset,
                    middle: OutlinedButton(
                      onPressed: _currentOffsetMs == 0 ? null : _resetOffset,
                      style: _smallButtonStyle(outlined: true),
                      child: const Text('Reset'),
                    ),
                  ),
                  if (!_isLoadingOffset &&
                      _currentRawLrc != null &&
                      LyricsService.parseLrc(
                        _currentRawLrc!,
                      ).any((l) => l.timed))
                    _buildLineNudgeCard(scheme),
                  _settingRow(
                    'Highlight delay',
                    'Lines are right but the word highlight is off? Slide right '
                        'if it runs ahead of the words, left if it lags. Only the '
                        'highlight moves, not the lines.',
                    Text(
                      LyricsDisplay.glowDelayMs.value == 0
                          ? 'Default'
                          : '${LyricsDisplay.glowDelayMs.value > 0 ? '+' : ''}'
                                '${LyricsDisplay.glowDelayMs.value} ms',
                      style: Theme.of(context).textTheme.labelLarge?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                  Slider(
                    key: const ValueKey('lyrics_glow_delay'),
                    min: -LyricsDisplay.glowDelayLimitMs.toDouble(),
                    max: LyricsDisplay.glowDelayLimitMs.toDouble(),
                    divisions: 20,
                    value: LyricsDisplay.glowDelayMs.value.toDouble(),
                    onChanged: (v) {
                      LyricsDisplay.setGlowDelayMs(v.round());
                      setState(() {});
                    },
                  ),
                ] else ...[
                  if (_lines.any((line) => line.timed))
                    Text(
                      _lines.any((line) => line.words.isNotEmpty)
                          ? 'Word timestamps available'
                          : 'Line timestamps only. Word timing is estimated.',
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  Wrap(
                    spacing: 4,
                    children: [
                      if (_currentRawLrc != null &&
                          !LyricsService.hasWordTiming(_currentRawLrc!))
                        TextButton.icon(
                          key: const ValueKey('lyrics_borrow_word_timing'),
                          onPressed: _isLoadingOffset || _isBorrowing
                              ? null
                              : _borrowWordTiming,
                          icon: const Icon(Icons.timer_outlined, size: 16),
                          label: const Text('Try NetEase word timing'),
                          style: _smallButtonStyle(),
                        ),
                      TextButton.icon(
                        key: const ValueKey('lyrics_report_timing'),
                        onPressed: _isLoadingOffset ? null : _copyTimingReport,
                        icon: const Icon(Icons.content_copy_rounded, size: 16),
                        label: const Text('Report timing'),
                        style: _smallButtonStyle(),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  // Search Alternate Section
                  Container(
                    decoration: BoxDecoration(
                      color: scheme.surfaceContainerHighest.withValues(
                        alpha: 0.25,
                      ),
                      borderRadius: BorderRadius.circular(
                        PearGlassTokens.r(16),
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Padding(
                          padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              const SizedBox(height: 10),
                              Row(
                                children: [
                                  Expanded(
                                    child: TextField(
                                      controller: _searchController,
                                      style: Theme.of(context)
                                          .textTheme
                                          .bodyMedium
                                          ?.copyWith(fontSize: 12.5),
                                      decoration: InputDecoration(
                                        hintText: 'Song or artist name...',
                                        hintStyle: Theme.of(context)
                                            .textTheme
                                            .bodyMedium
                                            ?.copyWith(
                                              fontSize: 12.5,
                                              color: scheme.onSurfaceVariant,
                                            ),
                                        isDense: true,
                                        contentPadding:
                                            const EdgeInsets.symmetric(
                                              horizontal: 12,
                                              vertical: 8,
                                            ),
                                        border: OutlineInputBorder(
                                          borderRadius: BorderRadius.circular(
                                            PearGlassTokens.r(10),
                                          ),
                                        ),
                                      ),
                                      onSubmitted: (_) => _performSearch(),
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  FilledButton.tonalIcon(
                                    onPressed: _isSearching
                                        ? null
                                        : _performSearch,
                                    icon: _isSearching
                                        ? const SizedBox(
                                            width: 14,
                                            height: 14,
                                            child: CircularProgressIndicator(
                                              strokeWidth: 2,
                                            ),
                                          )
                                        : const Icon(
                                            Icons.search_rounded,
                                            size: 15,
                                          ),
                                    label: Text(
                                      'Search',
                                      style: Theme.of(context)
                                          .textTheme
                                          .labelSmall
                                          ?.copyWith(fontSize: 12),
                                    ),
                                    style: FilledButton.styleFrom(
                                      visualDensity: VisualDensity.compact,
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 10,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                              if (_hasSearched) ...[
                                const SizedBox(height: 10),
                                if (_candidates.isEmpty && !_isSearching)
                                  Padding(
                                    padding: const EdgeInsets.symmetric(
                                      vertical: 14,
                                    ),
                                    child: Center(
                                      child: Text(
                                        'No alternate lyrics found on LRCLIB.',
                                        style: Theme.of(context)
                                            .textTheme
                                            .bodyMedium
                                            ?.copyWith(
                                              color: scheme.onSurfaceVariant,
                                              fontSize: 12,
                                            ),
                                      ),
                                    ),
                                  )
                                else
                                  ConstrainedBox(
                                    constraints: const BoxConstraints(
                                      maxHeight: 220,
                                    ),
                                    child: ListView.separated(
                                      shrinkWrap: true,
                                      padding: EdgeInsets.zero,
                                      itemCount: _candidates.length,
                                      separatorBuilder: (_, _) =>
                                          const SizedBox(height: 6),
                                      itemBuilder: (context, index) {
                                        final c = _candidates[index];
                                        final trackDur =
                                            widget.player.duration?.inSeconds ??
                                            0;
                                        final durSec = c.duration.round();
                                        final diff = durSec - trackDur;
                                        final isCloseDuration =
                                            trackDur > 0 && diff.abs() <= 3;

                                        final normalizedCurrent = _normalizeLrc(
                                          _currentRawLrc ?? '',
                                        );
                                        final int activeCandidateIndex =
                                            _selectedCandidateId != null
                                            ? _candidates.indexWhere(
                                                (cand) =>
                                                    cand.id ==
                                                    _selectedCandidateId,
                                              )
                                            : (normalizedCurrent.isNotEmpty
                                                  ? _candidates.indexWhere(
                                                      (cand) =>
                                                          _normalizeLrc(
                                                            cand.lyricsContent,
                                                          ) ==
                                                          normalizedCurrent,
                                                    )
                                                  : -1);

                                        final bool isCurrent =
                                            index == activeCandidateIndex;

                                        final String durBadgeText;
                                        if (trackDur > 0) {
                                          if (diff == 0) {
                                            durBadgeText =
                                                '${_formatDuration(c.duration)} • Match';
                                          } else if (diff > 0) {
                                            durBadgeText =
                                                '${_formatDuration(c.duration)} (+${diff}s)';
                                          } else {
                                            durBadgeText =
                                                '${_formatDuration(c.duration)} (${diff}s)';
                                          }
                                        } else {
                                          durBadgeText = _formatDuration(
                                            c.duration,
                                          );
                                        }

                                        return Container(
                                          decoration: BoxDecoration(
                                            color: isCurrent
                                                ? scheme.primary.withValues(
                                                    alpha: 0.14,
                                                  )
                                                : (isCloseDuration
                                                      ? scheme.primary
                                                            .withValues(
                                                              alpha: 0.07,
                                                            )
                                                      : scheme
                                                            .surfaceContainerHighest
                                                            .withValues(
                                                              alpha: 0.25,
                                                            )),
                                            borderRadius: BorderRadius.circular(
                                              PearGlassTokens.r(12),
                                            ),
                                          ),
                                          child: ListTile(
                                            dense: true,
                                            contentPadding:
                                                const EdgeInsets.symmetric(
                                                  horizontal: 10,
                                                  vertical: 2,
                                                ),
                                            title: Row(
                                              children: [
                                                Expanded(
                                                  child: Text(
                                                    c.trackName.isNotEmpty
                                                        ? c.trackName
                                                        : widget.song.title,
                                                    maxLines: 1,
                                                    overflow:
                                                        TextOverflow.ellipsis,
                                                    style: Theme.of(context)
                                                        .textTheme
                                                        .bodyMedium
                                                        ?.copyWith(
                                                          fontWeight:
                                                              FontWeight.w600,
                                                          fontSize: 12.5,
                                                          color: isCurrent
                                                              ? scheme.primary
                                                              : Colors.white,
                                                        ),
                                                  ),
                                                ),
                                                const SizedBox(width: 8),
                                                // Duration Badge
                                                Container(
                                                  padding:
                                                      const EdgeInsets.symmetric(
                                                        horizontal: 6,
                                                        vertical: 2,
                                                      ),
                                                  decoration: BoxDecoration(
                                                    color: isCloseDuration
                                                        ? scheme.primary
                                                              .withValues(
                                                                alpha: 0.20,
                                                              )
                                                        : Colors.white
                                                              .withValues(
                                                                alpha: 0.08,
                                                              ),
                                                    borderRadius:
                                                        BorderRadius.circular(
                                                          PearGlassTokens.r(6),
                                                        ),
                                                  ),
                                                  child: Text(
                                                    durBadgeText,
                                                    style: Theme.of(context)
                                                        .textTheme
                                                        .labelSmall
                                                        ?.copyWith(
                                                          fontSize: 10,
                                                          fontWeight:
                                                              FontWeight.w600,
                                                          color: isCloseDuration
                                                              ? scheme.primary
                                                              : Colors.white
                                                                    .withValues(
                                                                      alpha:
                                                                          0.60,
                                                                    ),
                                                        ),
                                                  ),
                                                ),
                                                const SizedBox(width: 4),
                                                // Synced Badge
                                                Container(
                                                  padding:
                                                      const EdgeInsets.symmetric(
                                                        horizontal: 6,
                                                        vertical: 2,
                                                      ),
                                                  decoration: BoxDecoration(
                                                    color: c.hasSyncedLyrics
                                                        ? scheme.secondary
                                                              .withValues(
                                                                alpha: 0.18,
                                                              )
                                                        : Colors.white
                                                              .withValues(
                                                                alpha: 0.08,
                                                              ),
                                                    borderRadius:
                                                        BorderRadius.circular(
                                                          PearGlassTokens.r(6),
                                                        ),
                                                  ),
                                                  child: Text(
                                                    c.hasSyncedLyrics
                                                        ? 'Synced'
                                                        : 'Plain',
                                                    style: Theme.of(context)
                                                        .textTheme
                                                        .labelSmall
                                                        ?.copyWith(
                                                          fontSize: 10,
                                                          fontWeight:
                                                              FontWeight.w600,
                                                          color:
                                                              c.hasSyncedLyrics
                                                              ? scheme.secondary
                                                              : Colors.white
                                                                    .withValues(
                                                                      alpha:
                                                                          0.60,
                                                                    ),
                                                        ),
                                                  ),
                                                ),
                                              ],
                                            ),
                                            subtitle: Column(
                                              crossAxisAlignment:
                                                  CrossAxisAlignment.start,
                                              children: [
                                                const SizedBox(height: 2),
                                                Text(
                                                  '${c.artistName}${c.albumName.isNotEmpty ? ' • ${c.albumName}' : ''}',
                                                  maxLines: 1,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                  style: Theme.of(context)
                                                      .textTheme
                                                      .bodySmall
                                                      ?.copyWith(
                                                        fontSize: 11,
                                                        color: Colors.white
                                                            .withValues(
                                                              alpha: 0.65,
                                                            ),
                                                      ),
                                                ),
                                                if (c.snippet.isNotEmpty) ...[
                                                  const SizedBox(height: 2),
                                                  Text(
                                                    '"${c.snippet}"',
                                                    maxLines: 1,
                                                    overflow:
                                                        TextOverflow.ellipsis,
                                                    style: Theme.of(context)
                                                        .textTheme
                                                        .bodySmall
                                                        ?.copyWith(
                                                          fontSize: 10.5,
                                                          fontStyle:
                                                              FontStyle.italic,
                                                          color: Colors.white
                                                              .withValues(
                                                                alpha: 0.40,
                                                              ),
                                                        ),
                                                  ),
                                                ],
                                              ],
                                            ),
                                            trailing: isCurrent
                                                ? Container(
                                                    padding:
                                                        const EdgeInsets.symmetric(
                                                          horizontal: 8,
                                                          vertical: 4,
                                                        ),
                                                    decoration: BoxDecoration(
                                                      color: scheme.primary
                                                          .withValues(
                                                            alpha: 0.20,
                                                          ),
                                                      borderRadius:
                                                          BorderRadius.circular(
                                                            PearGlassTokens.r(
                                                              8,
                                                            ),
                                                          ),
                                                    ),
                                                    child: Row(
                                                      mainAxisSize:
                                                          MainAxisSize.min,
                                                      children: [
                                                        Icon(
                                                          Icons.check_rounded,
                                                          size: 14,
                                                          color: scheme.primary,
                                                        ),
                                                        const SizedBox(
                                                          width: 4,
                                                        ),
                                                        Text(
                                                          'Active',
                                                          style: Theme.of(context)
                                                              .textTheme
                                                              .labelSmall
                                                              ?.copyWith(
                                                                fontSize: 11,
                                                                fontWeight:
                                                                    FontWeight
                                                                        .w600,
                                                                color: scheme
                                                                    .primary,
                                                              ),
                                                        ),
                                                      ],
                                                    ),
                                                  )
                                                : FilledButton.tonal(
                                                    onPressed: () =>
                                                        _applyCandidate(c),
                                                    style: FilledButton.styleFrom(
                                                      visualDensity:
                                                          VisualDensity.compact,
                                                      padding:
                                                          const EdgeInsets.symmetric(
                                                            horizontal: 10,
                                                          ),
                                                    ),
                                                    child: Text(
                                                      'Apply',
                                                      style: Theme.of(context)
                                                          .textTheme
                                                          .labelSmall
                                                          ?.copyWith(
                                                            fontSize: 11.5,
                                                          ),
                                                    ),
                                                  ),
                                          ),
                                        );
                                      },
                                    ),
                                  ),
                              ],
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ],
    );
    return Padding(
      padding: EdgeInsets.only(bottom: media.viewInsets.bottom),
      child: Material(
        color: const Color(0xff151322),
        borderRadius: BorderRadius.vertical(
          top: const Radius.circular(22),
          bottom: Radius.circular(desktop ? 22 : 0),
        ),
        clipBehavior: Clip.antiAlias,
        child: SafeArea(
          top: false,
          child: SizedBox(
            height: media.size.height * (wide ? .74 : .83),
            child: wide
                ? Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Expanded(flex: 4, child: banner),
                      Expanded(flex: 6, child: controls),
                    ],
                  )
                : LayoutBuilder(
                    builder: (context, box) => Column(
                      children: [
                        if (box.maxHeight > 330)
                          banner
                        else
                          Align(
                            alignment: Alignment.centerRight,
                            child: const ToolClose(),
                          ),
                        Expanded(child: controls),
                      ],
                    ),
                  ),
          ),
        ),
      ),
    );
  }

  Widget _buildOffsetButton(String label, VoidCallback? onPressed) {
    return FilledButton.tonal(
      onPressed: onPressed,
      style: FilledButton.styleFrom(
        visualDensity: VisualDensity.compact,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        minimumSize: const Size(0, 32),
        padding: const EdgeInsets.symmetric(horizontal: 8),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(PearGlassTokens.r(16)),
        ),
      ),
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Text(
          label,
          maxLines: 1,
          style: Theme.of(
            context,
          ).textTheme.labelSmall?.copyWith(fontSize: 11.5),
        ),
      ),
    );
  }
}

class _LyricPreview extends StatefulWidget {
  final PlayerService player;
  final Song song;
  final List<LyricLine> lines;
  final int offset;
  final Color ink;
  final Widget Function(TextSpan) builder;

  const _LyricPreview({
    required this.player,
    required this.song,
    required this.lines,
    required this.offset,
    required this.ink,
    required this.builder,
  });

  @override
  State<_LyricPreview> createState() => _LyricPreviewState();
}

class _LyricPreviewState extends State<_LyricPreview>
    with SingleTickerProviderStateMixin {
  final _highlight = LyricHighlight();
  late final _ticker = createTicker((_) => _refresh());
  int _index = -1;

  @override
  void initState() {
    super.initState();
    _highlight.addListener(_repaint);
    widget.player.addListener(_syncClock);
    _syncClock();
  }

  void _syncClock() {
    if (widget.player.playing && !_ticker.isActive) {
      _ticker.start();
    } else if (!widget.player.playing && _ticker.isActive) {
      _ticker.stop();
    }
  }

  void _repaint() => setState(() {});

  void _refresh({bool notify = true}) {
    final position =
        (widget.player.scrubbingPosition ??
            widget.player.position ??
            Duration.zero) +
        Duration(milliseconds: widget.offset);
    _index = LyricsService.findActiveIndex(widget.lines, position);
    if (_index >= 0) {
      _highlight.update(
        widget.lines,
        _index,
        position,
        widget.song,
        notify: notify,
      );
    }
  }

  @override
  void dispose() {
    widget.player.removeListener(_syncClock);
    _ticker.dispose();
    _highlight.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    _refresh(notify: false);
    final line = _index < 0 ? null : widget.lines[_index];
    final lit = TextStyle(color: widget.ink);
    if (line == null ||
        !line.timed ||
        line.text.isEmpty ||
        LyricsDisplay.wordGlow.value == WordGlowMode.off) {
      return widget.builder(
        TextSpan(
          text: line == null
              ? widget.song.title
              : line.text.isEmpty
              ? '···'
              : line.text,
          style: lit,
        ),
      );
    }
    return widget.builder(
      _highlight.text(lit, TextStyle(color: widget.ink.withValues(alpha: .45))),
    );
  }
}
