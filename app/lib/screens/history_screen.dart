import '../theme/glass.dart';
import '../widgets/pear_sheet.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../controllers/app_controller.dart';
import '../models/song.dart';
import '../theme/tokens.dart';
import '../widgets/pear_empty_state.dart';
import '../widgets/song_tile.dart';
import '../widgets/tactile_button.dart';
import 'home_shell.dart';

/// Short "when was this played" label for the History meta line: "just now",
/// "12 min ago", "3 h ago", "yesterday", "4 days ago", then a short date.
@visibleForTesting
String? playedAgo(DateTime? time, DateTime now) {
  if (time == null) return null;
  final diff = now.difference(time);
  if (diff.inMinutes < 1) return 'just now';
  if (diff.inMinutes < 60) return '${diff.inMinutes} min ago';
  if (diff.inHours < 24) return '${diff.inHours} h ago';
  // Past a day, count calendar days: a song played late on Monday was not
  // played "yesterday" early on Wednesday, however few hours ago that was.
  final local = time.toLocal();
  final today = now.toLocal();
  final days =
      (DateTime(today.year, today.month, today.day)
                  .difference(DateTime(local.year, local.month, local.day))
                  .inHours /
              24)
          .round();
  if (days <= 1) return 'yesterday';
  if (days < 7) return '$days days ago';
  return _shortDate(local, now);
}

const _months = [
  'Jan',
  'Feb',
  'Mar',
  'Apr',
  'May',
  'Jun',
  'Jul',
  'Aug',
  'Sep',
  'Oct',
  'Nov',
  'Dec',
];

/// "21 Sep", with the year only when it is not this year.
String _shortDate(DateTime local, DateTime now) {
  final date = '${local.day} ${_months[local.month - 1]}';
  return local.year == now.year ? date : '$date ${local.year}';
}

/// Date header over a group of plays: Today, Yesterday,
/// then the date, by calendar day.
@visibleForTesting
String historyDayLabel(DateTime time, DateTime now) {
  final local = time.toLocal();
  final days =
      (DateUtils.dateOnly(
                now.toLocal(),
              ).difference(DateUtils.dateOnly(local)).inHours /
              24)
          .round();
  if (days <= 0) return 'Today';
  if (days == 1) return 'Yesterday';
  return _shortDate(local, now.toLocal());
}

/// History tab: every song that started playing, newest first, local files and
/// online streams mixed together in one list.
///
class HistoryScreen extends StatelessWidget {
  const HistoryScreen({super.key});

  Future<void> _confirmClear(
    BuildContext context,
    AppController controller,
  ) async {
    final ok = await confirmLibraryChange(context, Notice.history);
    if (ok == true) {
      TactileFeedback.selection();
      await controller.clearHistory();
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = context.watch<AppController>();
    final songs = controller.historySongs;
    final currentSongId = controller.player.currentSong?.id;
    // Song id -> last play time, so each row can say when it was played.
    final playedAt = <String, DateTime>{
      for (final entry in controller.history?.entries ?? const [])
        entry.songId: entry.playedAt,
    };
    final now = DateTime.now();

    return _GroupedHistory(
      songs: songs,
      playedAt: playedAt,
      currentSongId: currentSongId,
      now: now,
      onClear: () => _confirmClear(context, controller),
    );
  }
}

class _GroupedHistory extends StatefulWidget {
  final List<Song> songs;
  final Map<String, DateTime> playedAt;
  final String? currentSongId;
  final DateTime now;
  final VoidCallback onClear;

  const _GroupedHistory({
    required this.songs,
    required this.playedAt,
    required this.currentSongId,
    required this.now,
    required this.onClear,
  });

  @override
  State<_GroupedHistory> createState() => _GroupedHistoryState();
}

class _GroupedHistoryState extends State<_GroupedHistory> {
  final _search = TextEditingController();
  final _scroll = ScrollController();

  @override
  void dispose() {
    _search.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _filter() {
    if (_scroll.hasClients) _scroll.jumpTo(0);
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final localizations = MaterialLocalizations.of(context);
    final use24h = MediaQuery.alwaysUse24HourFormatOf(context);
    final query = _search.text.trim().toLowerCase();
    final songs = query.isEmpty
        ? widget.songs
        : widget.songs
              .where(
                (song) =>
                    song.lowerTitle.contains(query) ||
                    song.lowerArtist.contains(query),
              )
              .toList();

    // Flatten the groups so only visible rows and headers need widgets.
    final items = <Object>[];
    final groups = <String, List<Song>>{};
    for (final song in songs) {
      final time = widget.playedAt[song.id];
      final day = time == null ? 'Earlier' : historyDayLabel(time, widget.now);
      groups
          .putIfAbsent(day, () {
            items.add(day);
            return [];
          })
          .add(song);
      items.add(song);
    }
    final search = TextField(
      controller: _search,
      onChanged: (_) => _filter(),
      textInputAction: TextInputAction.search,
      decoration: InputDecoration(
        hintText: 'Search history',
        fillColor: PearSection.history.panel,
        prefixIcon: const Icon(Icons.search_rounded),
        suffixIcon: _search.text.isEmpty
            ? null
            : IconButton(
                tooltip: 'Clear search',
                icon: const Icon(Icons.close_rounded),
                onPressed: () {
                  _search.clear();
                  _filter();
                },
              ),
      ),
    );
    return Scaffold(
      body: SafeArea(
        bottom: false,
        child: LayoutBuilder(
          builder: (context, constraints) {
            final inline = constraints.maxWidth >= 530;
            final inset = constraints.maxWidth >= 900 ? 28.0 : 16.0;
            return CustomScrollView(
              controller: _scroll,
              keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
              slivers: [
                SliverToBoxAdapter(
                  child: Padding(
                    padding: EdgeInsets.fromLTRB(
                      inset,
                      pearShortScreen(context) ? 4 : 10,
                      inset,
                      4,
                    ),
                    child: Column(
                      children: [
                        Row(
                          children: [
                            Text(
                              'HISTORY',
                              style: theme.textTheme.titleLarge?.copyWith(
                                fontSize: 20,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            const SizedBox(width: 16),
                            if (inline && widget.songs.isNotEmpty)
                              Expanded(child: search)
                            else
                              const Spacer(),
                            if (widget.songs.isNotEmpty)
                              TactileIconButton(
                                icon: const Icon(Icons.delete_sweep_outlined),
                                tooltip: 'Clear history',
                                onPressed: widget.onClear,
                              ),
                          ],
                        ),
                        if (!inline && widget.songs.isNotEmpty) search,
                      ],
                    ),
                  ),
                ),
                if (widget.songs.isEmpty)
                  SliverFillRemaining(
                    hasScrollBody: false,
                    child: PearEmptyState(
                      icon: Icons.history_rounded,
                      title: 'Nothing played yet',
                      message: 'Songs you play show up here, newest first.',
                      actionLabel: 'Go to Library',
                      onAction: () => HomeShell.requestTab(0),
                    ),
                  )
                else if (songs.isEmpty)
                  const SliverToBoxAdapter(
                    child: Padding(
                      padding: EdgeInsets.all(32),
                      child: Center(child: Text('No matching songs')),
                    ),
                  )
                else
                  SliverPadding(
                    padding: EdgeInsets.fromLTRB(inset - 8, 0, inset - 8, 16),
                    sliver: SliverList.builder(
                      itemCount: items.length,
                      itemBuilder: (context, i) {
                        final item = items[i];
                        if (item is String) {
                          final group = groups[item]!;
                          final label = item;
                          return Padding(
                            padding: const EdgeInsets.fromLTRB(8, 10, 8, 0),
                            child: Row(
                              children: [
                                Text(
                                  label,
                                  style: theme.textTheme.titleMedium?.copyWith(
                                    fontWeight: FontWeight.w700,
                                    fontSize: 19,
                                  ),
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: Text(
                                    '${group.length} ${group.length == 1 ? "song" : "songs"}',
                                    style: theme.textTheme.bodySmall?.copyWith(
                                      color: colors.onSurfaceVariant,
                                    ),
                                  ),
                                ),
                                IconButton(
                                  tooltip: 'Play $label',
                                  icon: const Icon(Icons.play_arrow_rounded),
                                  color: colors.primary,
                                  onPressed: () =>
                                      context.read<AppController>().playSong(
                                        group.first,
                                        queue: group,
                                        sourceId: 'history',
                                        sourceTitle: 'History · $label',
                                      ),
                                ),
                              ],
                            ),
                          );
                        }
                        final song = item as Song;
                        final time = widget.playedAt[song.id];
                        final first = items[i - 1] is String;
                        final last =
                            i + 1 == items.length || items[i + 1] is String;
                        const radius = Radius.circular(18);
                        return Container(
                          key: ValueKey(song.id),
                          height: PearRow.extent,
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.vertical(
                              top: first ? radius : Radius.zero,
                              bottom: last ? radius : Radius.zero,
                            ),
                            color:
                                (time != null &&
                                            DateUtils.isSameDay(
                                              time.toLocal(),
                                              widget.now,
                                            )
                                        ? PearSection.history.highlight
                                        : PearSection.history.panel)
                                    .withValues(alpha: .78),
                          ),
                          child: SongTile(
                            song: song,
                            queue: songs,
                            sourceId: 'history',
                            sourceTitle: 'History',
                            useRecordPrint: true,
                            isCurrent: widget.currentSongId == song.id,
                            playedTime: time == null
                                ? null
                                : localizations.formatTimeOfDay(
                                    TimeOfDay.fromDateTime(time.toLocal()),
                                    alwaysUse24HourFormat: use24h,
                                  ),
                          ),
                        );
                      },
                    ),
                  ),
              ],
            );
          },
        ),
      ),
    );
  }
}
