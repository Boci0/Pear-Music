import 'package:flutter/material.dart';

/// Gallery-only starting state. Sample text stays out of saved song metadata.
class PlayerPreview extends InheritedWidget {
  const PlayerPreview({
    super.key,
    required super.child,
    required this.lyrics,
    required this.queue,
    required this.lines,
    this.selection=false,
    this.menu,this.menuController,this.jumpKey,
    this.buffering=false,this.error,
  });
  final bool selection;
  final bool buffering;
  final String? error;
  final String? menu;
  final MenuController? menuController;
  final GlobalKey<PopupMenuButtonState<String>>? jumpKey;
  final bool lyrics;
  final bool queue;
  final List<String> lines;
  static PlayerPreview? of(BuildContext context) =>
      context.getInheritedWidgetOfExactType<PlayerPreview>();
  @override
  bool updateShouldNotify(PlayerPreview oldWidget) => false;
}
