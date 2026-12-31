import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../controllers/app_controller.dart';
import '../services/recommendation_service.dart';
import '../services/stream_cache_manager.dart';
import '../services/youtube_search_service.dart';
import '../theme/glass.dart';
import '../theme/tokens.dart';
import 'pear_network_artwork.dart';
import 'record_print.dart';
import 'youtube_song_tile.dart';

/// Window width from which Explore lays out for a desktop: larger cards and
/// chart rows in two columns.
const double kExploreWideWidth = 900;

/// Explore shares a search field and genre strip across discovery and results.
class ExploreDiscoveryView extends StatelessWidget {
  const ExploreDiscoveryView({
    super.key,
    required this.searchField,
    required this.genres,
    required this.selectedGenre,
    required this.liveOnly,
    required this.onGenreTap,
    required this.onLiveTap,
    required this.query,
    required this.isSearching,
    required this.error,
    required this.onRetry,
    required this.results,
    required this.recommended,
    required this.isLoadingRecommendations,
    required this.seedLabel,
    required this.onPlayMix,
    required this.onReroll,
    this.currentSongId,
    this.waitingForInput = false,
    this.preview = false,
  });

  final bool waitingForInput;
  final bool preview;
  final Widget searchField;
  final List<String> genres;
  final String? selectedGenre;
  final bool liveOnly;
  final ValueChanged<String> onGenreTap;
  final VoidCallback onLiveTap;

  /// The text in the search field, trimmed.
  final String query;
  final bool isSearching;
  final String? error;
  final VoidCallback onRetry;
  final List<YouTubeSearchResult> results;
  final List<YouTubeSearchResult> recommended;
  final bool isLoadingRecommendations;
  final String seedLabel;
  final VoidCallback? onPlayMix;
  final VoidCallback onReroll;
  final String? currentSongId;

  /// How many recommendations sit on the card shelf; the rest are the
  /// numbered chart below it.
  static const int shelfCount = 12;

  /// The least width of a shelf card in a wide window.
  static const double _wideCard = 160;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final wide = constraints.maxWidth >= kExploreWideWidth;
        final searching = query.isNotEmpty && selectedGenre == null;
        final side = wide ? 28.0 : 16.0;
        return CustomScrollView(
          keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
          slivers: [
            SliverToBoxAdapter(
              child: Padding(
                padding: EdgeInsets.fromLTRB(
                  side,
                  pearShortScreen(context) ? 6 : 16,
                  side,
                  10,
                ),
                child: constraints.maxWidth >= 580
                    ? Row(
                        children: [
                          _Header(search: searching),
                          const SizedBox(width: 28),
                          Expanded(child: searchField),
                        ],
                      )
                    : Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          _Header(search: searching),
                          const SizedBox(height: 16),
                          searchField,
                        ],
                      ),
              ),
            ),
            if (searching)
              SliverToBoxAdapter(
                child: Padding(
                  padding: EdgeInsets.symmetric(horizontal: side),
                  child: Row(
                    children: [
                      Expanded(
                        child: ExploreSectionHeader(
                          'Results',
                          count: results.isEmpty ? null : results.length,
                        ),
                      ),
                      ExploreChip(
                        label: 'Live',
                        icon: Icons.sensors_rounded,
                        selected: liveOnly,
                        onTap: onLiveTap,
                      ),
                    ],
                  ),
                ),
              )
            else
              SliverToBoxAdapter(
                child: _GenreStrip(
                  side: side,
                  arrows: constraints.maxWidth >= 530,
                  children: [
                    ExploreChip(
                      label: 'Live',
                      icon: Icons.sensors_rounded,
                      selected: liveOnly,
                      onTap: onLiveTap,
                    ),
                    for (final genre in genres)
                      ExploreChip(
                        label: genre,
                        selected: selectedGenre == genre,
                        onTap: () => onGenreTap(genre),
                      ),
                  ],
                ),
              ),
            ..._body(context, wide, side, constraints.maxWidth),
            const SliverToBoxAdapter(child: SizedBox(height: 16)),
          ],
        );
      },
    );
  }

  List<Widget> _body(
    BuildContext context,
    bool wide,
    double side,
    double width,
  ) {
    Widget boxed(Widget child) => SliverToBoxAdapter(
      child: Padding(
        padding: EdgeInsets.fromLTRB(side, 16, side, 0),
        child: child,
      ),
    );

    if (waitingForInput) {
      return [
        boxed(
          const Text(
            'Keep typing or press Search.',
            style: TextStyle(color: Colors.white70),
          ),
        ),
      ];
    }
    if (isSearching && results.isEmpty) {
      return [
        boxed(const ExploreStatePanel.searching()),
      ];
    }
    if (error != null) {
      return [
        boxed(
          ExploreStatePanel.searchError(error!, onRetry),
        ),
      ];
    }
    if (results.isNotEmpty) {
      return [
        if (selectedGenre != null || query.isEmpty)
          boxed(ExploreSectionHeader('Results', count: results.length)),
        if (isSearching)
          SliverToBoxAdapter(
            child: Padding(
              padding: EdgeInsets.fromLTRB(side, 8, side, 0),
              child: const LinearProgressIndicator(minHeight: 2),
            ),
          ),
        SliverToBoxAdapter(
          child: Padding(
            padding: EdgeInsets.fromLTRB(
              side - PearRowLook.rowInset,
              10,
              side - PearRowLook.rowInset,
              6,
            ),
            child: IgnorePointer(
              ignoring: preview,
              child: YouTubeSongTile(
                key: ValueKey('explore_${results.first.videoId}'),
                result: results.first,
                allResults: results,
                isCurrent: exploreIsCurrent(results.first, currentSongId),
                radioOnPlay: true,
                featured: true,
              ),
            ),
          ),
        ),
        if (results.length > 1) _rows(results, wide, numbered: false, start: 1),
      ];
    }
    if (query.isNotEmpty) {
      return [
        boxed(
          ExploreStatePanel.noResults(query),
        ),
      ];
    }

    // Fit a single row between desktop panels, two in an open wide window.
    final fit = width >= 530;
    final shelfSize = fit
        ? (wide ? 2 : 1) * ExploreShelf.fitColumns(width - 2 * side, _wideCard)
        : shelfCount;
    final shelf = recommended.take(shelfSize).toList();
    final chart = recommended.skip(shelfSize).toList();
    return [
      boxed(
        _QuickMix(
          seedLabel: seedLabel,
          onPlay: recommended.isEmpty ? null : onPlayMix,
          onReroll: isLoadingRecommendations ? null : onReroll,
          // Avoid stacked double spinners when the empty-state panel below is
          // already showing the primary loading indicator.
          loading: isLoadingRecommendations && recommended.isNotEmpty,
        ),
      ),
      if (isLoadingRecommendations && recommended.isEmpty)
        boxed(
          const ExploreStatePanel(
            loading: true,
            title: 'Finding music for you',
          ),
        )
      else if (recommended.isEmpty)
        boxed(
          const ExploreStatePanel(
            icon: Icons.wifi_off_rounded,
            title: 'No recommendations found',
            message: 'Check your connection, or try searching above.',
          ),
        )
      else ...[
        boxed(const ExploreSectionHeader('For you')),
        SliverToBoxAdapter(
          child: ExploreShelf(
            preview: preview,
            items: shelf,
            cardSize: fit ? _wideCard : 132,
            fit: fit,
            padding: side,
            currentSongId: currentSongId,
          ),
        ),
        if (chart.isNotEmpty) ...[
          boxed(ExploreSectionHeader('More to explore', count: chart.length)),
          _rows(chart, wide, numbered: true, firstNumber: shelf.length + 1),
        ],
      ],
    ];
  }

  Widget _rows(
    List<YouTubeSearchResult> items,
    bool wide, {
    required bool numbered,
    int firstNumber = 1,
    int start = 0,
  }) {
    Widget row(int index) {
      final item = items[index];
      final tile = IgnorePointer(
        ignoring: preview,
        child: YouTubeSongTile(
          key: ValueKey('explore_${item.videoId}'),
          result: item,
          allResults: items,
          isCurrent: exploreIsCurrent(item, currentSongId),
          radioOnPlay: true,
        ),
      );
      if (!numbered) return tile;
      return Row(
        children: [
          SizedBox(
            width: 34,
            child: Text(
              (firstNumber + index).toString().padLeft(2, '0'),
              textAlign: TextAlign.right,
              style: const TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w800,
                letterSpacing: 1.2,
                fontFeatures: [FontFeature.tabularFigures()],
                color: Colors.white54,
              ),
            ),
          ),
          Expanded(child: tile),
        ],
      );
    }

    return SliverPadding(
      padding: EdgeInsets.fromLTRB(wide ? 12 : 0, 6, wide ? 12 : 0, 0),
      sliver: SliverGrid.builder(
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: wide ? 2 : 1,
          mainAxisExtent: PearRow.extent,
          crossAxisSpacing: 12,
        ),
        itemCount: items.length - start,
        itemBuilder: (context, index) => row(index + start),
      ),
    );
  }
}

/// Whether [item] is the song now playing, as a stream or a saved copy.
bool exploreIsCurrent(YouTubeSearchResult item, String? currentSongId) =>
    currentSongId == 'stream_${item.videoId}' ||
    (currentSongId != null &&
        RecommendationService.extractVideoId(currentSongId) == item.videoId);

TextStyle _caps(double size, Color color) => TextStyle(
  fontSize: size,
  fontWeight: FontWeight.w800,
  letterSpacing: 2.2,
  color: color,
);

class _Header extends StatelessWidget {
  const _Header({required this.search});
  final bool search;

  @override
  Widget build(BuildContext context) => Text(
    search ? 'SEARCH' : 'EXPLORE',
    style: const TextStyle(
      fontSize: 20,
      fontWeight: FontWeight.w700,
      letterSpacing: .4,
    ),
  );
}

class _GenreStrip extends StatefulWidget {
  const _GenreStrip({
    required this.side,
    required this.arrows,
    required this.children,
  });
  final double side;
  final bool arrows;
  final List<Widget> children;
  @override
  State<_GenreStrip> createState() => _GenreStripState();
}

class _GenreStripState extends State<_GenreStrip> {
  final scroll = ScrollController();
  bool before = false;
  bool after = false;

  @override
  void dispose() {
    scroll.dispose();
    super.dispose();
  }

  bool update(ScrollMetrics metrics) {
    final left = metrics.extentBefore > .5;
    final right = metrics.extentAfter > .5;
    if (mounted && (before != left || after != right)) {
      setState(() {
        before = left;
        after = right;
      });
    }
    return false;
  }

  void move(int direction) {
    if (!scroll.hasClients) return;
    final position = scroll.position;
    scroll.animateTo(
      (position.pixels + direction * position.viewportDimension * .75).clamp(
        0.0,
        position.maxScrollExtent,
      ),
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOut,
    );
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: widget.side),
      child: Row(
        children: [
          Expanded(
            child: NotificationListener<ScrollMetricsNotification>(
              onNotification: (event) => update(event.metrics),
              child: NotificationListener<ScrollUpdateNotification>(
                onNotification: (event) => update(event.metrics),
                child: ShaderMask(
                  blendMode: BlendMode.dstIn,
                  shaderCallback: (bounds) => LinearGradient(
                    colors: [
                      before ? Colors.transparent : Colors.white,
                      Colors.white,
                      Colors.white,
                      after ? Colors.transparent : Colors.white,
                    ],
                    stops: const [0, .055, .945, 1],
                  ).createShader(bounds),
                  child: SingleChildScrollView(
                    controller: scroll,
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        for (var i = 0; i < widget.children.length; i++) ...[
                          if (i > 0) const SizedBox(width: 8),
                          widget.children[i],
                        ],
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
          if (widget.arrows && (before || after)) ...[
            IconButton(
              tooltip: 'Previous genres',
              onPressed: before ? () => move(-1) : null,
              icon: const Icon(Icons.chevron_left_rounded),
            ),
            IconButton(
              tooltip: 'More genres',
              onPressed: after ? () => move(1) : null,
              icon: const Icon(Icons.chevron_right_rounded),
            ),
          ],
        ],
      ),
    );
  }
}

class ExploreChip extends StatelessWidget {
  const ExploreChip({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
    this.icon,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    final accent = Theme.of(context).colorScheme.primary;
    final ink = selected
        ? (accent.computeLuminance() > 0.35
              ? PearGlassTokens.rail
              : Colors.white)
        : Colors.white70;
    final shape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(10),
    );
    return Semantics(
      button: true,
      selected: selected,
      child: Material(
        color: selected ? accent : Colors.transparent,
        shape: shape,
        child: InkWell(
          mouseCursor: WidgetStateMouseCursor.clickable,
          customBorder: shape,
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 12),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (icon != null) ...[
                  Icon(
                    icon,
                    size: 18,
                    color: selected ? ink : const Color(0xffff997e),
                  ),
                  const SizedBox(width: 6),
                ],
                Text(
                  label,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: ink,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class ExploreSectionHeader extends StatelessWidget {
  const ExploreSectionHeader(this.label, {super.key, this.count});

  final String label;
  final int? count;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Flexible(
          child: Text(
            label,
            style: const TextStyle(
              fontSize: 21,
              letterSpacing: -.6,
              fontWeight: FontWeight.w700,
            ),
          ),
        ),
        if (count != null) ...[
          const SizedBox(width: 10),
          Text(
            '$count',
            style: const TextStyle(fontSize: 14, color: Colors.white60),
          ),
        ],
      ],
    );
  }
}

class _QuickMix extends StatelessWidget {
  const _QuickMix({
    required this.seedLabel,
    required this.onPlay,
    required this.onReroll,
    required this.loading,
  });

  final String seedLabel;
  final VoidCallback? onPlay;
  final VoidCallback? onReroll;
  final bool loading;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, box) {
        final roomy = box.maxWidth >= 500;
        final inset = roomy ? 24.0 : 16.0;
        final right = math.min(box.maxWidth * .26, 172.0);
        return Material(
          color: PearSection.explore.panel,
          borderRadius: BorderRadius.circular(16),
          clipBehavior: Clip.antiAlias,
          child: Stack(
            children: [
              const Positioned.fill(
                child: IgnorePointer(
                  child: CustomPaint(painter: _RadioPrint()),
                ),
              ),
              Padding(
                padding: EdgeInsets.fromLTRB(inset, inset, right, 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Quick radio mix',
                      style: TextStyle(
                        fontSize: roomy ? 30 : 23,
                        fontWeight: FontWeight.w700,
                        letterSpacing: -.8,
                        height: 1.1,
                        color: Colors.white,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      seedLabel,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 13,
                        color: Color(0xffcfddf2),
                      ),
                    ),
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        Flexible(
                          child: FilledButton.icon(
                            onPressed: onPlay,
                            style: FilledButton.styleFrom(
                              backgroundColor: Colors.white,
                              foregroundColor: PearSection.explore.panel,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                              ),
                              minimumSize: const Size(0, 38),
                            ),
                            icon: const Icon(
                              Icons.play_arrow_rounded,
                              size: 22,
                            ),
                            label: const Text(
                              'Play mix',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        if (loading)
                          const Padding(
                            padding: EdgeInsets.all(12),
                            child: SizedBox.square(
                              dimension: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            ),
                          )
                        else
                          IconButton(
                            tooltip: 'Re-roll recommendations',
                            onPressed: onReroll,
                            icon: const Icon(
                              Icons.refresh_rounded,
                              size: 22,
                              color: Colors.white,
                            ),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// A printed record with a split-colour label. Its crop follows the card width.
class _RadioPrint extends CustomPainter {
  const _RadioPrint();

  @override
  void paint(Canvas canvas, Size size) {
    final bounds = Offset.zero & size;
    final center = Offset(
      size.width - math.min(118.0, size.width * .12),
      size.height * .58,
    );
    final radius = math.min(size.height * 1.15, size.width * .265);
    final paint = Paint()
      ..shader = const LinearGradient(
        colors: [Color(0xff192e50), Color(0xff345c95), Color(0xff83b5e9)],
        stops: [0, .62, 1],
      ).createShader(bounds);
    canvas.drawRect(bounds, paint);
    paint.shader = null;
    canvas.drawCircle(
      center,
      radius + 7,
      paint..color = const Color(0xff669bd5),
    );
    final disc = Rect.fromCircle(center: center, radius: radius);
    paint.shader = const SweepGradient(
      colors: [
        Color(0xff101f38),
        Color(0xff385881),
        Color(0xff0c172a),
        Color(0xff172945),
        Color(0xff42678f),
        Color(0xff0c172a),
        Color(0xff101f38),
      ],
    ).createShader(disc);
    canvas.drawCircle(center, radius, paint);
    paint
      ..shader = null
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1
      ..color = const Color(0x28bbcfee);
    for (double r = radius * .44; r < radius - 3; r += 4) {
      canvas.drawCircle(center, r, paint);
    }
    paint
      ..style = PaintingStyle.fill
      ..color = const Color(0xffffb581);
    canvas.drawCircle(center, radius * .37, paint);
    canvas.drawArc(
      Rect.fromCircle(center: center, radius: radius * .37),
      -.6,
      math.pi,
      true,
      paint..color = const Color(0xffe96657),
    );
    canvas.drawCircle(
      center,
      radius * .048,
      paint..color = const Color(0xff17243a),
    );
  }

  @override
  bool shouldRepaint(_RadioPrint oldDelegate) => false;
}

class ExploreShelf extends StatelessWidget {
  const ExploreShelf({
    super.key,
    required this.items,
    this.preview = false,
    required this.cardSize,
    required this.padding,
    this.currentSongId,
    this.fit = false,
  });

  final List<YouTubeSearchResult> items;
  final bool preview;

  /// The card's width when scrolling; with [fit], its least width.
  final double cardSize;
  final double padding;
  final String? currentSongId;
  final bool fit;

  static const double _gap = 12;

  /// How many cards of at least [minCard] fit across [width].
  static int fitColumns(double width, double minCard) =>
      math.max(1, ((width + _gap) / (minCard + _gap)).floor());

  @override
  Widget build(BuildContext context) {
    if (fit) {
      return LayoutBuilder(
        builder: (context, box) {
          final width = box.maxWidth - 2 * padding;
          final columns = fitColumns(width, cardSize);
          // A hair under, so rounding never pushes the last card to a new run.
          final size = (width - _gap * (columns - 1)) / columns - 0.01;
          return Padding(
            padding: EdgeInsets.fromLTRB(padding, 12, padding, 0),
            child: Wrap(
              spacing: _gap,
              runSpacing: 16,
              children: [
                for (final item in items)
                  IgnorePointer(
                    ignoring: preview,
                    child: ExploreCard(
                      result: item,
                      size: size,
                      isCurrent: exploreIsCurrent(item, currentSongId),
                    ),
                  ),
              ],
            ),
          );
        },
      );
    }
    return SizedBox(
      // The top gap, the square, then two lines of text under it with room
      // for larger system text.
      height: cardSize + 36 + MediaQuery.textScalerOf(context).scale(32) * 1.5,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: EdgeInsets.fromLTRB(padding, 12, padding, 0),
        itemCount: items.length,
        separatorBuilder: (_, _) => const SizedBox(width: _gap),
        itemBuilder: (context, index) => IgnorePointer(
          ignoring: preview,
          child: ExploreCard(
            result: items[index],
            size: cardSize,
            isCurrent: exploreIsCurrent(items[index], currentSongId),
          ),
        ),
      ),
    );
  }
}

class ExploreCard extends StatefulWidget {
  const ExploreCard({
    super.key,
    required this.result,
    required this.size,
    this.isCurrent = false,
  });

  final YouTubeSearchResult result;
  final double size;
  final bool isCurrent;

  @override
  State<ExploreCard> createState() => _ExploreCardState();
}

class _ExploreCardState extends State<ExploreCard> {
  static const Duration _hoverDwell = Duration(milliseconds: 250);
  Timer? _hoverTimer;

  void _onHover(bool hovering) {
    _hoverTimer?.cancel();
    if (!hovering) return;
    final videoId = widget.result.videoId;
    _hoverTimer = Timer(_hoverDwell, () {
      unawaited(StreamCacheManager.prefetchLink(videoId));
    });
  }

  @override
  void dispose() {
    _hoverTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final result = widget.result;
    final size = widget.size;
    final isCurrent = widget.isCurrent;
    final theme = Theme.of(context);
    final accent = theme.colorScheme.primary;
    final radius = BorderRadius.circular(12);
    final shape = RoundedRectangleBorder(
      borderRadius: radius,
      side: isCurrent ? BorderSide(color: accent, width: 2) : BorderSide.none,
    );
    final thumb = result.thumbnailUrl;
    final placeholder = RecordPrint(
      'stream_${result.videoId}',
      size: size,
      radius: 0,
    );
    return SizedBox(
      width: size,
      child: InkWell(
        mouseCursor: WidgetStateMouseCursor.clickable,
        borderRadius: radius,
        onHover: _onHover,
        onTap: () {
          _hoverTimer?.cancel();
          context.read<AppController>().player.startRadio(result.toSong());
        },
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              width: size,
              height: size,
              clipBehavior: Clip.antiAlias,
              decoration: ShapeDecoration(shape: shape),
              foregroundDecoration: ShapeDecoration(shape: shape),
              child: PearNetworkArtwork(
                url: thumb,
                videoId: result.videoId,
                cacheWidth: (size * 2).round(),
                placeholder: placeholder,
              ),
            ),
            const SizedBox(height: 10),
            Text(
              result.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodyMedium?.copyWith(
                fontSize: 13.5,
                fontWeight: FontWeight.w600,
                letterSpacing: -0.15,
                color: isCurrent
                    ? accent
                    : Colors.white.withValues(alpha: 0.92),
              ),
            ),
            const SizedBox(height: 2),
            Tooltip(
              message: [
                result.author,
                result.displaySource,
              ].where((s) => s.isNotEmpty).join(' · '),
              child: Text(
                result.author.isEmpty
                    ? result.displaySource
                    : result.isExternalSource
                    ? '${result.displaySource} · ${result.author}'
                    : result.author,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(
                  fontSize: 12,
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Loading, empty and error read-outs: a Graphite panel with an icon or a
/// spinner, a line of text and an optional action.
class ExploreStatePanel extends StatelessWidget {
  const ExploreStatePanel.searching({Key? key})
      : this(key: key, loading: true, title: 'Searching music');

  const ExploreStatePanel.noResults(String query, {Key? key})
      : this(
          key: key,
          icon: Icons.search_off_rounded,
          title: 'No songs found for "$query"',
          message: 'Try different keywords or check spelling.',
        );

  const ExploreStatePanel.searchError(String message, VoidCallback retry, {Key? key})
      : this(
          key: key,
          icon: Icons.error_outline_rounded,
          title: 'Search failed',
          message: message,
          actionLabel: 'Retry',
          onAction: retry,
          isError: true,
        );

  const ExploreStatePanel({
    super.key,
    required this.title,
    this.icon,
    this.message,
    this.actionLabel,
    this.onAction,
    this.loading = false,
    this.isError = false,
  });

  final String title;
  final IconData? icon;
  final String? message;
  final String? actionLabel;
  final VoidCallback? onAction;
  final bool loading;
  final bool isError;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final tone = isError ? scheme.error : scheme.primary;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 28),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (loading)
            SizedBox(
              width: 104,
              height: 4,
              child: LinearProgressIndicator(
                color: tone,
                backgroundColor: Colors.white12,
              ),
            )
          else if (icon != null)
            Icon(icon, size: 44, color: tone),
          const SizedBox(height: 14),
          Text(
            title.toUpperCase(),
            textAlign: TextAlign.center,
            style: _caps(14, isError ? scheme.error : Colors.white),
          ),
          if (message != null) ...[
            const SizedBox(height: 8),
            Text(
              message!,
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ],
          if (actionLabel != null) ...[
            const SizedBox(height: 16),
            FilledButton.tonal(
              onPressed: onAction,
              style: FilledButton.styleFrom(
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(8),
                ),
              ),
              child: Text(actionLabel!),
            ),
          ],
        ],
      ),
    );
  }
}
