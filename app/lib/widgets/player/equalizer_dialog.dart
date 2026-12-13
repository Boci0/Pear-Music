import 'dart:io';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../../services/equalizer.dart';
import '../../services/player_service.dart';
import '../../theme/glass.dart';
import '../pear_popup.dart';
import '../pear_sheet.dart';
import '../pear_switch_tile.dart';
import '../tactile_button.dart';

/// Modal popup/sheet for configuring the 5-band or 10-band graphic equalizer.
Future<void> showEqualizerDialog(
  BuildContext context,
  PlayerService player,
) async {
  await showPearPopup<void>(
    context: context,
    showDragHandle: true,
    maxWidth: 560,
    maxHeightFactor: 0.90,
    mobileMaxHeightFactor: 0.88,
    isScrollControlled: true,
    builder: (context) {
      return ListenableBuilder(
        listenable: player,
        builder: (context, _) => _EqualizerSheet(player: player),
      );
    },
  );
}

class _EqualizerSheet extends StatefulWidget {
  final PlayerService player;
  const _EqualizerSheet({required this.player});

  @override
  State<_EqualizerSheet> createState() => _EqualizerSheetState();
}

class _EqualizerSheetState extends State<_EqualizerSheet> {
  static String _gainLabel(double db) {
    final rounded = (db * 10).round() / 10.0;
    if (rounded.abs() < 0.05) return '0.0';
    final prefix = rounded > 0 ? '+' : '';
    return '$prefix${rounded.toStringAsFixed(1)}';
  }

  Future<void> _promptSavePreset() async {
    final name = await showDialog<String>(
      context: context,
      builder: (_) => const _SavePresetDialog(),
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

    return SafeArea(
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            PearSheetTitle(
              'Equalizer',
              subtitle: enabled ? player.equalizerPresetLabel : 'Off',
              trailing: SizedBox(
                height: 40,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SizedBox(
                      width: 74,
                      height: 34,
                      child: isFlat
                          ? null
                          : PearSheetButton(
                              key: const ValueKey('eq_reset_button'),
                              label: 'Reset',
                              height: 34,
                              onTap: () {
                                TactileFeedback.selection();
                                player.resetEqualizer();
                              },
                            ),
                    ),
                    const SizedBox(width: 8),
                    PearToggle(
                      key: const ValueKey('eq_enable_switch'),
                      value: enabled,
                      onChanged: (val) {
                        TactileFeedback.selection();
                        player.setEqualizerEnabled(val);
                      },
                    ),
                  ],
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
              child: Wrap(
                spacing: 8,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                alignment: WrapAlignment.spaceBetween,
                children: [
                  _BandCountToggle(
                    bandCount: bandCount,
                    onChanged: (count) {
                      TactileFeedback.selection();
                      player.setEqualizerBandCount(count);
                    },
                  ),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Tooltip(
                        message:
                            'Automatically lowers gain when boosting bands to prevent digital clipping',
                        child: _CompactTogglePill(
                          key: const ValueKey('eq_auto_headroom_pill'),
                          label: 'Auto-Gain',
                          selected: autoHeadroom,
                          onTap: () {
                            TactileFeedback.selection();
                            player.setEqualizerAutoHeadroom(!autoHeadroom);
                          },
                        ),
                      ),
                      const SizedBox(width: 6),
                      _CompactTogglePill(
                        key: const ValueKey('eq_save_preset_button'),
                        label: '+ Save',
                        selected: false,
                        onTap: () {
                          TactileFeedback.selection();
                          _promptSavePreset();
                        },
                      ),
                    ],
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 2, 20, 10),
              child: _InteractiveEqualizerCurve(
                gains: bands,
                frequencies: freqs,
                enabled: enabled,
                accent: accent,
                onBandsChanged: (updated, {required bool commit}) {
                  player.setEqualizerBands(updated, commit: commit);
                },
              ),
            ),
            if (hwBandCount != null && hwBandCount != bandCount)
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 6),
                child: Text(
                  'Curve mapped smoothly to your device\'s $hwBandCount-band hardware EQ',
                  style: TextStyle(
                    fontSize: 11,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
            Padding(
              padding: EdgeInsets.symmetric(horizontal: isCompact ? 14 : 10),
              child: AnimatedOpacity(
                duration: const Duration(milliseconds: 160),
                opacity: enabled ? 1.0 : 0.55,
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    final minColWidth = isCompact ? 52.0 : 44.0;
                    final needsScroll =
                        constraints.maxWidth < bandCount * minColWidth;
                    Widget buildBand(int i) => _BandSliderColumn(
                      key: ValueKey('eq_band_$i'),
                      frequencyHz: freqs[i],
                      gainDb: bands[i],
                      gainText: _gainLabel(bands[i]),
                      enabled: enabled,
                      compactLabels: !isCompact,
                      accent: accent,
                      onChanged: (v) =>
                          player.setEqualizerBand(i, v, commit: false),
                      onChangeEnd: (v) {
                        TactileFeedback.selection();
                        player.setEqualizerBand(i, v, commit: true);
                      },
                      onDoubleTap: () {
                        TactileFeedback.selection();
                        player.setEqualizerBand(i, 0.0, commit: true);
                      },
                    );
                    if (needsScroll) {
                      return ScrollConfiguration(
                        behavior: ScrollConfiguration.of(context).copyWith(
                          dragDevices: const {
                            PointerDeviceKind.touch,
                            PointerDeviceKind.mouse,
                            PointerDeviceKind.trackpad,
                          },
                        ),
                        child: SingleChildScrollView(
                          scrollDirection: Axis.horizontal,
                          physics: const BouncingScrollPhysics(),
                          child: Row(
                            children: [
                              for (var i = 0; i < bandCount; i++)
                                SizedBox(
                                  width: 46,
                                  child: buildBand(i),
                                ),
                            ],
                          ),
                        ),
                      );
                    }
                    return Row(
                      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                      children: [
                        for (var i = 0; i < bandCount; i++)
                          Expanded(child: buildBand(i)),
                      ],
                    );
                  },
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 8, 20, 4),
              child: AnimatedOpacity(
                duration: const Duration(milliseconds: 160),
                opacity: enabled ? 1.0 : 0.55,
                child: _PreampBar(
                  preampDb: preampDb,
                  gainText: '${_gainLabel(preampDb)} dB',
                  autoHeadroomDb: autoHeadroomDb,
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
            ),
            if (customPresets.isNotEmpty) ...[
              const PearSheetLabel('Saved Presets'),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 4, 20, 6),
                child: Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final custom in customPresets)
                      _CustomPresetChip(
                        key: ValueKey('eq_custom_preset_${custom.id}'),
                        label: custom.name,
                        selected: presetId == custom.id,
                        onTap: () {
                          TactileFeedback.selection();
                          player.setEqualizerPreset(custom.id);
                        },
                        onDelete: () {
                          TactileFeedback.selection();
                          player.deleteCustomEqualizerPreset(custom.id);
                        },
                      ),
                  ],
                ),
              ),
            ],
            const PearSheetLabel('Presets'),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 4, 20, 18),
              child: Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final preset in EqualizerProfile.presets)
                    PearSheetChip(
                      key: ValueKey('eq_preset_${preset.id}'),
                      label: preset.label,
                      selected: presetId == preset.id,
                      onTap: () {
                        TactileFeedback.selection();
                        player.setEqualizerPreset(preset.id);
                      },
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _BandCountToggle extends StatelessWidget {
  final int bandCount;
  final ValueChanged<int> onChanged;

  const _BandCountToggle({
    required this.bandCount,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.all(2),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.05),
        borderRadius: BorderRadius.circular(PearGlassTokens.r(10)),
        border: Border.all(color: Colors.white.withValues(alpha: 0.08)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final count in const [
            EqualizerProfile.compactBandCount,
            EqualizerProfile.studioBandCount,
          ])
            GestureDetector(
              key: ValueKey('eq_mode_${count}_bands'),
              onTap: () => onChanged(count),
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 140),
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                decoration: BoxDecoration(
                  color: bandCount == count
                      ? scheme.primaryContainer
                      : Colors.transparent,
                  borderRadius: BorderRadius.circular(PearGlassTokens.r(8)),
                ),
                child: Text(
                  '$count-Band',
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    color: bandCount == count
                        ? scheme.onPrimaryContainer
                        : scheme.onSurfaceVariant,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _CompactTogglePill extends StatelessWidget {
  final String label;
  final bool selected;
  final VoidCallback onTap;

  const _CompactTogglePill({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(PearGlassTokens.r(10)),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 140),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: selected
              ? scheme.primaryContainer
              : Colors.white.withValues(alpha: 0.05),
          borderRadius: BorderRadius.circular(PearGlassTokens.r(10)),
          border: Border.all(
            color: selected
                ? scheme.primary.withValues(alpha: 0.5)
                : Colors.white.withValues(alpha: 0.08),
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 11.5,
            fontWeight: FontWeight.w600,
            color: selected
                ? scheme.onPrimaryContainer
                : scheme.onSurfaceVariant,
          ),
        ),
      ),
    );
  }
}

class _CustomPresetChip extends StatelessWidget {
  final String label;
  final bool selected;
  final VoidCallback onTap;
  final VoidCallback onDelete;

  const _CustomPresetChip({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
    required this.onDelete,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      decoration: BoxDecoration(
        color: selected
            ? scheme.primaryContainer
            : Colors.white.withValues(alpha: 0.05),
        borderRadius: BorderRadius.circular(PearGlassTokens.r(10)),
        border: Border.all(
          color: selected
              ? scheme.primary.withValues(alpha: 0.5)
              : Colors.white.withValues(alpha: 0.10),
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          InkWell(
            onTap: onTap,
            borderRadius: BorderRadius.circular(PearGlassTokens.r(10)),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(11, 7, 6, 7),
              child: Text(
                label,
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: selected
                      ? scheme.onPrimaryContainer
                      : scheme.onSurface,
                ),
              ),
            ),
          ),
          Tooltip(
            message: 'Delete preset',
            child: Semantics(
              button: true,
              label: 'Delete $label preset',
              child: InkWell(
                onTap: onDelete,
                borderRadius: BorderRadius.circular(PearGlassTokens.r(10)),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(2, 7, 8, 7),
                  child: Icon(
                    Icons.close_rounded,
                    size: 14,
                    color: selected
                        ? scheme.onPrimaryContainer
                        : scheme.onSurfaceVariant,
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _SavePresetDialog extends StatefulWidget {
  const _SavePresetDialog();

  @override
  State<_SavePresetDialog> createState() => _SavePresetDialogState();
}

class _SavePresetDialogState extends State<_SavePresetDialog> {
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
      title: const Text('Save Equalizer Preset'),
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
        FilledButton(
          onPressed: _submit,
          child: const Text('Save'),
        ),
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
  final void Function(List<double> gains, {required bool commit}) onBandsChanged;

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

  static double _roundTenth(double db) =>
      ((db * 10).round() / 10.0).clamp(
        EqualizerProfile.minDecibels,
        EqualizerProfile.maxDecibels,
      );

  void _applyPointer(Offset localPos, Size size, {required bool commit}) {
    final base = _draftGains ?? widget.gains;
    if (base.isEmpty || size.width <= 0 || size.height <= 0) return;
    const padX = 24.0;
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
        final size = Size(constraints.maxWidth, 92);
        return RawGestureDetector(
          behavior: HitTestBehavior.opaque,
          gestures: {
            _EagerPanGestureRecognizer:
                GestureRecognizerFactoryWithHandlers<_EagerPanGestureRecognizer>(
                  () => _EagerPanGestureRecognizer(),
                  (instance) {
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
                  },
                ),
          },
          child: Container(
            height: 92,
            decoration: BoxDecoration(
              color: Colors.white.withValues(alpha: 0.03),
              borderRadius: BorderRadius.circular(PearGlassTokens.r(10)),
              border: Border.all(
                color: hasBadge
                    ? widget.accent.withValues(alpha: 0.45)
                    : Colors.white.withValues(alpha: 0.08),
              ),
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(PearGlassTokens.r(10)),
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
                              fontFeatures: const [FontFeature.tabularFigures()],
                            ),
                          ),
                          Text(
                            '0',
                            style: TextStyle(
                              fontSize: 8.5,
                              color: scheme.onSurfaceVariant.withValues(
                                alpha: 0.55,
                              ),
                              fontFeatures: const [FontFeature.tabularFigures()],
                            ),
                          ),
                          Text(
                            '-12',
                            style: TextStyle(
                              fontSize: 8.5,
                              color: scheme.onSurfaceVariant.withValues(
                                alpha: 0.55,
                              ),
                              fontFeatures: const [FontFeature.tabularFigures()],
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
                              fontFeatures: const [FontFeature.tabularFigures()],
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
  final double autoHeadroomDb;
  final Color accent;
  final ValueChanged<double> onChanged;
  final ValueChanged<double> onChangeEnd;
  final VoidCallback onDoubleTap;

  const _PreampBar({
    required this.preampDb,
    required this.gainText,
    required this.autoHeadroomDb,
    required this.accent,
    required this.onChanged,
    required this.onChangeEnd,
    required this.onDoubleTap,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final showHeadroom = autoHeadroomDb >= 0.05;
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
          if (showHeadroom)
            Align(
              alignment: Alignment.centerRight,
              child: Padding(
                padding: const EdgeInsets.only(bottom: 2),
                child: Text(
                  'Auto-Gain headroom: -${autoHeadroomDb.toStringAsFixed(1)} dB',
                  style: TextStyle(
                    fontSize: 10.5,
                    color: scheme.onSurfaceVariant,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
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
                    fontSize: compactLabels ? 10.5 : 11.5,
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
              height: 152,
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
                    fontSize: compactLabels ? 10.0 : 11.0,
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
    const padX = 24.0;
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
          color.withValues(alpha: enabled ? 0.24 : 0.09),
          color.withValues(alpha: 0.0),
        ],
      ).createShader(Rect.fromLTWH(0, 0, size.width, size.height));
    canvas.drawPath(fillPath, fillPaint);

    final strokePaint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.0
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    canvas.drawPath(linePath, strokePaint);

    final dotPaint = Paint()..color = color;
    final dotRadius = gains.length > 6 ? 2.6 : 3.2;
    for (var i = 0; i < points.length; i++) {
      final pt = points[i];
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
