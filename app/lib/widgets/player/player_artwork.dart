import 'dart:ui' as ui;
import 'package:flutter/material.dart';

import '../../theme/glass.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../controllers/app_controller.dart';
import '../../models/song.dart';
import '../../services/artwork_palette.dart';
import '../../services/artwork_service.dart';
import '../../services/lyrics_display.dart';
import '../../services/player_service.dart';
import '../../services/screen_awake.dart';
import '../../services/video_service.dart';
import 'lyric_sync_sheet.dart';
import 'lyrics_view.dart';
import 'visual_synthesizer_bar.dart';
import '../tactile_button.dart';

/// Large album artwork container with rounded corners, ambient accent glow,
/// and synchronized lyrics toggle display.
class PlayerArtwork extends StatefulWidget {
  static final ValueNotifier<bool> showLyricsNotifier = ValueNotifier<bool>(false);
  static bool get isLyricsShowing => showLyricsNotifier.value;
  static void closeLyrics() => showLyricsNotifier.value = false;
  static void toggleLyrics() => showLyricsNotifier.value = !showLyricsNotifier.value;

  final Song? song;
  final Uint8List? artwork;
  final String? networkUrl;
  final double size;
  final Color? accent;

  /// Offers the video button for a song that has a picture. Only the layouts
  /// that can show the video in the artwork's place turn this on.
  final bool videoEnabled;

  /// The video and lyrics buttons in the corner. Off where the page has its
  /// own view tabs (the new player).
  final bool viewButtons;
  const PlayerArtwork({
    super.key,
    this.song,
    this.artwork,
    this.networkUrl,
    this.size = 240,
    this.accent,
    this.videoEnabled = false,
    this.viewButtons = true,
  });

  @override
  State<PlayerArtwork> createState() => _PlayerArtworkState();
}

class _PlayerArtworkState extends State<PlayerArtwork> with SingleTickerProviderStateMixin {
  late final AnimationController _lyricsAnimController;
  late final Animation<double> _blurAnimation;
  late final Animation<double> _lyricsAnimation;
  late final Animation<double> _syncAnimation;

  int _lyricsVersion = 0;
  final GlobalKey _visualizerKey = GlobalKey();

  @override
  void initState() {
    super.initState();
    _lyricsAnimController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 140),
      reverseDuration: const Duration(milliseconds: 110),
      value: _lyricsShown ? 1.0 : 0.0,
    );

    // Snappy, front-loaded curves:
    // Blur layer softens into frosted glass immediately
    _blurAnimation = CurvedAnimation(
      parent: _lyricsAnimController,
      curve: Curves.easeOutQuad,
      reverseCurve: Curves.easeInQuad,
    );

    // Lyrics fade in closely behind the blur (starting at ~11ms)
    _lyricsAnimation = CurvedAnimation(
      parent: _lyricsAnimController,
      curve: const Interval(0.08, 1.0, curve: Curves.easeOutQuad),
      reverseCurve: const Interval(0.0, 0.70, curve: Curves.easeInQuad),
    );

    // Sync button animates with lyrics
    _syncAnimation = CurvedAnimation(
      parent: _lyricsAnimController,
      curve: const Interval(0.08, 1.0, curve: Curves.easeOutQuad),
      reverseCurve: const Interval(0.0, 0.70, curve: Curves.easeInQuad),
    );

    PlayerArtwork.showLyricsNotifier.addListener(_onLyricsVisibilityChanged);
    ArtworkPalette.paletteNotifier.addListener(_onPaletteUpdated);
    // The visualizer follows the lyrics text colour setting.
    LyricsDisplay.mode.addListener(_onPaletteUpdated);
    LyricsDisplay.keepScreenOn.addListener(_updateScreenAwake);
  }

  bool _useSynthesizer = false;

  /// Keeps the screen on while this card shows lyrics or the visualizer
  /// (when the Lyrics Options toggle allows it).
  void _updateScreenAwake() {
    ScreenAwake.hold(
      this,
      mounted &&
          widget.song != null &&
          LyricsDisplay.keepScreenOn.value &&
          (_useSynthesizer || _lyricsShown),
    );
  }

  /// Whether this card shows the lyrics. A page with its own view tabs (the
  /// new player) shows them elsewhere, so its card stays the cover and does
  /// no lyrics work, even while it slides out as the lyrics come in.
  bool get _lyricsShown =>
      widget.viewButtons && PlayerArtwork.showLyricsNotifier.value;

  void _onPaletteUpdated() {
    if (mounted) setState(() {});
  }

  void _onLyricsVisibilityChanged() {
    if (!mounted) return;
    _updateScreenAwake();
    if (_lyricsShown) {
      _lyricsAnimController.forward();
    } else {
      _lyricsAnimController.reverse();
    }
  }

  @override
  void dispose() {
    PlayerArtwork.showLyricsNotifier.removeListener(_onLyricsVisibilityChanged);
    ArtworkPalette.paletteNotifier.removeListener(_onPaletteUpdated);
    LyricsDisplay.mode.removeListener(_onPaletteUpdated);
    LyricsDisplay.keepScreenOn.removeListener(_updateScreenAwake);
    ScreenAwake.hold(this, false);
    _lyricsAnimController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final radius = BorderRadius.circular(10);
    final size = widget.size;
    final song = widget.song;
    final networkUrl = widget.networkUrl;
    final artwork = widget.artwork;
    final baseShadowColor = (widget.accent ?? scheme.primary);
    final isAccentDark = ThemeData.estimateBrightnessForColor(baseShadowColor) == Brightness.dark;
    final isLight = ArtworkPalette.prefersDarkText(song);
    // The colour the lyrics text actually uses (the Lyrics text colour
    // setting can override the cover's guess): the card behind the lyrics,
    // the visualizer and the border all follow it.
    final darkText = LyricsDisplay.resolveDarkText(
      mode: LyricsDisplay.mode.value,
      artworkPrefersDarkText: isLight,
    );
    final useSynthesizer = context.select<AppController?, bool>(
      (c) => (c?.identity.synthesizerBar ?? false) && !(c?.identity.reducedEffects ?? false),
    );
    _useSynthesizer = useSynthesizer;
    _updateScreenAwake();

    final songArt = song?.artwork;
    final isNetwork = networkUrl != null || (songArt != null && songArt.startsWith('http'));
    final rawNetworkUrl = networkUrl ?? (isNetwork ? songArt : null);
    final effectiveNetworkUrl = rawNetworkUrl != null && rawNetworkUrl.isNotEmpty
        ? ArtworkService.optimizeArtworkUrl(rawNetworkUrl)
        : null;
    // Cached bytes paint immediately; the FutureBuilder below decodes in the
    // background otherwise. Decoding base64 in build would stall the first
    // frame for artwork that scrolled out of the byte cache.
    final initialBytes = artwork ?? (song != null ? ArtworkPalette.cachedBytes(song) : null);
    final dpr = MediaQuery.maybeOf(context)?.devicePixelRatio ?? 1.0;
    final targetPx = (size * dpr).round().clamp(96, 768);

    final Widget imageWidget;
    if (effectiveNetworkUrl != null && effectiveNetworkUrl.isNotEmpty) {
      imageWidget = Image.network(
        effectiveNetworkUrl,
        key: ValueKey('net_$effectiveNetworkUrl'),
        width: size,
        height: size,
        cacheWidth: targetPx,
        fit: BoxFit.cover,
        alignment: Alignment.center,
        gaplessPlayback: true,
        frameBuilder: (context, child, frame, wasSynchronouslyLoaded) {
          if (frame != null && song != null && !ArtworkPalette.hasResolved(song)) {
            ArtworkPalette.dominant(song);
          }
          return child;
        },
        errorBuilder: (_, _, _) {
          if (rawNetworkUrl != null && rawNetworkUrl != effectiveNetworkUrl) {
            return Image.network(
              rawNetworkUrl,
              width: size,
              height: size,
              cacheWidth: targetPx,
              fit: BoxFit.cover,
              alignment: Alignment.center,
              errorBuilder: (_, _, _) => _placeholder(scheme),
            );
          }
          return _placeholder(scheme);
        },
      );
    } else if (initialBytes != null && initialBytes.isNotEmpty) {
      imageWidget = Image.memory(
        initialBytes,
        key: ValueKey('mem_${song?.id ?? initialBytes.hashCode}'),
        width: size,
        height: size,
        cacheWidth: targetPx,
        fit: BoxFit.cover,
        alignment: Alignment.center,
        gaplessPlayback: true,
        errorBuilder: (_, _, _) => _placeholder(scheme),
      );
    } else if (song != null) {
      imageWidget = FutureBuilder<Uint8List?>(
        key: ValueKey('async_${song.id}'),
        future: ArtworkPalette.bytesAsync(song),
        initialData: initialBytes,
        builder: (context, snapshot) {
          final bytes = snapshot.data ?? initialBytes;
          if (bytes == null || bytes.isEmpty) return _placeholder(scheme);
          return Image.memory(
            bytes,
            width: size,
            height: size,
            cacheWidth: targetPx,
            fit: BoxFit.cover,
            alignment: Alignment.center,
            gaplessPlayback: true,
            errorBuilder: (_, _, _) => _placeholder(scheme),
          );
        },
      );
    } else {
      imageWidget = _placeholder(scheme);
    }

    // The same provider (so the same cached decode) the card's image uses.
    final ImageProvider? coverProvider = effectiveNetworkUrl != null &&
            effectiveNetworkUrl.isNotEmpty
        ? ResizeImage.resizeIfNeeded(
            targetPx, null, NetworkImage(effectiveNetworkUrl))
        : (initialBytes != null && initialBytes.isNotEmpty
            ? ResizeImage.resizeIfNeeded(
                targetPx, null, MemoryImage(initialBytes))
            : null);

    final currentArtKey = effectiveNetworkUrl ??
        (song?.id ?? (initialBytes != null ? '${initialBytes.hashCode}' : 'placeholder'));

    final crossfadeImage = AnimatedSwitcher(
      duration: const Duration(milliseconds: 200),
      switchInCurve: Curves.easeOut,
      switchOutCurve: Curves.easeIn,
      layoutBuilder: (currentChild, previousChildren) {
        return Stack(
          fit: StackFit.expand,
          children: [
            ...previousChildren,
            ?currentChild,
          ],
        );
      },
      child: KeyedSubtree(
        key: ValueKey(currentArtKey),
        child: SizedBox.expand(child: imageWidget),
      ),
    );

    final playerService = context.read<PlayerService?>();
    // Whether there is a real cover to work with. Songs without artwork fall
    // back to [_placeholder], and blurring that placeholder glyph for the
    // lyrics backdrop smeared it into two soft blobs that read as a glow
    // floating well away from the lyric line, so those songs get a flat panel
    // instead of a blurred image.
    final hasArtwork = effectiveNetworkUrl != null ||
        (initialBytes?.isNotEmpty ?? false) ||
        (song?.artwork?.isNotEmpty ?? false);

    // Low-res blurred cover for the lyrics backdrop: 96 px decoded with
    // sigma 6 looks identical to blurring the 768 px cover at sigma 18 while
    // using ~64x less GPU blur memory.
    Widget? lowResBackdropImage;
    if (song != null && playerService != null && hasArtwork) {
      if (effectiveNetworkUrl != null && effectiveNetworkUrl.isNotEmpty) {
        lowResBackdropImage = Image.network(
          effectiveNetworkUrl,
          width: size,
          height: size,
          cacheWidth: 96,
          fit: BoxFit.cover,
          alignment: Alignment.center,
          gaplessPlayback: true,
          errorBuilder: (_, _, _) => _placeholder(scheme),
        );
      } else if (initialBytes != null && initialBytes.isNotEmpty) {
        lowResBackdropImage = Image.memory(
          initialBytes,
          width: size,
          height: size,
          cacheWidth: 96,
          fit: BoxFit.cover,
          alignment: Alignment.center,
          gaplessPlayback: true,
          errorBuilder: (_, _, _) => _placeholder(scheme),
        );
      } else {
        lowResBackdropImage = FutureBuilder<Uint8List?>(
          key: ValueKey('blur_async_${song.id}'),
          future: ArtworkPalette.bytesAsync(song),
          builder: (context, snapshot) {
            final bytes = snapshot.data;
            if (bytes == null || bytes.isEmpty) return _placeholder(scheme);
            return Image.memory(
              bytes,
              width: size,
              height: size,
              cacheWidth: 96,
              fit: BoxFit.cover,
              alignment: Alignment.center,
              gaplessPlayback: true,
              errorBuilder: (_, _, _) => _placeholder(scheme),
            );
          },
        );
      }
    }

    final Widget? glassBackdrop = lowResBackdropImage != null
        ? RepaintBoundary(
            child: ClipRRect(
              borderRadius: radius,
              clipBehavior: Clip.antiAlias,
              child: Transform.scale(
                scale: 1.15,
                child: ImageFiltered(
                  imageFilter: ui.ImageFilter.blur(sigmaX: 6, sigmaY: 6),
                  child: lowResBackdropImage,
                ),
              ),
            ),
          )
        : null;

    return Stack(
      alignment: Alignment.center,
      children: [
        RepaintBoundary(
          child: Container(
            width: size,
            height: size,
            decoration: BoxDecoration(
              borderRadius: radius,
              border: Border.all(
                color: Colors.white.withValues(alpha: 0.18),
                width: 1.0,
              ),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.30),
                  blurRadius: 16.0,
                  offset: const Offset(0, 8),
                ),
              ],
            ),
            child: ClipRRect(
              borderRadius: radius,
              clipBehavior: Clip.antiAlias,
              child: AnimatedBuilder(
                animation: _lyricsAnimController,
                child: glassBackdrop,
                builder: (context, cachedBackdrop) {
                  final isLyricsActive = _lyricsAnimController.value > 0.0;
                  final isLyricsFullyOpen = _lyricsShown;
                  final visualizer = playerService == null
                      ? const SizedBox.shrink()
                      : ArtworkVisualizer(
                          key: _visualizerKey,
                          player: playerService,
                          accentColor: baseShadowColor,
                          onBrightArt: darkText,
                          cover: coverProvider,
                        );

                  return Stack(
                    fit: StackFit.expand,
                    children: [
                      RepaintBoundary(
                        child: Stack(
                            fit: StackFit.expand,
                            children: [
                      crossfadeImage,
                      if (cachedBackdrop != null && isLyricsActive)
                        FadeTransition(
                          opacity: _blurAnimation,
                          child: IgnorePointer(
                            ignoring: !isLyricsFullyOpen,
                            child: cachedBackdrop,
                          ),
                        ),
                      // No cover to blur: settle the placeholder into a flat
                      // panel so the lyrics sit on something calm.
                      if (!hasArtwork &&
                          song != null &&
                          playerService != null &&
                          isLyricsActive)
                        FadeTransition(
                          opacity: _blurAnimation,
                          child: IgnorePointer(
                            child: Container(
                              color: scheme.surfaceContainerHighest
                                  .withValues(alpha: 0.94),
                            ),
                          ),
                        ),
                      // Evens the blurred cover out towards the side the text
                      // stands against: a light wash behind dark text, a dark
                      // one behind white text. A cover with both a black and
                      // a white part (a dark figure on a white page) otherwise
                      // leaves either text colour unreadable on one of them.
                      if (cachedBackdrop != null && isLyricsActive)
                        FadeTransition(
                          opacity: _blurAnimation,
                          child: IgnorePointer(
                            child: Container(
                              color: darkText
                                  ? Colors.white.withValues(alpha: 0.55)
                                  : Colors.black.withValues(alpha: 0.42),
                            ),
                          ),
                        ),
                            ],
                        ),
                      ),
                      // Equalizer spectrum visualizer stacked behind lyrics and border.
                      // The key keeps the same visualizer (and its bars) when
                      // the lyrics mask is added or removed around it.
                      if (song != null && playerService != null && useSynthesizer)
                        Positioned.fill(
                          child: IgnorePointer(
                            ignoring: isLyricsFullyOpen,
                            // With lyrics showing, the bars keep their full
                            // height but fade towards their tips, where a long
                            // line can overlap them, so the text stays
                            // readable on top.
                            // (The mask is only added while lyrics show, so
                            // the visualizer alone costs no extra layer.)
                            child: isLyricsActive
                                ? ShaderMask(
                                    blendMode: BlendMode.dstIn,
                                    shaderCallback: (rect) {
                                      final top = 1 -
                                          0.65 * _lyricsAnimController.value;
                                      return LinearGradient(
                                        begin: Alignment.topCenter,
                                        end: Alignment.bottomCenter,
                                        colors: [
                                          Colors.white.withValues(alpha: top),
                                          Colors.white.withValues(alpha: top),
                                          Colors.white,
                                        ],
                                        stops: const [0.0, 0.66, 0.9],
                                      ).createShader(rect);
                                    },
                                    child: visualizer,
                                  )
                                : visualizer,
                          ),
                        ),
                      if (song != null && playerService != null)
                        Visibility(
                          visible: isLyricsActive,
                          maintainState: true,
                          child: FadeTransition(
                            opacity: _lyricsAnimation,
                            child: LyricsView(
                              key: ValueKey('lyrics_${song.id}_$_lyricsVersion'),
                              song: song,
                              player: playerService,
                              accent: widget.accent,
                              size: size,
                              isVisible: isLyricsFullyOpen,
                            ),
                          ),
                        ),
                      // Razor-thin crisp border framing the big artwork
                      Positioned.fill(
                        child: IgnorePointer(
                          child: Container(
                            decoration: BoxDecoration(
                              borderRadius: radius,
                              border: Border.all(
                                color: (isLyricsFullyOpen && darkText)
                                    ? Colors.black.withValues(alpha: 0.12)
                                    : (isLyricsFullyOpen
                                        ? Colors.white.withValues(alpha: 0.22)
                                        : Colors.white.withValues(alpha: 0.16)),
                                width: 1.0,
                              ),
                            ),
                          ),
                        ),
                      ),
                      if (song != null && playerService != null)
                        Positioned(
                          top: 10,
                          left: 10,
                          child: FadeTransition(
                            opacity: _syncAnimation,
                            child: IgnorePointer(
                              ignoring: !isLyricsFullyOpen,
                              child: PlayerPillButton(
                                tooltip: 'Lyrics options',
                                activeColor: baseShadowColor,
                                isActive: false,
                                onTap: () {
                                  showLyricSyncSheet(
                                    context,
                                    song: song,
                                    player: playerService,
                                    onLyricsUpdated: () {
                                      setState(() {
                                        _lyricsVersion++;
                                      });
                                    },
                                  );
                                },
                                child: const Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(
                                      Icons.tune_rounded,
                                      size: 13,
                                      color: Colors.white,
                                    ),
                                    SizedBox(width: 4.5),
                                    Text(
                                      'Options',
                                      style: TextStyle(
                                        fontSize: 11,
                                        fontWeight: FontWeight.w600,
                                        color: Colors.white,
                                        letterSpacing: 0.2,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                      if (song != null &&
                          playerService != null &&
                          widget.viewButtons)
                        Positioned(
                          top: 10,
                          right: 10,
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (widget.videoEnabled &&
                                  (context
                                          .watch<VideoService?>()
                                          ?.canOffer(song) ??
                                      false)) ...[
                                PlayerPillButton(
                                  isCircle: true,
                                  activeColor: baseShadowColor,
                                  tooltip: 'Show video',
                                  onTap: () {
                                    PlayerArtwork.closeLyrics();
                                    context.read<VideoService>().show();
                                  },
                                  child: Icon(
                                    Icons.videocam_rounded,
                                    size: 16,
                                    color: Colors.white.withValues(alpha: 0.90),
                                  ),
                                ),
                                const SizedBox(width: 8),
                              ],
                              PlayerPillButton(
                                isCircle: true,
                                isActive: isLyricsFullyOpen,
                                tooltip: isLyricsFullyOpen ? 'Show album artwork' : 'Show lyrics',
                                activeColor: baseShadowColor,
                                onTap: () {
                                  final willOpen = !isLyricsFullyOpen;
                                  if (willOpen) {
                                    PlayerArtwork.showLyricsNotifier.value = true;
                                  } else {
                                    PlayerArtwork.closeLyrics();
                                  }
                                },
                                child: AnimatedSwitcher(
                                  duration: const Duration(milliseconds: 90),
                                  transitionBuilder: (child, anim) => FadeTransition(
                                    opacity: anim,
                                    child: child,
                                  ),
                                  child: Icon(
                                    isLyricsFullyOpen ? Icons.image_rounded : Icons.lyrics_rounded,
                                    key: ValueKey(isLyricsFullyOpen),
                                    size: 16,
                                    color: isLyricsFullyOpen
                                        ? (isAccentDark ? Colors.white : const Color(0xFF141416))
                                        : Colors.white.withValues(alpha: 0.90),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                    ],
                  );
                },
              ),
            ),
          ),
        ),
      ],
    );

  }

  Widget _placeholder(ColorScheme scheme) {
    final size = widget.size;
    return Container(
      width: size,
      height: size,
      color: scheme.surfaceContainerHighest,
      child: Icon(
        Icons.music_note,
        size: size * 0.45,

        color: scheme.onSurfaceVariant,
      ),
    );
  }
}

/// Artwork wrapped in a Hero tag to animate from the bottom bar into the
/// player screen.
class PlayerArtworkHero extends StatelessWidget {
  final Song song;
  final Uint8List? artwork;
  final double size;
  final Color? accent;
  final bool videoEnabled;
  final bool viewButtons;

  const PlayerArtworkHero({
    super.key,
    required this.song,
    this.artwork,
    this.size = 240,
    this.accent,
    this.videoEnabled = false,
    this.viewButtons = true,
  });

  @override
  Widget build(BuildContext context) {
    final isNetwork = song.artwork != null && song.artwork!.startsWith('http');
    return Material(
      type: MaterialType.transparency,
      child: PlayerArtwork(
        song: song,
        artwork: isNetwork ? null : artwork,
        networkUrl: isNetwork ? song.artwork : null,
        size: size,
        accent: accent,
        videoEnabled: videoEnabled,
        viewButtons: viewButtons,
      ),
    );
  }
}

/// Song title, artist/device info line, and favorite toggle button.
class PlayerSongInfo extends StatelessWidget {
  final Song song;

  /// One short row (save or radio button, title over the source line, favourite)
  /// that fits the player's top bar, for a screen with no height to spare.
  final bool compact;
  const PlayerSongInfo({super.key, required this.song, this.compact = false});

  @override
  Widget build(BuildContext context) {
    final controller = context.read<AppController>();
    final isFav = context.select<AppController, bool>(
      (c) => c.isFavorite(song.id),
    );
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isStream = song.sourceDeviceId == 'stream';
    final route = context.select<PlayerService, StreamRouteType>(
      (p) => p.currentRouteType,
    );
    final isConnecting = context.select<PlayerService, bool>(
      (p) => p.isBufferingNext,
    );

    if (compact) {
      return Row(
        children: [
          if (isStream)
            TactileIconButton(
              icon: Icon(
                Icons.download_rounded,
                color: theme.colorScheme.primary,
              ),
              tooltip: 'Save to library',
              onPressed: () => controller.saveStreamToLibrary(song),
            )
          else
            TactileIconButton(
              icon: Icon(
                Icons.sensors_rounded,
                color: theme.colorScheme.onSurfaceVariant,
              ),
              tooltip: 'Start Radio mix',
              onPressed: () => controller.startRadio(song),
            ),
          Expanded(
            child: InkWell(
              mouseCursor: WidgetStateMouseCursor.clickable,
              borderRadius: BorderRadius.circular(PearGlassTokens.r(8)),
              onTap: () => _copyTitle(context, song.title),
              onLongPress: () => _copyTitle(context, song.title),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    song.title,
                    textAlign: TextAlign.center,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                      letterSpacing: -0.2,
                    ),
                  ),
                  // Just the title, level with the buttons beside it; the
                  // source line only appears while a stream connects.
                  if (isStream && isConnecting)
                    _buildSourceInfo(
                      context,
                      isStream,
                      route,
                      isConnecting,
                      scheme,
                      theme,
                    ),
                ],
              ),
            ),
          ),
          TactileIconButton(
            icon: Icon(
              isFav ? Icons.favorite : Icons.favorite_border,
              color: isFav
                  ? theme.colorScheme.primary
                  : theme.colorScheme.onSurfaceVariant,
            ),
            tooltip: isFav ? 'Remove from favorites' : 'Add to favorites',
            onPressed: () => controller.toggleFavorite(song.id, song: song),
          ),
        ],
      );
    }

    // A small read-out above the title, like a status line on a console:
    // stripe mark, NOW PLAYING and the queue position.
    final kicker = MediaQuery.sizeOf(context).height >= 600;
    final queueLength = context.select<PlayerService, int>(
      (p) => p.queue.length,
    );
    final queuePos = context.select<PlayerService, int>((p) => p.queueIndex);
    return ConstrainedBox(
      constraints: BoxConstraints(
        minHeight: 96,
        maxHeight: kicker ? 134 : 114,
      ),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          if (kicker)
            Padding(
              padding: const EdgeInsets.only(bottom: 2),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Text(
                    // The figure is the place in the queue, not the list
                    // number, so it says so.
                    queueLength > 0 ? 'NOW PLAYING  ·  QUEUE' : 'NOW PLAYING',
                    style: TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.w600,
                      letterSpacing: 1.6,
                      color: Colors.white.withValues(alpha: 0.45),
                    ),
                  ),
                  if (queueLength > 0) ...[
                    const SizedBox(width: 12),
                    // Position as a big figure over a small total, like a
                    // module's "3/3" read-out.
                    Text.rich(
                      TextSpan(
                        children: [
                          TextSpan(
                            text: (queuePos + 1).toString().padLeft(2, '0'),
                            style: const TextStyle(
                              fontSize: 17,
                              fontWeight: FontWeight.w700,
                              height: 1,
                            ),
                          ),
                          TextSpan(
                            text: ' /${queueLength.toString().padLeft(2, '0')}',
                            style: TextStyle(
                              fontSize: 10,
                              fontWeight: FontWeight.w600,
                              color: Colors.white.withValues(alpha: 0.45),
                            ),
                          ),
                        ],
                      ),
                      style: const TextStyle(
                        fontFeatures: [FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 58, maxHeight: 72),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                if (isStream)
                  TactileIconButton(
                    icon: Icon(
                      Icons.download_rounded,
                      color: theme.colorScheme.primary,
                    ),
                    tooltip: 'Save to library',
                    onPressed: () => controller.saveStreamToLibrary(song),
                  )
                else
                  TactileIconButton(
                    icon: Icon(
                      Icons.sensors_rounded,
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                    tooltip: 'Start Radio mix',
                    onPressed: () => controller.startRadio(song),
                  ),
                Expanded(
                  child: Tooltip(
                    message: 'Tap or long-press to copy title',
                    child: InkWell(
                      mouseCursor: WidgetStateMouseCursor.clickable,
                      borderRadius: BorderRadius.circular(PearGlassTokens.r(8)),
                      onTap: () => _copyTitle(context, song.title),
                      onLongPress: () => _copyTitle(context, song.title),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 6),
                        child: Center(
                          child: Text(
                            song.title,
                            textAlign: TextAlign.center,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.headlineSmall?.copyWith(
                              height: 1.24,
                              fontWeight: FontWeight.w600,
                              letterSpacing: -0.3,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                TactileIconButton(
                  icon: Icon(
                    isFav ? Icons.favorite : Icons.favorite_border,
                    color: isFav
                        ? theme.colorScheme.primary
                        : theme.colorScheme.onSurfaceVariant,
                  ),
                  tooltip: isFav ? 'Remove from favorites' : 'Add to favorites',
                  onPressed: () => controller.toggleFavorite(song.id, song: song),
                ),
              ],
            ),
          ),
          const SizedBox(height: 6),
          _buildSourceInfo(
            context,
            isStream,
            route,
            isConnecting,
            scheme,
            theme,
          ),
        ],
      ),
    );
  }

  Widget _buildSourceInfo(
    BuildContext context,
    bool isStream,
    StreamRouteType route,
    bool isConnecting,
    ColorScheme scheme,
    ThemeData theme,
  ) {
    final Widget content;

    if (isStream && isConnecting) {
      content = Row(
        key: const ValueKey('source_buffering'),
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            width: 8,
            height: 8,
            child: CircularProgressIndicator(
              strokeWidth: 1.5,
              color: scheme.primary,
            ),
          ),
          const SizedBox(width: 6),
          Text(
            'Connecting...',
            style: theme.textTheme.bodyMedium?.copyWith(
              color: scheme.primary,
              fontWeight: FontWeight.w500,
            ),
          ),
        ],
      );
    } else if (isStream) {
      // A streamed song says nothing here: the radio label is gone.
      content = const SizedBox.shrink(key: ValueKey('source_stream'));
    } else {
      final label = song.sourceDeviceId == null ? 'Local Library' : 'Shared from peer';
      content = Row(
        key: ValueKey('source_local_${song.id}'),
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            song.sourceDeviceId == null ? Icons.folder_outlined : Icons.devices_rounded,
            size: 14,
            color: scheme.onSurfaceVariant,
          ),
          const SizedBox(width: 5),
          Text(
            label,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
        ],
      );
    }


    return SizedBox(
      height: 26,
      child: Center(
        child: AnimatedSwitcher(
          duration: const Duration(milliseconds: 200),
          switchInCurve: Curves.easeOut,
          switchOutCurve: Curves.easeIn,
          child: content,
        ),
      ),
    );
  }

  static Future<void> _copyTitle(BuildContext context, String title) async {
    await Clipboard.setData(ClipboardData(text: title));
    if (context.mounted) {
      ScaffoldMessenger.of(context).hideCurrentSnackBar();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Copied "$title" to clipboard'),
          duration: const Duration(seconds: 2),
          behavior: SnackBarBehavior.floating,
        ),
      );
    }
  }
}

class PlayerPillButton extends StatefulWidget {
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  final Widget child;
  final String? tooltip;
  final Color activeColor;
  final bool isCircle;
  final bool isActive;

  const PlayerPillButton({
    super.key,
    required this.onTap,
    this.onLongPress,
    required this.child,
    required this.activeColor,
    this.tooltip,
    this.isCircle = false,
    this.isActive = false,
  });

  @override
  State<PlayerPillButton> createState() => _PlayerPillButtonState();
}

class _PlayerPillButtonState extends State<PlayerPillButton> {
  bool _isPressed = false;
  bool _isHovered = false;

  @override
  Widget build(BuildContext context) {
    final pillRadius = widget.isCircle ? BorderRadius.circular(PearGlassTokens.r(20)) : BorderRadius.circular(PearGlassTokens.r(16));
    final accent = widget.activeColor;
    final isActive = widget.isActive;

    final Color bgColor;
    final Color borderColor;
    final Color shadowColor;

    if (isActive) {
      bgColor = _isPressed
          ? accent.withValues(alpha: 0.90)
          : (_isHovered ? accent.withValues(alpha: 0.96) : accent);
      borderColor = Colors.white.withValues(alpha: _isHovered ? 0.45 : 0.30);
      shadowColor = accent.withValues(alpha: 0.40);
    } else {
      bgColor = Colors.black.withValues(
        alpha: _isPressed ? 0.62 : (_isHovered ? 0.52 : 0.42),
      );
      borderColor = Colors.white.withValues(
        alpha: _isHovered ? 0.34 : 0.26,
      );
      shadowColor = Colors.black.withValues(alpha: 0.25);
    }

    Widget button = MouseRegion(
      onEnter: (_) => setState(() => _isHovered = true),
      onExit: (_) => setState(() => _isHovered = false),
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTapDown: (_) => setState(() => _isPressed = true),
        onTapUp: (_) {
          TactileFeedback.click();
          setState(() => _isPressed = false);
          widget.onTap();
        },
        onTapCancel: () => setState(() => _isPressed = false),
        onLongPress: widget.onLongPress != null
            ? () {
                TactileFeedback.click();
                widget.onLongPress!();
              }
            : null,
        behavior: HitTestBehavior.opaque,
        child: AnimatedScale(
          scale: _isPressed ? 0.92 : (_isHovered ? 1.05 : 1.0),
          duration: const Duration(milliseconds: 90),
          curve: Curves.easeOutQuad,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 100),
            curve: Curves.easeOutQuad,
            padding: widget.isCircle
                ? const EdgeInsets.all(7.5)
                : const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
            decoration: BoxDecoration(
              shape: BoxShape.rectangle,
              borderRadius: pillRadius,
              color: bgColor,
              border: Border.all(
                color: borderColor,
                width: 1.0,
              ),
              boxShadow: [
                BoxShadow(
                  color: shadowColor,
                  blurRadius: 6.0,
                  offset: const Offset(0, 2),
                ),
              ],
            ),
            child: widget.child,
          ),
        ),
      ),
    );

    if (widget.tooltip != null) {
      button = Tooltip(message: widget.tooltip!, child: button);
    }
    return button;
  }
}

/// Fades the outer [width] pixels of [child] to transparent on all four sides,
/// so a card dissolves into the glow and page behind it instead of ending in a
/// hard edge. Two nested masks (one per axis); callers keep it around static
/// layers or a video, never around a 60 fps painter.
class EdgeFeather extends StatelessWidget {
  final double width;
  final Widget child;
  const EdgeFeather({super.key, this.width = 16, required this.child});

  static const _clear = Color(0x00FFFFFF);

  static ui.Shader _mask(Rect rect, double feather, Axis axis) {
    final horizontal = axis == Axis.horizontal;
    final f = (feather / (horizontal ? rect.width : rect.height)).clamp(0.0, 0.5);
    return LinearGradient(
      begin: horizontal ? Alignment.centerLeft : Alignment.topCenter,
      end: horizontal ? Alignment.centerRight : Alignment.bottomCenter,
      colors: const [_clear, Colors.white, Colors.white, _clear],
      stops: [0.0, f, 1 - f, 1.0],
    ).createShader(rect);
  }

  @override
  Widget build(BuildContext context) {
    return ShaderMask(
      blendMode: BlendMode.dstIn,
      shaderCallback: (rect) => _mask(rect, width, Axis.horizontal),
      child: ShaderMask(
        blendMode: BlendMode.dstIn,
        shaderCallback: (rect) => _mask(rect, width, Axis.vertical),
        child: child,
      ),
    );
  }
}
