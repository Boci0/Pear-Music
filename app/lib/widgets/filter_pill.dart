import 'package:flutter/material.dart';

import '../theme/glass.dart';
import 'tactile_button.dart';

/// Shared filters for the library, settings and discovery.
class FilterPill extends StatefulWidget {
  final String? label;
  final IconData? icon;
  final String? tooltip;
  final bool isSelected;
  final VoidCallback onTap;

  const FilterPill({
    super.key,
    this.label,
    this.icon,
    this.tooltip,
    required this.isSelected,
    required this.onTap,
  });

  @override
  State<FilterPill> createState() => _FilterPillState();
}

class _FilterPillState extends State<FilterPill> {
  bool _isHovered = false;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final primary = theme.colorScheme.primary;

    final bgColor = widget.isSelected
        ? primary.withValues(alpha: _isHovered ? 0.88 : 1.0)
        : (_isHovered ? PearGlassTokens.raised : PearGlassTokens.angularPanel);

    final borderColor = widget.isSelected
        ? Colors.transparent
        : PearGlassTokens.hairlineTint.withValues(alpha: _isHovered ? 0.12 : 0);

    final textColor = widget.isSelected
        ? Colors.black
        : theme.colorScheme.onSurfaceVariant.withValues(
            alpha: _isHovered ? 1.0 : 0.9,
          );

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) {
        if (!_isHovered) setState(() => _isHovered = true);
      },
      onExit: (_) {
        if (_isHovered) setState(() => _isHovered = false);
      },
      child: TactileBounce(
        scaleDown: 0.95,
        duration: const Duration(milliseconds: 80),
        onTap: widget.onTap,
        tooltip: widget.tooltip,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 120),
          curve: Curves.easeOutQuad,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
          decoration: BoxDecoration(
            color: bgColor,
            borderRadius: BorderRadius.circular(30),
            border: Border.all(color: borderColor),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (widget.icon != null) ...[
                Icon(widget.icon, size: 15, color: textColor),
                const SizedBox(width: 6),
              ],
              if (widget.label != null)
                Text(
                  widget.label!,
                  style: theme.textTheme.labelMedium?.copyWith(
                    fontSize: 13,
                    fontWeight: widget.isSelected
                        ? FontWeight.w600
                        : FontWeight.w500,
                    color: textColor,
                    letterSpacing: -0.1,
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
