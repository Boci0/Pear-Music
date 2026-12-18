import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../controllers/app_controller.dart';
import '../models/playlist.dart';
import '../screens/playlists_screen.dart';
import '../theme/glass.dart';
import 'tactile_button.dart';

/// The wide shell's left rail: the Pear mark,
/// a search field (Ctrl+K), the sections, your playlists, and Settings at the
/// foot. [compact] shrinks it to a column of icons (Theater mode).
///
/// Indexes are the shell's screen indexes: 5 Home, 2 Explore, 0 Library,
/// 3 History, 1 Playlists, 4 Settings.
class WideRail extends StatefulWidget {
  const WideRail({
    super.key,
    required this.selectedIndex,
    required this.onDestinationSelected,
    required this.onOpenPlaylist,
    required this.onOpenLiked,
    required this.onSearch,
    required this.searchFocus,
    this.compact = false,
    this.openPlaylist,
  });

  final int selectedIndex;
  final ValueChanged<int> onDestinationSelected;
  final ValueChanged<Playlist> onOpenPlaylist;
  final VoidCallback onOpenLiked;

  /// Called with the query when the search field is submitted.
  final ValueChanged<String> onSearch;

  /// Owned by the shell, which focuses it on Ctrl+K.
  final FocusNode searchFocus;
  final bool compact;

  /// The playlist open in the Playlists tab ([liked] for Liked songs), lit
  /// in the list while that tab shows it.
  final String? openPlaylist;

  static const String liked = 'liked';

  static const double width = 248;
  static const double compactWidth = 72;

  static const List<({int index, String label, IconData icon})> sections = [
    (index: 5, label: 'Home', icon: Icons.home_outlined),
    (index: 2, label: 'Explore', icon: Icons.explore_outlined),
    (index: 0, label: 'Library', icon: Icons.library_music_outlined),
    (index: 3, label: 'History', icon: Icons.history_outlined),
  ];

  @override
  State<WideRail> createState() => _WideRailState();
}

class _WideRailState extends State<WideRail> {
  final _search = TextEditingController();

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  void _submit(String query) {
    final q = query.trim();
    if (q.isEmpty) return;
    widget.onSearch(q);
    _search.clear();
    widget.searchFocus.unfocus();
  }

  @override
  Widget build(BuildContext context) {
    final compact = widget.compact;
    // A Material, not a coloured box: the rows' hover and press ink paints
    // on it, where a box would cover it.
    return Material(
      key: const ValueKey('wide_rail'),
      color: PearGlassTokens.rail,
      shape: const Border(right: BorderSide(color: PearGlassTokens.cardRim)),
      child: SizedBox(
        width: compact ? WideRail.compactWidth : WideRail.width,
        child: compact ? _buildCompact() : _buildFull(context),
      ),
    );
  }

  Widget _buildCompact() {
    return Column(
      children: [
        const SizedBox(height: 16),
        for (final s in WideRail.sections)
          _icon(s.icon, s.label, s.index),
        _icon(Icons.queue_music_outlined, 'Playlists', 1),
        const Spacer(),
        _icon(Icons.settings_outlined, 'Settings', 4),
        const SizedBox(height: 12),
      ],
    );
  }

  Widget _icon(IconData icon, String label, int index) {
    final selected = widget.selectedIndex == index;
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 200),
        curve: Curves.easeOut,
        decoration: PearGlassTokens.navPill(
          selected ? PearGlassTokens.navTint(scheme) : Colors.transparent,
        ),
        child: TactileIconButton(
          tooltip: label,
          icon: Icon(
            icon,
            color: selected
                ? scheme.primary
                : Colors.white.withValues(alpha: 0.6),
          ),
          onPressed: () => widget.onDestinationSelected(index),
        ),
      ),
    );
  }

  Widget _buildFull(BuildContext context) {
    final controller = context.watch<AppController>();
    final accent = Theme.of(context).colorScheme.primary;
    final muted = Colors.white.withValues(alpha: 0.47);
    final openList = widget.selectedIndex == 1 ? widget.openPlaylist : null;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.only(left: 8, bottom: 20),
            child: Row(
              children: [
                Image.asset('assets/pear_logo.png', width: 32, height: 32, cacheWidth: 80),
                const SizedBox(width: 10),
                const Text(
                  'PEAR',
                  style: TextStyle(
                    fontSize: 19,
                    fontWeight: FontWeight.w800,
                    letterSpacing: 2,
                  ),
                ),
              ],
            ),
          ),
          SizedBox(
            height: 40,
            child: TextField(
              key: const ValueKey('rail_search'),
              controller: _search,
              focusNode: widget.searchFocus,
              onSubmitted: _submit,
              textInputAction: TextInputAction.search,
              style: const TextStyle(fontSize: 13),
              decoration: InputDecoration(
                hintText: 'Search',
                hintStyle: TextStyle(fontSize: 13, color: muted),
                prefixIcon: Icon(Icons.search_rounded, size: 16, color: muted),
                suffixIcon: Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: Center(
                    widthFactor: 1,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 5,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: PearGlassTokens.raised,
                        borderRadius: BorderRadius.circular(4),
                        border: Border.all(
                          color: PearGlassTokens.hairlineTint.withValues(
                            alpha: 0.08,
                          ),
                        ),
                      ),
                      child: Text(
                        'Ctrl K',
                        style: TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w500,
                          color: Colors.white.withValues(alpha: 0.50),
                        ),
                      ),
                    ),
                  ),
                ),
                filled: true,
                fillColor: PearGlassTokens.field,
                contentPadding: EdgeInsets.zero,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: BorderSide(
                    color: PearGlassTokens.hairlineTint.withValues(
                      alpha: PearGlassTokens.edge,
                    ),
                  ),
                ),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: BorderSide(
                    color: PearGlassTokens.hairlineTint.withValues(
                      alpha: PearGlassTokens.edge,
                    ),
                  ),
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: BorderSide(color: accent.withValues(alpha: 0.55)),
                ),
              ),
            ),
          ),
          const SizedBox(height: 16),
          for (final s in WideRail.sections)
            _RailRow(
              label: s.label,
              icon: s.icon,
              selected: widget.selectedIndex == s.index,
              onTap: () => widget.onDestinationSelected(s.index),
            ),
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: Divider(
              height: 1,
              color: Colors.white.withValues(alpha: 0.06),
            ),
          ),
          _RailRow(
            label: 'Playlists',
            icon: Icons.queue_music_outlined,
            selected: widget.selectedIndex == 1 && openList == null,
            onTap: () => widget.onDestinationSelected(1),
          ),
          const SizedBox(height: 4),
          Expanded(
            child: ListView(
              padding: EdgeInsets.zero,
              children: [
                _PlaylistRow(
                  key: const ValueKey('rail_liked'),
                  name: 'Liked songs',
                  thumb: Container(
                    key: const ValueKey('rail_liked_thumb'),
                    width: 22,
                    height: 22,
                    decoration: BoxDecoration(
                      color: accent,
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Icon(
                      Icons.favorite_rounded,
                      size: 13,
                      // Dark on a light accent, white on a dark one.
                      color: accent.computeLuminance() > 0.35
                          ? PearGlassTokens.rail
                          : Colors.white,
                    ),
                  ),
                  selected: openList == WideRail.liked,
                  onTap: widget.onOpenLiked,
                ),
                for (final p in controller.playlists)
                  _PlaylistRow(
                    key: ValueKey('rail_playlist_${p.id}'),
                    name: p.name,
                    thumb: PlaylistArtwork(
                      firstSong: PlaylistArtwork.firstSongOf(controller, p),
                      size: 22,
                      radius: 6,
                    ),
                    selected: openList == p.id,
                    onTap: () => widget.onOpenPlaylist(p),
                  ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.only(top: 8, bottom: 8),
            child: Divider(
              height: 1,
              color: Colors.white.withValues(alpha: 0.06),
            ),
          ),
          _RailRow(
            label: 'Settings',
            icon: Icons.settings_outlined,
            selected: widget.selectedIndex == 4,
            onTap: () => widget.onDestinationSelected(4),
          ),
        ],
      ),
    );
  }
}

/// A section link: icon and name. The selected one sits in an
/// accent-tinted pill with accent text; the pill fades, it never moves.
class _RailRow extends StatelessWidget {
  const _RailRow({
    required this.label,
    required this.icon,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final IconData icon;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Semantics(
      selected: selected,
      button: true,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 1),
        child: InkWell(
          mouseCursor: WidgetStateMouseCursor.clickable,
          onTap: () {
            TactileFeedback.click();
            onTap();
          },
          customBorder: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
          hoverColor: _railHover,
          highlightColor: _railPress,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 180),
            curve: Curves.easeOut,
            height: 40,
            decoration: BoxDecoration(
              color: selected
                  ? scheme.primary.withValues(alpha: 0.12)
                  : Colors.transparent,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Row(
              children: [
                AnimatedContainer(
                  duration: const Duration(milliseconds: 180),
                  width: 2.5,
                  height: selected ? 16 : 0,
                  decoration: BoxDecoration(
                    color: selected ? scheme.primary : Colors.transparent,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
                const SizedBox(width: 9.5),
                Icon(
                  icon,
                  size: 20,
                  color: selected
                      ? scheme.primary
                      : Colors.white.withValues(alpha: 0.56),
                ),
                const SizedBox(width: 11),
                Expanded(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight:
                          selected ? FontWeight.w600 : FontWeight.w500,
                      color: selected
                          ? scheme.primary
                          : Colors.white.withValues(alpha: 0.84),
                    ),
                  ),
                ),
                const SizedBox(width: 10),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Hover and press fills shared by every rail row.
final Color _railHover = Colors.white.withValues(alpha: 0.07);
final Color _railPress = Colors.white.withValues(alpha: 0.12);

/// A playlist link: thumbnail and name. The open one gets the sections'
/// accent pill.
class _PlaylistRow extends StatelessWidget {
  const _PlaylistRow({
    super.key,
    required this.name,
    required this.thumb,
    required this.selected,
    required this.onTap,
  });

  final String name;
  final Widget thumb;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Semantics(
      selected: selected,
      button: true,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 1),
        child: InkWell(
          mouseCursor: WidgetStateMouseCursor.clickable,
          onTap: () {
            TactileFeedback.click();
            onTap();
          },
          customBorder: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
          hoverColor: _railHover,
          highlightColor: _railPress,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 180),
            curve: Curves.easeOut,
            height: 34,
            decoration: BoxDecoration(
              color: selected
                  ? scheme.primary.withValues(alpha: 0.12)
                  : Colors.transparent,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Row(
              children: [
                AnimatedContainer(
                  duration: const Duration(milliseconds: 180),
                  width: 2.5,
                  height: selected ? 14 : 0,
                  decoration: BoxDecoration(
                    color: selected ? scheme.primary : Colors.transparent,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
                const SizedBox(width: 8.5),
                thumb,
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                      color: selected
                          ? scheme.primary
                          : Colors.white.withValues(alpha: 0.78),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
