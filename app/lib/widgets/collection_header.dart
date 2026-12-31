import 'package:flutter/material.dart';
import '../models/song.dart';
import '../theme/glass.dart';
import 'playlist_artwork.dart';

/// "12 songs · 1 hr 4 min"; the length is left off while no song has one.
String playlistSummary(List<Song> songs) {
  final count = '${songs.length} song${songs.length == 1 ? '' : 's'}';
  final total = Duration(
    milliseconds: songs.fold<int>(0, (t, s) => t + (s.durationMs ?? 0)),
  );
  final h = total.inHours;
  final m = total.inMinutes % 60;
  final length = [if (h > 0) '$h hr', if (m > 0) '$m min'].join(' ');
  return length.isEmpty ? count : '$count · $length';
}

class CollectionHeader extends StatelessWidget {
  const CollectionHeader({
    super.key,
    required this.title,
    required this.songs,
    required this.horizontal,
    required this.onPlay,
    required this.onShuffle,
    this.menu,
    this.liked = false,
    required this.filter,
    required this.showFilter,
    required this.onFilterChanged,
    required this.onToggleFilter,
  });

  final String title;
  final List<Song> songs;
  final bool horizontal;
  final VoidCallback? onPlay;
  final VoidCallback? onShuffle;
  final Widget? menu;
  final bool liked;
  final TextEditingController filter;
  final bool showFilter;
  final VoidCallback onFilterChanged;
  final VoidCallback onToggleFilter;

  @override
  Widget build(BuildContext context) {
    final size = horizontal ? 200.0 : 132.0;
    final cover = DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(16),
        boxShadow: const [
          BoxShadow(
            color: Color(0x55000000),
            blurRadius: 20,
            offset: Offset(0, 8),
            spreadRadius: -5,
          ),
        ],
      ),
      child: liked
          ? ClipRRect(
              borderRadius: BorderRadius.circular(16),
              child: CustomPaint(
                size: Size.square(size),
                painter: const _LikedPrint(),
              ),
            )
          : PlaylistCover(songs: songs, size: size),
    );
    final buttons = Row(
      children: [
        Tooltip(
          message: horizontal ? 'Play collection' : 'Play',
          child: FilledButton.icon(
            onPressed: onPlay,
            style: FilledButton.styleFrom(
              minimumSize: const Size(104, 46),
              foregroundColor: PearGlassTokens.rail,
              backgroundColor: PearGlassTokens.brand,
            ),
            icon: const Icon(Icons.play_arrow_rounded, size: 25),
            label: const Text(
              'Play',
              style: TextStyle(fontWeight: FontWeight.w700),
            ),
          ),
        ),
        const SizedBox(width: 10),
        IconButton(
          tooltip: 'Shuffle',
          onPressed: onShuffle,
          icon: const Icon(Icons.shuffle_rounded),
        ),
        if (menu != null) ...[
          if (horizontal) const SizedBox(width: 4) else const Spacer(),
          menu!,
        ],
      ],
    );
    final info = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          title,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontWeight: FontWeight.w700,
            fontSize: horizontal ? 34 : 24,
            letterSpacing: -.8,
            height: 1.12,
          ),
        ),
        const SizedBox(height: 8),
        Text(
          playlistSummary(songs),
          style: const TextStyle(color: Colors.white70, fontSize: 14),
        ),
        if (horizontal) ...[const SizedBox(height: 22), buttons],
      ],
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: liked
                  ? const [
                      Color(0xff753556),
                      Color(0xff321f38),
                      Color(0xff201a2b),
                    ]
                  : const [
                      Color(0xff573e79),
                      Color(0xff34284b),
                      Color(0xff211d31),
                    ],
            ),
            borderRadius: BorderRadius.circular(20),
          ),
          padding: EdgeInsets.all(horizontal ? 20 : 12),
          child: Column(
            children: [
              Row(
                crossAxisAlignment: horizontal
                    ? CrossAxisAlignment.end
                    : CrossAxisAlignment.center,
                children: [
                  cover,
                  SizedBox(width: horizontal ? 22 : 14),
                  Expanded(child: info),
                ],
              ),
              if (!horizontal) ...[const SizedBox(height: 14), buttons],
            ],
          ),
        ),
        if (!horizontal) ...[
          const SizedBox(height: 10),
          Row(
            children: [
              const Expanded(
                child: Text(
                  'Songs',
                  style: TextStyle(fontSize: 19, fontWeight: FontWeight.w700),
                ),
              ),
              TextButton.icon(
                onPressed: onToggleFilter,
                icon: Icon(
                  showFilter ? Icons.close_rounded : Icons.search_rounded,
                  size: 19,
                ),
                label: Text(showFilter ? 'Close' : 'Filter'),
              ),
            ],
          ),
        ],
        if (horizontal || showFilter) ...[
          SizedBox(height: horizontal ? 16 : 6),
          TextField(
            key: ValueKey(liked ? 'liked_filter' : 'playlist_filter'),
            controller: filter,
            onChanged: (_) => onFilterChanged(),
            decoration: InputDecoration(
              isDense: true,
              filled: true,
              hintText: liked ? 'Filter liked songs' : 'Filter this playlist',
              fillColor: liked
                  ? const Color(0xff342333)
                  : PearSection.playlists.panel,
              prefixIcon: const Icon(Icons.search_rounded, size: 20),
              suffixIcon: filter.text.isEmpty
                  ? null
                  : IconButton(
                      tooltip: 'Clear filter',
                      icon: const Icon(Icons.close_rounded, size: 18),
                      onPressed: () {
                        filter.clear();
                        onFilterChanged();
                      },
                    ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: BorderSide.none,
              ),
            ),
          ),
        ],
      ],
    );
  }
}

class _LikedPrint extends CustomPainter {
  const _LikedPrint();

  @override
  void paint(Canvas canvas, Size size) {
    final bounds = Offset.zero & size;
    final paint = Paint()
      ..shader = const LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [Color(0xffffb68c), Color(0xffd34b79), Color(0xff512354)],
      ).createShader(bounds);
    canvas.drawRect(bounds, paint);
    paint.shader = null;
    final heart = Path()
      ..moveTo(0, .47)
      ..cubicTo(-.13, .32, -.5, .12, -.5, -.16)
      ..cubicTo(-.5, -.46, -.15, -.56, 0, -.32)
      ..cubicTo(.15, -.56, .5, -.46, .5, -.16)
      ..cubicTo(.5, .12, .13, .32, 0, .47)
      ..close();
    canvas.save();
    canvas.translate(size.width * .5, size.height * .53);
    canvas.rotate(-.16);
    for (final (i, color) in const [
      0xff7b2458,
      0xffa92c63,
      0xffe54773,
      0xffff786e,
      0xffffb381,
      0xffffecd3,
    ].indexed) {
      canvas.save();
      canvas.scale(size.width * (1.36 - i * .2));
      canvas.drawPath(heart, paint..color = Color(color));
      canvas.restore();
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_LikedPrint oldDelegate) => false;
}
