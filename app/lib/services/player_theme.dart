import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart';

import '../theme/glass.dart';
import '../theme/tokens.dart';
import 'artwork_palette.dart';
import 'player_service.dart';

/// Browsing uses Pear green. The player and visualizer share the artwork
/// colour in the tertiary slot without reseeding navigation on every song.
class PlayerTheme extends ChangeNotifier {
  PlayerTheme(PlayerService player) : _player = player {
    _player.addListener(_onPlayerChanged);
    ArtworkPalette.paletteNotifier.addListener(_onPaletteUpdated);
    _onPlayerChanged();
  }

  final PlayerService _player;
  ThemeData _theme = forArtwork(ArtworkPalette.fallback);
  ThemeData get theme => _theme;

  /// Song id whose colour is currently applied. Guards against re-resolving the
  /// artwork colour on every player notify — play/pause/seek fire constantly,
  /// but the colour only needs to change when the SONG changes.
  String? _appliedSongId;

  static final Map<Color, ThemeData> _cache = {};
  static const int _cacheMax = 6;

  /// Builds the app theme around [scheme]: the fixed dark structure (scaffold,
  /// card, app bar) plus this color scheme. BOTH the per-song target theme and
  /// every animation frame of a colour transition go through here, so derived
  /// colours (primaryColor, textTheme, iconTheme, inputDecorationTheme, ...)
  /// always match the scheme being shown. That keeps the transition a smooth
  /// fade instead of a snap at the halfway point.
  /// Opaque equivalent of the translucent card fill, for chrome that floats
  /// over scrolling content (nav bar, mini player, side rail): the cards' own
  /// tone, but nothing shows through.
  static Color cardFillOpaque(ColorScheme scheme) => Color.alphaBlend(
    scheme.surfaceContainerHighest.withValues(alpha: 0.5),
    scheme.surface,
  );

  static ThemeData buildFromScheme(ColorScheme source) {
    // The artwork colours the controls. Keep surfaces and text neutral
    // so the reading contrast stays the same across tracks.
    const surfaceDark = PearGlassTokens.angularPanel;
    const surfaceHighlight = PearGlassTokens.field;
    final scheme = source.copyWith(
      surface: PearGlassTokens.canvas,
      surfaceDim: PearGlassTokens.canvas,
      surfaceBright: PearGlassTokens.raised,
      surfaceContainerLowest: const Color(0xFF06090A),
      surfaceContainerLow: PearGlassTokens.rail,
      surfaceContainer: surfaceDark,
      surfaceContainerHigh: surfaceHighlight,
      surfaceContainerHighest: PearGlassTokens.raised,
      surfaceTint: Colors.transparent,
      onSurface: const Color(0xFFF5F5F5),
      onSurfaceVariant: const Color(0xFFB6C6C6),
      outline: const Color(0xFF919191),
      outlineVariant: const Color(0xFF454545),
    );

    return ThemeData(
      useMaterial3: true,
      // Keep press, hover and focus fills without an expanding tap wave.
      splashFactory: switch (defaultTargetPlatform) {
        TargetPlatform.android || TargetPlatform.windows => NoSplash.splashFactory,
        _ => null,
      },
      // Hover and press fills: plain enough to stay calm, strong enough that
      // every click visibly lands.
      hoverColor: scheme.primary.withValues(alpha: 0.08),
      // Keyboard focus gets its own subtle fill (plus the Material focus
      // overlay on icon buttons) so tabbing through the desktop shell is
      // visible without being loud.
      focusColor: scheme.primary.withValues(alpha: 0.17),
      splashColor: scheme.primary.withValues(alpha: 0.12),
      highlightColor: PearGlassTokens.hairlineTint.withValues(alpha: 0.06),
      colorScheme: scheme,
      // Screens stay transparent so PearBackdrop can paint the canvas (and its
      // watermark) once, behind every route.
      scaffoldBackgroundColor: Colors.transparent,
      iconButtonTheme: IconButtonThemeData(
        style: ButtonStyle(
          mouseCursor: _hand,
          overlayColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.pressed)) {
              return scheme.primary.withValues(alpha: 0.14);
            }
            if (states.contains(WidgetState.focused)) {
              return Colors.white.withValues(alpha: 0.10);
            }
            if (states.contains(WidgetState.hovered)) {
              return Colors.white.withValues(alpha: 0.06);
            }
            return Colors.transparent;
          }),
        ),
      ),
      pageTransitionsTheme: const PageTransitionsTheme(
        builders: {
          TargetPlatform.android: _FastFadePageTransitionsBuilder(),
          TargetPlatform.iOS: _FastFadePageTransitionsBuilder(),
          TargetPlatform.windows: _FastFadePageTransitionsBuilder(),
          TargetPlatform.linux: _FastFadePageTransitionsBuilder(),
          TargetPlatform.macOS: _FastFadePageTransitionsBuilder(),
        },
      ),
      appBarTheme: AppBarTheme(
        // Transparent so the backdrop runs to the top edge instead of
        // stopping at a band behind the bar.
        backgroundColor: Colors.transparent,
        scrolledUnderElevation: 0,
        elevation: 0,
        centerTitle: false,
        titleSpacing: 16,
      ),
      cardTheme: CardThemeData(
        color: surfaceDark,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(PearGlassTokens.r(PearRadius.card)),
          side: BorderSide(
            color: PearGlassTokens.hairlineTint.withValues(
              alpha: PearGlassTokens.edge,
            ),
          ),
        ),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: surfaceHighlight,
        elevation: 4,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(PearGlassTokens.r(PearRadius.sheet)),
          side: BorderSide(color: Colors.white.withValues(alpha: 0.10)),
        ),
        titleTextStyle: const TextStyle(
          fontSize: 19,
          fontWeight: FontWeight.w600,
          letterSpacing: -0.2,
        ),
      ),
      // Desktop menus (menu bar, sort, library profile, right-click context
      // menus) use the same surface as PearGlass popups.
      popupMenuTheme: PopupMenuThemeData(
        color: PearGlassTokens.angularPanel,
        surfaceTintColor: Colors.transparent,
        elevation: 4,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(PearGlassTokens.panelRadius),
          side: BorderSide(
            color: PearGlassTokens.hairlineTint.withValues(alpha: 0.12),
          ),
        ),
        textStyle: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w500),
      ),
      menuTheme: MenuThemeData(
        style: MenuStyle(
          backgroundColor: const WidgetStatePropertyAll(
            PearGlassTokens.angularPanel,
          ),
          surfaceTintColor: const WidgetStatePropertyAll(Colors.transparent),
          elevation: const WidgetStatePropertyAll(4),
          shadowColor: WidgetStatePropertyAll(
            Colors.black.withValues(alpha: 0.45),
          ),
          padding: const WidgetStatePropertyAll(
            EdgeInsets.symmetric(horizontal: 6, vertical: 6),
          ),
          shape: WidgetStatePropertyAll(
            RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(PearGlassTokens.panelRadius),
              side: BorderSide(
                color: PearGlassTokens.hairlineTint.withValues(alpha: 0.12),
              ),
            ),
          ),
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: PearGlassTokens.field,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 14,
          vertical: 12,
        ),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(PearGlassTokens.r(PearRadius.field)),
          borderSide: BorderSide(
            color: Colors.white.withValues(alpha: PearGlassTokens.edge),
          ),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(PearGlassTokens.r(PearRadius.field)),
          borderSide: BorderSide(
            color: Colors.white.withValues(alpha: PearGlassTokens.edge),
          ),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(PearGlassTokens.r(PearRadius.field)),
          borderSide: BorderSide(
            color: scheme.primary.withValues(alpha: 0.6),
            width: 1.5,
          ),
        ),
      ),
      chipTheme: ChipThemeData(
        backgroundColor: Colors.white.withValues(alpha: 0.06),
        selectedColor: scheme.primary.withValues(alpha: 0.18),
        secondarySelectedColor: scheme.primary.withValues(alpha: 0.18),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
        labelStyle: TextStyle(
          fontSize: 12.5,
          fontWeight: FontWeight.w500,
          color: scheme.onSurface,
        ),
        secondaryLabelStyle: TextStyle(
          fontSize: 12.5,
          fontWeight: FontWeight.w600,
          color: scheme.primary,
        ),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(PearGlassTokens.r(20)),
          side: BorderSide(color: Colors.white.withValues(alpha: 0.08)),
        ),
        side: BorderSide(color: Colors.white.withValues(alpha: 0.08)),
        showCheckmark: false,
      ),
      // Desktop scrollbars: thin, rounded, and only visible while the pointer
      // is near them, so long lists keep the borderless card look.
      scrollbarTheme: ScrollbarThemeData(
        thumbColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.dragged) ||
              states.contains(WidgetState.hovered)) {
            return Colors.white.withValues(alpha: 0.30);
          }
          return Colors.white.withValues(alpha: 0.16);
        }),
        thickness: const WidgetStatePropertyAll(6),
        radius: Radius.circular(PearGlassTokens.r(999)),
        trackVisibility: const WidgetStatePropertyAll(false),
        crossAxisMargin: 2,
      ),
      // Tooltips share the popup card material instead of the flat grey
      // Material default, and wait a beat so they do not flash while the
      // pointer crosses a toolbar.
      tooltipTheme: TooltipThemeData(
        waitDuration: const Duration(milliseconds: 420),
        showDuration: const Duration(seconds: 4),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: surfaceHighlight,
          borderRadius: BorderRadius.circular(PearGlassTokens.r(10)),
          border: Border.all(color: Colors.white.withValues(alpha: 0.10)),
        ),
        textStyle: const TextStyle(
          fontSize: 12.5,
          fontWeight: FontWeight.w500,
          color: Colors.white,
        ),
      ),
      // The Explore search bar drops its elevated grey slab and matches the
      // anodized field the library header uses.
      searchBarTheme: SearchBarThemeData(
        elevation: const WidgetStatePropertyAll(0),
        backgroundColor: WidgetStatePropertyAll(
          PearGlassTokens.field,
        ),
        surfaceTintColor: const WidgetStatePropertyAll(Colors.transparent),
        shadowColor: const WidgetStatePropertyAll(Colors.transparent),
        shape: WidgetStatePropertyAll(
          RoundedRectangleBorder(
            borderRadius: BorderRadius.all(Radius.circular(PearGlassTokens.r(14))),
          ),
        ),
        side: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.focused)) {
            return BorderSide(
              color: scheme.primary.withValues(alpha: 0.5),
            );
          }
          return BorderSide(
            color: Colors.white.withValues(alpha: PearGlassTokens.edge),
          );
        }),
        padding: const WidgetStatePropertyAll(
          EdgeInsets.symmetric(horizontal: 12),
        ),
        textStyle: const WidgetStatePropertyAll(TextStyle(fontSize: 14)),
        hintStyle: WidgetStatePropertyAll(
          TextStyle(
            fontSize: 14,
            color: scheme.onSurfaceVariant.withValues(alpha: 0.75),
          ),
        ),
      ),
      // Borderless segmented buttons (the lyrics colour picker) so the last
      // bordered control joins the app's chip language.
      segmentedButtonTheme: SegmentedButtonThemeData(
        style: ButtonStyle(
          mouseCursor: _hand,
          side: const WidgetStatePropertyAll(BorderSide.none),
          backgroundColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.selected)) {
              return scheme.primary.withValues(alpha: 0.20);
            }
            return Colors.white.withValues(alpha: 0.05);
          }),
          foregroundColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.selected)) return scheme.primary;
            return scheme.onSurfaceVariant;
          }),
          textStyle: const WidgetStatePropertyAll(
            TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
          ),
          visualDensity: VisualDensity.compact,
        ),
      ),
      switchTheme: SwitchThemeData(
        thumbColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) {
            return scheme.primary;
          }
          return Colors.white.withValues(alpha: 0.4);
        }),
        trackColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) {
            return scheme.primary.withValues(alpha: 0.25);
          }
          return Colors.white.withValues(alpha: 0.08);
        }),
        trackOutlineColor: const WidgetStatePropertyAll(Colors.transparent),
      ),
      dividerTheme: DividerThemeData(
        color: Colors.white.withValues(alpha: 0.05),
        thickness: 1,
        space: 1,
      ),
      navigationBarTheme: NavigationBarThemeData(
        backgroundColor: surfaceDark,
        elevation: 0,
        height: 65,
        indicatorColor: scheme.primary.withValues(alpha: 0.2),
        labelBehavior: NavigationDestinationLabelBehavior.alwaysShow,
      ),
      snackBarTheme: SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
        backgroundColor:const Color(0xff183038),actionTextColor:scheme.primary,
        contentTextStyle:const TextStyle(color:Colors.white,fontSize:14,height:1.35),
        shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(14)),
      ),
      progressIndicatorTheme:ProgressIndicatorThemeData(color:scheme.primary,linearTrackColor:Colors.white12),
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: surfaceDark,
        constraints: BoxConstraints(maxWidth: 640),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(PearGlassTokens.r(24))),
        ),
      ),
      // Desktop Flutter shows an arrow over buttons by default; the hand
      // tells the user every one of them is clickable.
      textButtonTheme: const TextButtonThemeData(
        style: ButtonStyle(mouseCursor: _hand),
      ),
      filledButtonTheme: const FilledButtonThemeData(
        style: ButtonStyle(mouseCursor: _hand),
      ),
      outlinedButtonTheme: const OutlinedButtonThemeData(
        style: ButtonStyle(mouseCursor: _hand),
      ),
      elevatedButtonTheme: const ElevatedButtonThemeData(
        style: ButtonStyle(mouseCursor: _hand),
      ),
      listTileTheme: ListTileThemeData(
        mouseCursor: WidgetStateMouseCursor.clickable,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(PearGlassTokens.r(8))),
      ),
      iconTheme: IconThemeData(color: scheme.onSurface),
      primaryColor: scheme.primary,
    );
  }

  static final _base = ColorScheme.fromSeed(
    seedColor: PearGlassTokens.brand,
    brightness: Brightness.dark,
  ).copyWith(primary: PearGlassTokens.brand, onPrimary: PearGlassTokens.canvas);

  static ThemeData forArtwork(Color accent) {
    final cached = _cache[accent];
    if (cached != null) return cached;
    final vivid = ArtworkPalette.vivid(accent);
    final scheme = _base.copyWith(
      tertiary: vivid,
      onTertiary: vivid.computeLuminance() > 0.35 ? PearGlassTokens.rail : Colors.white,
    );
    final built = buildFromScheme(scheme);
    // Bounded cache: evict the oldest accent so the cache can't grow without
    // bound as more songs with distinct artwork colours are played.
    if (_cache.length >= _cacheMax) {
      _cache.remove(_cache.keys.first);
    }
    _cache[accent] = built;
    return built;
  }

  void _onPaletteUpdated() {
    final song = _player.currentSong;
    if (song != null && ArtworkPalette.hasResolved(song)) {
      final color = ArtworkPalette.dominantSync(song);
      _apply(color);
    }
  }

  void _onPlayerChanged() {
    final song = _player.currentSong;
    final id = song?.id;
    if (id == _appliedSongId &&
        (song == null || ArtworkPalette.hasResolved(song))) {
      return;
    }
    _appliedSongId = id;
    if (song == null) {
      // Nothing playing -> back to the default accent.
      _apply(ArtworkPalette.fallback);
      return;
    }
    ArtworkPalette.dominant(song).then((color) {
      if (_appliedSongId == id) _apply(color);
    });
  }

  /// Forces the theme to re-resolve from the current song. Called on app
  /// resume so the colour scheme is restored even if caches were cleared.
  void reapply() {
    _appliedSongId = null;
    _onPlayerChanged();
  }

  void _apply(Color accent) {
    final next = forArtwork(accent);
    if (!identical(next, _theme)) {
      _theme = next;
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _appliedSongId = null;
    _player.removeListener(_onPlayerChanged);
    ArtworkPalette.paletteNotifier.removeListener(_onPaletteUpdated);
    super.dispose();
  }
}

/// Lightweight 150ms opacity fade transition for zero-lag 60fps route pushes.
class _FastFadePageTransitionsBuilder extends PageTransitionsBuilder {
  const _FastFadePageTransitionsBuilder();

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    return FadeTransition(
      opacity: CurvedAnimation(
        parent: animation,
        curve: Curves.easeOutQuad,
        reverseCurve: Curves.easeInQuad,
      ),
      child: child,
    );
  }
}

/// The pointing hand over anything enabled to click, the arrow when disabled
/// (a WidgetStateMouseCursor is itself a WidgetStateProperty).
const WidgetStateMouseCursor _hand = WidgetStateMouseCursor.clickable;
