import 'package:flutter/material.dart';

/// Common artwork-tinted icon for Home and Library shortcuts.
class CollectionIcon extends StatelessWidget {
  const CollectionIcon(this.icon, {super.key});
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    final accent = Theme.of(context).colorScheme.primary;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: accent.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(9),
      ),
      child: SizedBox.square(
        dimension: 30,
        child: Icon(icon, size: 18, color: accent),
      ),
    );
  }
}
