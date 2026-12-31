import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../controllers/app_controller.dart';
import '../models/song.dart';
import '../services/artwork_palette.dart';
import '../services/player_service.dart';
import '../services/video_service.dart';
import '../theme/glass.dart';
import '../theme/tokens.dart';
import 'pear_network_artwork.dart';
import 'record_print.dart';
import 'player/equalizer_dialog.dart';
import 'player/playback_speed_dialog.dart';
import 'player/player_artwork.dart';
import 'player/lyric_sync_sheet.dart';
import 'player/lyrics_view.dart';
import 'player/player_preview.dart';
import 'player/queue_controls.dart';
import 'player/player_controls.dart';
import 'player/player_stage_body.dart';
import 'player/player_video_view.dart';
import 'player/sleep_timer_dialog.dart';
import 'live_seek_bar.dart';
import 'tactile_button.dart';

/// The wide shell's player panel: a header with the Cover / Video switch and
/// the song's tools, the cover (click for Theater mode), song info, seek
/// line, transport, volume and Up next / Lyrics tabs, pinned to the right of
/// the window.
class NowPlayingPanel extends StatefulWidget {
  /// Folds the panel into [NowPlayingStrip].
  final VoidCallback onCollapse;

  /// Clicking the cover opens Theater mode.
  final VoidCallback onOpenTheater;

  const NowPlayingPanel({
    super.key,
    required this.onCollapse,
    required this.onOpenTheater,
  });

  /// Width of the collapsed strip, gutter not included.
  static const double stripWidth = 76;

  /// Shared by the shell's width animation and the panel, so the pane grows
  /// as one motion.
  static const Duration expandTransitionDuration = Duration(milliseconds: 220);

  /// The pane card's docked width. The pane lays its content out at the final
  /// width for the whole animation, so a width change only moves the card's
  /// clip edge (see [_PaneLayoutWidth]).
  static const double expandedPaneWidth = 508;

  /// The card's width while it shows a song's video: half the window, within
  /// a range that keeps both the video and the page beside it usable.
  static double videoPaneWidthFor(double windowWidth) =>
      (windowWidth * 0.5).clamp(640.0, 860.0);

  /// Keep the content aligned while the shell animates its width.
  static const double _paneInset = 1;

  @override
  State<NowPlayingPanel> createState() => _NowPlayingPanelState();
}

class _NowPlayingPanelState extends State<NowPlayingPanel> {
  bool _expanded = false;
  @override
  void initState() {
    super.initState();
    final preview = PlayerPreview.of(context);
    _expanded = preview?.queue == true || preview?.lyrics == true;
  }

  @override
  Widget build(BuildContext context) {
    final (song, _) = context.select<PlayerService, (Song?, Duration?)>(
      (p) => (p.currentSong, p.duration),
    );
    final player = context.read<PlayerService>();
    final theme = Theme.of(context);
    final showVideo = context.select<VideoService?, bool>(
      (v) => v?.showingFor(song) ?? false,
    );
    final width = showVideo
        ? NowPlayingPanel.videoPaneWidthFor(MediaQuery.sizeOf(context).width)
        : NowPlayingPanel.expandedPaneWidth;

    return PearGlass(
      showBorder: false,
      key: const ValueKey('now_playing_panel'),
      color: song == null ? null : PearGlassTokens.rail,
      child: song == null
          ? _buildEmptyState(theme)
          : Ink(
              padding: const EdgeInsets.all(NowPlayingPanel._paneInset),
              decoration: BoxDecoration(
                gradient: _coverTint(theme.colorScheme.tertiary, showVideo),
              ),
              child: _PaneLayoutWidth(
                width: width - 2 * NowPlayingPanel._paneInset,
                child: _buildExpandedState(
                  context,
                  player,
                  song,
                  theme,
                  showVideo: showVideo,
                ),
              ),
            ),
    );
  }

  // Let the album tint recede before the queue, even in a narrow pane.
  LinearGradient _coverTint(Color accent, bool video) {
    final depth = video || _expanded ? .32 : .65;
    return LinearGradient(
      begin: Alignment.topCenter,
      end: Alignment.bottomCenter,
      colors: [
        Color.lerp(PearGlassTokens.rail, accent, .16)!,
        PearGlassTokens.rail,
      ],
      stops: [0, depth],
    );
  }

  /// The player: cover, song info, transport, seek bar and volume, with Up
  /// next and Lyrics tabs under them.
  Widget _buildExpandedState(
    BuildContext context,
    PlayerService player,
    Song song,
    ThemeData theme, {
    required bool showVideo,
  }) {
    final controller = context.read<AppController>();
    final accent = ArtworkPalette.dominantSync(song);
    final control = ArtworkPalette.controlAccent(accent);

    final column = Column(
      key: const ValueKey('now_playing_panel_expanded'),
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 8, 0),
          child: Row(
            children: [
              const SizedBox(width: 10),
              Expanded(
                child: Align(
                  alignment: Alignment.centerLeft,
                  child:
                      (context.watch<VideoService?>()?.canOffer(song) ?? false)
                      ? PlayerViewTabs(
                          song: song,
                          accent: accent,
                          lyrics: false,
                        )
                      : const Text(
                          'Now playing',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                ),
              ),
              EqualizerButton(player: player),
              PlaybackSpeedButton(player: player),
              SleepTimerButton(player: player),
              if (song.sourceDeviceId == 'stream')
                TactileIconButton(
                  icon: const Icon(Icons.download_rounded),
                  tooltip: 'Save to library',
                  onPressed: () => controller.saveStreamToLibrary(song),
                )
              else
                TactileIconButton(
                  icon: const Icon(Icons.sensors_rounded),
                  tooltip: 'Start Radio mix',
                  onPressed: () => controller.startRadio(song),
                ),
              PlayerMoreButton(song: song),
              TactileIconButton(
                key: const ValueKey('pane_fold'),
                iconSize: 20,
                icon: const Icon(Icons.chevron_right_rounded),
                tooltip: 'Collapse panel',
                onPressed: widget.onCollapse,
              ),
              const SizedBox(width: 4),
            ],
          ),
        ),
        Expanded(
          child: LayoutBuilder(
            builder: (context, constraints) {
              final showQueue = !showVideo;
              // The player block takes what it needs and the queue gets the
              // rest, so no empty band opens between the seek bar and volume.
              // The artwork is the part that flexes: it gives way first so
              // the queue has room for its tab bar and several tracks.
              final queueMin = showQueue ? 132.0 : 0.0;
              // Four 44px rows plus the tabs, gap and bottom inset.
              final queueRoom = showQueue ? 4 * 44.0 + 36 + 8 + 16 : 0.0;
              final artSize = math
                  .min(
                    constraints.maxWidth - 44,
                    math.min(
                      constraints.maxHeight * 0.54,
                      // Info, seek line, transport and volume under the cover.
                      constraints.maxHeight - queueRoom - 300,
                    ),
                  )
                  .clamp(140.0, 520.0);
              // Keep labels and controls aligned even on a short window
              // where the cover shrinks to make room for the queue.
              final lineWidth = constraints.maxWidth - 48;
              final compact =
                  !showVideo && (_expanded || constraints.maxHeight < 650);
              final info = StageSongInfo(song: song, accent: accent);
              final picture = PlayerPictureSwap(
                video: showVideo,
                child: showVideo
                    ? PlayerVideoView(
                        accent: accent,
                        maxWidth: constraints.maxWidth - 44,
                        maxHeight: constraints.maxHeight * 0.6,
                      )
                    : MouseRegion(
                        cursor: SystemMouseCursors.click,
                        child: GestureDetector(
                          key: const ValueKey('pane_theater'),
                          onTap: widget.onOpenTheater,
                          child: Tooltip(
                            message: 'Theater mode',
                            child: DecoratedBox(
                              decoration: BoxDecoration(
                                borderRadius: BorderRadius.circular(16),
                                boxShadow: [
                                  BoxShadow(
                                    color: const Color(0x61000000),
                                    blurRadius: compact ? 14 : 26,
                                    spreadRadius: compact ? -3 : -6,
                                    offset: Offset(0, compact ? 5 : 10),
                                  ),
                                ],
                              ),
                              child: PlayerArtworkHero(
                                song: song,
                                size: compact ? 96 : artSize,
                                artwork: ArtworkPalette.cachedBytes(song),
                                accent: accent,
                                viewButtons: false,
                              ),
                            ),
                          ),
                        ),
                      ),
              );
              final block = ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: constraints.maxHeight - queueMin,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Flexible(
                      child: SingleChildScrollView(
                        child: Column(
                          children: [
                            const SizedBox(height: 12),
                            if (compact)
                              SizedBox(
                                key: const ValueKey('pane_compact_track'),
                                width: lineWidth,
                                child: Row(
                                  children: [
                                    picture,
                                    const SizedBox(width: 16),
                                    Expanded(child: info),
                                  ],
                                ),
                              )
                            else ...[
                              picture,
                              const SizedBox(height: 20),
                              SizedBox(width: lineWidth, child: info),
                            ],
                            const SizedBox(height: 6),
                            SizedBox(
                              width: lineWidth,
                              child: PlayerSeekBar(
                                player: player,
                                duration: player.duration ?? Duration.zero,
                                accent: accent,
                              ),
                            ),
                            const SizedBox(height: 4),
                            PlayerTransport(
                              player: player,
                              controller: controller,
                              accent: accent,
                            ),
                          ],
                        ),
                      ),
                    ),
                    // Volume stays outside the scroll area: at shorter window
                    // heights it used to end up below the fold with no
                    // scrollbar cue, which read as a missing control.
                    Padding(
                      padding: const EdgeInsets.fromLTRB(20, 4, 20, 16),
                      child: PlayerVolumeRow(accent: control),
                    ),
                  ],
                ),
              );
              return Column(
                children: [
                  block,
                  if (showQueue)
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(24, 0, 24, 16),
                        child: _UpNextOrLyrics(
                          expanded: _expanded,
                          onExpand: constraints.maxHeight < 650
                              ? null
                              : () => setState(() => _expanded = !_expanded),
                          player: player,
                          song: song,
                          accent: accent,
                          theme: theme,
                        ),
                      ),
                    )
                  else
                    const Spacer(),
                ],
              );
            },
          ),
        ),
      ],
    );
    if (!showVideo || player.queue.isEmpty) return column;

    // Widened for a picture: the queue stands beside the player at full
    // height instead of under it, where it had room for three rows.
    final paneWidth = NowPlayingPanel.videoPaneWidthFor(
      MediaQuery.sizeOf(context).width,
    );
    return Row(
      children: [
        Expanded(child: column),
        SizedBox(
          width: (paneWidth * 0.38).clamp(250.0, 320.0),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(0, 16, 16, 16),
            child: _QueueContextList(
              player: player,
              control: Theme.of(context).colorScheme.tertiary,
              theme: theme,
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildEmptyState(ThemeData theme) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 56,
              height: 56,
              decoration: BoxDecoration(
                color: PearGlassTokens.field,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: PearGlassTokens.hairlineTint.withValues(
                    alpha: PearGlassTokens.edge,
                  ),
                ),
              ),
              child: Icon(
                Icons.music_note_rounded,
                size: 26,
                color: theme.colorScheme.primary,
              ),
            ),
            const SizedBox(height: 16),
            Text(
              'Nothing playing',
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w600,
                color: Colors.white.withValues(alpha: 0.82),
              ),
            ),
            const SizedBox(height: 4),
            Text(
              'Pick a song to start listening',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: Colors.white.withValues(alpha: 0.48),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Up next and Lyrics as tabs over the space under the
/// controls, the queue or the synced lyrics in it.
class _UpNextOrLyrics extends StatefulWidget {
  final PlayerService player;
  final Song song;
  final Color accent;
  final ThemeData theme;
  final bool expanded;
  final VoidCallback? onExpand;

  const _UpNextOrLyrics({
    required this.player,
    required this.song,
    required this.accent,
    required this.theme,
    required this.expanded,
    required this.onExpand,
  });

  @override
  State<_UpNextOrLyrics> createState() => _UpNextOrLyricsState();
}

class _UpNextOrLyricsState extends State<_UpNextOrLyrics> {
  late bool _lyrics = PlayerPreview.of(context)?.lyrics ?? false;
  int _lyricsVersion = 0;

  Widget _tab(
    String label,
    bool selected,
    VoidCallback onTap, {
    String? position,
  }) {
    return Semantics(
      selected: selected,
      button: true,
      child: InkWell(
        mouseCursor: WidgetStateMouseCursor.clickable,
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4),
          child: Container(
            height: 36,
            decoration: BoxDecoration(
              border: Border(
                bottom: BorderSide(
                  width: 2,
                  color: selected ? widget.accent : Colors.transparent,
                ),
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  label,
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                    color: selected ? Colors.white : Colors.white60,
                  ),
                ),
                if (position != null) ...[
                  const SizedBox(width: 8),
                  Flexible(
                    child: Text(
                      position,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 12,
                        color: Colors.white60,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final (index, count) = context.select<PlayerService, (int, int)>(
      (p) => (
        playingRow(p.queue, p.queueIndex, p.currentSong?.id),
        p.queue.length,
      ),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Row(
                children: [
                  Flexible(
                    child: _tab(
                      'Up next',
                      !_lyrics,
                      () => setState(() => _lyrics = false),
                      position: index >= 0 ? '${index + 1} / $count' : null,
                    ),
                  ),
                  const SizedBox(width: 16),
                  _tab('Lyrics', _lyrics, () => setState(() => _lyrics = true)),
                ],
              ),
            ),

            if (_lyrics)
              TextButton.icon(
                key: const ValueKey('pane_lyrics_options'),
                onPressed: () => showLyricSyncSheet(
                  context,
                  song: widget.song,
                  player: widget.player,
                  onLyricsUpdated: () {
                    if (mounted) setState(() => _lyricsVersion++);
                  },
                ),
                icon: const Icon(Icons.tune_rounded, size: 16),
                label: const Text('Options'),
                style: TextButton.styleFrom(
                  foregroundColor: Colors.white70,
                  minimumSize: const Size(0, 36),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
              )
            else
              QueueControls(player: widget.player, compact: true),
            if (widget.onExpand != null)
              IconButton(
                tooltip: widget.expanded
                    ? 'Restore large cover'
                    : 'Expand queue and lyrics',
                onPressed: widget.onExpand,
                icon: Icon(
                  widget.expanded
                      ? Icons.unfold_less_rounded
                      : Icons.unfold_more_rounded,
                  size: 20,
                ),
              ),
          ],
        ),
        const SizedBox(height: 6),
        Expanded(
          child: _lyrics
              ? ClipRect(
                  child: LayoutBuilder(
                    builder: (context, constraints) => LyricsView(
                      key: ValueKey(
                        'pane_lyrics_${widget.song.id}_$_lyricsVersion',
                      ),
                      song: widget.song,
                      player: widget.player,
                      accent: widget.accent,
                      size: constraints.maxWidth,
                      scrolling: true,
                    ),
                  ),
                )
              : count == 0
              ? const Center(
                  child: Text(
                    'Nothing queued',
                    style: TextStyle(color: Colors.white60),
                  ),
                )
              : _QueueContextList(
                  player: widget.player,
                  showHeader: false,
                  control: widget.theme.colorScheme.tertiary,
                  theme: widget.theme,
                ),
        ),
      ],
    );
  }
}

/// The player panel folded to a slim strip on the window's
/// right edge: expand, the cover (its tooltip names the song), previous,
/// play or pause, next, and a vertical progress line to click or drag.
class NowPlayingStrip extends StatelessWidget {
  /// Opens the full player: the panel when there is room, else Theater.
  final VoidCallback onExpand;

  const NowPlayingStrip({super.key, required this.onExpand});

  @override
  Widget build(BuildContext context) {
    final player = context.watch<PlayerService>();
    final controller = context.read<AppController>();
    final song = player.currentSong;
    final accent = song == null
        ? Theme.of(context).colorScheme.primary
        : ArtworkPalette.controlAccent(ArtworkPalette.dominantSync(song));
    return PearGlass(
      showBorder: false,
      key: const ValueKey('now_playing_strip'),
      color: song == null ? null : PearGlassTokens.playerPanel(accent),
      child: Column(
        children: [
          const SizedBox(height: 10),
          TactileIconButton(
            key: const ValueKey('pane_unfold'),
            icon: const Icon(Icons.chevron_left_rounded),
            tooltip: 'Expand player panel',
            onPressed: onExpand,
          ),
          if (song != null) ...[
            const SizedBox(height: 8),
            Tooltip(
              key: const ValueKey('strip_cover'),
              message: song.title,
              child: MouseRegion(
                cursor: SystemMouseCursors.click,
                child: GestureDetector(
                  onTap: onExpand,
                  child: SizedBox(
                    width: 48,
                    height: 48,
                    child: _Artwork(song: song, cacheWidth: 96),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 10),
            TactileIconButton(
              tooltip: 'Previous',
              icon: Icon(Icons.skip_previous_rounded, color: accent),
              onPressed: () => controller.previousTrack(),
            ),
            TactileIconButton(
              tooltip: player.playing ? 'Pause' : 'Play',
              icon: Icon(
                player.playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                color: accent,
              ),
              iconSize: 28,
              onPressed: () => controller.togglePlayback(),
            ),
            TactileIconButton(
              tooltip: 'Next',
              icon: Icon(Icons.skip_next_rounded, color: accent),
              onPressed: () => controller.nextTrack(),
            ),
            const SizedBox(height: 12),
            Flexible(
              child: _StripSeekLine(
                key: ValueKey(player.currentSong?.id),
                player: player,
                color: accent,
              ),
            ),
            const SizedBox(height: 12),
          ],
        ],
      ),
    );
  }
}

/// The strip's progress, a thin vertical line filling from the bottom.
/// Click or drag along it to seek, like the panel's line: it follows the
/// drag and seeks on release. It thickens under the pointer.
class _StripSeekLine extends StatefulWidget {
  final PlayerService player;
  final Color color;

  const _StripSeekLine({super.key, required this.player, required this.color});

  @override
  State<_StripSeekLine> createState() => _StripSeekLineState();
}

class _StripSeekLineState extends State<_StripSeekLine> {
  bool _hovered = false;

  /// The dragged-to fraction; null when not dragging.
  double? _drag;

  int get _totalMs => widget.player.duration?.inMilliseconds ?? 0;

  double _at(double dy, double height) => (1 - dy / height).clamp(0.0, 1.0);

  Duration _to(double f) => Duration(milliseconds: (f * _totalMs).round());

  void _scrub(double f) {
    setState(() => _drag = f);
    widget.player.setScrubbingPosition(_to(f));
  }

  void _commit(double f) {
    widget.player.seek(_to(f));
    widget.player.setScrubbingPosition(null);
    setState(() => _drag = null);
  }

  void _cancel() {
    widget.player.setScrubbingPosition(null);
    setState(() => _drag = null);
  }

  @override
  Widget build(BuildContext context) {
    final pending = context.select<PlayerService, Duration?>(
      (p) => p.pendingSeek,
    );
    return ConstrainedBox(
      constraints: const BoxConstraints(maxHeight: 160),
      child: LayoutBuilder(
        builder: (context, box) {
          final h = box.maxHeight;
          // Live streams have no length to seek in.
          final seekable = _totalMs > 0;
          final thick = _hovered || _drag != null || pending != null;
          return MouseRegion(
            cursor: seekable ? SystemMouseCursors.click : MouseCursor.defer,
            onEnter: (_) => setState(() => _hovered = true),
            onExit: (_) => setState(() => _hovered = false),
            child: GestureDetector(
              key: const ValueKey('strip_seek'),
              behavior: HitTestBehavior.opaque,
              onTapUp: seekable
                  ? (d) => _commit(_at(d.localPosition.dy, h))
                  : null,
              onVerticalDragStart: seekable
                  ? (d) => _scrub(_at(d.localPosition.dy, h))
                  : null,
              onVerticalDragUpdate: seekable
                  ? (d) => _scrub(_at(d.localPosition.dy, h))
                  : null,
              onVerticalDragEnd: seekable ? (_) => _commit(_drag ?? 0) : null,
              onVerticalDragCancel: seekable ? _cancel : null,
              // A 28 px wide target around the thin line.
              child: SizedBox(
                width: 28,
                height: h,
                // Ticks while playing: its own layer.
                child: RepaintBoundary(
                  child: StreamBuilder<Duration>(
                    stream: widget.player.uiPositionStream,
                    initialData: widget.player.position ?? Duration.zero,
                    builder: (context, snapshot) {
                      final at =
                          (pending ?? snapshot.data)?.inMilliseconds ?? 0;
                      final fraction =
                          _drag ??
                          (seekable ? (at / _totalMs).clamp(0.0, 1.0) : 0.0);
                      final width = thick ? 5.0 : 3.0;
                      return Center(
                        child: Container(
                          width: width,
                          alignment: Alignment.bottomCenter,
                          color: Colors.white.withValues(alpha: 0.18),
                          child: FractionallySizedBox(
                            heightFactor: fraction,
                            child: Container(width: width, color: widget.color),
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

/// The compact pane's progress line. Click or drag anywhere along it to seek,
/// the same way as the full player's seek bar: the time label follows the
/// drag and the seek happens on release.
class _ProgressLine extends StatefulWidget {
  final PlayerService player;
  final Color color;
  final ThemeData theme;

  const _ProgressLine({
    required this.player,
    required this.color,
    required this.theme,
  });

  @override
  State<_ProgressLine> createState() => _ProgressLineState();
}

class _ProgressLineState extends State<_ProgressLine> {
  bool _hovered = false;

  /// Where a drag currently points, in milliseconds; null when not dragging.
  double? _dragMs;

  static String _formatTime(Duration d) {
    final h = d.inHours;
    final m = d.inMinutes % 60;
    final s = d.inSeconds % 60;
    final ss = s.toString().padLeft(2, '0');
    if (h > 0) return '$h:${m.toString().padLeft(2, '0')}:$ss';
    return '$m:$ss';
  }

  double _msAt(double dx, double width, double totalMs) =>
      (dx / width).clamp(0.0, 1.0) * totalMs;

  void _scrub(double ms) {
    setState(() => _dragMs = ms);
    widget.player.setScrubbingPosition(Duration(milliseconds: ms.round()));
  }

  void _commit(double ms) {
    widget.player.seek(Duration(milliseconds: ms.round()));
    widget.player.setScrubbingPosition(null);
    setState(() => _dragMs = null);
  }

  void _cancel() {
    widget.player.setScrubbingPosition(null);
    setState(() => _dragMs = null);
  }

  @override
  Widget build(BuildContext context) {
    final player = widget.player;
    final color = widget.color;
    final timeStyle = widget.theme.textTheme.labelSmall?.copyWith(
      fontSize: 10.5,
      color: Colors.white.withValues(alpha: 0.5),
      fontFeatures: const [FontFeature.tabularFigures()],
    );

    // A live stream has no length: the bar spans the history YouTube keeps.
    if (player.isLive) {
      return LiveSeekBar(
        player: player,
        color: color,
        style: timeStyle,
        compact: true,
      );
    }

    final pending = context.select<PlayerService, Duration?>(
      (p) => p.pendingSeek,
    );
    return StreamBuilder<Duration?>(
      stream: player.durationStream,
      initialData: player.duration,
      builder: (context, durSnapshot) {
        final total = player.duration ?? durSnapshot.data ?? Duration.zero;
        final totalMs = total.inMilliseconds.toDouble();
        return StreamBuilder<Duration>(
          stream: player.uiPositionStream,
          initialData: player.position ?? Duration.zero,
          builder: (context, posSnapshot) {
            final playing =
                pending ?? posSnapshot.data ?? player.position ?? Duration.zero;
            final pos = _dragMs != null
                ? Duration(milliseconds: _dragMs!.round())
                : playing;
            final fraction = totalMs <= 0
                ? 0.0
                : (pos.inMilliseconds / totalMs).clamp(0.0, 1.0);
            final active = _hovered || _dragMs != null;
            return Row(
              children: [
                Text(_formatTime(pos), style: timeStyle),
                const SizedBox(width: 8),
                Expanded(
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      final width = constraints.maxWidth;
                      final canSeek = totalMs > 0 && width > 0;
                      return MouseRegion(
                        cursor: canSeek
                            ? SystemMouseCursors.click
                            : MouseCursor.defer,
                        onEnter: (_) => setState(() => _hovered = true),
                        onExit: (_) => setState(() => _hovered = false),
                        child: GestureDetector(
                          key: const ValueKey('pane_progress'),
                          behavior: HitTestBehavior.opaque,
                          onTapUp: canSeek
                              ? (d) => _commit(
                                  _msAt(d.localPosition.dx, width, totalMs),
                                )
                              : null,
                          onHorizontalDragStart: canSeek
                              ? (d) => _scrub(
                                  _msAt(d.localPosition.dx, width, totalMs),
                                )
                              : null,
                          onHorizontalDragUpdate: canSeek
                              ? (d) => _scrub(
                                  _msAt(d.localPosition.dx, width, totalMs),
                                )
                              : null,
                          onHorizontalDragEnd: canSeek
                              ? (_) => _commit(
                                  _dragMs ?? playing.inMilliseconds.toDouble(),
                                )
                              : null,
                          onHorizontalDragCancel: canSeek ? _cancel : null,
                          // A taller hit area than the 4 px line, so it is
                          // easy to grab.
                          child: SizedBox(
                            height: 18,
                            child: Stack(
                              clipBehavior: Clip.none,
                              alignment: Alignment.centerLeft,
                              children: [
                                ClipRRect(
                                  borderRadius: BorderRadius.circular(2),
                                  child: SizedBox(
                                    height: active ? 5 : 4,
                                    child: Stack(
                                      fit: StackFit.expand,
                                      children: [
                                        ColoredBox(
                                          color: Colors.white.withValues(
                                            alpha: 0.08,
                                          ),
                                        ),
                                        FractionallySizedBox(
                                          alignment: Alignment.centerLeft,
                                          widthFactor: fraction,
                                          child: ColoredBox(color: color),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                                if (active && canSeek)
                                  Positioned(
                                    left: fraction * width - 5,
                                    child: Container(
                                      width: 10,
                                      height: 10,
                                      decoration: BoxDecoration(
                                        color: color,
                                        shape: BoxShape.rectangle,
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
                const SizedBox(width: 8),
                Text(_formatTime(total), style: timeStyle),
              ],
            );
          },
        );
      },
    );
  }
}

class _Artwork extends StatelessWidget {
  final Song song;

  /// Decode width for the remote cover, in physical pixels.
  final int cacheWidth;

  const _Artwork({required this.song, required this.cacheWidth});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final placeholder = Container(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(PearGlassTokens.r(16)),
        gradient: LinearGradient(
          colors: [
            theme.colorScheme.primaryContainer,
            theme.colorScheme.primary.withValues(alpha: 0.6),
          ],
        ),
      ),
      child: Icon(
        Icons.music_note_rounded,
        color: theme.colorScheme.onPrimaryContainer,
        size: 56,
      ),
    );

    final artwork = song.artwork;
    Widget image;
    if (artwork == null || artwork.isEmpty) {
      image = RecordPrint(song.id, size: 52, radius: 8);
    } else if (artwork.startsWith('http')) {
      image = PearNetworkArtwork(
        url: artwork,
        videoId: song.id,
        cacheWidth: cacheWidth,
        placeholder: placeholder,
      );
    } else {
      final cached = ArtworkPalette.cachedBytes(song);
      image = FutureBuilder<Uint8List?>(
        initialData: cached,
        future: ArtworkPalette.bytesAsync(song),
        builder: (context, snapshot) {
          final bytes = snapshot.data ?? cached;
          if (bytes == null || bytes.isEmpty) return placeholder;
          return Image.memory(
            bytes,
            cacheWidth: cacheWidth,
            fit: BoxFit.cover,
            gaplessPlayback: true,
            errorBuilder: (_, _, _) => placeholder,
          );
        },
      );
    }

    final radius = BorderRadius.circular(
      PearGlassTokens.r(PearRadius.sheet - 4),
    );
    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: radius,
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.30),
            blurRadius: 16,
            offset: const Offset(0, 8),
          ),
        ],
      ),
      child: DecoratedBox(
        position: DecorationPosition.foreground,
        decoration: BoxDecoration(
          borderRadius: radius,
          border: Border.all(color: Colors.white.withValues(alpha: 0.10)),
        ),
        child: ClipRRect(borderRadius: radius, child: image),
      ),
    );
  }
}

/// Compact "Up Next" list under the pane controls: the next few queue tracks,
/// tappable, the way classic desktop sidebars show what is coming.
/// The pane's queue view: the whole queue with the playing track marked, so
/// finished tracks do not just vanish off the top and the position in the
/// queue is always readable. Follows the playing row with an auto-scroll.
class _QueueContextList extends StatefulWidget {
  final PlayerService player;
  final Color control;
  final ThemeData theme;

  final bool showHeader;

  const _QueueContextList({
    this.showHeader = true,
    required this.player,
    required this.control,
    required this.theme,
  });

  @override
  State<_QueueContextList> createState() => _QueueContextListState();
}

class _QueueContextListState extends State<_QueueContextList> {
  static const double _rowExtent = 44;

  final ScrollController _scrollController = ScrollController();
  int? _lastIndex;
  String? _lastSongId;

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  /// The playing row, resolved by song identity the same way the queue sheet
  /// does. The player's queueIndex getter also syncs itself, but resolving
  /// from [Song.id] keeps the indicator correct even when the queue and the
  /// index disagree.
  int _playingIndex(List<Song> queue) {
    return playingRow(
      queue,
      widget.player.queueIndex,
      widget.player.currentSong?.id,
    );
  }

  /// Keeps the playing track in view as the queue advances: jump on the first
  /// build, animate on track changes, and only when the track actually changes
  /// (the player notifies on every position tick).
  void _syncScrollToCurrent() {
    final queue = widget.player.queue;
    final index = _playingIndex(queue);
    final songId = widget.player.currentSong?.id;
    if (index < 0) return;
    if (index == _lastIndex && songId == _lastSongId) return;
    final animate = _lastIndex != null;
    _lastIndex = index;
    _lastSongId = songId;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollController.hasClients) return;
      final position = _scrollController.position;
      // Keep a whole row at the top when following the playing song.
      final rowsBefore = (position.viewportDimension / _rowExtent).floor() ~/ 2;
      final target = ((index - rowsBefore) * _rowExtent).clamp(
        0.0,
        position.maxScrollExtent,
      );
      if (animate) {
        _scrollController.animateTo(
          target,
          duration: const Duration(milliseconds: 240),
          curve: Curves.easeOutCubic,
        );
      } else {
        _scrollController.jumpTo(target);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final player = widget.player;
    final queue = context.select<PlayerService, List<Song>>((p) => p.queue);
    final index = _playingIndex(queue);
    final theme = widget.theme;
    final control = widget.control;
    _syncScrollToCurrent();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (widget.showHeader)
          Row(
            children: [
              Icon(Icons.queue_music_rounded, size: 15, color: control),
              const SizedBox(width: 6),
              Text(
                'QUEUE',
                style: theme.textTheme.labelSmall?.copyWith(
                  fontSize: 10.5,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 0.8,
                  color: control.withValues(alpha: 0.9),
                ),
              ),
              const Spacer(),
              Text(
                '${index + 1} / ${queue.length}',
                style: const TextStyle(color: Colors.white60, fontSize: 12),
              ),
            ],
          ),
        if (widget.showHeader) const SizedBox(height: 6),
        Expanded(
          // The rows' hover and press fills paint on the nearest Material, not
          // on the list, so scrolling fast let them show through above the
          // list over the controls. Their own clipped Material keeps them in.
          child: ClipRect(
            child: Material(
              type: MaterialType.transparency,
              child: ListView.builder(
                controller: _scrollController,
                padding: EdgeInsets.zero,
                itemExtent: _rowExtent,
                itemCount: queue.length,
                itemBuilder: (context, i) {
                  final song = queue[i];
                  final isCurrent = i == index;
                  final isPlayed = i < index;
                  return InkWell(
                    mouseCursor: WidgetStateMouseCursor.clickable,
                    borderRadius: BorderRadius.circular(PearGlassTokens.r(10)),
                    hoverColor: Colors.white.withValues(
                      alpha: PearOverlay.hover,
                    ),
                    // Desktop rows: instant press fill, no touch ripple.
                    splashFactory: NoSplash.splashFactory,
                    highlightColor: Colors.white.withValues(alpha: 0.06),
                    onTap: () {
                      TactileFeedback.click();
                      player.playSong(
                        song,
                        queue: queue,
                        sourceId: player.queueSourceId,
                        initialIndex: i,
                      );
                    },
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(
                          PearGlassTokens.r(10),
                        ),
                        color: isCurrent
                            ? control.withValues(alpha: .11)
                            : null,
                      ),
                      child: Row(
                        children: [
                          SizedBox(
                            width: queue.length >= 100 ? 32 : 22,
                            child: isCurrent
                                ? Icon(
                                    Icons.graphic_eq_rounded,
                                    size: 13,
                                    color: control,
                                  )
                                : Text(
                                    '${i + 1}'.padLeft(2, '0'),
                                    maxLines: 1,
                                    style: theme.textTheme.labelSmall?.copyWith(
                                      fontSize: 11,
                                      fontFeatures: const [
                                        FontFeature.tabularFigures(),
                                      ],
                                      color: Colors.white.withValues(
                                        alpha: 0.48,
                                      ),
                                    ),
                                  ),
                          ),
                          _QueueThumb(song: song),
                          const SizedBox(width: 9),
                          Expanded(
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  song.titleOnly,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 13.5,
                                    height: 1.18,
                                    fontWeight: FontWeight.w600,
                                    color: isCurrent
                                        ? control
                                        : isPlayed
                                        ? Colors.white54
                                        : Colors.white,
                                  ),
                                ),
                                if (song.artist?.trim().isNotEmpty == true &&
                                    MediaQuery.textScalerOf(context).scale(14) <
                                        20)
                                  Text(
                                    song.artist!,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      height: 1.2,
                                      color: isPlayed
                                          ? Colors.white38
                                          : Colors.white60,
                                    ),
                                  ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 6),
                          Text(
                            song.durationLabel ?? song.sizeLabel,
                            style: const TextStyle(
                              fontSize: 11.5,
                              color: Colors.white60,
                              fontFeatures: [FontFeature.tabularFigures()],
                            ),
                          ),
                          SizedBox(
                            width: 32,
                            child: isCurrent
                                ? null
                                : IconButton(
                                    padding: EdgeInsets.zero,
                                    iconSize: 16,
                                    color: Colors.white54,
                                    tooltip: 'Remove from queue',
                                    icon: const Icon(Icons.close_rounded),
                                    onPressed: () => player.removeFromQueue(i),
                                  ),
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// Small rounded artwork square for a pane queue row. Cached bytes paint
/// immediately; the decode is awaited only for songs whose artwork has not
/// been read yet, and a plain tile covers songs without artwork.
class _QueueThumb extends StatelessWidget {
  final Song song;
  const _QueueThumb({required this.song});

  static const double _size = 32;

  @override
  Widget build(BuildContext context) {
    final placeholder = Container(
      width: _size,
      height: _size,
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(PearGlassTokens.r(8)),
      ),
      child: Icon(
        Icons.music_note_rounded,
        size: 13,
        color: Colors.white.withValues(alpha: 0.35),
      ),
    );

    final art = song.artwork;
    Widget image;
    if (art == null || art.isEmpty) {
      return RecordPrint(song.id, size: _size, radius: 6);
    } else if (art.startsWith('http')) {
      image = PearNetworkArtwork(
        url: art,
        videoId: song.id,
        width: _size,
        height: _size,
        cacheWidth: MediaQuery.devicePixelRatioOf(context) <= 1.5 ? 64 : 96,
        placeholder: placeholder,
      );
    } else {
      final cached = ArtworkPalette.cachedBytes(song);
      image = FutureBuilder<Uint8List?>(
        // A reused row keeps its old snapshot when only the future changes,
        // so key by song to start fresh from this song's cached bytes.
        key: ValueKey(song.id),
        initialData: cached,
        future: ArtworkPalette.bytesAsync(song),
        builder: (context, snapshot) {
          final bytes = snapshot.data ?? cached;
          if (bytes == null || bytes.isEmpty) return placeholder;
          return Image.memory(
            bytes,
            width: _size,
            height: _size,
            cacheWidth: MediaQuery.devicePixelRatioOf(context) <= 1.5 ? 64 : 96,
            fit: BoxFit.cover,
            gaplessPlayback: true,
            errorBuilder: (_, _, _) => placeholder,
          );
        },
      );
    }

    return ClipRRect(
      borderRadius: BorderRadius.circular(PearGlassTokens.r(8)),
      child: image,
    );
  }
}

/// Pins the pane's content to its final width while the card around it
/// animates its width, so expanding or collapsing only moves the clip edge.
/// Anything inside that reacts to constraints (the artwork size, its cached
/// glow texture, the queue rows) then keeps one layout for the whole
/// transition instead of re-flowing on every animation frame.
class _PaneLayoutWidth extends StatelessWidget {
  final double width;
  final Widget child;

  const _PaneLayoutWidth({required this.width, required this.child});

  @override
  Widget build(BuildContext context) {
    return OverflowBox(
      minWidth: width,
      maxWidth: width,
      alignment: Alignment.center,
      child: child,
    );
  }
}
