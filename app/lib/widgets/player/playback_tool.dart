import 'package:flutter/material.dart';

import '../../services/player_service.dart';
import '../beat_sparks.dart';
import 'player_preview.dart';

/// Keep nested Gallery routes inside their simulated device.
Future<void> showPlaybackTool(
  BuildContext context, {
  required double width,
  required Widget child,
}) async {
  final desktop = switch (Theme.of(context).platform) {
    TargetPlatform.windows ||
    TargetPlatform.macOS ||
    TargetPlatform.linux => true,
    _ => false,
  };
  final panel = Material(
    color: const Color(0xff10141b),
    clipBehavior: Clip.antiAlias,
    borderRadius: BorderRadius.vertical(
      top: const Radius.circular(22),
      bottom: Radius.circular(desktop ? 22 : 0),
    ),
    child: SafeArea(
      top: false,
      child: SingleChildScrollView(primary: false, child: child),
    ),
  );
  if (desktop) {
    await showDialog<void>(
      context: context,
      useRootNavigator: PlayerPreview.of(context) == null,
      builder: (_) => Dialog(
        constraints: BoxConstraints(maxWidth: width),
        backgroundColor: Colors.transparent,
        shape: const RoundedRectangleBorder(),
        insetPadding: const EdgeInsets.all(16),
        elevation: 0,
        child: panel,
      ),
    );
  } else {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Colors.transparent,
      builder: (_) => panel,
    );
  }
}

class ToolDots extends StatelessWidget {
  const ToolDots(this.player, {super.key});
  final PlayerService player;
  @override
  Widget build(BuildContext context) {
    final identity = player.identity;
    if (identity == null) return const SizedBox.shrink();
    return IgnorePointer(
      child: ClipRect(
        child: ListenableBuilder(
          listenable: identity,
          builder: (context, _) => !identity.reactiveDotsEnabled
              ? const SizedBox.shrink()
              : PlayerPreview.of(context) != null
              ? BeatSparks.preview(player: player)
              : BeatSparks(enabled: true, player: player),
        ),
      ),
    );
  }
}

class ToolClose extends StatelessWidget {
  const ToolClose({super.key});
  @override
  Widget build(BuildContext context) => IconButton(
    tooltip: MaterialLocalizations.of(context).closeButtonTooltip,
    onPressed: () => Navigator.pop(context),
    icon: const Icon(Icons.close_rounded, size: 21, color: Colors.white70),
  );
}
