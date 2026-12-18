import 'package:flutter/material.dart';

import '../theme/glass.dart';
import 'pear_popup.dart';

/// The Graphite dialog every confirmation, prompt and notice shares: an
/// angular panel with a spaced-capitals title. Takes the same arguments as an
/// [AlertDialog].
class PearAlertDialog extends StatelessWidget {
  const PearAlertDialog({
    super.key,
    required this.title,
    this.content,
    this.actions,
    this.scrollable = false,
  });

  final Widget title;
  final Widget? content;
  final List<Widget>? actions;
  final bool scrollable;

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: PearGlassTokens.angularPanel,
      surfaceTintColor: Colors.transparent,
      shape: PearGlassTokens.angularShape(),
      scrollable: scrollable,
      titlePadding: const EdgeInsets.fromLTRB(22, 20, 22, 0),
      contentPadding: const EdgeInsets.fromLTRB(22, 12, 22, 4),
      actionsPadding: const EdgeInsets.fromLTRB(14, 8, 14, 14),
      title: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          DefaultTextStyle.merge(
            style: const TextStyle(
              fontSize: 15,
              fontWeight: FontWeight.w700,
              letterSpacing: 0.4,
            ),
            child: title,
          ),
        ],
      ),
      content: content,
      actions: actions,
    );
  }
}

/// A sheet's heading: an optional picture ([leading], a song's cover), a
/// title and an optional line under it, and [trailing] on the right.
class PearSheetTitle extends StatelessWidget {
  const PearSheetTitle(
    this.title, {
    super.key,
    this.subtitle,
    this.leading,
    this.trailing,
    this.padding,
  });

  final String title;
  final String? subtitle;
  final Widget? leading;
  final Widget? trailing;
  final EdgeInsetsGeometry? padding;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding:
          padding ??
          EdgeInsets.fromLTRB(20, isDesktopPopupPlatform ? 20 : 8, 20, 16),
      child: Row(
        children: [
          if (leading != null) ...[
            ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: SizedBox(width: 48, height: 48, child: leading),
            ),
            const SizedBox(width: 12),
          ],
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
                if (subtitle?.isNotEmpty ?? false) ...[
                  const SizedBox(height: 4),
                  Text(
                    subtitle!,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ],
            ),
          ),
          if (trailing != null) ...[const SizedBox(width: 8), trailing!],
        ],
      ),
    );
  }
}

/// A section label in spaced capitals.
class PearSheetLabel extends StatelessWidget {
  const PearSheetLabel(this.text, {super.key, this.first = false});

  final bool first;

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: EdgeInsets.fromLTRB(20, first ? 0 : 16, 20, 4),
    child: Text(
      text.toUpperCase(),
      style: TextStyle(
        fontSize: 10.5,
        fontWeight: FontWeight.w700,
        letterSpacing: 1.6,
        color: Theme.of(context).colorScheme.primary,
      ),
    ),
  );
}

/// A menu row with an inset hover target: an optional icon, a label, and
/// on the right an optional hint and a chevron for a row that opens more.
class PearSheetRow extends StatelessWidget {
  const PearSheetRow({
    super.key,
    required this.label,
    required this.onTap,
    this.hint,
    this.detail,
    this.icon,
    this.danger = false,
    this.selected = false,
    this.chevron = false,
    this.trailingIcon,
  });

  final String label;
  final String? hint;

  /// A chevron at the right edge: the row opens another list.
  final bool chevron;
  final IconData? trailingIcon;

  /// A smaller line under the label saying what the row does.
  final String? detail;
  final IconData? icon;
  final bool danger;
  final bool selected;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final color = danger
        ? scheme.error
        : selected
        ? scheme.primary
        : scheme.onSurface;
    return Opacity(
      opacity: onTap == null ? 0.45 : 1,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8),
        child: InkWell(
          borderRadius: BorderRadius.circular(10),
          onTap: onTap,
          child: Container(
            constraints: const BoxConstraints(minHeight: 48),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            child: Row(
              children: [
                if (icon != null) ...[
                  Icon(icon, size: 20, color: color),
                  const SizedBox(width: 12),
                ],
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        label,
                        style: TextStyle(
                          fontSize: 15,
                          color: color,
                          fontWeight: selected
                              ? FontWeight.w700
                              : FontWeight.w400,
                        ),
                      ),
                      if (detail != null) ...[
                        const SizedBox(height: 4),
                        Text(
                          detail!,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                // Not flexible: sharing the width with the label left the hint
                // floating mid-row.
                if (hint != null) ...[
                  const SizedBox(width: 10),
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 160),
                    child: Text(
                      hint!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                ],
                if (trailingIcon != null)
                  Icon(trailingIcon, size: 20, color: color),
                if (chevron) ...[
                  const SizedBox(width: 6),
                  Icon(
                    Icons.chevron_right_rounded,
                    size: 20,
                    color: scheme.onSurfaceVariant,
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Give each shortcut an equal share of the same inset as the cover and rows.
class PearSheetActions extends StatelessWidget {
  const PearSheetActions({super.key, required this.children});

  final List<PearSheetButton> children;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
    child: Row(
      spacing: 8,
      children: [for (final button in children) Expanded(child: button)],
    ),
  );
}

/// A soft rounded button for sheets: a quiet tonal fill with the icon in the
/// accent, [filled] takes the accent, [danger] turns it red.
class PearSheetButton extends StatelessWidget {
  const PearSheetButton({
    super.key,
    required this.label,
    required this.onTap,
    this.icon,
    this.filled = false,
    this.danger = false,
    this.height = 48,
    this.stacked = false,
  });

  final String label;
  final IconData? icon;
  final VoidCallback? onTap;
  final bool filled;
  final bool danger;
  final double height;
  final bool stacked;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final tone = danger ? scheme.error : scheme.primary;
    final fg = filled
        ? (tone.computeLuminance() > 0.35 ? PearGlassTokens.rail : Colors.white)
        : danger
        ? tone
        : scheme.onSurface;
    final enabled = onTap != null;
    return Opacity(
      opacity: enabled ? 1 : 0.45,
      child: Material(
        color: filled ? tone : Colors.white.withValues(alpha: 0.07),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          mouseCursor: WidgetStateMouseCursor.clickable,
          onTap: onTap,
          child: Container(
            constraints: BoxConstraints(minHeight: stacked ? 64 : height),
            alignment: Alignment.center,
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
            child: Flex(
              direction: stacked ? Axis.vertical : Axis.horizontal,
              mainAxisSize: MainAxisSize.min,
              spacing: stacked ? 4 : 8,
              children: [
                if (icon != null)
                  Icon(
                    icon,
                    size: stacked ? 21 : 18,
                    color: filled ? fg : tone,
                  ),
                Flexible(
                  child: Text(
                    label,
                    textAlign: TextAlign.center,
                    maxLines: stacked ? 2 : 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: fg,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Balanced rows for playback presets. The timer keeps its two end conditions
/// together and the speed picker keeps normal speed in the first row.
class PearSheetChoices extends StatelessWidget {
  const PearSheetChoices({
    super.key,
    required this.children,
    this.timer = false,
  });

  final List<Widget> children;
  final bool timer;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
    child: LayoutBuilder(
      builder: (context, box) {
        final width =
            box.maxWidth * 13 / MediaQuery.textScalerOf(context).scale(13);
        final columns = switch (width) {
          >= 340 when timer => 5,
          >= 236 when !timer => 4,
          >= 204 => 3,
          _ => 2,
        };
        final split = timer ? children.length - 2 : children.length;
        assert(split > 0);
        final rows = (split / columns).ceil();
        final perRow = (split / rows).ceil();
        Widget row(Iterable<Widget> chips) => Row(
          spacing: 8,
          children: [for (final chip in chips) Expanded(child: chip)],
        );
        return Column(
          spacing: 8,
          children: [
            for (int i = 0; i < split; i += perRow)
              row(children.take(split).skip(i).take(perRow)),
            if (timer) row(children.skip(split)),
          ],
        );
      },
    ),
  );
}

/// A choice chip for timers and speeds: the selected one is filled.
class PearSheetChip extends StatelessWidget {
  const PearSheetChip({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Material(
      color: selected ? scheme.primary : Colors.white.withValues(alpha: 0.05),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(PearGlassTokens.r(8)),
        side: BorderSide(
          color: selected
              ? scheme.primary
              : Colors.white.withValues(alpha: PearGlassTokens.edge),
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        mouseCursor: WidgetStateMouseCursor.clickable,
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 12),
          child: Text(
            label,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: selected
                  ? (scheme.primary.computeLuminance() > 0.35
                        ? PearGlassTokens.rail
                        : Colors.white)
                  : scheme.onSurface,
            ),
          ),
        ),
      ),
    );
  }
}

/// One row of a right-click menu. [separatorBefore] draws a hairline above it.
class PearMenuEntry {
  const PearMenuEntry(
    this.value,
    this.label, {
    this.color,
    this.separatorBefore = false,
  });

  final String value;
  final String label;
  final Color? color;
  final bool separatorBefore;
}

/// The desktop right-click menu at [position]: a Graphite panel with text rows
/// and hairlines between the groups.
Future<String?> showPearContextMenu(
  BuildContext context,
  Offset position,
  List<PearMenuEntry> entries,
) {
  final overlay =
      Navigator.of(context).overlay?.context.findRenderObject() as RenderBox?;
  if (overlay == null) return Future.value();
  final items = <PopupMenuEntry<String>>[];
  for (final e in entries) {
    if (e.separatorBefore) items.add(const PopupMenuDivider(height: 9));
    items.add(
      PopupMenuItem<String>(
        value: e.value,
        height: 38,
        child: Text(
          e.label,
          softWrap: false,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(color: e.color, fontSize: 14),
        ),
      ),
    );
  }
  return showMenu<String>(
    context: context,
    position: RelativeRect.fromRect(
      position & const Size(1, 1),
      Offset.zero & overlay.size,
    ),
    items: items,
    color: PearGlassTokens.angularPanel,
    surfaceTintColor: Colors.transparent,
    shape: PearGlassTokens.angularShape(),
    constraints: const BoxConstraints(minWidth: 220),
  );
}
