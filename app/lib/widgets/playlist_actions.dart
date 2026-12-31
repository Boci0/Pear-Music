import 'package:flutter/material.dart';

import '../controllers/app_controller.dart';
import '../models/playlist.dart';
import '../models/song.dart';
import 'action_panel.dart';
import 'player/playback_tool.dart';
import 'playlist_artwork.dart';
import 'playlist_dialogs.dart';

const playlistLilac = Color(0xffcebaff);

Future<void> showAddToPlaylistSheet(
  BuildContext context,
  AppController controller,
  Song song,
) async {
  await addSongsToPlaylist(context, controller, [song]);
}

/// Returns false on dismissal so Library selection survives a cancelled pick.
Future<bool> addSongsToPlaylist(
  BuildContext context,
  AppController controller,
  List<Song> songs,
) async {
  if (songs.isEmpty) return false;
  final messenger = ScaffoldMessenger.of(context);
  final pick = await showActionPanel<({Playlist? playlist, String? name})>(
    context,
    width: 660,
    builder: (desktop) => _Picker(controller, songs, desktop),
  );
  if (pick == null) return false;
  final playlist = pick.playlist ?? await controller.createPlaylist(pick.name!);
  var added = 0;
  for (final song in songs) {
    // The controller also registers online tracks so they can be resolved later.
    if (await controller.addSongToPlaylist(playlist.id, song.id, song: song)) {
      added++;
    }
  }
  if (messenger.mounted) {
    final skipped = songs.length - added;
    final message = songs.length == 1
        ? added == 0
              ? 'Already in "${playlist.name}"'
              : 'Added "${songs.first.titleOnly}" to "${playlist.name}"'
        : added == 0
        ? 'All ${songs.length} songs are already in ${playlist.name}'
        : 'Added $added ${added == 1 ? "song" : "songs"} to ${playlist.name}${skipped > 0 ? " ($skipped already there)" : ""}';
    messenger.showSnackBar(SnackBar(content: Text(message)));
  }
  return true;
}

class _Picker extends StatefulWidget {
  const _Picker(this.controller, this.songs, this.desktop);
  final AppController controller;
  final List<Song> songs;
  final bool desktop;
  @override
  State<_Picker> createState() => _PickerState();
}

class _PickerState extends State<_Picker> {
  final search = TextEditingController();
  late final ids = widget.songs.map((s) => s.id).toSet();

  @override
  void dispose() {
    search.dispose();
    super.dispose();
  }

  Future<void> create() async {
    final name = await askPlaylistName(
      context,
      suggestion: search.text.trim(),
      songs: widget.songs,
    );
    if (mounted && name != null && name.isNotEmpty) {
      Navigator.pop(context, (playlist: null, name: name));
    }
  }

  Widget destination(Playlist playlist) {
    final count = playlist.songIds.length;
    final present = playlist.songIds.where(ids.contains).length;
    final full = present == ids.length;
    final covers = playlist.songIds
        .map(widget.controller.findSongById)
        .whereType<Song>()
        .take(4)
        .toList();
    return InkWell(
      key: ValueKey('playlist_target_${playlist.id}'),
      borderRadius: BorderRadius.circular(10),
      hoverColor: playlistLilac.withValues(alpha: .11),
      focusColor: playlistLilac.withValues(alpha: .16),
      onTap: () => Navigator.pop(context, (playlist: playlist, name: null)),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
        child: Row(
          children: [
            PlaylistCover(songs: covers, size: 48),
            const SizedBox(width: 13),
            Expanded(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    playlist.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 16,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    !full && present > 0
                        ? '$present of ${ids.length} already added'
                        : '$count ${count == 1 ? "song" : "songs"}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: full ? playlistLilac : Colors.white60,
                      fontSize: 13,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 6),
            Icon(
              full ? Icons.check_rounded : Icons.add_rounded,
              semanticLabel: full ? 'Already added' : 'Add',
              color: full ? playlistLilac : Colors.white54,
              size: 21,
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final all = widget.controller.playlists;
    final query = search.text.trim().toLowerCase();
    final results = all
        .where((p) => p.name.toLowerCase().contains(query))
        .toList();
    final songs = widget.songs;
    final bottom = MediaQuery.viewInsetsOf(context).bottom;
    return Padding(
      padding: EdgeInsets.only(bottom: bottom),
      child: Material(
        key: const ValueKey('playlist_picker'),
        clipBehavior: Clip.antiAlias,
        color: const Color(0xff12121c),
        borderRadius: BorderRadius.vertical(
          top: const Radius.circular(22),
          bottom: Radius.circular(widget.desktop ? 22 : 0),
        ),
        child: SafeArea(
          top: false,
          child: LayoutBuilder(
            builder: (context, box) {
              final wide = box.maxWidth >= 580;
              final inset = wide ? 24.0 : 16.0;
              final columns = wide ? 2 : 1;
              return ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: MediaQuery.sizeOf(context).height * .82,
                ),
                child: CustomScrollView(
                  shrinkWrap: true,
                  primary: false,
                  slivers: [
                    SliverToBoxAdapter(
                      child: Stack(
                        children: [
                          Positioned.fill(
                            child: ToolDots(widget.controller.player),
                          ),
                          Padding(
                            padding: EdgeInsets.fromLTRB(
                              inset + 6,
                              18,
                              inset + 38,
                              14,
                            ),
                            child: Row(
                              children: [
                                PlaylistCover(songs: songs, size: 54),
                                const SizedBox(width: 14),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      const Text(
                                        'Add to playlist',
                                        style: TextStyle(
                                          color: Colors.white,
                                          fontSize: 22,
                                          fontWeight: FontWeight.w700,
                                          letterSpacing: -.6,
                                        ),
                                      ),
                                      const SizedBox(height: 4),
                                      Text(
                                        songs.length == 1
                                            ? [
                                                songs.first.titleOnly,
                                                if (songs
                                                        .first
                                                        .artist
                                                        ?.isNotEmpty ??
                                                    false)
                                                  songs.first.artist!,
                                              ].join(' · ')
                                            : '${songs.length} songs selected',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(
                                          color: playlistLilac,
                                          fontSize: 14,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const Positioned(
                            top: 10,
                            right: 8,
                            child: ToolClose(),
                          ),
                        ],
                      ),
                    ),
                    SliverPadding(
                      padding: EdgeInsets.symmetric(horizontal: inset),
                      sliver: SliverToBoxAdapter(
                        child: Row(
                          children: [
                            if (all.isNotEmpty)
                              Expanded(
                                child: TextField(
                                  key: const ValueKey('playlist_search'),
                                  controller: search,
                                  onChanged: (_) => setState(() {}),
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 15,
                                  ),
                                  decoration: InputDecoration(
                                    filled: false,
                                    border: InputBorder.none,
                                    enabledBorder: InputBorder.none,
                                    focusedBorder: InputBorder.none,
                                    hintText: 'Find playlist',
                                    hintStyle: const TextStyle(
                                      color: Colors.white60,
                                    ),
                                    prefixIcon: const Icon(
                                      Icons.search_rounded,
                                      color: Colors.white60,
                                      size: 22,
                                    ),
                                    prefixIconConstraints:
                                        const BoxConstraints(minWidth: 36),
                                    suffixIcon: search.text.isEmpty
                                        ? null
                                        : IconButton(
                                            tooltip: 'Clear search',
                                            onPressed: () =>
                                                setState(search.clear),
                                            icon: const Icon(
                                              Icons.close_rounded,
                                              size: 18,
                                              color: Colors.white70,
                                            ),
                                          ),
                                  ),
                                  onSubmitted: (_) {
                                    if (results.length == 1) {
                                      Navigator.pop(context, (
                                        playlist: results.single,
                                        name: null,
                                      ));
                                    }
                                  },
                                ),
                              ),
                            TextButton.icon(
                              key: const ValueKey('picker_create'),
                              onPressed: create,
                              icon: const Icon(Icons.add_rounded, size: 20),
                              label: const Text('New playlist'),
                            ),
                          ],
                        ),
                      ),
                    ),
                    if (results.isEmpty)
                      SliverToBoxAdapter(
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(24, 18, 24, 34),
                          child: Text(
                            all.isEmpty
                                ? 'Create your first playlist to add these tracks.'
                                : 'No matching playlists',
                            style: const TextStyle(color: Colors.white70),
                          ),
                        ),
                      )
                    else
                      SliverPadding(
                        padding: EdgeInsets.fromLTRB(inset, 4, inset, 18),
                        sliver: SliverGrid(
                          gridDelegate:
                              SliverGridDelegateWithFixedCrossAxisCount(
                                crossAxisCount: columns,
                                crossAxisSpacing: 22,
                                mainAxisExtent:
                                    72 +
                                    (MediaQuery.textScalerOf(
                                              context,
                                            ).scale(30) -
                                            30)
                                        .clamp(0, 100),
                              ),
                          delegate: SliverChildBuilderDelegate(
                            (_, index) => destination(results[index]),
                            childCount: results.length,
                          ),
                        ),
                      ),
                  ],
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}
