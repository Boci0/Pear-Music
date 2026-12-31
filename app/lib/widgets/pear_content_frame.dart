import 'package:flutter/material.dart';
import '../theme/glass.dart';

/// Docks a screen to the rail inside a max-width column on wide windows, so
/// every tab's header and content share one left edge instead of starting at
/// a different x per tab width.
///
/// On phone widths the constraint is larger than the viewport, so this is a
/// no-op there and the phone layout is untouched.
class PearContentFrame extends StatelessWidget {
  final double maxWidth;
  final Widget child;
  final PearSection? section;

  const PearContentFrame({
    super.key,
    required this.maxWidth,
    required this.child,
    this.section,
  });

  @override
  Widget build(BuildContext context) {
    // Docked to the rail instead of centered: every tab's header and content
    // then start at the same edge. Centering made each tab (with its own
    // maxWidth) start at a different x, so the header visibly jumped when
    // switching tabs. At phone widths the constraint is larger than the
    // viewport, so this stays a no-op there.
    return Align(
      alignment: AlignmentDirectional.centerStart,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: maxWidth),
        child: section == null
            ? child
            : DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      section!.panel.withValues(alpha: .58),
                      section!.panel.withValues(alpha: 0),
                    ],
                    stops: const [0, .72],
                  ),
                ),
                child: child,
              ),
      ),
    );
  }
}
