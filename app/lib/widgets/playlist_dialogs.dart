import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../controllers/app_controller.dart';
import '../models/playlist.dart';
import '../models/song.dart';
import 'player/playback_tool.dart';
import 'playlist_artwork.dart';

enum _Task {
  create('New playlist', 'Create', Color(0xff50ebbc)),
  rename('Rename playlist', 'Rename', Color(0xffcebaff)),
  delete('Delete playlist?', 'Delete', Color(0xffff948e));

  const _Task(this.title, this.label, this.accent);
  final String title, label;
  final Color accent;
}

Future<String?> askPlaylistName(
  BuildContext context, {
  String suggestion = '',
  List<Song> songs = const [],
}) => _prompt(context, _Task.create, suggestion, songs);

Future<bool> editPlaylist(
  BuildContext context,
  Playlist playlist, {
  required bool delete,
}) async {
  final controller = context.read<AppController>();
  final songs = playlist.songIds
      .map(controller.findSongById)
      .whereType<Song>()
      .take(4)
      .toList();
  final result = await _prompt(
    context,
    delete ? _Task.delete : _Task.rename,
    playlist.name,
    songs,
  );
  if (result == null) return false;
  if (delete) {
    await controller.deletePlaylist(playlist.id);
    return true;
  }
  if (result != playlist.name) {
    await controller.renamePlaylist(playlist.id, result);
  }
  return false;
}

Future<String?> _prompt(
  BuildContext context,
  _Task task,
  String name,
  List<Song> songs,
) {
  final controller = context.read<AppController>();
  final desktop = switch (Theme.of(context).platform) {
    TargetPlatform.windows ||
    TargetPlatform.macOS ||
    TargetPlatform.linux => true,
    _ => false,
  };
  return showDialog<String>(
    context: context,
    useRootNavigator: false,
    barrierColor: Colors.black.withValues(alpha: .62),
    builder: (context) => Dialog(
      alignment: desktop ? Alignment.center : Alignment.bottomCenter,
      constraints: BoxConstraints(maxWidth: desktop ? 528 : 500),
      insetPadding: desktop ? const EdgeInsets.all(16) : EdgeInsets.zero,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(
          top: Radius.circular(desktop ? 20 : 28),
          bottom: Radius.circular(desktop ? 20 : 0),
        ),
      ),
      clipBehavior: Clip.antiAlias,
      backgroundColor: const Color(0xff14131e),
      surfaceTintColor: Colors.transparent,
      child: _Prompt(task, name, songs, controller, desktop),
    ),
  );
}

class _Prompt extends StatefulWidget {
  const _Prompt(
    this.task,
    this.name,
    this.songs,
    this.controller,
    this.desktop,
  );
  final _Task task;
  final String name;
  final List<Song> songs;
  final AppController controller;
  final bool desktop;
  @override
  State<_Prompt> createState() => _PromptState();
}

class _PromptState extends State<_Prompt> {
  late final field = TextEditingController(
    text: widget.name,
  )..selection = TextSelection(baseOffset: 0, extentOffset: widget.name.length);

  @override
  void dispose() {
    field.dispose();
    super.dispose();
  }

  void submit() {
    final deleting = widget.task == _Task.delete;
    final value = field.text.trim();
    if (deleting || value.isNotEmpty) {
      Navigator.pop(context, deleting ? widget.name : value);
    }
  }

  @override
  Widget build(BuildContext context) {
    final task = widget.task;
    final deleting = task == _Task.delete;
    return LayoutBuilder(
      builder: (context, bounds) {
        final wide = widget.desktop && bounds.maxWidth >= 465;
        final compact = bounds.maxHeight < 350;
        final art = _Sleeve(
          widget.songs,
          task,
          wide
              ? 100
              : compact
              ? 54
              : 86,
        );
        final title = Semantics(
          header: true,
          child: Text(
            task.title,
            style: TextStyle(
              color: Colors.white,
              fontSize: wide ? 23 : 24,
              fontWeight: FontWeight.w700,
              letterSpacing: -.6,
            ),
          ),
        );
        final content = Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            title,
            SizedBox(height: deleting ? 10 : 6),
            if (deleting) ...[
              Text(
                widget.name,
                style: TextStyle(
                  color: task.accent,
                  fontSize: 18,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 6),
              const Text(
                'Your songs will stay in your library.',
                style: TextStyle(
                  color: Colors.white70,
                  fontSize: 15,
                  height: 1.35,
                ),
              ),
            ] else
              TextSelectionTheme(
                data: TextSelectionTheme.of(context).copyWith(
                  selectionColor: task.accent.withValues(alpha: .32),
                  selectionHandleColor: task.accent,
                ),
                child: TextFormField(
                  controller: field,
                  autofocus: true,
                  textCapitalization: TextCapitalization.sentences,
                  textInputAction: TextInputAction.done,
                  cursorColor: task.accent,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 19,
                    fontWeight: FontWeight.w500,
                  ),
                  decoration: InputDecoration(
                    hintText: 'Playlist name',
                    hintStyle: const TextStyle(color: Colors.white60),
                    filled: false,
                    contentPadding: const EdgeInsets.symmetric(vertical: 12),
                    enabledBorder: const UnderlineInputBorder(
                      borderSide: BorderSide(color: Colors.white38),
                    ),
                    focusedBorder: UnderlineInputBorder(
                      borderSide: BorderSide(color: task.accent, width: 1.5),
                    ),
                  ),
                  onFieldSubmitted: (_) => submit(),
                ),
              ),
          ],
        );
        return Stack(
          children: [
            Positioned.fill(
              child: ColoredBox(
                color: const Color(0xff14131e),
                child: ToolDots(widget.controller.player),
              ),
            ),
            SingleChildScrollView(
              primary: false,
              padding: EdgeInsets.all(compact ? 16 : 24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (wide)
                    Row(
                      children: [
                        art,
                        const SizedBox(width: 24),
                        Expanded(child: content),
                      ],
                    )
                  else ...[
                    if (bounds.maxHeight >= 270) ...[
                      art,
                      SizedBox(height: compact ? 10 : 20),
                    ],
                    content,
                  ],
                  SizedBox(height: compact ? 14 : 26),
                  OverflowBar(
                    alignment: MainAxisAlignment.end,
                    spacing: 12,
                    overflowSpacing: 6,
                    children: [
                      TextButton(
                        autofocus: deleting && widget.desktop,
                        style: TextButton.styleFrom(
                          foregroundColor: Colors.white70,
                          minimumSize: const Size(84, 48),
                        ),
                        onPressed: () => Navigator.pop(context),
                        child: const Text('Cancel'),
                      ),
                      ValueListenableBuilder<TextEditingValue>(
                        valueListenable: field,
                        builder: (context, value, _) => FilledButton(
                          style: FilledButton.styleFrom(
                            foregroundColor: const Color(0xff15131e),
                            backgroundColor: task.accent,
                            disabledForegroundColor: task.accent.withValues(
                              alpha: .75,
                            ),
                            disabledBackgroundColor: task.accent.withValues(
                              alpha: .12,
                            ),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(13),
                            ),
                            minimumSize: Size(wide ? 110 : 128, 48),
                          ),
                          onPressed: deleting || value.text.trim().isNotEmpty
                              ? submit
                              : null,
                          child: Text(task.label),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}

class _Sleeve extends StatelessWidget {
  const _Sleeve(this.songs, this.task, this.size);
  final List<Song> songs;
  final _Task task;
  final double size;
  @override
  Widget build(BuildContext context) => ExcludeSemantics(
    child: SizedBox(
      width: size * 1.5,
      height: size,
      child: Stack(
        children: [
          Positioned(
            right: 0,
            child: CustomPaint(
              size: Size.square(size),
              painter: _Vinyl(task.accent),
            ),
          ),
          if (songs.isNotEmpty || task != _Task.create)
            PlaylistCover(songs: songs, size: size)
          else
            Container(
              width: size,
              height: size,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(14),
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [
                    const Color(0xffbaffd2),
                    task.accent,
                    const Color(0xff158a90),
                  ],
                ),
              ),
              child: Icon(
                Icons.playlist_add_rounded,
                size: size * .61,
                color: const Color(0xff103a39),
              ),
            ),
        ],
      ),
    ),
  );
}

class _Vinyl extends CustomPainter {
  const _Vinyl(this.accent);
  final Color accent;
  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    final radius = size.width / 2;
    final paint = Paint()
      ..shader = const SweepGradient(
        colors: [
          Color(0xff090911),
          Color(0xff383545),
          Color(0xff090911),
          Color(0xff101018),
          Color(0xff090911),
          Color(0xff454257),
          Color(0xff090911),
          Color(0xff090911),
        ],
      ).createShader(Offset.zero & size);
    canvas.drawCircle(center, radius, paint);
    paint
      ..shader = null
      ..style = PaintingStyle.stroke
      ..strokeWidth = .6
      ..color = Colors.white12;
    for (var i = 5; i < 12; i++) {
      canvas.drawCircle(center, radius * i / 12, paint);
    }
    paint
      ..style = PaintingStyle.fill
      ..color = accent;
    canvas.drawCircle(center, radius * .34, paint);
    canvas.drawCircle(center, radius * .075, paint..color = Colors.black);
  }

  @override
  bool shouldRepaint(_Vinyl oldDelegate) => accent != oldDelegate.accent;
}
