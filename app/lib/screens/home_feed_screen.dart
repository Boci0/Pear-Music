import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../controllers/app_controller.dart';
import '../models/song.dart';
import '../theme/glass.dart';
import '../theme/tokens.dart';
import '../widgets/pear_app_bar.dart';
import '../widgets/collection_header.dart';
import '../widgets/pear_empty_state.dart';
import '../widgets/pear_page_route.dart';
import '../widgets/song_tile.dart';
import '../widgets/record_print.dart';
import '../widgets/tactile_button.dart';
import 'home_shell.dart';
import 'playlists_screen.dart';

/// Home tab: where you left off, shortcuts to your own
/// music and what you played last. The other tabs stay where they are;
/// [onOpenTab] switches to one by its screen index, as the nav bar does.
///
/// shortcut: no "For you" mixes, Downloads or Offline tiles yet, there is no
/// data or screen behind them; add them when those exist.
class HomeFeedScreen extends StatelessWidget {
  const HomeFeedScreen({super.key, required this.onOpenTab});

  /// Only the interactive preview installs a transition browser.
  static WidgetBuilder? animationPreview;

  final ValueChanged<int> onOpenTab;

  @override
  Widget build(BuildContext context) {
    final controller = context.watch<AppController>();
    final history = controller.historySongs;
    final currentId = controller.player.currentSong?.id;

    final sideways = MediaQuery.sizeOf(context).height < 500;

    final resume = currentId == null ? history.firstOrNull : null;
    final featured = Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
      child: _FeaturedRecord(
        resume: resume,
        cover: resume ?? controller.songs.firstOrNull,
        songCount: controller.songs.length,
        onTap: () {
          if (resume != null) {
            controller.playSong(
              resume,
              queue: history,
              sourceId: 'history',
              sourceTitle: 'History',
            );
          } else {
            onOpenTab(controller.songs.isEmpty ? 2 : 0);
          }
        },
      ),
    );
    List<Widget> tiles(bool row) => [
      _Shortcut(
        key: const ValueKey('home_liked'),
        icon: Icons.favorite_rounded,
        label: 'Liked',
        count: controller.favoriteSongs.length,
        row: row,
        onTap: () => Navigator.of(
          context,
        ).push(PearPageRoute(builder: (_) => const LikedPage())),
      ),
      _Shortcut(
        key: const ValueKey('home_playlists'),
        icon: Icons.queue_music_rounded,
        label: 'Playlists',
        count: controller.playlists.length,
        row: row,
        onTap: () => onOpenTab(1),
      ),
      _Shortcut(
        key: const ValueKey('home_history'),
        icon: Icons.history_rounded,
        label: 'History',
        count: history.length,
        row: row,
        onTap: () => onOpenTab(3),
      ),
    ];

    Widget shortcutList() => Column(
      children: [
        for (final tile in tiles(true)) ...[tile, const SizedBox(height: 8)],
      ],
    );

    final wide = HomeShell.usesWideShell(MediaQuery.sizeOf(context));
    final overview = LayoutBuilder(
      builder: (context, box) {
        // The expanded rail already links to Liked, Playlists and History.
        if (wide) return featured;
        final cards = tiles(false);
        return Column(
          children: [
            featured,
            Padding(
              padding: _gutter,
              child:
                  box.maxWidth < 340 ||
                      MediaQuery.textScalerOf(context).scale(14) > 18
                  ? shortcutList()
                  : Row(
                      children: [
                        for (var i = 0; i < cards.length; i++) ...[
                          if (i > 0) const SizedBox(width: 8),
                          Expanded(child: cards[i]),
                        ],
                      ],
                    ),
            ),
            const SizedBox(height: 6),
          ],
        );
      },
    );
    final showLibrary = history.isEmpty && controller.songs.isNotEmpty;
    final tracks = showLibrary ? controller.songs : history;
    // Bound the scan even on large libraries. Keep the shelf and list distinct.
    final shown = tracks.take(12).map((song) => song.id).toSet();
    final more = controller.songs
        .take(17)
        .where((s) => !shown.contains(s.id))
        .take(5)
        .toList();
    final recent = <Widget>[
      if (!sideways && tracks.isNotEmpty)
        _RecordShelf(
          tracks: tracks,
          library: showLibrary,
          currentId: currentId,
          onSeeAll: () => onOpenTab(showLibrary ? 0 : 3),
        )
      else
        _Header(
          showLibrary ? 'From your library' : 'Recently played',
          action: tracks.isEmpty
              ? null
              : TextButton(
                  onPressed: () => onOpenTab(showLibrary ? 0 : 3),
                  child: const Text('SEE ALL'),
                ),
        ),
      if (tracks.isEmpty)
        const Padding(
          padding: EdgeInsets.all(16),
          child: Text('Songs you play show up here.'),
        )
      else if (sideways)
        for (final song in tracks.take(6))
          SongTile(
            key: ValueKey('recent_${song.id}'),
            song: song,
            queue: tracks,
            sourceId: showLibrary ? 'library' : 'history',
            sourceTitle: showLibrary ? 'Library' : 'History',
            isCurrent: song.id == currentId,
          ),
      if (!sideways && more.isNotEmpty) ...[
        const SizedBox(height: 12),
        _MusicHeading('Your library', onTap: () => onOpenTab(0)),
        for (final song in more)
          SongTile(
            song: song,
            queue: controller.songs,
            sourceId: 'library',
            sourceTitle: 'Library',
            isCurrent: song.id == currentId,
            useRecordPrint: true,
          ),
      ],
    ];

    return Scaffold(
      appBar: PearAppBar(
        label: 'Home',
        actions: [
          if (HomeFeedScreen.animationPreview case final builder?)
            TactileIconButton(
              tooltip: 'Animations',
              icon: const Icon(Icons.animation_rounded),
              onPressed: () => Navigator.of(
                context,
              ).push(PearPageRoute<void>(builder: builder)),
            ),
          if (!wide) ...[
            TactileIconButton(
              icon: const Icon(Icons.search_rounded),
              tooltip: 'Search',
              onPressed: () => onOpenTab(2),
            ),
            TactileIconButton(
              icon: const Icon(Icons.settings_outlined),
              tooltip: 'Settings',
              onPressed: () => onOpenTab(4),
            ),
          ],
        ],
      ),
      body: sideways
          ? Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(
                  width: 200,
                  child: ListView(
                    padding: const EdgeInsets.only(top: 4, bottom: 12),
                    children: [
                      Padding(padding: _gutter, child: shortcutList()),
                    ],
                  ),
                ),
                Expanded(
                  child: ListView(
                    padding: const EdgeInsets.only(top: 4, bottom: 12),
                    children: [if (resume != null) featured, ...recent],
                  ),
                ),
              ],
            )
          : ListView(
              // Song rows bring their own side padding, like the History list.
              padding: const EdgeInsets.only(top: 8, bottom: 16),
              children: [overview, ...recent],
            ),
    );
  }
}

const EdgeInsets _gutter = EdgeInsets.symmetric(horizontal: 16);

/// Section title in spaced capitals, with an optional action on the right.
class _Header extends StatelessWidget {
  const _Header(this.text, {this.action});

  final String text;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    return PearSectionHeader(
      label: text,
      trailing: action,
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
    );
  }
}

class _MusicHeading extends StatelessWidget {
  const _MusicHeading(this.label, {required this.onTap, this.controls});
  final Widget? controls;
  final String label;
  final VoidCallback onTap;
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(left: 16, right: 8, bottom: 4),
    child: Row(
      children: [
        Expanded(
          child: Text(
            label,
            style: const TextStyle(
              fontWeight: FontWeight.w700,
              fontSize: 21,
              letterSpacing: -.6,
            ),
          ),
        ),
        ?controls,
        TextButton(onPressed: onTap, child: const Text('See all')),
      ],
    ),
  );
}

Widget _cover(Song song, double size, {double radius = 12}) =>
    (song.artwork?.isEmpty ?? true)
    ? RecordPrint(song.id, size: size, radius: radius)
    : PlaylistArtwork(firstSong: song, size: size, radius: radius);

class _RecordShelf extends StatefulWidget {
  final VoidCallback onSeeAll;
  const _RecordShelf({
    required this.onSeeAll,
    required this.tracks,
    required this.library,
    required this.currentId,
  });
  final List<Song> tracks;
  final bool library;
  final String? currentId;

  @override
  State<_RecordShelf> createState() => _RecordShelfState();
}

class _RecordShelfState extends State<_RecordShelf> {
  final _scroll = ScrollController();
  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      final tracks = widget.tracks;
      final library = widget.library;
      final currentId = widget.currentId;
      // With arrow controls, fit complete covers between the page margins.
      // On touch layouts, reveal part of the next cover to invite a swipe.
      final fullCovers = box.maxWidth >= 530;
      final available = box.maxWidth - 32;
      final columns = ((available + 14) / 164).round();
      final size = fullCovers
          ? (available + 14) / columns - 14
          : (available / 2.45).clamp(120.0, 178.0);
      final scale = MediaQuery.textScalerOf(context);
      final count = tracks.length.clamp(0, 12);
      final extent = (size + 14) * count + 18 - box.maxWidth;
      void move(int direction) {
        final position = _scroll.position;
        final target = position.pixels + direction * (size + 14) * 2;
        _scroll.animateTo(
          target.clamp(0.0, position.maxScrollExtent),
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOut,
        );
      }

      return Column(
        children: [
          _MusicHeading(
            library ? 'From your library' : 'Recently played',
            onTap: widget.onSeeAll,
            controls: fullCovers && extent > .5
                ? ListenableBuilder(
                    listenable: _scroll,
                    builder: (context, _) {
                      final offset = _scroll.hasClients ? _scroll.offset : 0.0;
                      return Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          IconButton(
                            tooltip: 'Previous covers',
                            onPressed: offset > 0.5 ? () => move(-1) : null,
                            icon: const Icon(Icons.chevron_left_rounded),
                          ),
                          IconButton(
                            tooltip: 'Next covers',
                            onPressed: offset < extent - .5
                                ? () => move(1)
                                : null,
                            icon: const Icon(Icons.chevron_right_rounded),
                          ),
                        ],
                      );
                    },
                  )
                : null,
          ),
          Container(
            margin: fullCovers ? _gutter : EdgeInsets.zero,
            // The menu keeps its tap target when text is scaled down.
            height:
                size +
                (14 + scale.scale(14) * 1.4 + scale.scale(12) * 1.4).clamp(
                  48.0,
                  double.infinity,
                ),
            child: ListView.separated(
              controller: _scroll,
              scrollDirection: Axis.horizontal,
              padding: fullCovers ? EdgeInsets.zero : _gutter,
              itemCount: count,
              separatorBuilder: (_, _) => const SizedBox(width: 14),
              itemBuilder: (context, i) {
                final song = tracks[i];
                final active = song.id == currentId;
                return SizedBox(
                  width: size,
                  child: GestureDetector(
                    onSecondaryTapUp: (details) => SongTile.showContextMenuFor(
                      context,
                      song,
                      details.globalPosition,
                    ),
                    child: Material(
                      color: Colors.transparent,
                      child: InkWell(
                        key: ValueKey('recent_${song.id}'),
                        borderRadius: BorderRadius.circular(12),
                        onLongPress: () => SongTile.showMenuFor(context, song),
                        onTap: () => context.read<AppController>().playSong(
                          song,
                          queue: tracks,
                          sourceId: library ? 'library' : 'history',
                          sourceTitle: library ? 'Library' : 'History',
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            _cover(song, size),
                            const SizedBox(height: 6),
                            Row(
                              children: [
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        song.titleOnly,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 14,
                                          height: 1.2,
                                          fontWeight: FontWeight.w600,
                                          color: active
                                              ? Theme.of(
                                                  context,
                                                ).colorScheme.primary
                                              : Colors.white,
                                        ),
                                      ),
                                      if (song.artist?.isNotEmpty == true ||
                                          song.durationLabel != null) ...[
                                        const SizedBox(height: 3),
                                        Text(
                                          song.artist?.isNotEmpty == true
                                              ? song.artist!
                                              : song.durationLabel!,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(
                                            fontSize: 12,
                                            height: 1.2,
                                            color: Colors.white60,
                                          ),
                                        ),
                                      ],
                                    ],
                                  ),
                                ),
                                IconButton(
                                  tooltip: 'Options for ${song.titleOnly}',
                                  visualDensity: VisualDensity.compact,
                                  padding: EdgeInsets.zero,
                                  constraints: const BoxConstraints(
                                    minWidth: 36,
                                    minHeight: 40,
                                  ),
                                  onPressed: () =>
                                      SongTile.showMenuFor(context, song),
                                  icon: const Icon(
                                    Icons.more_horiz_rounded,
                                    color: Colors.white60,
                                    size: 19,
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      );
    },
  );
}

class _FeaturedRecord extends StatelessWidget {
  const _FeaturedRecord({
    required this.resume,
    required this.cover,
    required this.songCount,
    required this.onTap,
  });
  final Song? resume;
  final Song? cover;
  final int songCount;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final empty = songCount == 0;
    final title =
        resume?.titleOnly ?? (empty ? 'Discover music' : 'Your collection');
    final action = resume != null
        ? 'Play'
        : empty
        ? 'Explore'
        : 'Open library';
    final subtitle = resume?.artist;
    return LayoutBuilder(
      builder: (context, box) {
        final height = box.maxWidth >= 600 ? 218.0 : 190.0;
        final artSize = (box.maxWidth * .68).clamp(height * 1.45, 490.0);
        return Material(
          color: PearSection.home.panel,
          borderRadius: BorderRadius.circular(20),
          clipBehavior: Clip.antiAlias,
          child: Stack(
            children: [
              Positioned.fill(
                child: Align(
                  alignment: Alignment.centerRight,
                  child: OverflowBox(
                    alignment: Alignment.centerRight,
                    minWidth: 0,
                    minHeight: 0,
                    maxWidth: double.infinity,
                    maxHeight: double.infinity,
                    child: cover == null
                        ? RecordPrint('pear', size: artSize, radius: 0)
                        : _cover(cover!, artSize, radius: 0),
                  ),
                ),
              ),
              Positioned.fill(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      colors: [
                        PearSection.home.panel,
                        PearSection.home.panel,
                        PearSection.home.panel.withValues(alpha: .92),
                        PearSection.home.panel.withValues(alpha: .06),
                      ],
                      stops: [
                        0,
                        (1 - artSize / box.maxWidth).clamp(0.0, .95),
                        (1 - artSize * .82 / box.maxWidth).clamp(.35, .96),
                        1,
                      ],
                    ),
                  ),
                ),
              ),
              // Keep ink repaints off the artwork and gradient below.
              RepaintBoundary(
                child: Material(
                  type: MaterialType.transparency,
                  child: InkWell(
                    key: const ValueKey('home_feature'),
                    splashFactory: NoSplash.splashFactory,
                    onTap: onTap,
                    child: Container(
                      width: double.infinity,
                      constraints: BoxConstraints(minHeight: height),
                      padding: EdgeInsets.fromLTRB(
                        20,
                        20,
                        box.maxWidth * .23,
                        20,
                      ),
                      alignment: Alignment.centerLeft,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            resume != null
                                ? 'CONTINUE LISTENING'
                                : empty
                                ? 'PEAR MUSIC'
                                : '$songCount ${songCount == 1 ? "SONG" : "SONGS"}',
                            style: const TextStyle(
                              color: Colors.white70,
                              fontWeight: FontWeight.w600,
                              fontSize: 11,
                              letterSpacing: 1.5,
                            ),
                          ),
                          const SizedBox(height: 8),
                          Text(
                            title,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: Colors.white,
                              fontSize: box.maxWidth >= 480 ? 36 : 28,
                              letterSpacing: -1,
                              height: 1.08,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          if (subtitle != null && subtitle.isNotEmpty)
                            Padding(
                              padding: const EdgeInsets.only(top: 5),
                              child: Text(
                                subtitle,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(color: Colors.white70),
                              ),
                            ),
                          const SizedBox(height: 20),
                          DecoratedBox(
                            decoration: BoxDecoration(
                              color: Colors.white,
                              borderRadius: PearRadius.pillAll,
                            ),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 16,
                                vertical: 10,
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    resume != null
                                        ? Icons.play_arrow_rounded
                                        : Icons.arrow_forward_rounded,
                                    color: Colors.black,
                                    size: 20,
                                  ),
                                  const SizedBox(width: 6),
                                  Flexible(
                                    child: Text(
                                      action,
                                      style: const TextStyle(
                                        color: Colors.black,
                                        fontWeight: FontWeight.w700,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// Home shortcut with a compact horizontal layout on short screens.
class _Shortcut extends StatelessWidget {
  const _Shortcut({
    super.key,
    required this.icon,
    required this.label,
    required this.count,
    required this.onTap,
    this.row = false,
  });

  final IconData icon;
  final String label;
  final int count;
  final VoidCallback onTap;

  /// One line (icon, label, count) for the narrow sideways column.
  final bool row;

  @override
  Widget build(BuildContext context) {
    final glyph = Icon(
      icon,
      size: 21,
      color: Theme.of(context).colorScheme.primary,
    );
    final name = Text(
      label,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w500),
    );
    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: () {
          TactileFeedback.selection();
          onTap();
        },
        child: row
            ? Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 14,
                ),
                child: Row(
                  children: [
                    glyph,
                    const SizedBox(width: 12),
                    Expanded(child: name),
                    if (count > 0)
                      Text(
                        '$count',
                        style: const TextStyle(color: Colors.white60),
                      ),
                  ],
                ),
              )
            : Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Column(
                  children: [glyph, const SizedBox(height: 6), name],
                ),
              ),
      ),
    );
  }
}

/// Every liked song in one list, opened from the Liked tile and from
/// Library's Liked songs row.
class LikedPage extends StatefulWidget {
  const LikedPage({super.key});

  @override
  State<LikedPage> createState() => _LikedPageState();
}

class _LikedPageState extends State<LikedPage> {
  final _filter = TextEditingController();
  bool _showFilter = false;

  @override
  void dispose() {
    _filter.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final controller = context.watch<AppController>();
    final songs = controller.favoriteSongs;
    final currentId = controller.player.currentSong?.id;
    final query = _filter.text.trim().toLowerCase();
    final shown = query.isEmpty
        ? songs
        : songs
              .where(
                (s) =>
                    s.lowerTitle.contains(query) ||
                    s.lowerArtist.contains(query),
              )
              .toList();

    return Scaffold(
      appBar: PearAppBar(title: const SizedBox.shrink(), showBackButton: true),
      body: LayoutBuilder(
        builder: (context, box) {
          final inset = box.maxWidth >= 900 ? 28.0 : 16.0;
          return CustomScrollView(
            keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
            slivers: [
              SliverToBoxAdapter(
                child: Padding(
                  padding: EdgeInsets.fromLTRB(inset, 4, inset, 10),
                  child: CollectionHeader(
                    liked: true,
                    title: 'Liked songs',
                    songs: songs,
                    horizontal: box.maxWidth >= 570,
                    onPlay: songs.isEmpty
                        ? null
                        : () => controller.playLikedSongs(),
                    onShuffle: songs.isEmpty
                        ? null
                        : () => controller.playLikedSongs(shuffle: true),
                    filter: _filter,
                    showFilter: _showFilter,
                    onFilterChanged: () => setState(() {}),
                    onToggleFilter: () => setState(() {
                      _showFilter = !_showFilter;
                      if (!_showFilter) _filter.clear();
                    }),
                  ),
                ),
              ),
              if (shown.isEmpty)
                SliverFillRemaining(
                  hasScrollBody: false,
                  child: songs.isEmpty
                      ? const PearEmptyState(
                          icon: Icons.favorite_border_rounded,
                          title: 'No liked songs yet',
                          message: 'Tap the heart on any song to keep it here.',
                        )
                      : const PearEmptyState(
                          icon: Icons.search_off_rounded,
                          title: 'No matching songs',
                          message: 'Try another title or artist.',
                        ),
                )
              else
                SliverPadding(
                  padding: EdgeInsets.fromLTRB(inset - 16, 0, inset - 16, 16),
                  sliver: SliverFixedExtentList.builder(
                    itemExtent: PearRow.extent,
                    itemCount: shown.length,
                    itemBuilder: (context, i) => SongTile(
                      key: ValueKey(shown[i].id),
                      useRecordPrint: true,
                      song: shown[i],
                      queue: songs,
                      sourceId: 'favorites',
                      sourceTitle: 'Liked songs',
                      isCurrent: shown[i].id == currentId,
                    ),
                  ),
                ),
            ],
          );
        },
      ),
    );
  }
}
