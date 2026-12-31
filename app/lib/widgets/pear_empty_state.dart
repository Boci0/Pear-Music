import 'package:flutter/material.dart';

/// The redesign's empty screen: an icon in a Graphite panel, a title in
/// spaced capitals, one line of help and an optional action.
class PearEmptyState extends StatelessWidget {
  final IconData icon;
  final String title;
  final String message;

  /// Button label; no button unless both this and [onAction] are given.
  final String? actionLabel;
  final VoidCallback? onAction;

  const PearEmptyState({
    super.key,
    required this.icon,
    required this.title,
    required this.message,
    this.actionLabel,
    this.onAction,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final primary = theme.colorScheme.primary;

    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              width: 148,
              height: 100,
              child: Stack(
                alignment: Alignment.center,
                children: [
                  for (final direction in [-1, 1])
                    Transform.translate(
                      offset: Offset(33.0 * direction, 4),
                      child: Transform.rotate(
                        angle: .22 * direction,
                        child: Container(
                          width: 57,
                          height: 65,
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(12),
                            color: primary.withValues(alpha: .11),
                          ),
                        ),
                      ),
                    ),
                  Container(
                    width: 76,
                    height: 80,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(17),
                      gradient: LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: [
                          primary,
                          Color.lerp(primary, const Color(0xff145271), .65)!,
                        ],
                      ),
                    ),
                    child: Icon(icon, size: 36, color: const Color(0xff0b1d22)),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 20),
            Text(
              title.toUpperCase(),
              textAlign: TextAlign.center,
              style: const TextStyle(
                fontSize: 16,
                letterSpacing: 1.1,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              message,
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium?.copyWith(
                fontSize: 15,
                color: theme.colorScheme.onSurfaceVariant.withValues(
                  alpha: 0.9,
                ),
              ),
            ),
            if (actionLabel != null && onAction != null) ...[
              const SizedBox(height: 20),
              FilledButton(
                onPressed: onAction,
                style: FilledButton.styleFrom(
                  backgroundColor: primary,
                  foregroundColor: const Color(0xff0b1d22),
                  minimumSize: const Size(144, 48),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(13),
                  ),
                ),
                child: Text(
                  actionLabel!.toUpperCase(),
                  style: const TextStyle(
                    fontSize: 12,
                    letterSpacing: 1.6,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
