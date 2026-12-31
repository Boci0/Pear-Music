import 'dart:io';

import 'package:flutter/foundation.dart' show kIsWeb, listEquals;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../../services/equalizer.dart';
import '../../services/player_service.dart';
import '../../theme/glass.dart';
import '../beat_sparks.dart';
import 'player_preview.dart';
import '../pear_sheet.dart';

import '../tactile_button.dart';

/// Modal popup/sheet for configuring the 5-band or 10-band graphic equalizer.
Future<void> showEqualizerDialog(
  BuildContext context,
  PlayerService player,
) async {
  final desktop = switch (Theme.of(context).platform) {
    TargetPlatform.windows ||
    TargetPlatform.linux ||
    TargetPlatform.macOS => true,
    _ => false,
  };
  Widget content(BuildContext ctx) => ListenableBuilder(
    listenable: player,
    builder: (_, _) => _EqualizerSheet(player: player, desktop: desktop),
  );
  if (desktop) {
    await showDialog<void>(
      context: context,
      useRootNavigator: PlayerPreview.of(context) == null,
      builder: (ctx) => Dialog(
        backgroundColor: Colors.transparent,
        elevation: 0,
        shape: const RoundedRectangleBorder(),
        insetPadding: const EdgeInsets.all(16),
        constraints: const BoxConstraints(maxWidth: 846),
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(ctx).height * .92,
          ),
          child: content(ctx),
        ),
      ),
    );
  } else {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Colors.transparent,
      builder: content,
    );
  }
}

class _EqualizerSheet extends StatefulWidget {
  final PlayerService player;
  final bool desktop;
  const _EqualizerSheet({required this.player, required this.desktop});

  @override
  State<_EqualizerSheet> createState() => _EqualizerSheetState();
}

class _EqualizerSheetState extends State<_EqualizerSheet> {
  final _selectedPreset = GlobalKey();
  (String, bool)? _lastSelection;

  void _revealPreset(String id, bool wide) {
    if (_lastSelection == (id, wide)) return;
    _lastSelection = (id, wide);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final item = _selectedPreset.currentContext;
      if (item == null) return;
      // Scroll just the preset list, keeping the editor in place.
      Scrollable.of(
        item,
      ).position.ensureVisible(item.findRenderObject()!, alignment: .5);
    });
  }

  static String _gainLabel(double db) {
    final rounded = (db * 10).round() / 10.0;
    if (rounded.abs() < 0.05) return '0.0';
    final prefix = rounded > 0 ? '+' : '';
    return '$prefix${rounded.toStringAsFixed(1)}';
  }

  Future<void> _promptSavePreset() async {
    final name = await showDialog<String>(
      context: context,
      useRootNavigator: false,
      builder: (_) => const SavePresetDialog(),
    );
    if (!mounted) return;
    if (name != null && name.trim().isNotEmpty) {
      await widget.player.saveCustomEqualizerPreset(name);
    }
  }

  @override
  Widget build(BuildContext context) {
    final player = widget.player;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final enabled = player.equalizerEnabled;
    final presetId = player.equalizerPresetId;
    final bandCount = player.equalizerBandCount;
    final freqs = player.equalizerFrequencies;
    final bands = player.equalizerBands;
    final preampDb = player.equalizerPreampDb;
    final autoHeadroom = player.equalizerAutoHeadroom;
    final autoHeadroomDb = player.equalizerAutoHeadroomDb;
    final hwBandCount = (!kIsWeb && Platform.isAndroid)
        ? player.androidHardwareBandCount
        : null;
    final customPresets = player.customEqualizerPresets;
    final isFlat = player.isEqualizerFlat;
    final accent = scheme.primary;
    final isCompact = bandCount == EqualizerProfile.compactBandCount;

    return LayoutBuilder(
      builder: (context, box) {
        final wide = widget.desktop && box.maxWidth >= 735;
        final pad = wide ? 28.0 : 18.0;
        final compact = box.maxHeight < 680;
        final muted = scheme.onSurfaceVariant;
        final ink = scheme.onSurface;
        final base = theme.brightness == Brightness.dark
            ? const Color(0xff10151a)
            : scheme.surface;
        Widget buildBand(int i) => _BandSliderColumn(
          key: ValueKey('eq_band_$i'),
          frequencyHz: freqs[i],
          gainDb: bands[i],
          gainText: _gainLabel(bands[i]),
          enabled: enabled,
          compactLabels: !isCompact,
          trackExtent: wide
              ? 194
              : compact
              ? 112
              : 152,
          accent: _tone(accent, i / (bandCount - 1)),
          onChanged: (v) => player.setEqualizerBand(i, v, commit: false),
          onChangeEnd: (v) {
            TactileFeedback.selection();
            player.setEqualizerBand(i, v, commit: true);
          },
          onDoubleTap: () {
            TactileFeedback.selection();
            player.setEqualizerBand(i, 0.0, commit: true);
          },
        );

        Widget preset(
          String id,
          String name,
          List<double> gains, {
          bool saved = false,
        }) {
          final selected = presetId == id;
          final color = selected ? accent : muted;
          final graph = CustomPaint(
            size: Size(wide ? 34 : 52, 21),
            painter: _PresetShape(gains, color),
          );
          final label = Text(
            name,
            overflow: TextOverflow.ellipsis,
            maxLines: 1,
            style: TextStyle(
              fontSize: wide ? 14 : 12,
              fontWeight: FontWeight.w600,
              color: color,
            ),
          );
          return SizedBox(
            key: selected ? _selectedPreset : null,
            width: wide
                ? null
                : saved
                ? 164
                : 88,
            height: wide ? 41 : 68,
            child: Row(
              children: [
                Expanded(
                  child: Semantics(
                    selected: selected,
                    child: InkWell(
                      key: ValueKey(
                        saved ? 'eq_custom_preset_$id' : 'eq_preset_$id',
                      ),
                      borderRadius: BorderRadius.circular(8),
                      onTap: () {
                        TactileFeedback.selection();
                        player.setEqualizerPreset(id);
                      },
                      child: Center(
                        child: wide
                            ? Row(
                                children: [
                                  graph,
                                  const SizedBox(width: 14),
                                  Expanded(child: label),
                                ],
                              )
                            : Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  graph,
                                  const SizedBox(height: 6),
                                  label,
                                ],
                              ),
                      ),
                    ),
                  ),
                ),
                if (saved)
                  IconButton(
                    tooltip: 'Delete $name',
                    icon: const Icon(Icons.delete_outline_rounded, size: 18),
                    onPressed: () {
                      TactileFeedback.selection();
                      player.deleteCustomEqualizerPreset(id);
                    },
                  ),
              ],
            ),
          );
        }

        _revealPreset(presetId, wide);
        final presets = ScrollConfiguration(
          behavior: ScrollConfiguration.of(context).copyWith(
            dragDevices: {
              ...ScrollConfiguration.of(context).dragDevices,
              PointerDeviceKind.mouse,
            },
          ),
          child: SingleChildScrollView(
            primary: false,
            scrollDirection: wide ? Axis.vertical : Axis.horizontal,
            child: Flex(
              direction: wide ? Axis.vertical : Axis.horizontal,
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final c in customPresets)
                  preset(c.id, c.name, c.gains, saved: true),
                for (final p in EqualizerProfile.presets)
                  preset(p.id, p.label, p.gainsForBandCount(bandCount)),
              ],
            ),
          ),
        );
        final save = TextButton.icon(
          key: const ValueKey('eq_save_preset_button'),
          onPressed: _promptSavePreset,
          icon: const Icon(Icons.add_rounded, size: 18),
          label: const Text('Save preset'),
        );
        final editor = SingleChildScrollView(
          primary: false,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (!widget.desktop)
                Container(
                  margin: const EdgeInsets.only(top: 10),
                  width: 36,
                  height: 4,
                  decoration: BoxDecoration(
                    color: muted.withValues(alpha: .35),
                    borderRadius: BorderRadius.circular(4),
                  ),
                ),
              Padding(
                padding: EdgeInsets.fromLTRB(pad, wide ? 20 : 10, pad - 6, 6),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Equalizer',
                            style: TextStyle(
                              fontSize: wide ? 30 : 26,
                              fontWeight: FontWeight.w700,
                              letterSpacing: -.9,
                              color: ink,
                            ),
                          ),
                          Text(
                            enabled ? player.equalizerPresetLabel : 'Off',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 14,
                              color: enabled ? accent : muted,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (!isFlat)
                      IconButton(
                        key: const ValueKey('eq_reset_button'),
                        tooltip: 'Reset equalizer',
                        icon: const Icon(Icons.restart_alt_rounded),
                        onPressed: () {
                          TactileFeedback.selection();
                          player.resetEqualizer();
                        },
                      ),
                    Semantics(
                      label: 'Enable equalizer',
                      child: Switch(
                        key: const ValueKey('eq_enable_switch'),
                        value: enabled,
                        onChanged: (v) {
                          TactileFeedback.selection();
                          player.setEqualizerEnabled(v);
                        },
                      ),
                    ),
                    if (widget.desktop)
                      IconButton(
                        tooltip: 'Close equalizer',
                        onPressed: () => Navigator.pop(context),
                        icon: const Icon(Icons.close_rounded, size: 20),
                      ),
                  ],
                ),
              ),
              if (!wide) SizedBox(height: 68, child: presets),
              Padding(
                padding: EdgeInsets.symmetric(horizontal: pad - 8),
                child: Row(
                  children: [
                    for (final n in [5, 10])
                      TextButton(
                        key: ValueKey('eq_mode_${n}_bands'),
                        style: TextButton.styleFrom(
                          foregroundColor: bandCount == n ? accent : muted,
                          padding: const EdgeInsets.symmetric(horizontal: 9),
                        ),
                        onPressed: () {
                          TactileFeedback.selection();
                          player.setEqualizerBandCount(n);
                        },
                        child: Text('$n bands'),
                      ),
                    if (!wide)
                      Expanded(
                        child: Align(
                          alignment: Alignment.centerRight,
                          child: save,
                        ),
                      )
                    else ...[
                      const Spacer(),
                      Text(
                        'Drag the curve to tune',
                        style: TextStyle(color: muted, fontSize: 12),
                      ),
                    ],
                  ],
                ),
              ),
              Padding(
                padding: EdgeInsets.symmetric(horizontal: wide ? pad : 6),
                child: Column(
                  children: [
                    SizedBox(
                      height: wide
                          ? 162
                          : compact
                          ? 104
                          : 140,
                      key: const ValueKey('eq_curve'),
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          if (player.identity case final identity?)
                            ListenableBuilder(
                              listenable: identity,
                              builder: (context, _) =>
                                  !identity.reactiveDotsEnabled
                                  ? const SizedBox.shrink()
                                  : IgnorePointer(
                                      child: ClipRect(
                                        child: PlayerPreview.of(context) != null
                                            ? BeatSparks.preview(player: player)
                                            : BeatSparks(
                                                enabled: true,
                                                player: player,
                                              ),
                                      ),
                                    ),
                            ),
                          _InteractiveEqualizerCurve(
                            gains: bands,
                            frequencies: freqs,
                            enabled: enabled,
                            accent: accent,
                            onBandsChanged: (updated, {required bool commit}) {
                              player.setEqualizerBands(updated, commit: commit);
                            },
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        for (var i = 0; i < bandCount; i++)
                          Expanded(child: buildBand(i)),
                      ],
                    ),
                  ],
                ),
              ),
              if (hwBandCount != null && hwBandCount != bandCount)
                Text(
                  'Mapped to the $hwBandCount-band hardware EQ',
                  style: TextStyle(color: muted, fontSize: 12),
                ),
              Padding(
                padding: EdgeInsets.fromLTRB(pad, wide ? 16 : 8, pad, 0),
                child: _PreampBar(
                  preampDb: preampDb,
                  gainText: '${_gainLabel(preampDb)} dB',
                  accent: enabled ? accent : scheme.onSurfaceVariant,
                  onChanged: (v) => player.setEqualizerPreamp(v, commit: false),
                  onChangeEnd: (v) {
                    TactileFeedback.selection();
                    player.setEqualizerPreamp(v, commit: true);
                  },
                  onDoubleTap: () {
                    TactileFeedback.selection();
                    player.setEqualizerPreamp(0.0, commit: true);
                  },
                ),
              ),
              Padding(
                padding: EdgeInsets.fromLTRB(pad, 0, pad, wide ? 16 : 8),
                child: Semantics(
                  checked: autoHeadroom,
                  child: InkWell(
                    key: const ValueKey('eq_auto_headroom_pill'),
                    onTap: () {
                      TactileFeedback.selection();
                      player.setEqualizerAutoHeadroom(!autoHeadroom);
                    },
                    child: SizedBox(
                      height: 48,
                      child: Row(
                        children: [
                          Icon(
                            autoHeadroom
                                ? Icons.check_box_rounded
                                : Icons.check_box_outline_blank_rounded,
                            color: autoHeadroom ? accent : muted,
                            size: 20,
                          ),
                          const SizedBox(width: 8),
                          const Text('Auto-Gain'),
                          Expanded(
                            child: Text(
                              autoHeadroomDb >= .05
                                  ? '-${autoHeadroomDb.toStringAsFixed(1)} dB headroom'
                                  : 'Prevent clipping',
                              textAlign: TextAlign.right,
                              style: TextStyle(color: muted, fontSize: 12),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        );
        return Material(
          color: base,
          clipBehavior: Clip.antiAlias,
          borderRadius: BorderRadius.vertical(
            top: const Radius.circular(22),
            bottom: Radius.circular(widget.desktop ? 22 : 0),
          ),
          child: SafeArea(
            top: false,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (wide)
                  Container(
                    width: 212,
                    height: box.maxHeight.clamp(0, 650),
                    color: Colors.black.withValues(alpha: .22),
                    padding: const EdgeInsets.fromLTRB(20, 24, 10, 12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Presets',
                          style: TextStyle(
                            fontSize: 19,
                            fontWeight: FontWeight.bold,
                            color: ink,
                          ),
                        ),
                        const SizedBox(height: 10),
                        Expanded(child: presets),
                        save,
                      ],
                    ),
                  ),
                Expanded(child: editor),
              ],
            ),
          ),
        );
      },
    );
  }
}

Color _tone(Color accent, double t) =>
    Color.lerp(accent, const Color(0xffa999ff), t)!;

class _PresetShape extends CustomPainter {
  final List<double> gains;
  final Color color;
  const _PresetShape(this.gains, this.color);
  @override
  void paint(Canvas canvas, Size size) {
    final path = Path();
    for (var i = 0; i < gains.length; i++) {
      final x = size.width * i / (gains.length - 1);
      final y = size.height * (.55 - gains[i].clamp(-8, 8) / 18);
      if (i == 0) {
        path.moveTo(x, y);
      } else {
        path.lineTo(x, y);
      }
    }
    canvas.drawPath(
      path,
      Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.8
        ..strokeJoin = StrokeJoin.round
        ..strokeCap = StrokeCap.round,
    );
  }

  @override
  bool shouldRepaint(_PresetShape old) =>
      old.color != color || !listEquals(old.gains, gains);
}

class SavePresetDialog extends StatefulWidget {
  const SavePresetDialog({super.key});

  @override
  State<SavePresetDialog> createState() => SavePresetDialogState();
}

class SavePresetDialogState extends State<SavePresetDialog> {
  final TextEditingController _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit([String? value]) {
    final text = (value ?? _controller.text).trim();
    if (text.isEmpty) return;
    Navigator.of(context).pop(text);
  }

  @override
  Widget build(BuildContext context) {
    return PearAlertDialog(
      notice:Notice.preset, title: const Text('Save Equalizer Preset'),
      content: TextField(
        controller: _controller,
        autofocus: true,
        maxLength: 24,
        textInputAction: TextInputAction.done,
        decoration: const InputDecoration(
          hintText: 'Preset name (e.g. Late Night Bass)',
        ),
        onSubmitted: _submit,
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(onPressed: _submit, child: const Text('Save')),
      ],
    );
  }
}

/// Pan recognizer that claims single-finger drags immediately inside the EQ
/// curve box so parent scroll views and Android bottom sheets cannot steal
/// vertical curve adjustments.
class _EagerPanGestureRecognizer extends PanGestureRecognizer {
  @override
  void addAllowedPointer(PointerDownEvent event) {
    super.addAllowedPointer(event);
    resolve(GestureDisposition.accepted);
  }
}

class _InteractiveEqualizerCurve extends StatefulWidget {
  final List<double> gains;
  final List<double> frequencies;
  final bool enabled;
  final Color accent;
  final void Function(List<double> gains, {required bool commit})
  onBandsChanged;

  const _InteractiveEqualizerCurve({
    required this.gains,
    required this.frequencies,
    required this.enabled,
    required this.accent,
    required this.onBandsChanged,
  });

  @override
  State<_InteractiveEqualizerCurve> createState() =>
      _InteractiveEqualizerCurveState();
}

class _InteractiveEqualizerCurveState
    extends State<_InteractiveEqualizerCurve> {
  int? _activeDragIndex;
  int? _lastDragIndex;
  double? _lastDragGain;
  List<double>? _draftGains;

  @override
  void didUpdateWidget(covariant _InteractiveEqualizerCurve oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_draftGains != null && _draftGains!.length != widget.gains.length) {
      _draftGains = null;
      _activeDragIndex = null;
      _lastDragIndex = null;
      _lastDragGain = null;
    }
  }

  static double _roundTenth(double db) => ((db * 10).round() / 10.0).clamp(
    EqualizerProfile.minDecibels,
    EqualizerProfile.maxDecibels,
  );

  void _applyPointer(Offset localPos, Size size, {required bool commit}) {
    final base = _draftGains ?? widget.gains;
    if (base.isEmpty || size.width <= 0 || size.height <= 0) return;
    final padX = size.width / (2 * base.length);
    final usableW = (size.width - padX * 2).clamp(1.0, size.width);
    final t = ((localPos.dx - padX) / usableW).clamp(0.0, 1.0);
    final idx = (t * (base.length - 1)).round().clamp(0, base.length - 1);

    final midY = size.height / 2;
    final ampY = (size.height / 2) - 10.0;
    final norm = ((midY - localPos.dy) / ampY).clamp(-1.0, 1.0);
    final gain = _roundTenth(norm * EqualizerProfile.maxDecibels);

    final next = List<double>.from(base);
    next[idx] = gain;

    // Smoothly bridge skipped bands when dragging rapidly horizontally.
    if (_lastDragIndex != null &&
        _lastDragGain != null &&
        (_lastDragIndex! - idx).abs() > 1) {
      final start = _lastDragIndex!;
      final end = idx;
      final step = start < end ? 1 : -1;
      final span = (end - start).abs();
      for (var k = 1; k < span; k++) {
        final interpIdx = start + k * step;
        final frac = k / span;
        next[interpIdx] = _roundTenth(
          _lastDragGain! + (gain - _lastDragGain!) * frac,
        );
      }
    }

    if (_activeDragIndex != idx) {
      TactileFeedback.selection();
    }
    setState(() {
      _activeDragIndex = commit ? null : idx;
      _draftGains = commit ? null : next;
    });
    _lastDragIndex = commit ? null : idx;
    _lastDragGain = commit ? null : gain;
    widget.onBandsChanged(next, commit: commit);
  }

  void _finishDrag() {
    final committed = _draftGains ?? widget.gains;
    if (_activeDragIndex != null || _draftGains != null) {
      setState(() {
        _activeDragIndex = null;
        _draftGains = null;
      });
    }
    _lastDragIndex = null;
    _lastDragGain = null;
    widget.onBandsChanged(committed, commit: true);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final activeIdx = _activeDragIndex;
    final displayGains = _draftGains ?? widget.gains;
    final hasBadge =
        activeIdx != null &&
        activeIdx >= 0 &&
        activeIdx < displayGains.length &&
        activeIdx < widget.frequencies.length;

    return LayoutBuilder(
      builder: (context, constraints) {
        final size = constraints.biggest;
        return RawGestureDetector(
          behavior: HitTestBehavior.opaque,
          gestures: {
            _EagerPanGestureRecognizer:
                GestureRecognizerFactoryWithHandlers<
                  _EagerPanGestureRecognizer
                >(() => _EagerPanGestureRecognizer(), (instance) {
                  instance
                    ..onDown = (d) {
                      _lastDragIndex = null;
                      _lastDragGain = null;
                      _draftGains = List<double>.from(widget.gains);
                      _applyPointer(d.localPosition, size, commit: false);
                    }
                    ..onUpdate = (d) {
                      _applyPointer(d.localPosition, size, commit: false);
                    }
                    ..onEnd = (_) {
                      _finishDrag();
                    }
                    ..onCancel = _finishDrag;
                }),
          },
          child: SizedBox.expand(
            child: ClipRect(
              child: Stack(
                fit: StackFit.expand,
                children: [
                  RepaintBoundary(
                    child: CustomPaint(
                      painter: _EqualizerCurvePainter(
                        gains: displayGains,
                        enabled: widget.enabled,
                        accent: widget.accent,
                        activeBandIndex: activeIdx,
                      ),
                    ),
                  ),
                  Positioned(
                    left: 5,
                    top: 4,
                    bottom: 4,
                    child: IgnorePointer(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '+12',
                            style: TextStyle(
                              fontSize: 8.5,
                              color: scheme.onSurfaceVariant.withValues(
                                alpha: 0.55,
                              ),
                              fontFeatures: const [
                                FontFeature.tabularFigures(),
                              ],
                            ),
                          ),
                          Text(
                            '0',
                            style: TextStyle(
                              fontSize: 8.5,
                              color: scheme.onSurfaceVariant.withValues(
                                alpha: 0.55,
                              ),
                              fontFeatures: const [
                                FontFeature.tabularFigures(),
                              ],
                            ),
                          ),
                          Text(
                            '-12',
                            style: TextStyle(
                              fontSize: 8.5,
                              color: scheme.onSurfaceVariant.withValues(
                                alpha: 0.55,
                              ),
                              fontFeatures: const [
                                FontFeature.tabularFigures(),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  if (hasBadge)
                    Positioned(
                      right: 8,
                      top: 6,
                      child: IgnorePointer(
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 7,
                            vertical: 2.5,
                          ),
                          decoration: BoxDecoration(
                            color: PearGlassTokens.angularPanel.withValues(
                              alpha: 0.90,
                            ),
                            borderRadius: BorderRadius.circular(
                              PearGlassTokens.r(6),
                            ),
                            border: Border.all(
                              color: widget.accent.withValues(alpha: 0.45),
                            ),
                          ),
                          child: Text(
                            '${EqualizerProfile.formatFrequencyFull(widget.frequencies[activeIdx])}  '
                            '${_EqualizerSheetState._gainLabel(displayGains[activeIdx])} dB',
                            style: TextStyle(
                              fontSize: 10.5,
                              fontWeight: FontWeight.w600,
                              color: widget.accent,
                              fontFeatures: const [
                                FontFeature.tabularFigures(),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _PreampBar extends StatelessWidget {
  final double preampDb;
  final String gainText;

  final Color accent;
  final ValueChanged<double> onChanged;
  final ValueChanged<double> onChangeEnd;
  final VoidCallback onDoubleTap;

  const _PreampBar({
    required this.preampDb,
    required this.gainText,

    required this.accent,
    required this.onChanged,
    required this.onChangeEnd,
    required this.onDoubleTap,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return GestureDetector(
      onDoubleTap: onDoubleTap,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              SizedBox(
                width: 56,
                child: Text(
                  'Preamp',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
              Expanded(
                child: SliderTheme(
                  data: SliderTheme.of(context).copyWith(
                    trackHeight: 3.5,
                    activeTrackColor: accent,
                    inactiveTrackColor: Colors.white.withValues(alpha: 0.14),
                    thumbColor: accent,
                    overlayColor: accent.withValues(alpha: 0.14),
                    thumbShape: const RoundSliderThumbShape(
                      enabledThumbRadius: 6.5,
                    ),
                    overlayShape: const RoundSliderOverlayShape(
                      overlayRadius: 14,
                    ),
                  ),
                  child: Slider(
                    key: const ValueKey('eq_preamp_slider'),
                    value: preampDb.clamp(
                      EqualizerProfile.minPreampDb,
                      EqualizerProfile.maxPreampDb,
                    ),
                    min: EqualizerProfile.minPreampDb,
                    max: EqualizerProfile.maxPreampDb,
                    onChanged: onChanged,
                    onChangeEnd: onChangeEnd,
                  ),
                ),
              ),
              SizedBox(
                width: 60,
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerRight,
                  child: Text(
                    gainText,
                    textAlign: TextAlign.right,
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                      color: preampDb.abs() >= 0.05
                          ? accent
                          : scheme.onSurfaceVariant,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _BandSliderColumn extends StatelessWidget {
  final double frequencyHz;
  final double gainDb;
  final String gainText;
  final bool enabled;
  final bool compactLabels;
  final double trackExtent;
  final Color accent;
  final ValueChanged<double> onChanged;
  final ValueChanged<double> onChangeEnd;
  final VoidCallback onDoubleTap;

  const _BandSliderColumn({
    super.key,
    required this.frequencyHz,
    required this.gainDb,
    required this.gainText,
    required this.enabled,
    required this.compactLabels,
    required this.trackExtent,
    required this.accent,
    required this.onChanged,
    required this.onChangeEnd,
    required this.onDoubleTap,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final activeColor = enabled ? accent : scheme.onSurfaceVariant;
    final freqLabel = compactLabels
        ? EqualizerProfile.formatFrequencyLabel(frequencyHz)
        : EqualizerProfile.formatFrequencyFull(frequencyHz);
    final freqFull = EqualizerProfile.formatFrequencyFull(frequencyHz);

    return Semantics(
      label: '$freqFull band',
      value: '$gainText dB',
      child: GestureDetector(
        onDoubleTap: onDoubleTap,
        behavior: HitTestBehavior.translucent,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              width: double.infinity,
              height: 16,
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  gainText,
                  maxLines: 1,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: compactLabels ? 11.5 : 13,
                    fontWeight: FontWeight.w600,
                    color: gainDb.abs() >= 0.05 && enabled
                        ? accent
                        : scheme.onSurfaceVariant,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
            ),
            const SizedBox(height: 2),
            SizedBox(
              height: trackExtent,
              child: Stack(
                alignment: Alignment.center,
                children: [
                  Container(
                    width: compactLabels ? 12 : 18,
                    height: 1,
                    color: Colors.white.withValues(alpha: 0.16),
                  ),
                  RotatedBox(
                    quarterTurns: 3,
                    child: Theme(
                      data: Theme.of(context).copyWith(
                        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      child: SliderTheme(
                        data: SliderTheme.of(context).copyWith(
                          trackHeight: compactLabels ? 3.2 : 4.0,
                          activeTrackColor: activeColor,
                          inactiveTrackColor: Colors.white.withValues(
                            alpha: 0.14,
                          ),
                          thumbColor: activeColor,
                          overlayColor: activeColor.withValues(alpha: 0.14),
                          thumbShape: RoundSliderThumbShape(
                            enabledThumbRadius: compactLabels ? 6.0 : 7.0,
                          ),
                          overlayShape: RoundSliderOverlayShape(
                            overlayRadius: compactLabels ? 12.0 : 15.0,
                          ),
                        ),
                        child: Slider(
                          value: gainDb.clamp(
                            EqualizerProfile.minDecibels,
                            EqualizerProfile.maxDecibels,
                          ),
                          min: EqualizerProfile.minDecibels,
                          max: EqualizerProfile.maxDecibels,
                          onChanged: onChanged,
                          onChangeEnd: onChangeEnd,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 2),
            SizedBox(
              width: double.infinity,
              height: 15,
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  freqLabel,
                  maxLines: 1,
                  style: TextStyle(
                    fontSize: compactLabels ? 11.5 : 13,
                    color: scheme.onSurfaceVariant,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _EqualizerCurvePainter extends CustomPainter {
  final List<double> gains;
  final bool enabled;
  final Color accent;
  final int? activeBandIndex;

  const _EqualizerCurvePainter({
    required this.gains,
    required this.enabled,
    required this.accent,
    this.activeBandIndex,
  });

  @override
  void paint(Canvas canvas, Size size) {
    if (gains.length < 2 || size.width <= 0 || size.height <= 0) return;
    final midY = size.height / 2;
    final padX = size.width / (2 * gains.length);
    final usableW = (size.width - padX * 2).clamp(1.0, size.width);
    final ampY = (size.height / 2) - 10.0;

    // +6 / 0 / -6 dB reference lines.
    final gridPaint = Paint()
      ..color = Colors.white.withValues(alpha: 0.05)
      ..strokeWidth = 1;
    canvas.drawLine(
      Offset(0, midY - ampY * 0.5),
      Offset(size.width, midY - ampY * 0.5),
      gridPaint,
    );
    canvas.drawLine(
      Offset(0, midY + ampY * 0.5),
      Offset(size.width, midY + ampY * 0.5),
      gridPaint,
    );

    final basePaint = Paint()
      ..color = Colors.white.withValues(alpha: 0.12)
      ..strokeWidth = 1;
    canvas.drawLine(Offset(0, midY), Offset(size.width, midY), basePaint);

    final points = <Offset>[];
    for (var i = 0; i < gains.length; i++) {
      final t = i / (gains.length - 1);
      final x = padX + t * usableW;
      final norm = (gains[i] / EqualizerProfile.maxDecibels).clamp(-1.0, 1.0);
      final y = midY - norm * ampY;
      points.add(Offset(x, y));
      final isActive = i == activeBandIndex;
      canvas.drawLine(
        Offset(x, 6),
        Offset(x, size.height - 6),
        isActive
            ? (Paint()
                ..color = accent.withValues(alpha: 0.28)
                ..strokeWidth = 1.2)
            : gridPaint,
      );
    }

    final linePath = Path()..moveTo(0, points.first.dy);
    linePath.lineTo(points.first.dx, points.first.dy);
    for (var i = 0; i < points.length - 1; i++) {
      final p0 = i > 0 ? points[i - 1] : points[i];
      final p1 = points[i];
      final p2 = points[i + 1];
      final p3 = i + 2 < points.length ? points[i + 2] : points[i + 1];
      final cp1 = Offset(
        p1.dx + (p2.dx - p0.dx) / 6,
        p1.dy + (p2.dy - p0.dy) / 6,
      );
      final cp2 = Offset(
        p2.dx - (p3.dx - p1.dx) / 6,
        p2.dy - (p3.dy - p1.dy) / 6,
      );
      linePath.cubicTo(
        cp1.dx,
        cp1.dy.clamp(4.0, size.height - 4.0),
        cp2.dx,
        cp2.dy.clamp(4.0, size.height - 4.0),
        p2.dx,
        p2.dy,
      );
    }
    linePath.lineTo(size.width, points.last.dy);

    final color = enabled ? accent : Colors.white.withValues(alpha: 0.42);
    final fillPath = Path.from(linePath)
      ..lineTo(size.width, size.height)
      ..lineTo(0, size.height)
      ..close();
    final fillPaint = Paint()
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [
          color.withValues(alpha: enabled ? 0.50 : 0.12),
          color.withValues(alpha: 0.0),
        ],
      ).createShader(Rect.fromLTWH(0, 0, size.width, size.height));
    canvas.drawPath(fillPath, fillPaint);

    final strokePaint = Paint()
      ..shader = LinearGradient(
        colors: [color, enabled ? _tone(color, 1) : color],
      ).createShader(Offset.zero & size)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.0
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    canvas.drawPath(linePath, strokePaint);

    final dotPaint = Paint()..color = color;
    final dotRadius = gains.length > 6 ? 4.3 : 5.0;
    for (var i = 0; i < points.length; i++) {
      final pt = points[i];
      dotPaint.color = enabled ? _tone(color, i / (points.length - 1)) : color;
      canvas.drawCircle(
        pt,
        dotRadius + 2,
        Paint()..color = const Color(0xff111820),
      );
      if (i == activeBandIndex) {
        canvas.drawCircle(
          pt,
          dotRadius + 4.0,
          Paint()..color = color.withValues(alpha: 0.25),
        );
        canvas.drawCircle(pt, dotRadius + 1.2, dotPaint);
      } else {
        canvas.drawCircle(pt, dotRadius, dotPaint);
      }
    }
  }

  @override
  bool shouldRepaint(covariant _EqualizerCurvePainter oldDelegate) {
    if (oldDelegate.enabled != enabled ||
        oldDelegate.accent != accent ||
        oldDelegate.activeBandIndex != activeBandIndex) {
      return true;
    }
    if (oldDelegate.gains.length != gains.length) return true;
    for (var i = 0; i < gains.length; i++) {
      if ((oldDelegate.gains[i] - gains[i]).abs() >= 0.01) return true;
    }
    return false;
  }
}

/// Compact button for the player header displaying equalizer state.
class EqualizerButton extends StatelessWidget {
  final PlayerService player;
  const EqualizerButton({super.key, required this.player});

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: player,
      builder: (context, _) {
        final active = player.equalizerEnabled;
        final scheme = Theme.of(context).colorScheme;
        return TactileIconButton(
          tooltip: active
              ? 'Equalizer: ${player.equalizerPresetLabel}'
              : 'Equalizer',
          icon: AnimatedContainer(
            duration: const Duration(milliseconds: 180),
            curve: Curves.easeOutCubic,
            width: 26,
            height: 26,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: active ? scheme.primaryContainer : Colors.transparent,
              borderRadius: BorderRadius.circular(PearGlassTokens.r(8)),
            ),
            child: Icon(
              Icons.equalizer_rounded,
              size: 20,
              color: active ? scheme.onPrimaryContainer : null,
            ),
          ),
          onPressed: () => showEqualizerDialog(context, player),
        );
      },
    );
  }
}
