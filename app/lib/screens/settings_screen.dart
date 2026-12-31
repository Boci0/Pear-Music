import '../widgets/pear_sheet.dart';
import '../widgets/player/player_preview.dart';
import 'dart:async';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderAbstractViewport;
import 'package:provider/provider.dart';

import '../controllers/app_controller.dart';
import '../services/identity_service.dart';
import '../services/stream_cache_manager.dart';
import '../services/update_service.dart';
import '../theme/glass.dart';
import '../widgets/pear_switch_tile.dart';
import '../widgets/about_dialog.dart';
import '../widgets/audio_engine_card.dart';
import '../widgets/filter_pill.dart';
import '../widgets/player/equalizer_dialog.dart';
import '../widgets/player/player_controls.dart';
import '../widgets/immersion_filter.dart';
import '../widgets/player/visualizer_permission.dart';
import '../widgets/tactile_button.dart';

/// Shared preferences and platform-specific playback controls.
  Future<void> showExternalSourcesDialog(
    BuildContext context,
    IdentityService identity,
  ) async {
    await showDialog<void>(
      context: context,
      useRootNavigator:false,
      builder: (ctx) => PearAlertDialog(notice:Notice.sources,
        title: const Text('External audio sources'),
        scrollable: true,
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460),
          child: ListenableBuilder(
            listenable: identity,
            builder: (context, _) => Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                PearSwitchTile(
                  secondary: const Icon(Icons.cloud_queue_rounded),
                  title: const Text('SoundCloud'),
                  subtitle: const Text(
                    'Include tracks in search and recommendations, and open links.',
                  ),
                  value: identity.sourceSoundCloud,
                  onChanged: (val) async {
                    TactileFeedback.selection();
                    await identity.setSourceSoundCloud(val);
                  },
                ),

                PearSwitchTile(
                  secondary: const Icon(Icons.live_tv_rounded),
                  title: const Text('Bilibili'),
                  subtitle: const Text(
                    'Discover music and open shared video links.',
                  ),
                  value: identity.sourceBilibili,
                  onChanged: (val) async {
                    TactileFeedback.selection();
                    await identity.setSourceBilibili(val);
                  },
                ),

                PearSwitchTile(
                  secondary: const Icon(Icons.album_outlined),
                  title: const Text('Bandcamp'),
                  subtitle: const Text(
                    'Stream and import pasted track and album links via yt-dlp',
                  ),
                  value: identity.sourceBandcamp,
                  onChanged: (val) async {
                    TactileFeedback.selection();
                    await identity.setSourceBandcamp(val);
                  },
                ),

                PearSwitchTile(
                  secondary: const Icon(Icons.radio_rounded),
                  title: const Text('Direct audio & radio links'),
                  subtitle: const Text(
                    'Play pasted .mp3, .flac, .m3u8, and podcast URLs directly',
                  ),
                  value: identity.sourceDirectAudio,
                  onChanged: (val) async {
                    TactileFeedback.selection();
                    await identity.setSourceDirectAudio(val);
                  },
                ),

                PearSwitchTile(
                  secondary: const Icon(Icons.link_rounded),
                  title: const Text('Spotify & Apple Music link bridge'),
                  subtitle: const Text(
                    'Read public metadata from pasted links and match playable audio',
                  ),
                  value: identity.sourceSpotifyBridge,
                  onChanged: (val) async {
                    TactileFeedback.selection();
                    await identity.setSourceSpotifyBridge(val);
                  },
                ),
              ],
            ),
          ),
        ),
        actions: [
          FilledButton(
            onPressed: () {
              TactileFeedback.click();
              Navigator.pop(ctx);
            },
            child: const Text('Done'),
          ),
        ],
      ),
    );
  }

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key,this.initialSection});
  final String? initialSection;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  String _cacheSizeLabel([int? bytesOverride]) {
    final bytes =
        bytesOverride ?? StreamCacheManager.getCacheStats().totalBytes;
    if (bytes <= 0) return '0.0 MB used';
    final mb = bytes / (1024 * 1024);
    if (mb < 1000) {
      return '${mb.toStringAsFixed(1)} MB used';
    }
    return '${(mb / 1024).toStringAsFixed(2)} GB used';
  }

  String _externalSourcesSummary(IdentityService identity) {
    final active = <String>[
      if (identity.sourceSoundCloud) 'SoundCloud',
      if (identity.sourceBilibili) 'Bilibili',
      if (identity.sourceBandcamp) 'Bandcamp',
      if (identity.sourceDirectAudio) 'Direct links',
      if (identity.sourceSpotifyBridge) 'Spotify & Apple bridge',
    ];
    if (active.isEmpty) return 'None enabled (default discovery only)';
    return active.join(', ');
  }

  Future<void> _confirmClearCache(BuildContext context) async {
    final ok = await confirmLibraryChange(context, Notice.cache);
    if (ok && context.mounted && PlayerPreview.of(context)==null) {
      await StreamCacheManager.clearCache();
      if (mounted) {
        setState(() {});
      }
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Streaming cache cleared')),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = context.watch<AppController>();
    final identity = controller.identity;

    final platform = Theme.of(context).platform;
    final android = !kIsWeb && platform == TargetPlatform.android;
    final sections = <_Group>[
      _Group('Playback', Icons.headphones_rounded, [
        (
          'master volume mute sound',
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Master volume',
                  style: Theme.of(
                    context,
                  ).textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 10),
                const PlayerVolumeSlider(),
              ],
            ),
          ),
        ),
        (
          'loudness normalization normalize volume',
          PearSwitchTile(
            secondary: const Icon(Icons.equalizer_rounded),
            title: const Text('Loudness normalization'),
            subtitle: const Text('Equalize volume across tracks'),
            value: identity.loudnessNormalization,
            onChanged: (val) async {
              TactileFeedback.selection();
              await identity.setLoudnessNormalization(val);
              await controller.player.setLoudnessNormalization(val);
            },
          ),
        ),
        (
          'equalizer eq bass preset',
          ListenableBuilder(
            listenable: controller.player,
            builder: (context, _) {
              final player = controller.player;
              return ListTile(
                leading: const Icon(Icons.tune_rounded),
                title: const Text('Equalizer'),
                subtitle: Text(
                  player.equalizerEnabled
                      ? 'On (${player.equalizerPresetLabel})'
                      : 'Off',
                ),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () {
                  TactileFeedback.selection();
                  showEqualizerDialog(context, player);
                },
              );
            },
          ),
        ),
        (
          'crossfade blend transition',
          ListenableBuilder(
            listenable: identity,
            builder: (context, _) {
              final seconds = identity.crossfadeSeconds;
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  ListTile(
                    leading: const Icon(Icons.swap_horiz_rounded),
                    title: const Text('Crossfade'),
                    trailing: Text(
                      seconds == 0 ? 'Off' : '$seconds s',
                      style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(30, 0, 16, 4),
                    child: SliderTheme(
                      data: SliderTheme.of(context).copyWith(
                        trackHeight: 4,
                        thumbShape: const RoundSliderThumbShape(
                          enabledThumbRadius: 6,
                        ),
                        inactiveTrackColor: Colors.white.withValues(
                          alpha: 0.14,
                        ),
                        activeTickMarkColor: Colors.white.withValues(
                          alpha: 0.35,
                        ),
                        inactiveTickMarkColor: Colors.white.withValues(
                          alpha: 0.25,
                        ),
                      ),
                      child: Slider(
                        value: seconds.toDouble(),
                        max: IdentityService.maxCrossfadeSeconds.toDouble(),
                        divisions: IdentityService.maxCrossfadeSeconds,
                        label: seconds == 0 ? 'Off' : '$seconds s',
                        onChanged: (val) {
                          if (val.round() == seconds) return;
                          TactileFeedback.selection();
                          unawaited(identity.setCrossfadeSeconds(val.round()));
                          unawaited(
                            controller.player.setCrossfadeSeconds(val.round()),
                          );
                        },
                      ),
                    ),
                  ),
                ],
              );
            },
          ),
        ),
        if (android)
          (
            'hardware audio offload power battery',
            PearSwitchTile(
              secondary: const Icon(Icons.battery_saver_outlined),
              title: const Text('Hardware audio offload'),
              subtitle: Text(
                identity.audioOffload && !identity.audioOffloadAllowed
                    ? 'Waiting for normal speed with Visualizer, Equalizer and Crossfade off.'
                    : 'Save power on compatible local tracks. Takes effect on the next song. Turn off if audio skips.',
              ),
              value: identity.audioOffload,
              onChanged: identity.setAudioOffload,
            ),
          ),
      ]),
      _Group('Appearance', Icons.palette_outlined, [
        (
          'visualizer visualiser wave audio',
          PearSwitchTile(
            secondary: const Icon(Icons.graphic_eq_rounded),
            title: const Text('Visualizer'),
            subtitle: Text(
              android
                  ? 'A wave that moves with the music. Needs audio access'
                  : 'A wave that moves with the music',
            ),
            value: identity.synthesizerBar,
            onChanged: (val) async {
              TactileFeedback.selection();
              // Explains the audio access before asking. Declining
              // leaves the switch off.
              if (val && PlayerPreview.of(context)==null && !await VisualizerPermission.request(context)) {
                return;
              }
              await controller.updateSynthesizerBar(val);
            },
          ),
        ),
        (
          'wave mini player battery',
          PearSwitchTile(
            secondary: const Icon(Icons.view_headline_rounded),
            title: const Text('Wave on the mini player'),
            subtitle: Text(
              identity.synthesizerBar
                  ? 'Uses more battery'
                  : 'Turn on Visualizer first',
            ),
            value: identity.miniVisualizer,
            // The wave comes from the visualizer, so it needs it on.
            onChanged: identity.synthesizerBar
                ? (val) async {
                    TactileFeedback.selection();
                    await controller.updateMiniVisualizer(val);
                  }
                : null,
          ),
        ),
        (
          'reactive halftone dots album art background visualizer',
          PearSwitchTile(
            secondary: const Icon(Icons.grain_rounded),
            title: const Text('Reactive halftone dots'),
            subtitle: Text(
              !identity.synthesizerBar
                  ? 'Turn on Visualizer first'
                  : identity.reducedEffects
                  ? 'Turn off Reduced effects to see dots'
                  : 'Show cover art as dots that move with the music.',
            ),
            value: identity.beatSparks,
            onChanged: identity.synthesizerBar
                ? (val) async {
                    TactileFeedback.selection();
                    await controller.updateBeatSparks(val);
                  }
                : null,
          ),
        ),
        (
          'colour color filter theme warm cool mono sepia faded',
          ListenableBuilder(
            listenable: identity,
            builder: (context, _) => Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const ListTile(
                  leading: Icon(Icons.filter_vintage_rounded),
                  title: Text('Colour filter'),
                  subtitle: Text('Apply a tint across Pear Music'),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                  child: _ChoicePills(
                    choices: [
                      for (var i = 0; i < ColorGrade.labels.length; i++)
                        (i, ColorGrade.labels[i]),
                    ],
                    selected: identity.colorGrade,
                    onPick: controller.updateColorGrade,
                  ),
                ),
              ],
            ),
          ),
        ),
        (
          'soft blur',
          PearSwitchTile(
            secondary: const Icon(Icons.blur_on_rounded),
            title: const Text('Soft blur'),
            subtitle: const Text('Soften the entire screen'),
            value: identity.softBlur,
            onChanged: (val) async {
              TactileFeedback.selection();
              await controller.updateSoftBlur(val);
            },
          ),
        ),
        (
          'reduced effects motion animations battery',
          PearSwitchTile(
            secondary: const Icon(Icons.battery_saver_rounded),
            title: const Text('Reduced effects'),
            subtitle: const Text(
              'Reduce animations and turn off reactive dots.',
            ),
            value: identity.reducedEffects,
            onChanged: (val) async {
              TactileFeedback.selection();
              await controller.updateReducedEffects(val);
            },
          ),
        ),
      ]),
      _Group('Discovery', Icons.explore_outlined, [
        (
          'endless play autoplay recommendations',
          PearSwitchTile(
            secondary: const Icon(Icons.playlist_play_rounded),
            title: const Text('Endless play'),
            subtitle: const Text(
              'Keep playing recommendations when queue ends',
            ),
            value: controller.player.autoplay,
            onChanged: (val) {
              TactileFeedback.selection();
              controller.player.setAutoplay(val);
            },
          ),
        ),
        (
          'auto reroll seed refresh recommendations next track',
          PearSwitchTile(
            secondary: const Icon(Icons.casino_rounded),
            title: const Text('Refresh recommendations'),
            subtitle: const Text(
              'Use the current song to pick what plays next',
            ),
            value: controller.player.autoRerollSeed,
            onChanged: (val) {
              TactileFeedback.selection();
              controller.player.setAutoRerollSeed(val);
            },
          ),
        ),
        (
          'recommendation batch size autoplay radio tracks',
          ListenableBuilder(
            listenable: identity,
            builder: (context, _) => Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const ListTile(
                  leading: Icon(Icons.queue_music_rounded),
                  title: Text('Recommendation batch size'),
                  subtitle: Text(
                    'Limit new tracks added by autoplay or radio.',
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                  child: _ChoicePills(
                    choices: const [
                      (5, '5 tracks'),
                      (8, '8 tracks'),
                      (10, '10 tracks'),
                    ],
                    selected: identity.recommendationBatchSize,
                    onPick: identity.setRecommendationBatchSize,
                  ),
                ),
              ],
            ),
          ),
        ),
        (
          'expanded search scope videos covers community',
          PearSwitchTile(
            secondary: const Icon(Icons.travel_explore_rounded),
            title: const Text('Expanded search'),
            subtitle: const Text(
              'Include music videos, covers and community uploads',
            ),
            value: identity.extendedSearch,
            onChanged: (val) async {
              TactileFeedback.selection();
              await identity.setExtendedSearch(val);
            },
          ),
        ),
        (
          'external audio sources soundcloud bandcamp bilibili spotify apple music radio direct links',
          ListenableBuilder(
            listenable: identity,
            builder: (context, _) => ListTile(
              leading: const Icon(Icons.hub_outlined),
              title: const Text('External audio sources'),
              subtitle: Text(
                _externalSourcesSummary(identity),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              trailing: const Icon(Icons.chevron_right_rounded),
              onTap: () {
                TactileFeedback.selection();
                showExternalSourcesDialog(context, identity);
              },
            ),
          ),
        ),
      ]),
      _Group('Streaming', Icons.cloud_outlined, [
        (
          'video quality resolution auto 360p 480p 720p 1080p data',
          ListenableBuilder(
            listenable: identity,
            builder: (context, _) => Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const ListTile(
                  leading: Icon(Icons.high_quality_rounded),
                  title: Text('Video quality'),
                  subtitle: Text(
                    'Auto uses 360p on mobile data and 720p otherwise. A '
                    'moving 720p music video is about 30 MB a minute and '
                    '1080p about twice that.',
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                  child: _ChoicePills(
                    choices: const [
                      (0, 'Auto'),
                      (360, '360p'),
                      (480, '480p'),
                      (720, '720p'),
                      (1080, '1080p'),
                    ],
                    selected: identity.videoQuality,
                    onPick: identity.setVideoQuality,
                  ),
                ),
              ],
            ),
          ),
        ),
        (
          'fast audio engine yt-dlp',
          PearSwitchTile(
            secondary: const Icon(Icons.bolt_rounded),
            title: const Text('Fast audio engine'),
            subtitle: const Text(
              'Starts songs sooner, with yt-dlp as the fallback',
            ),
            value: identity.fastEngine,
            onChanged: (val) async {
              TactileFeedback.selection();
              await identity.setFastEngine(val);
            },
          ),
        ),
        (
          'backup audio engine yt-dlp',
          PearSwitchTile(
            secondary: const Icon(Icons.safety_check_rounded),
            title: const Text('Backup audio engine'),
            subtitle: const Text('Try the built-in engine if yt-dlp fails'),
            value: identity.backupEngine,
            onChanged: (val) async {
              TactileFeedback.selection();
              await identity.setBackupEngine(val);
            },
          ),
        ),
        (
          'clear streaming cache storage space',
          ValueListenableBuilder<int>(
            valueListenable: StreamCacheManager.cacheBytesNotifier,
            builder: (context, bytes, _) => ListTile(
              leading: const Icon(Icons.cleaning_services_rounded),
              title: const Text('Clear streaming cache'),
              subtitle: Text('${_cacheSizeLabel(bytes)} · Free up space'),
              trailing: const Icon(Icons.chevron_right, size: 20),
              onTap: () {
                TactileFeedback.click();
                _confirmClearCache(context);
              },
            ),
          ),
        ),
      ]),
      if (!kIsWeb && platform == TargetPlatform.windows)
        _Group('Engine tools', Icons.build_outlined, [
          (
            'audio engine yt-dlp javascript runtime deno import export bundle update automatic own',
            const AudioEngineCard(),
          ),
        ]),
      _Group('About', Icons.info_outline_rounded, [
        (
          'check for updates version',
          ListTile(
            leading: const Icon(Icons.system_update_outlined),
            title: const Text('Check for updates'),
            subtitle: Text('Version ${UpdateService.displayVersion}'),
            trailing: ValueListenableBuilder<bool>(
              valueListenable: UpdateService.updateAvailable,
              builder: (context, available, child) => Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (available) ...[
                    Container(
                      width: 8,
                      height: 8,
                      decoration: BoxDecoration(
                        color: Theme.of(context).colorScheme.error,
                        shape: BoxShape.rectangle,
                      ),
                    ),
                    const SizedBox(width: 6),
                  ],
                  const Icon(Icons.chevron_right, size: 20),
                ],
              ),
            ),
            onTap: () {
              TactileFeedback.click();
              if(PlayerPreview.of(context)!=null){
                ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('Choose an update preview in Gallery.')));
                return;
              }
              UpdateService.checkForUpdates(context, quiet: false);
            },
          ),
        ),
        (
          'about pear music',
          ListTile(
            leading: const Icon(Icons.info_outline_rounded),
            title: const Text('About Pear Music'),
            trailing: const Icon(Icons.chevron_right, size: 20),
            onTap: () {
              TactileFeedback.click();
              showPearMusicAboutDialog(context);
            },
          ),
        ),
        (
          'resource overlay fps ram memory performance',
          PearSwitchTile(
            secondary: const Icon(Icons.speed_rounded),
            title: const Text('Resource overlay'),
            subtitle: const Text('Show live FPS, RAM, and image cache usage'),
            value: identity.resourceOverlay,
            onChanged: (val) async {
              TactileFeedback.selection();
              await controller.updateResourceOverlay(val);
            },
          ),
        ),
      ]),
    ];
    return _SettingsBody(sections: sections,initialSection:widget.initialSection);
  }
}

/// Search terms include the visible name and common alternatives.
typedef _Entry = (String, Widget);

class _Group {
  const _Group(this.title, this.icon, this.rows);
  final String title;
  final IconData icon;
  final List<_Entry> rows;

  _Group matching(List<String> words) {
    if (words.isEmpty) return this;
    return _Group(
      title,
      icon,
      rows.where((row) {
        final terms = '${title.toLowerCase()} ${row.$1}';
        return words.every(terms.contains);
      }).toList(),
    );
  }
}

class _SettingsBody extends StatefulWidget {
  const _SettingsBody({required this.sections,this.initialSection});
  final String? initialSection;
  final List<_Group> sections;
  @override
  State<_SettingsBody> createState() => _SettingsBodyState();
}

class _SettingsBodyState extends State<_SettingsBody> {
  final _search = TextEditingController();
  final _scroll = ScrollController();
  final _keys = <String, GlobalKey>{};
  String? _current;
  int _jump = 0;
  bool _jumping = false;
  @override
  void initState(){
    super.initState();
    final title=widget.initialSection;
    if(title!=null) WidgetsBinding.instance.addPostFrameCallback((_){if(mounted)_go(title);});
  }

  @override
  void dispose() {
    _search.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _filter() {
    _jump++;
    _jumping = false;
    if (_scroll.hasClients) _scroll.jumpTo(0);
    setState(() => _current = null);
  }

  void _track(List<_Group> groups) {
    if (_jumping || groups.isEmpty || !_scroll.hasClients) return;
    final pos = _scroll.position;
    var title = groups.first.title;
    if (pos.maxScrollExtent > 0 && pos.pixels >= pos.maxScrollExtent - 1) {
      title = groups.last.title;
    } else {
      for (final group in groups) {
        final box = _keys[group.title]?.currentContext?.findRenderObject();
        if (box == null) continue;
        if (RenderAbstractViewport.of(box).getOffsetToReveal(box, 0).offset >
            pos.pixels + 24) {
          break;
        }
        title = group.title;
      }
    }
    if (_current != title) setState(() => _current = title);
  }

  Future<void> _go(String title) async {
    final target = _keys[title]?.currentContext;
    if (target == null) return;
    final jump = ++_jump;
    FocusScope.of(context).unfocus();
    TactileFeedback.click();
    setState(() {
      _current = title;
      _jumping = true;
    });
    await Scrollable.ensureVisible(
      target,
      duration: MediaQuery.disableAnimationsOf(context)
          ? Duration.zero
          : const Duration(milliseconds: 240),
      curve: Curves.easeOutCubic,
    );
    if (mounted && _jump == jump) _jumping = false;
  }

  @override
  Widget build(BuildContext context) {
    final query = _search.text.trim().toLowerCase();
    final words = query.isEmpty ? <String>[] : query.split(RegExp(r'\s+'));
    final groups = widget.sections
        .map((g) => g.matching(words))
        .where((g) => g.rows.isNotEmpty)
        .toList();

    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final rowTheme = theme.copyWith(
      cardTheme: const CardThemeData(
        color: Colors.transparent,
        elevation: 0,
        margin: EdgeInsets.zero,
        shape: RoundedRectangleBorder(),
      ),
      dividerTheme: const DividerThemeData(color: Colors.transparent),
      listTileTheme: theme.listTileTheme.copyWith(
        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 2),
        visualDensity: const VisualDensity(vertical: -1),
        horizontalTitleGap: 12,
        minLeadingWidth: 24,
        iconColor: const Color(0xFFA9C5DD),
        titleTextStyle: theme.textTheme.titleSmall?.copyWith(
          fontSize: 15,
          fontWeight: FontWeight.w600,
        ),
        subtitleTextStyle: theme.textTheme.bodySmall?.copyWith(
          fontSize: 13,
          height: 1.35,
          color: scheme.onSurfaceVariant,
        ),
      ),
    );
    return Scaffold(
      body: SafeArea(
        bottom: false,
        child: LayoutBuilder(
          builder: (context, box) {
            final short = MediaQuery.sizeOf(context).height < 480;
            final wide =
                box.maxWidth >= 640 &&
                MediaQuery.textScalerOf(context).scale(14) <= 18;
            final inline = box.maxWidth >= 480 || short;
            final search = TextField(
              controller: _search,
              onChanged: (_) => _filter(),
              textInputAction: TextInputAction.search,
              decoration: InputDecoration(
                hintText: 'Search settings',
                filled: true,
                fillColor: PearSection.settings.highlight,
                prefixIcon: const Icon(Icons.search_rounded),
                suffixIcon: _search.text.isEmpty
                    ? null
                    : IconButton(
                        tooltip: 'Clear search',
                        icon: const Icon(Icons.close_rounded),
                        onPressed: _clear,
                      ),
                isDense: true,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(14),
                  borderSide: BorderSide.none,
                ),
              ),
            );
            final menu = PopupMenuButton<String>(
              key:PlayerPreview.of(context)?.jumpKey,
              tooltip: 'Jump to section',
              color: const Color(0xff17212c),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(15)),
              icon: const Icon(Icons.format_list_bulleted_rounded),
              onSelected: _go,
              itemBuilder: (_) => [
                for (final g in groups)
                  PopupMenuItem(
                    value: g.title,
                    child: Row(
                      children: [
                        Icon(g.icon, size: 20,color: const Color(0xff84e6cb)),
                        const SizedBox(width: 12),
                        Flexible(child: Text(g.title)),
                      ],
                    ),
                  ),
              ],
            );
            final railWidth = box.maxWidth >= 900 ? 204.0 : 168.0;
            return Align(
              alignment: Alignment.topLeft,
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: 792 + (wide ? railWidth : 0),
                ),
                child: Column(
                  children: [
                    Padding(
                      padding: EdgeInsets.fromLTRB(
                        16,
                        short ? 4 : 8,
                        16,
                        short ? 4 : 8,
                      ),
                      child: Column(
                        children: [
                          Row(
                            children: [
                              if (!short || box.maxWidth >= 480)
                                SizedBox(
                                  width: wide ? railWidth : null,
                                  child: Text(
                                    'SETTINGS',
                                    style: theme.textTheme.titleLarge?.copyWith(
                                      fontSize: 20,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                ),
                              if (inline) ...[
                                if (!wide && box.maxWidth >= 480)
                                  const SizedBox(width: 18),
                                Expanded(child: search),
                              ] else
                                const Spacer(),
                              if (!wide && groups.length > 1)
                                menu
                              else if (!inline)
                                const SizedBox(height: 48),
                            ],
                          ),
                          if (!inline) search,
                        ],
                      ),
                    ),

                    Expanded(
                      child: _results(groups, wide, railWidth, rowTheme),
                    ),
                  ],
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _results(
    List<_Group> groups,
    bool wide,
    double railWidth,
    ThemeData rowTheme,
  ) {
    if (groups.isEmpty) {
      return Center(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                'No matching settings',
                style: rowTheme.textTheme.titleMedium,
              ),
              TextButton(
                onPressed: _clear,
                child: const Text('Show all settings'),
              ),
            ],
          ),
        ),
      );
    }
    final active = _current ?? groups.first.title;
    final accent = rowTheme.colorScheme.primary;
    final panels = SingleChildScrollView(
      controller: _scroll,
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
      child: Theme(
        data: rowTheme,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [for (final group in groups) _panel(group, rowTheme)],
        ),
      ),
    );
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (wide)
          SizedBox(
            width: railWidth,
            child: ListView(
              primary: false,
              padding: const EdgeInsets.fromLTRB(12, 8, 0, 16),
              children: [
                for (final g in groups)
                  ListTile(
                    key: ValueKey('jump_${g.title}'),
                    selected: active == g.title,
                    selectedTileColor: accent.withValues(alpha: .13),
                    selectedColor: accent,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                    contentPadding: const EdgeInsets.symmetric(horizontal: 10),
                    minLeadingWidth: 20,
                    horizontalTitleGap: 10,
                    leading: Icon(g.icon, size: 20,color: const Color(0xff84e6cb)),
                    title: Text(
                      g.title,
                      style: const TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    onTap: () => _go(g.title),
                  ),
              ],
            ),
          ),
        Expanded(
          child: NotificationListener<ScrollUpdateNotification>(
            onNotification: (event) {
              if (wide &&
                  event.depth == 0 &&
                  event.metrics.axis == Axis.vertical) {
                _track(groups);
              }
              return false;
            },
            child: panels,
          ),
        ),
      ],
    );
  }

  Widget _panel(_Group group, ThemeData theme) => Padding(
    key: _keys.putIfAbsent(group.title, () => GlobalKey()),
    padding: const EdgeInsets.only(top: 10, bottom: 12),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Semantics(
          header: true,
          child: Text(
            group.title,
            key: ValueKey('heading_${group.title}'),
            style: theme.textTheme.titleMedium?.copyWith(
              fontWeight: FontWeight.w700,
              fontSize: 19,
            ),
          ),
        ),
        const SizedBox(height: 10),
        Material(
          key: ValueKey('panel_${group.title}'),
          color: PearSection.settings.panel.withValues(alpha: .9),
          borderRadius: BorderRadius.circular(18),
          clipBehavior: Clip.antiAlias,
          child: Column(
            children: [
              for (final (terms, row) in group.rows)
                KeyedSubtree(key: ValueKey(terms), child: row),
            ],
          ),
        ),
      ],
    ),
  );

  void _clear() {
    _search.clear();
    _filter();
  }
}

class _ChoicePills extends StatelessWidget {
  const _ChoicePills({
    required this.choices,
    required this.selected,
    required this.onPick,
  });

  final List<(int, String)> choices;
  final int selected;
  final Future<void> Function(int value) onPick;

  @override
  Widget build(BuildContext context) => Wrap(
    spacing: 6,
    runSpacing: 6,
    children: [
      for (final (value, label) in choices)
        FilterPill(
          label: label,
          isSelected: value == selected,
          onTap: () {
            if (value == selected) return;
            TactileFeedback.selection();
            unawaited(onPick(value));
          },
        ),
    ],
  );
}
