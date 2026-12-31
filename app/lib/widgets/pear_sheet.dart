import 'package:flutter/material.dart';

import '../theme/glass.dart';
import 'pear_popup.dart';
import 'package:provider/provider.dart';
import '../services/player_service.dart';
import 'player/playback_tool.dart';
import 'player/player_preview.dart';

enum Notice {
  remove(Icons.delete_outline_rounded, 0xffff998c),
  history(Icons.history_rounded, 0xffffbd87),
  cache(Icons.cleaning_services_outlined, 0xff83d4ff),
  preset(Icons.graphic_eq_rounded, 0xff72f0bd),
  sources(Icons.hub_outlined, 0xffa8baff),
  update(Icons.system_update_alt_rounded, 0xff74efd1),
  security(Icons.gpp_maybe_outlined, 0xffffbd73),
  sound(Icons.multitrack_audio_rounded, 0xffcbb2ff);

  const Notice(this.icon, this.tint);
  final int tint;
  final IconData icon;
  Color get accent => Color(tint);
}

class PearAlertDialog extends StatelessWidget {
  const PearAlertDialog({
    super.key,
    required this.title,
    this.content,
    this.actions,
    this.scrollable = false,
    this.notice = Notice.history,
  });
  final Widget title;
  final Widget? content;
  final List<Widget>? actions;
  final bool scrollable;
  final Notice notice;
  @override
  Widget build(BuildContext context) {
    final player = context.read<PlayerService?>();
    final accent = notice.accent;
    final phone = Theme.of(context).platform == TargetPlatform.android;
    final broad = notice == Notice.sources || notice == Notice.update;
    final base = Theme.of(context);
    return Theme(
      data: base.copyWith(
        textButtonTheme: TextButtonThemeData(
          style: TextButton.styleFrom(
            foregroundColor: Colors.white70,
            minimumSize: const Size(70, 46),
          ),
        ),
        filledButtonTheme: FilledButtonThemeData(
          style: FilledButton.styleFrom(
            backgroundColor: accent,
            foregroundColor: const Color(0xff121519),
            minimumSize: const Size(100, 46),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
            ),
          ),
        ),
        iconTheme: IconThemeData(color: accent),
      ),
      child: AlertDialog(
        alignment: phone ? Alignment.bottomCenter : Alignment.center,
        constraints: BoxConstraints(
          minWidth: phone ? 440 : 408,
          maxWidth: broad ? 540 : 440,
        ),
        insetPadding: phone ? EdgeInsets.zero : const EdgeInsets.all(16),
        backgroundColor: const Color(0xff131722),
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(
            top: Radius.circular(phone ? 26 : 19),
            bottom: Radius.circular(phone ? 0 : 19),
          ),
        ),
        clipBehavior: Clip.antiAlias,
        scrollable: true,
        titlePadding: EdgeInsets.zero,
        contentPadding: EdgeInsets.fromLTRB(
          broad ? 16 : 24,
          6,
          broad ? 16 : 24,
          10,
        ),
        actionsPadding: const EdgeInsets.fromLTRB(16, 10, 20, 20),
        title: Stack(
          children: [
            if (player != null) Positioned.fill(child: ToolDots(player)),
            Padding(
              padding: const EdgeInsets.fromLTRB(22, 26, 22, 16),
              child: Row(
                children: [
                  Icon(notice.icon, color: accent, size: 32),
                  const SizedBox(width: 15),
                  Expanded(
                    child: DefaultTextStyle.merge(
                      style: TextStyle(
                        fontFamily: phone ? "Roboto" : "Segoe UI",
                        fontSize: 22,
                        height: 1.16,
                        fontWeight: FontWeight.w700,
                        letterSpacing: -.55,
                        color: Colors.white,
                      ),
                      child: title,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
        content: content == null
            ? null
            : DefaultTextStyle.merge(
                style: const TextStyle(
                  color: Color(0xffcad0de),
                  fontSize: 15,
                  height: 1.45,
                ),
                child: content!,
              ),
        actions: actions,
      ),
    );
  }
}

Future<bool> confirmLibraryChange(
  BuildContext context,
  Notice type, {
  String? song,
  int? count,
}) async {
  final (title, body, verb) = switch (type) {
    Notice.history => (
      'Clear listening history?',
      'Your songs, favorites and playlists will stay in your library.',
      'Clear',
    ),
    Notice.cache => (
      'Clear streaming cache?',
      'Remove temporary radio and streaming files. Songs saved to your library will stay on this device.',
      'Clear cache',
    ),
    Notice.remove when song != null => (
      'Remove "$song"?',
      'This permanently deletes the song from this device and removes it from your library and playlists.',
      'Remove',
    ),
    Notice.remove => (
      'Remove $count ${count == 1 ? "song" : "songs"}?',
      'This permanently deletes the selected songs from this device and removes them from your library and playlists.',
      'Remove All',
    ),
    _ => throw ArgumentError.value(type),
  };
  final ok = await showDialog<bool>(
    context: context,
    useRootNavigator: PlayerPreview.of(context) == null,
    builder: (ctx) => PearAlertDialog(
      notice: type,
      title: Text(title),
      content: Text(body),
      actions: [
        TextButton(
          autofocus: true,
          onPressed: () => Navigator.pop(ctx, false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(ctx, true),
          child: Text(verb),
        ),
      ],
    ),
  );
  return ok == true;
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
    items.add(
      PopupMenuItem<String>(
        value: e.value,
        height: 44,
        child: Row(
          children: [
            Icon(
              switch (e.value) {
                'play' => Icons.play_arrow_rounded,
                'play_next' => Icons.skip_next_rounded,
                'add_to_queue' => Icons.queue_music_rounded,
                'remove' => Icons.playlist_remove_rounded,
                _ => Icons.music_note_rounded,
              },
              size: 20,
              color: e.color ?? const Color(0xffc9b6ff),
            ),
            const SizedBox(width: 12),
            Flexible(
              child: Text(
                e.label,
                softWrap: false,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: e.color, fontSize: 14),
              ),
            ),
          ],
        ),
      ),
    );
  }
  return showMenu<String>(
    context: context,
    position: RelativeRect.fromRect(
      overlay.globalToLocal(position) & const Size(1, 1),
      Offset.zero & overlay.size,
    ),
    items: items,
    color: const Color(0xff1d192b),
    surfaceTintColor: Colors.transparent,
    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
    constraints: const BoxConstraints(minWidth: 220),
  );
}
