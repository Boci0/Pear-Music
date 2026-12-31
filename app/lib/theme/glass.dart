/// Shared surfaces, list rows and section headings for Pear Music.
library;

import 'package:flutter/material.dart';

import 'tokens.dart';

/// A quiet base for each destination and a stronger fill for focal content.
enum PearSection {
  library(Color(0xFF172D2B), Color(0xFF23433C)),
  playlists(Color(0xFF282139), Color(0xFF40305A)),
  explore(Color(0xFF17283E), Color(0xFF203E60)),
  history(Color(0xFF302331), Color(0xFF503042)),
  settings(Color(0xFF19252F), Color(0xFF273845)),
  home(Color(0xFF102B24), Color(0xFF1D4135));

  const PearSection(this.panel, this.highlight);
  final Color panel;
  final Color highlight;
}

/// Values shared by every panel.
class PearGlassTokens {
  static const brand = Color(0xFF39E7AD);

  static Color playerPanel(Color accent) =>
      Color.alphaBlend(accent.withValues(alpha: .105), rail);

  PearGlassTokens._();

  /// Whisper-quiet hairline alpha of panels and rules.
  static const double edge = 0.08;

  /// Neutral edges keep the panel colours independent of the cover.
  static const Color hairlineTint = Color(0xFFE8E8E8);

  /// Resting fill for cards and rows that sit on the page.
  static const double cardFill = 0.04;

  /// Hairline edge of tiles and cards.
  static const Color cardRim = Color.fromRGBO(232, 232, 232, edge);

  /// Corner radius of floating chrome: side rail, nav bar, mini player.
  static const double floatingRadius = 20;

  /// Inner margin of the phone dock (mini player over nav bar): the cover,
  /// the hairline and the selected tab all sit this far in.
  static const double dockInset = 10;
  static const double dockInnerRadius = floatingRadius - dockInset;

  /// Thumbnails, controls and full panels share a stepped radius scale.
  static double r(double radius) {
    if (radius <= 0) return 0;
    if (radius >= 900) return 999;
    if (radius >= 18) return panelRadius;
    if (radius >= 12) return PearRadius.field;
    return radius.clamp(4, 8).toDouble();
  }

  static const double panelRadius = 16;
  static const Color canvas = Color(0xFF090E10);
  static const Color rail = Color(0xFF0F181A);
  static const Color angularPanel = Color(0xFF172226);
  static const Color field = Color(0xFF213034);
  static const Color raised = Color(0xFF304146);

  static ShapeBorder angularShape() => RoundedRectangleBorder(
    borderRadius: BorderRadius.circular(panelRadius),
    side: const BorderSide(color: cardRim),
  );

  /// Navigation (phone bar, sideways rail) capsule indicator: the accent tint
  /// ([navTint]) for the selected destination. Never animate its size.
  static BoxDecoration navPill(Color color) =>
      BoxDecoration(color: color, borderRadius: BorderRadius.circular(999));
  static Color navTint(ColorScheme scheme) =>
      scheme.primary.withValues(alpha: 0.14);

  /// The selected section in Settings' section list: a refined tinted bar
  /// with the accent as a crisp edge along its foot.
  static BoxDecoration selectionPill(ColorScheme scheme) => BoxDecoration(
    color: scheme.primary.withValues(alpha: 0.10),
    borderRadius: BorderRadius.circular(6),
    border: Border(bottom: BorderSide(color: scheme.primary, width: 2)),
  );
}

/// Which edges of a [PearGlass] panel draw the hairline rim.
enum PearGlassEdge {
  /// Floating panel with a full rim.
  all,

  /// Window-wide strip at the top: only the bottom edge, facing the content.
  bottom,

  /// Window-wide strip at the bottom: only the top edge.
  top,
}

/// A rounded panel or a window-wide strip with just its inner edge.
class PearGlass extends StatelessWidget {
  final Widget child;
  final PearGlassEdge edge;
  final Color? color;

  /// False draws only [child]: for a bar that sits inside a larger panel
  /// (the phone dock) and must not paint a second surface.
  final bool surface;
  final bool showBorder;

  const PearGlass({
    super.key,
    required this.child,
    this.edge = PearGlassEdge.all,
    this.color,
    this.surface = true,
    this.showBorder = true,
  });

  @override
  Widget build(BuildContext context) {
    if (!surface) return child;
    // Rows and buttons inside paint their hover and press ink on this
    // Material; without it the ink lands on the Scaffold under the panel.
    final inked = Material(type: MaterialType.transparency, child: child);
    if (edge != PearGlassEdge.all) {
      final line = BorderSide(
        color: PearGlassTokens.hairlineTint.withValues(
          alpha: PearGlassTokens.edge,
        ),
      );
      return DecoratedBox(
        decoration: BoxDecoration(
          color: color ?? PearGlassTokens.angularPanel,
          border: !showBorder
              ? null
              : edge == PearGlassEdge.top
              ? Border(top: line)
              : Border(bottom: line),
        ),
        child: inked,
      );
    }
    const corners = BorderRadius.all(
      Radius.circular(PearGlassTokens.panelRadius),
    );
    return DecoratedBox(
      decoration: BoxDecoration(
        color: color ?? PearGlassTokens.angularPanel,
        borderRadius: corners,
        border: showBorder
            ? const Border.fromBorderSide(
                BorderSide(color: PearGlassTokens.cardRim),
              )
            : null,
      ),
      child: ClipRRect(borderRadius: corners, child: inked),
    );
  }
}

/// Rows use spacing by default. The gallery can opt into separators.
class PearRowLook extends InheritedWidget {
  const PearRowLook({super.key, this.divided = false, required super.child});

  final bool divided;

  static bool dividedOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<PearRowLook>()?.divided ??
      false;

  /// Width of the index column ("01") before the cover.
  static const double numberWidth = 28;

  // Together with the one-pixel card border these put the cover at 16.
  static const double rowInset = 6;
  static const double contentInset = 9;

  /// Corner radius of a row (its body and its hover fill).
  static double radius() => PearGlassTokens.r(14);

  /// A song row's body: clean rounded geometry; the playing row gets a subtle
  /// accent wash and hairline (plus the left accent mark), a selected row gets
  /// a deeper highlight. Every variant keeps a 1px border so the row stays
  /// [PearRow.extent] tall.
  static BoxDecoration body(
    BuildContext context, {
    required bool current,
    bool selected = false,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return BoxDecoration(
      borderRadius: BorderRadius.circular(radius()),
      color: current
          ? scheme.primary.withValues(alpha: 0.11)
          : selected
          ? scheme.primaryContainer.withValues(alpha: 0.22)
          : null,
      border: Border.all(
        color: current
            ? scheme.primary.withValues(alpha: 0.12)
            : Colors.transparent,
      ),
    );
  }

  /// The notch on the left edge of the playing row. Goes first in the row's
  /// stack.
  static Widget accentBar(BuildContext context, {required bool current}) =>
      current
      ? Positioned(
          left: 0,
          top: 0,
          bottom: 0,
          child: Center(
            child: PearRowNotch(color: Theme.of(context).colorScheme.primary),
          ),
        )
      : const SizedBox.shrink();

  @override
  bool updateShouldNotify(PearRowLook oldWidget) =>
      divided != oldWidget.divided;
}

/// Draws the hairline under a row when its [PearRowLook] is divided: from the
/// title's start to the row's end, over the row's own gap so the row keeps
/// its height ([PearRow.extent]).
class PearRowRule extends StatelessWidget {
  const PearRowRule({super.key, this.numbered = false, required this.child});

  final bool numbered;
  final Widget child;

  @override
  Widget build(BuildContext context) => PearRowLook.dividedOf(context)
      ? CustomPaint(
          foregroundPainter: _RowRulePainter(
            0.045,
            indent:
                _RowRulePainter.baseIndent +
                (numbered ? PearRowLook.numberWidth : 0),
          ),
          child: child,
        )
      : child;
}

class _RowRulePainter extends CustomPainter {
  const _RowRulePainter(this.alpha, {required this.indent});

  final double alpha;
  final double indent;

  /// Where the title starts: row inset, content padding and the cover.
  static double get baseIndent => PearRowLook.rowInset + PearRowLook.contentInset + 1 + PearRow.cover + 12;

  @override
  void paint(Canvas canvas, Size size) {
    final y = size.height - 0.5;
    canvas.drawLine(
      Offset(indent, y),
      Offset(size.width - 16, y),
      Paint()
        ..color = Colors.white.withValues(alpha: alpha)
        ..strokeWidth = 1,
    );
  }

  @override
  bool shouldRepaint(covariant _RowRulePainter oldDelegate) =>
      oldDelegate.alpha != alpha || oldDelegate.indent != indent;
}

/// Deliberate editorial section header: tracked uppercase label (with optional
/// inline badge and right-aligned action) grounded beneath by a broken
/// horizontal baseline rule (short flush-left accent dash + moonlight hairline).
/// Avoids generic vertical colored accent bars beside headings.
class PearSectionHeader extends StatelessWidget {
  const PearSectionHeader({
    super.key,
    required this.label,
    this.badge,
    this.trailing,
    this.padding = EdgeInsets.zero,
  });

  final String label;
  final Widget? badge;
  final Widget? trailing;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final accent = Theme.of(context).colorScheme.primary;
    return Padding(
      padding: padding,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Expanded(
                child: Text(
                  label.toUpperCase(),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    letterSpacing: 1.25,
                    color: Colors.white.withValues(alpha: 0.78),
                  ),
                ),
              ),
              if (badge != null) ...[const SizedBox(width: 8), badge!],
              if (trailing != null) ...[const SizedBox(width: 8), trailing!],
            ],
          ),
          const SizedBox(height: 6),
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Container(
                width: 22,
                height: 1.5,
                color: accent.withValues(alpha: 0.85),
              ),
              const SizedBox(width: 4),
              Expanded(
                child: Container(
                  height: 1,
                  color: PearGlassTokens.hairlineTint.withValues(alpha: 0.11),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// The playing-row marker: a small notch cut into the
/// row's left edge instead of a full-height bar.
class PearRowNotch extends StatelessWidget {
  const PearRowNotch({super.key, required this.color});

  final Color color;

  @override
  Widget build(BuildContext context) => SizedBox(
    width: 7,
    height: 12,
    child: CustomPaint(painter: _NotchPainter(color)),
  );
}

class _NotchPainter extends CustomPainter {
  const _NotchPainter(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawPath(
      Path()
        ..moveTo(0, 0)
        ..lineTo(size.width, size.height / 2)
        ..lineTo(0, size.height)
        ..close(),
      Paint()..color = color,
    );
  }

  @override
  bool shouldRepaint(covariant _NotchPainter old) => old.color != color;
}

/// A spec-sheet rule: a hairline with an accent tick at its
/// start and a short stripe block at its end. Sits under a list's controls.
class PearSpecRule extends StatelessWidget {
  const PearSpecRule({super.key});

  @override
  Widget build(BuildContext context) {
    final accent = Theme.of(context).colorScheme.primary;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Container(
            width: 22,
            height: 1.5,
            color: accent.withValues(alpha: 0.85),
          ),
          const SizedBox(width: 4),
          Expanded(
            child: Container(
              height: 1,
              color: PearGlassTokens.hairlineTint.withValues(alpha: 0.11),
            ),
          ),
        ],
      ),
    );
  }
}

/// A small count badge ("14", "12 / 14"): a quiet accent tint with
/// tabular numerals.
class PearCountChip extends StatelessWidget {
  const PearCountChip(
    this.text, {
    super.key,
    required this.color,
    this.fontSize = 10.5,
  });

  final String text;
  final Color color;
  final double fontSize;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: ShapeDecoration(
        color: color.withValues(alpha: 0.13),
        shape: RoundedRectangleBorder(borderRadius: PearRadius.pillAll),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: fontSize,
          fontWeight: FontWeight.w600,
          letterSpacing: 0.6,
          fontFeatures: const [FontFeature.tabularFigures()],
          color: color,
        ),
      ),
    );
  }
}

/// A phone held sideways (or any window under 500 px tall): headings and top
/// bars shrink so the lists start near the top.
bool pearShortScreen(BuildContext context) =>
    MediaQuery.sizeOf(context).height < 500;
