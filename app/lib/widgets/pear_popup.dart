import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../theme/glass.dart';

/// True when popups should use the desktop treatment (a centered card) instead
/// of the phone push-up sheet: Windows, Linux and macOS.
bool get isDesktopPopupPlatform =>
    defaultTargetPlatform == TargetPlatform.windows ||
    defaultTargetPlatform == TargetPlatform.linux ||
    defaultTargetPlatform == TargetPlatform.macOS;

/// Shows [builder]'s content as a modal popup.
///
/// Phones keep the familiar pull-up sheet. Desktop gets a centered card capped
/// by [maxWidth] and [maxHeightFactor], because a sheet sliding up from the
/// taskbar edge reads as an Android import on Windows. Both flavors close on
/// an outside tap, and the desktop card also closes on Escape.
///
/// The content sits directly on the popup surface, exactly like the old
/// sheets. Tall content should bring its own scrolling, since the desktop
/// card caps the height at [maxHeightFactor] of the window.
Future<T?> showPearPopup<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  bool showDragHandle = false,
  bool isScrollControlled = false,
  bool useSafeArea = false,
  bool useRootNavigator = false,
  double maxWidth = 380,
  double maxHeightFactor = 0.8,
  // Optional cap for the phone sheet; null keeps the sheet free to grow
  // (scroll-controlled content can take the full screen).
  double? mobileMaxHeightFactor,
  Color? barrierColor,
  bool useDialogSurface = true,
  // When set, desktop menus open next to this global position (for example
  // the three-dot button that triggered them) instead of in the middle of the
  // window. Phones always use the sheet and ignore it.
  Offset? anchor,
  bool anchorAlignRight = false,
}) {
  if (isDesktopPopupPlatform) {
    final menuAnchor = anchor;
    if (menuAnchor != null) {
      return _showAnchoredPopup<T>(
        context: context,
        anchor: menuAnchor,
        alignRight: anchorAlignRight,
        maxWidth: maxWidth,
        builder: builder,
      );
    }
    return showGeneralDialog<T>(
      context: context,
      useRootNavigator: true,
      barrierDismissible: true,
      barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
      barrierColor: barrierColor ?? Colors.black.withValues(alpha: 0.55),
      transitionDuration: const Duration(milliseconds: 180),
      transitionBuilder: (ctx, animation, secondaryAnimation, child) {
        final fade = animation.drive(
          CurveTween(
            curve: animation.status == AnimationStatus.reverse
                ? const Interval(0.45, 1, curve: Curves.easeIn)
                : const Interval(0, 0.75, curve: Curves.easeOut),
          ),
        );
        final scale = animation.drive(
          Tween<double>(begin: 0.96, end: 1).chain(
            CurveTween(
              curve: animation.status == AnimationStatus.reverse
                  ? const Interval(0.45, 1, curve: Curves.easeIn)
                  : Curves.easeOutCubic,
            ),
          ),
        );
        return FadeTransition(
          opacity: fade,
          child: ScaleTransition(scale: scale, child: child),
        );
      },
      pageBuilder: (ctx, animation, secondaryAnimation) {
        final height = MediaQuery.sizeOf(ctx).height;
        final content = ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: maxWidth,
            maxHeight: height * maxHeightFactor,
          ),
          child: builder(ctx),
        );
        // The dialog surface is a graphite card. Some content (the
        // Info pane) paints its own card, so it gets no surface at all.
        return Dialog(
          backgroundColor: Colors.transparent,
          elevation: 0,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.all(Radius.circular(PearGlassTokens.r(24))),
          ),
          child: useDialogSurface
              ? PearGlass(
                  child: Material(
                    type: MaterialType.transparency,
                    child: content,
                  ),
                )
              : content,
        );
      },
    );
  }
  WidgetBuilder effectiveBuilder = builder;
  final mobileCap = mobileMaxHeightFactor;
  if (mobileCap != null) {
    effectiveBuilder = (ctx) => ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(ctx).height * mobileCap,
          ),
          child: builder(ctx),
        );
  }
  // The phone sheet is a graphite panel rising from the bottom edge.
  final sheetBuilder = effectiveBuilder;
  return showModalBottomSheet<T>(
    context: context,
    useRootNavigator: useRootNavigator,
    isScrollControlled: isScrollControlled,
    // Flutter's own handle is painted on the sheet's (transparent) surface,
    // above the glass panel, so it would float over the page. The handle is
    // drawn inside the glass instead.
    showDragHandle: false,
    useSafeArea: useSafeArea,
    barrierColor: barrierColor,
    backgroundColor: Colors.transparent,
    elevation: 0,
    builder: (ctx) => PearGlass(
      child: Material(
        type: MaterialType.transparency,
        child: showDragHandle
            ? Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const _SheetHandle(key: ValueKey('pear_sheet_handle')),
                  Flexible(child: sheetBuilder(ctx)),
                ],
              )
            : sheetBuilder(ctx),
      ),
    ),
  );
}

/// The grab bar at the top of a phone sheet, drawn inside the glass panel.
class _SheetHandle extends StatelessWidget {
  const _SheetHandle({super.key});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 10, bottom: 6),
      child: Container(
        width: 36,
        height: 4,
        decoration: BoxDecoration(
          color: Colors.white.withValues(alpha: 0.28),
          borderRadius: BorderRadius.circular(PearGlassTokens.r(2)),
        ),
      ),
    );
  }
}

/// Opens a desktop popup card next to [anchor]: below it when there is room,
/// flipped above when the anchor sits near the bottom edge, and always kept
/// inside the window. This is the desktop "menu" flavor of [showPearPopup].
Future<T?> _showAnchoredPopup<T>({
  required BuildContext context,
  required Offset anchor,
  required bool alignRight,
  required double maxWidth,
  required WidgetBuilder builder,
}) {
  return showGeneralDialog<T>(
    context: context,
    useRootNavigator: true,
    barrierDismissible: true,
    barrierLabel: 'Dismiss menu',
    barrierColor: Colors.black.withValues(alpha: 0.10),
    transitionDuration: const Duration(milliseconds: 165),
    // Crisp easeOutCubic entrance from the anchor corner with no overshoot
    // shimmer on 1 px hairline rims, and a fast reverse fade so picking an
    // item never feels like waiting on the menu.
    transitionBuilder: (ctx, animation, secondaryAnimation, child) =>
        FadeTransition(
      opacity: animation.drive(
        CurveTween(
          curve: animation.status == AnimationStatus.reverse
              ? const Interval(0.55, 1, curve: Curves.easeIn)
              : const Interval(0, 0.65, curve: Curves.easeOut),
        ),
      ),
      child: child,
    ),
    pageBuilder: (ctx, animation, secondaryAnimation) {
      final screen = MediaQuery.sizeOf(ctx);
      const margin = 8.0;
      final cardWidth = maxWidth <= screen.width - margin * 2
          ? maxWidth
          : screen.width - margin * 2;
      var left = alignRight ? anchor.dx - cardWidth : anchor.dx;
      left = left.clamp(margin, screen.width - cardWidth - margin);
      final belowTop = anchor.dy + 6;
      final spaceBelow = screen.height - belowTop - margin;
      final spaceAbove = anchor.dy - 6 - margin;
      final openAbove = spaceBelow < 240 && spaceAbove > spaceBelow;
      final maxHeight =
          (openAbove ? spaceAbove : spaceBelow).clamp(120.0, screen.height * 0.9);

      final scale = animation.drive(
        Tween<double>(begin: 0.95, end: 1).chain(
          CurveTween(
            curve: animation.status == AnimationStatus.reverse
                ? const Interval(0.55, 1, curve: Curves.easeIn)
                : Curves.easeOutCubic,
          ),
        ),
      );
      final card = PearGlass(
        child: Material(
          type: MaterialType.transparency,
          child: ConstrainedBox(
            constraints: BoxConstraints(maxHeight: maxHeight),
            child: builder(ctx),
          ),
        ),
      );
      // Pops from the corner nearest the control that opened it.
      final popping = ScaleTransition(
        scale: scale,
        alignment: Alignment(alignRight ? 1 : -1, openAbove ? 1 : -1),
        child: card,
      );

      return Stack(
        children: [
          if (openAbove)
            Positioned(
              left: left,
              bottom: screen.height - (anchor.dy - 6),
              width: cardWidth,
              child: popping,
            )
          else
            Positioned(
              left: left,
              top: belowTop,
              width: cardWidth,
              child: popping,
            ),
        ],
      );
    },
  );
}

/// Global bottom-right corner of [context]'s render box, used to anchor a
/// popup menu under the control that opened it. Returns null when the box
/// cannot be measured, in which case the popup falls back to centered.
Offset? popupAnchorBelowRight(
  BuildContext context, {
  double insetX = 0,
  double insetY = 0,
}) {
  final box = context.findRenderObject();
  if (box is! RenderBox || !box.hasSize) return null;
  final corner = box.localToGlobal(box.size.bottomRight(Offset.zero));
  return Offset(corner.dx - insetX, corner.dy - insetY);
}

/// Global bottom-left corner of [context]'s render box (toolbar controls that
/// should open their menu down and to the right).
Offset? popupAnchorBelowLeft(BuildContext context) {
  final box = context.findRenderObject();
  if (box is! RenderBox || !box.hasSize) return null;
  return box.localToGlobal(box.size.bottomLeft(Offset.zero));
}
