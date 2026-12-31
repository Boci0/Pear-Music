import 'dart:async';

import 'package:flutter/widgets.dart';

/// Shared clock for the player's ambient glows.
///
/// The halo breath and the seek-bar shimmer are slow loops. Driving them from
/// the display vsync makes the engine render and composite the whole player
/// scene 60 times a second for motion nobody can see, so they run from this
/// clock instead, and consumers share it so that their updates land on the
/// same tick and cost one frame between them rather than one each.
///
/// The clock beats every [step]. A listener asks to run on every [every]th
/// beat and is handed the time that covers (`step * every`), so a loop that
/// advances by the step it is given keeps its real speed at any rate. Slow,
/// soft glows ask for a low rate (about 15 updates a second is smooth for
/// them); the visualizer's bars, which are meant to be lively, can ask for
/// every beat.
class AmbientTicker with WidgetsBindingObserver {
  AmbientTicker._(this._period);

  final Duration _period;

  static final AmbientTicker instance = AmbientTicker._(step);

  /// Wall-clock labels share a slow timer independent of animation demand.
  static final seconds = AmbientTicker._(const Duration(seconds: 1));

  /// The beat of the clock. Consumers advance their loops by the step they are
  /// handed rather than by wall-clock time, which keeps behaviour identical
  /// under the fake clocks widget tests use.
  static const Duration step = Duration(milliseconds: 33);

  final Map<void Function(Duration step), int> _listeners = {};
  Timer? _timer;
  int _beat = 0;
  List<MapEntry<void Function(Duration), int>>? _snapshot;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed ||
        state == AppLifecycleState.inactive) {
      if (_listeners.isNotEmpty) {
        _timer ??= Timer.periodic(_period, (_) => _tick());
      }
    } else {
      _timer?.cancel();
      _timer = null;
    }
  }

  void addListener(void Function(Duration step) listener, {int every = 1}) {
    if (_listeners.containsKey(listener)) return;
    _listeners[listener] = every < 1 ? 1 : every;
    _snapshot = null;
    if (_listeners.length == 1) {
      final binding = WidgetsBinding.instance;
      binding.addObserver(this);
      didChangeAppLifecycleState(
        binding.lifecycleState ?? AppLifecycleState.resumed,
      );
    }
  }

  void removeListener(void Function(Duration step) listener) {
    if (_listeners.remove(listener) == null) return;
    _snapshot = null;
    if (_listeners.isEmpty) {
      WidgetsBinding.instance.removeObserver(this);
      _timer?.cancel();
      _timer = null;
    }
  }

  void _tick() {
    _beat++;
    // Copy so listeners may unregister from inside a tick.
    final entries = _snapshot ??= _listeners.entries.toList(growable: false);
    for (final entry in entries) {
      if (!_listeners.containsKey(entry.key)) continue;
      if (_beat % entry.value != 0) continue;
      entry.key(_period * entry.value);
    }
  }
}
