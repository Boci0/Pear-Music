import 'package:flutter/material.dart';

import '../theme/glass.dart';

/// A settings row with an on/off switch, drawn as a square toggle (a block
/// that slides along a framed track).
class PearSwitchTile extends StatelessWidget {
  const PearSwitchTile({
    super.key,
    required this.value,
    required this.onChanged,
    this.title,
    this.subtitle,
    this.secondary,
  });

  final bool value;
  final ValueChanged<bool>? onChanged;
  final Widget? title;
  final Widget? subtitle;
  final Widget? secondary;

  @override
  Widget build(BuildContext context) {
    final enabled = onChanged != null;
    return MergeSemantics(
      child: ListTile(
        leading: secondary,
        title: title,
        subtitle: subtitle,
        enabled: enabled,
        onTap: enabled ? () => onChanged!(!value) : null,
        trailing: PearToggle(value: value, enabled: enabled),
      ),
    );
  }
}

/// Shared Midnight Dark hardware toggle used in Settings and Equalizer.
class PearToggle extends StatelessWidget {
  const PearToggle({
    super.key,
    required this.value,
    this.onChanged,
    this.enabled = true,
  });

  final bool value;
  final ValueChanged<bool>? onChanged;
  final bool enabled;

  static const double _width = 40;
  static const double _height = 20;
  static const double _block = 14;

  @override
  Widget build(BuildContext context) {
    final accent = Theme.of(context).colorScheme.primary;
    final interactive = enabled && onChanged != null;
    final on = value && enabled;
    final box = Semantics(
      toggled: value,
      child: Opacity(
        opacity: enabled ? 1 : 0.4,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 140),
          curve: Curves.easeOutCubic,
          width: _width,
          height: _height,
          padding: const EdgeInsets.all(2),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(5),
            color: on
                ? accent.withValues(alpha: 0.22)
                : Colors.white.withValues(alpha: 0.04),
            border: Border.all(
              color: on
                  ? accent
                  : PearGlassTokens.hairlineTint.withValues(
                      alpha: PearGlassTokens.edge * 2,
                    ),
            ),
          ),
          child: AnimatedAlign(
            duration: const Duration(milliseconds: 140),
            curve: Curves.easeOutCubic,
            alignment: on ? Alignment.centerRight : Alignment.centerLeft,
            child: Container(
              width: _block,
              height: _block,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(3),
                color: on ? accent : Colors.white.withValues(alpha: 0.45),
              ),
            ),
          ),
        ),
      ),
    );
    if (!interactive) return box;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => onChanged!(!value),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 2),
          child: box,
        ),
      ),
    );
  }
}
