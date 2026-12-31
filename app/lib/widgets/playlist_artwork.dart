import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import '../controllers/app_controller.dart';
import '../models/playlist.dart';
import '../models/song.dart';
import '../services/artwork_palette.dart';
import '../theme/glass.dart';
import 'pear_network_artwork.dart';
import 'record_print.dart';

/// Keep the same recognisable cover when opening the playlist. Only the
/// first four available tracks are needed, even for a very long playlist.
class PlaylistCover extends StatelessWidget {
  const PlaylistCover({super.key, required this.songs, required this.size});
  final List<Song> songs;
  final double size;
  @override
  Widget build(BuildContext context) {
    final radius = size < 80 ? 10.0 : 16.0;
    if (songs.length < 4) {
      return PlaylistArtwork(
        firstSong: songs.firstOrNull,
        size: size,
        radius: radius,
      );
    }
    final side = size / 2;
    return ClipRRect(
      borderRadius: BorderRadius.circular(radius),
      child: SizedBox.square(
        dimension: size,
        child: Column(
          children: [
            for (final start in [0, 2])
              Row(
                children: [
                  for (final song in songs.skip(start).take(2))
                    PlaylistArtwork(firstSong: song, size: side, radius: 0),
                ],
              ),
          ],
        ),
      ),
    );
  }
}

/// A playlist's thumbnail: its first song's cover, or the playlist icon
/// when it has none. Shared by the Playlists list and the wide rail.
class PlaylistArtwork extends StatelessWidget {
  final Song? firstSong;
  final bool isActive;
  final double size;

  /// Corner radius; null is the list's rounded 10.
  final double? radius;

  const PlaylistArtwork({
    super.key,
    required this.firstSong,
    this.isActive = false,
    this.size = 46,
    this.radius,
  });

  /// The playlist's first song still in the library, for its cover.
  static Song? firstSongOf(AppController controller, Playlist playlist) {
    for (final id in playlist.songIds) {
      final s = controller.findSongById(id);
      if (s != null) return s;
    }
    return null;
  }

  BorderRadius get _corners =>
      BorderRadius.circular(radius ?? PearGlassTokens.r(10));

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    Widget content;
    if (firstSong == null) {
      content = Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          borderRadius: _corners,
          color: scheme.surfaceContainerHighest.withValues(alpha: 0.6),
        ),
        child: Icon(
          Icons.queue_music_rounded,
          color: scheme.onSurfaceVariant.withValues(alpha: 0.6),
          size: size * 0.48,
        ),
      );
    } else {
      final song = firstSong!;
      final bytes =
          ArtworkPalette.cachedBytes(song) ??
          (song.artwork != null &&
                  song.artwork!.isNotEmpty &&
                  !song.artwork!.startsWith('http') &&
                  song.artwork!.length < 65536
              ? ArtworkPalette.bytes(song)
              : null);
      final isNetwork =
          song.artwork != null && song.artwork!.startsWith('http');
      if (isNetwork) {
        content = ClipRRect(
          borderRadius: _corners,
          child: PearNetworkArtwork(
            key: ValueKey('pl_net_${song.id}'),
            url: song.artwork,
            videoId: song.id,
            width: size,
            height: size,
            cacheWidth: (size * 2).round(),
            placeholder: _fallback(),
          ),
        );
      } else if (bytes != null && bytes.isNotEmpty) {
        content = ClipRRect(
          borderRadius: _corners,
          child: Image.memory(
            bytes,
            key: ValueKey('pl_mem_${song.id}'),
            width: size,
            height: size,
            cacheWidth: (size * 2).round(),
            fit: BoxFit.cover,
            gaplessPlayback: true,
            errorBuilder: (_, _, _) => _fallback(),
          ),
        );
      } else {
        content = FutureBuilder<Uint8List?>(
          key: ValueKey('pl_async_${song.id}'),
          initialData: bytes,
          future: ArtworkPalette.bytesAsync(song),
          builder: (context, snap) {
            final b = snap.data ?? bytes;
            if (b != null && b.isNotEmpty) {
              return ClipRRect(
                borderRadius: _corners,
                child: Image.memory(
                  b,
                  key: ValueKey('pl_mem_${song.id}'),
                  width: size,
                  height: size,
                  cacheWidth: (size * 2).round(),
                  fit: BoxFit.cover,
                  gaplessPlayback: true,
                  errorBuilder: (_, _, _) => _fallback(),
                ),
              );
            }
            return _fallback();
          },
        );
      }
    }

    if (!isActive) return content;
    return Container(
      width: size,
      height: size,
      foregroundDecoration: BoxDecoration(
        borderRadius: _corners,
        border: Border.all(
          color: scheme.primary.withValues(alpha: 0.65),
          width: 1.5,
        ),
      ),
      child: content,
    );
  }

  Widget _fallback() =>
      RecordPrint(firstSong!.id, size: size, radius: radius ?? 10);
}
