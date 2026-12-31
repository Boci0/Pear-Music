import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:peerm_app/services/artwork_palette.dart';
import 'package:peerm_app/services/player_theme.dart';

import 'package:peerm_app/theme/glass.dart';

void main() {
  test('cover changes tint the player while navigation stays Pear green', () {
    final blue = PlayerTheme.forArtwork(const Color(0xFF162454));
    final warm = PlayerTheme.forArtwork(const Color(0xFFFF7530));
    expect(blue.colorScheme.primary, PearGlassTokens.brand);
    expect(warm.colorScheme.primary, blue.colorScheme.primary);
    expect(blue.colorScheme.surface, warm.colorScheme.surface);
    expect(
      PearGlassTokens.playerPanel(blue.colorScheme.tertiary),
      isNot(PearGlassTokens.playerPanel(warm.colorScheme.tertiary)),
    );
    expect(PearSection.values.map((s) => s.panel).toSet(), hasLength(6));
    for (final section in PearSection.values) {
      for (final fill in [section.panel, section.highlight]) {
        final contrast =
            (blue.colorScheme.onSurfaceVariant.computeLuminance() + .05) /
            (fill.computeLuminance() + .05);
        expect(contrast, greaterThanOrEqualTo(4.5), reason: section.name);
      }
    }
  });

  test(
    'colour transition is continuous and cheap (copyWith + ColorScheme.lerp)',
    () {
      final a = PlayerTheme.forArtwork(ArtworkPalette.fallback);
      final b = PlayerTheme.forArtwork(const Color(0xFF4CAF50));

      // Exactly what the tween does each frame: lerp the scheme, copyWith onto
      // the target. No full ThemeData rebuild (that janked on mobile), no
      // ThemeData.lerp mid-fade snap.
      final mid = b.copyWith(
        colorScheme: ColorScheme.lerp(a.colorScheme, b.colorScheme, 0.5),
      );
      final end = b.copyWith(
        colorScheme: ColorScheme.lerp(a.colorScheme, b.colorScheme, 1.0),
      );

      // Must not throw; the midpoint differs from both endpoints and the end
      // matches the target scheme.
      expect(mid.colorScheme.tertiary, isNot(a.colorScheme.tertiary));
      expect(mid.colorScheme.tertiary, isNot(b.colorScheme.tertiary));
      expect(end.colorScheme.tertiary, b.colorScheme.tertiary);
    },
  );
}
