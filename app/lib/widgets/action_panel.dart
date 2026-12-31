import 'package:flutter/material.dart';

import 'pear_popup.dart';
import 'player/player_preview.dart';

/// Keep menus in their Gallery frame, including pointer anchors in scaled
/// Windows previews. On mobile, long presses open a reachable bottom sheet.
Future<T?> showActionPanel<T>(
  BuildContext context, {
  required Widget Function(bool desktop) builder,
  Offset? anchor,
  bool atPointer = false,
  double width = 360,
  double anchoredWidth = 342,
}) {
  final desktop =
      atPointer ||
      switch (Theme.of(context).platform) {
        TargetPlatform.windows ||
        TargetPlatform.macOS ||
        TargetPlatform.linux => true,
        _ => false,
      };
  final root = desktop && PlayerPreview.of(context) == null;
  final panel = builder(desktop);
  if (!desktop) {
    return showModalBottomSheet<T>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Colors.transparent,
      builder: (_) => panel,
    );
  }
  // A Gallery frame may be scaled and offset inside its host window.
  final overlay =
      Navigator.of(
            context,
            rootNavigator: root,
          ).overlay!.context.findRenderObject()!
          as RenderBox;
  final point = anchor == null ? null : overlay.globalToLocal(anchor);
  return showDialog<T>(
    context: context,
    useRootNavigator: root,
    barrierColor: point == null
        ? Colors.black54
        : Colors.black.withValues(alpha: .20),
    builder: (_) => Padding(
      padding: const EdgeInsets.all(PearMenuLayout.margin),
      child: point == null
          ? Center(
              child: ConstrainedBox(
                constraints: BoxConstraints(maxWidth: width),
                child: panel,
              ),
            )
          : CustomSingleChildLayout(
              delegate: PearMenuLayout(point, !atPointer, anchoredWidth),
              child: panel,
            ),
    ),
  );
}
