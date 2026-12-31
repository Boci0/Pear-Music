import 'player/player_preview.dart';
import 'package:flutter/material.dart';
import '../theme/glass.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../controllers/app_controller.dart';
import '../services/player_service.dart';
import 'about_dialog.dart';
import 'import_export_sheet.dart';
import 'player/equalizer_dialog.dart';
import 'player/playback_speed_dialog.dart';

/// Classic desktop menu bar for wide windows. Deliberately app-level only:
/// navigation lives in the side rail and transport lives on the Now Playing
/// pane, so the menus never repeat either.
class PearMenuBar extends StatelessWidget {
  const PearMenuBar({super.key});

  static ButtonStyle get _itemStyle => ButtonStyle(
    overlayColor: WidgetStateProperty.resolveWith((states)=>states.contains(WidgetState.hovered)||states.contains(WidgetState.focused)?const Color(0x2263f2c6):null),
    minimumSize: const WidgetStatePropertyAll(Size(218, 42)),
    padding: const WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 12)),
    visualDensity: VisualDensity.compact,
    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    shape: WidgetStatePropertyAll(
      RoundedRectangleBorder(
        borderRadius: BorderRadius.all(Radius.circular(PearGlassTokens.r(10))),
      ),
    ),
  );

  static ButtonStyle get _topStyle => ButtonStyle(
    minimumSize: WidgetStatePropertyAll(Size(0, 32)),
    padding: WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 12)),
    visualDensity: VisualDensity.compact,
    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    shape: WidgetStatePropertyAll(
      RoundedRectangleBorder(
        borderRadius: BorderRadius.all(Radius.circular(PearGlassTokens.r(8))),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final controller = context.read<AppController>();
    final player = context.watch<PlayerService>();
    final theme = Theme.of(context);
    final preview=PlayerPreview.of(context);
    MenuController? opener(String name)=>preview?.menu==name?preview?.menuController:null;
    void previewOnly()=>ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('This action is disabled in Pear Gallery.')));

    Widget check() =>
        Icon(Icons.check_rounded, size: 16, color: theme.colorScheme.primary);

    final loopLabel = switch (player.loopMode) {
      LoopSetting.off => 'Repeat: Off',
      LoopSetting.all => 'Repeat: All',
      LoopSetting.one => 'Repeat: One',
    };

    Widget animated(Widget child) => _MenuItemReveal(child: child);

    return Align(
      alignment: AlignmentDirectional.centerStart,
      child: MenuBar(
        key: const ValueKey('pear_menu_bar'),
        style: const MenuStyle(
          backgroundColor: WidgetStatePropertyAll(Colors.transparent),
          elevation: WidgetStatePropertyAll(0),
          padding: WidgetStatePropertyAll(EdgeInsets.only(left: 8, right: 8)),
        ),
        children: [
          SubmenuButton(
            controller:opener('File'),
            style: _topStyle,
            menuStyle: const MenuStyle(
              backgroundColor:WidgetStatePropertyAll(Color(0xff142129)),
              surfaceTintColor:WidgetStatePropertyAll(Colors.transparent),
              shape:WidgetStatePropertyAll(RoundedRectangleBorder(borderRadius:BorderRadius.all(Radius.circular(14)))),
              padding:WidgetStatePropertyAll(EdgeInsets.all(6)),
            ),
            menuChildren: [
              animated(
                MenuItemButton(
                  style: _itemStyle,
                  leadingIcon: const Icon(Icons.audio_file_outlined, size: 16),
                  onPressed: preview!=null?previewOnly:() => controller.addFilesFromPicker(),
                  child: const Text('Add audio files...'),
                ),
              ),
              animated(
                MenuItemButton(
                  style: _itemStyle,
                  leadingIcon: const Icon(Icons.ios_share_rounded, size: 16),
                  onPressed: preview!=null?previewOnly:() => controller.exportLibraryProfile(),
                  child: const Text('Export library backup...'),
                ),
              ),
              animated(
                MenuItemButton(
                  style: _itemStyle,
                  leadingIcon: const Icon(Icons.playlist_add_rounded, size: 16),
                  onPressed: () => showPlaylistImportDialog(context, controller),
                  child: const Text('Import playlists...'),
                ),
              ),
              const SizedBox(height:6),
              animated(
                MenuItemButton(
                  style: _itemStyle,
                  leadingIcon: const Icon(Icons.restart_alt_rounded, size: 16),
                  onPressed: preview!=null?previewOnly:() => controller.restartApp(),
                  child: const Text('Restart'),
                ),
              ),
            ],
            child: const Text('File'),
          ),
          SubmenuButton(
            controller:opener('Playback'),
            style: _topStyle,
            menuStyle: const MenuStyle(
              backgroundColor:WidgetStatePropertyAll(Color(0xff142129)),
              surfaceTintColor:WidgetStatePropertyAll(Colors.transparent),
              shape:WidgetStatePropertyAll(RoundedRectangleBorder(borderRadius:BorderRadius.all(Radius.circular(14)))),
              padding:WidgetStatePropertyAll(EdgeInsets.all(6)),
            ),
            menuChildren: [
              // Transport first, with the keys the app actually listens to
              // shown right in the menu, so the shortcuts are discoverable
              // without reading the README.
              animated(
                MenuItemButton(
                  style: _itemStyle,
                  leadingIcon: Icon(
                    player.playing
                        ? Icons.pause_rounded
                        : Icons.play_arrow_rounded,
                    size: 16,
                  ),
                  onPressed: player.currentSong == null
                      ? null
                      : () => controller.togglePlayback(),
                  shortcut: const SingleActivator(LogicalKeyboardKey.space),
                  child: Text(player.playing ? 'Pause' : 'Play'),
                ),
              ),
              animated(
                MenuItemButton(
                  style: _itemStyle,
                  leadingIcon: const Icon(Icons.skip_previous_rounded, size: 16),
                  onPressed: player.currentSong == null
                      ? null
                      : () => controller.previousTrack(),
                  shortcut: const SingleActivator(LogicalKeyboardKey.comma),
                  child: const Text('Previous Track'),
                ),
              ),
              animated(
                MenuItemButton(
                  style: _itemStyle,
                  leadingIcon: const Icon(Icons.skip_next_rounded, size: 16),
                  onPressed: player.currentSong == null
                      ? null
                      : () => controller.nextTrack(),
                  shortcut: const SingleActivator(LogicalKeyboardKey.period),
                  child: const Text('Next Track'),
                ),
              ),
              const SizedBox(height:6),
              animated(
                MenuItemButton(
                  style: _itemStyle,
                  leadingIcon: const Icon(Icons.shuffle_rounded, size: 16),
                  trailingIcon: player.shuffle ? check() : null,
                  onPressed: () => player.toggleShuffle(),
                  child: const Text('Shuffle'),
                ),
              ),
              animated(
                MenuItemButton(
                  style: _itemStyle,
                  leadingIcon: const Icon(Icons.repeat_rounded, size: 16),
                  trailingIcon: player.loopMode != LoopSetting.off
                      ? check()
                      : null,
                  onPressed: () => player.toggleLoop(),
                  child: Text(loopLabel),
                ),
              ),
              animated(
                MenuItemButton(
                  style: _itemStyle,
                  leadingIcon: const Icon(Icons.auto_awesome_rounded, size: 16),
                  trailingIcon: player.autoplay ? check() : null,
                  onPressed: () => player.setAutoplay(!player.autoplay),
                  child: const Text('Endless Play'),
                ),
              ),
              const SizedBox(height:6),
              animated(
                MenuItemButton(
                  style: _itemStyle,
                  leadingIcon: const Icon(Icons.equalizer_rounded, size: 16),
                  onPressed: () => showEqualizerDialog(context, player),
                  child: const Text('Equalizer...'),
                ),
              ),
              animated(
                MenuItemButton(
                  style: _itemStyle,
                  leadingIcon: const Icon(Icons.speed_rounded, size: 16),
                  onPressed: () => showPlaybackSpeedDialog(context, player),
                  child: const Text('Playback speed...'),
                ),
              ),
            ],
            child: const Text('Playback'),
          ),
          SubmenuButton(
            controller:opener('Help'),
            style: _topStyle,
            menuStyle: const MenuStyle(
              backgroundColor:WidgetStatePropertyAll(Color(0xff142129)),
              surfaceTintColor:WidgetStatePropertyAll(Colors.transparent),
              shape:WidgetStatePropertyAll(RoundedRectangleBorder(borderRadius:BorderRadius.all(Radius.circular(14)))),
              padding:WidgetStatePropertyAll(EdgeInsets.all(6)),
            ),
            menuChildren: [
              animated(
                MenuItemButton(
                  style: _itemStyle,
                  leadingIcon: const Icon(Icons.info_outline_rounded, size: 16),
                  onPressed: () => showPearMusicAboutDialog(context),
                  child: const Text('About Pear Music'),
                ),
              ),
            ],
            child: const Text('Help'),
          ),
        ],
      ),
    );
  }
}

/// Subtle 120 ms fade + 3 px drop when a desktop menu bar dropdown opens,
/// replacing Material MenuBar's abrupt 0 ms snap-in.
class _MenuItemReveal extends StatelessWidget {
  const _MenuItemReveal({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0.0, end: 1.0),
      duration: const Duration(milliseconds: 120),
      curve: Curves.easeOutCubic,
      builder: (context, t, c) => Opacity(
        opacity: t,
        child: Transform.translate(offset: Offset(0, (1 - t) * -3), child: c),
      ),
      child: child,
    );
  }
}
