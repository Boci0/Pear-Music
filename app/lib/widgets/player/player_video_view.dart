import 'dart:math' as math;

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:provider/provider.dart';

import '../../services/video_relay.dart';
import '../../services/video_service.dart';
import '../../theme/glass.dart';
import 'player_artwork.dart';
import 'player_fullscreen.dart';

/// The picture of the playing song, in the artwork's place, as large as fits
/// [maxWidth] by [maxHeight] in its own shape (black bars the video carries
/// are trimmed, see `VideoService.crop`). The player's own controls stay the
/// only controls; this adds only the way back to the artwork and, for a
/// streamed picture, what it has used so far, as the livestream shows.
class PlayerVideoView extends StatefulWidget {
  final Color accent;
  final double maxWidth;
  final double maxHeight;

  /// Shown by the full-screen page: square corners, no caption and no
  /// buttons over the picture (the page has its own).
  final bool fullscreen;

  const PlayerVideoView({
    super.key,
    required this.accent,
    required this.maxWidth,
    required this.maxHeight,
    this.fullscreen = false,
  });

  @override
  State<PlayerVideoView> createState() => _PlayerVideoViewState();
}

class _PlayerVideoViewState extends State<PlayerVideoView> {
  final ValueNotifier<bool> _hovered = ValueNotifier<bool>(false);

  @override
  void dispose() {
    _hovered.dispose();
    super.dispose();
  }

  static String _size(int bytes) => bytes < 1024 * 1024
      ? '${(bytes / 1024).round()} KB'
      : '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';

  @override
  Widget build(BuildContext context) {
    final video = context.watch<VideoService>();
    final controller = video.controller;
    final crop = video.crop;
    final frame = video.frameAspect ?? 16 / 9;
    final aspect = frame * (crop.width / crop.height);
    final width = math.min(widget.maxWidth, widget.maxHeight * aspect);
    final height = width / aspect;
    final fullWidth = width / crop.width;
    final fullHeight = height / crop.height;
    final fullscreen = widget.fullscreen;
    final radius = BorderRadius.circular(fullscreen ? 0 : 10);
    final phone =
        defaultTargetPlatform == TargetPlatform.android ||
        defaultTargetPlatform == TargetPlatform.iOS;

    final picture = ColoredBox(
      color: Colors.black,
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (controller != null)
            OverflowBox(
              alignment: Alignment.topLeft,
              minWidth: fullWidth,
              maxWidth: fullWidth,
              minHeight: fullHeight,
              maxHeight: fullHeight,
              child: FractionalTranslation(
                translation: Offset(-crop.left, -crop.top),
                child: Video(
                  controller: controller,
                  controls: NoVideoControls,
                  fill: Colors.black,
                ),
              ),
            )
          else if (video.failure != null)
            Center(
              child: Padding(
                padding: const EdgeInsets.all(20),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      video.failure!,
                      textAlign: TextAlign.center,
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: Colors.white.withValues(alpha: 0.75),
                      ),
                    ),
                    const SizedBox(height: 8),
                    TextButton(
                      onPressed: video.retry,
                      child: const Text('Try again'),
                    ),
                  ],
                ),
              ),
            )
          else if (video.isShown)
            const Center(
              child: SizedBox(
                width: 22,
                height: 22,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            ),
          if (controller != null && video.isBuffering)
            Center(
              child: Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.56),
                  shape: BoxShape.circle,
                ),
                padding: const EdgeInsets.all(10),
                child: const CircularProgressIndicator(
                  strokeWidth: 2,
                  color: Colors.white,
                ),
              ),
            ),
        ],
      ),
    );

    final frameWidget = SizedBox(
      width: width,
      height: height,
      child: DecoratedBox(
        decoration: fullscreen
            ? const BoxDecoration()
            : BoxDecoration(
                borderRadius: radius,
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.32),
                    blurRadius: 12,
                    offset: const Offset(0, 4),
                  ),
                ],
              ),
        child: ClipRRect(
          borderRadius: radius,
          child: Stack(
            fit: StackFit.expand,
            children: [
              fullscreen
                  ? picture
                  : GestureDetector(
                      behavior: HitTestBehavior.translucent,
                      onDoubleTap: () => PlayerFullscreenPage.open(context),
                      child: picture,
                    ),
              if (!fullscreen) ...[
                Positioned.fill(
                  child: IgnorePointer(
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        borderRadius: radius,
                        border: Border.all(
                          color: PearGlassTokens.hairlineTint.withValues(
                            alpha: 0.12,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                Positioned(
                  top: 10,
                  left: 10,
                  child: ValueListenableBuilder<bool>(
                    valueListenable: _hovered,
                    builder: (context, hovered, child) => AnimatedOpacity(
                      opacity: phone ? 0.88 : (hovered ? 1.0 : 0.34),
                      duration: const Duration(milliseconds: 160),
                      child: child,
                    ),
                    child: PlayerPillButton(
                      isCircle: true,
                      activeColor: widget.accent,
                      tooltip: 'Fullscreen',
                      onTap: () => PlayerFullscreenPage.open(context),
                      child: const Icon(
                        Icons.fullscreen_rounded,
                        size: 16,
                        color: Colors.white,
                      ),
                    ),
                  ),
                ),
                Positioned(
                  top: 10,
                  right: 10,
                  child: ValueListenableBuilder<bool>(
                    valueListenable: _hovered,
                    builder: (context, hovered, child) => AnimatedOpacity(
                      opacity: phone ? 0.88 : (hovered ? 1.0 : 0.34),
                      duration: const Duration(milliseconds: 160),
                      child: child,
                    ),
                    child: PlayerPillButton(
                      isCircle: true,
                      activeColor: widget.accent,
                      tooltip: 'Show album artwork',
                      onTap: video.hide,
                      child: const Icon(
                        Icons.image_rounded,
                        size: 16,
                        color: Colors.white,
                      ),
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        fullscreen
            ? frameWidget
            : MouseRegion(
                onEnter: (_) => _hovered.value = true,
                onExit: (_) => _hovered.value = false,
                child: frameWidget,
              ),
        ValueListenableBuilder<int>(
          valueListenable: VideoRelay.bytesUsed,
          builder: (context, bytes, _) {
            if (fullscreen) return const SizedBox.shrink();
            // A picture read from disk moves no network bytes: it shows its
            // own size instead, so the line under the picture is never empty
            // and never reuses a previous stream's total.
            final String label;
            if (video.streamPicture) {
              final lines = video.streamHeight;
              if (lines == null) return const SizedBox.shrink();
              label = bytes <= 0
                  ? 'Streaming ${lines}p'
                  : 'Streaming ${lines}p · ${_size(bytes)} used';
            } else {
              final size = video.pictureSize;
              if (size == null) return const SizedBox.shrink();
              label = '${size.width}x${size.height} · from this device';
            }
            return Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.labelSmall?.copyWith(
                  color: Colors.white.withValues(alpha: 0.72),
                ),
              ),
            );
          },
        ),
      ],
    );
  }
}

/// Cross-fades the artwork card and the video picture and eases the size
/// change between them (square cover, wide picture) instead of a jump cut.
/// The caller picks the child; [video] keys the switch. Size changes that are
/// not a swap (a resized window) are not animated.
class PlayerPictureSwap extends StatefulWidget {
  final bool video;
  final Widget child;
  const PlayerPictureSwap({
    super.key,
    required this.video,
    required this.child,
  });

  @override
  State<PlayerPictureSwap> createState() => _PlayerPictureSwapState();
}

class _PlayerPictureSwapState extends State<PlayerPictureSwap> {
  static const _fade = Duration(milliseconds: 220);
  static const _ease = Duration(milliseconds: 240);

  DateTime _swappedAt = DateTime.fromMillisecondsSinceEpoch(0);

  @override
  void didUpdateWidget(PlayerPictureSwap old) {
    super.didUpdateWidget(old);
    if (old.video != widget.video) _swappedAt = DateTime.now();
  }

  @override
  Widget build(BuildContext context) {
    final swapping = DateTime.now().difference(_swappedAt) < _ease * 2;
    return AnimatedSize(
      duration: swapping ? _ease : Duration.zero,
      curve: Curves.easeOutCubic,
      // The artwork's glow paints outside its box.
      clipBehavior: Clip.none,
      child: AnimatedSwitcher(
        duration: _fade,
        switchInCurve: Curves.easeOut,
        switchOutCurve: Curves.easeIn,
        // Only the incoming child sizes the stack, so the box eases once to
        // its size; the outgoing one fades at its own size over it.
        layoutBuilder: (current, previous) => Stack(
          alignment: Alignment.center,
          clipBehavior: Clip.none,
          children: [
            for (final old in previous)
              Positioned.fill(
                child: IgnorePointer(
                  child: OverflowBox(
                    minWidth: 0,
                    minHeight: 0,
                    maxWidth: double.infinity,
                    maxHeight: double.infinity,
                    child: old,
                  ),
                ),
              ),
            ?current,
          ],
        ),
        child: KeyedSubtree(key: ValueKey(widget.video), child: widget.child),
      ),
    );
  }
}
