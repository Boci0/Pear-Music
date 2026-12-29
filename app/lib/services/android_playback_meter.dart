import 'dart:async';
import 'dart:isolate';

import 'package:flutter/services.dart';

import '../models/song.dart';
import 'debug_log.dart';
import 'loudness_meter.dart';
import 'loudness_service.dart';

/// One primary player. The crossfade tail never owns this channel.
class AndroidPlaybackMeter {
  static const _control = MethodChannel('com.ryanheise.just_audio.methods');
  static const _pcm = MethodChannel('peerm/playback_pcm');
  // Only installed by the isolated music verification route.
  static void Function(Uint8List)? labPcm;
  static void Function(double)? labLevel;
  Future<LoudnessAnalysis?> labSnapshot() async {
    final reply = ReceivePort();
    try {
      _active?._input?.send(reply.sendPort);
      return await reply.first.timeout(const Duration(seconds: 2)) as LoudnessAnalysis?;
    } finally {
      reply.close();
    }
  }

  static int _sequence = 0;
  _Run? _active;
  bool _installed = false;
  int get frames => _active?.processedFrames ?? 0;

  Future<void> prepare(
    Song? song,
    void Function(double) onLevel,
    Duration? Function() duration,
  ) async {
    if (!_installed) {
      _installed = true;
      _pcm.setMethodCallHandler(_receive);
    }
    _active?.close();
    final run = _active = song != null && !LoudnessService.isMeasured(song)
        ? _Run((++_sequence).toString(), song, onLevel, duration)
        : null;
    try {
      await _control.invokeMethod<void>('pearPrepareMeter', run?.id);
    } catch (e) {
      run?.close();
      DebugLog.write('[meter] PCM unavailable: $e');
    }
  }

  Future<void> _receive(MethodCall call) async {
    final args = call.arguments as List;
    final run = _active;
    if (run == null || run.id != args.first || run.closed) return;
    if (call.method == 'abort') {
      run.close();
    } else if (call.method == 'end') {
      _active = null;
      run.finish();
    } else if (call.method == 'pcm') {
      if (const bool.fromEnvironment('PEAR_ENGINE_LAB')) {
        labPcm?.call(args[3] as Uint8List);
      }
      run.add(args[1] as int, args[2] as int, args[3] as Uint8List);
    }
  }

  void dispose() {
    if (_installed) _pcm.setMethodCallHandler(null);
    _active?.close();
    _active = null;
  }
}

class _Run {
  final String id;
  final Song song;
  final void Function(double) onLevel;
  final Duration? Function() duration;
  final _port = ReceivePort();
  final _waiting = <Uint8List>[];
  Isolate? _isolate;
  SendPort? _input;
  int frames = 0;
  int processedFrames = 0;
  int _pending = 0;
  bool closed = false;
  bool _ended = false;
  Duration? _expected;
  _Run(this.id, this.song, this.onLevel, this.duration);

  void add(int hz, int channels, Uint8List pcm) {
    if (_ended || ++_pending > 8) {
      close();
      return;
    }
    if (frames == 0) {
      _port.listen(_reply);
      unawaited(_start(hz, channels));
    }
    frames += pcm.length ~/ (2 * channels);
    if (_input == null) {
      _waiting.add(pcm);
    } else {
      _input!.send(pcm);
    }
  }

  Future<void> _start(int hz, int channels) async {
    try {
      final worker = await Isolate.spawn(
        _process,
        (_port.sendPort, hz, channels),
        onError: _port.sendPort,
        debugName: 'playback meter',
      );
      if (closed) {
        worker.kill();
      } else {
        _isolate = worker;
      }
    } catch (_) {
      close();
    }
  }

  void _reply(dynamic message) {
    if (closed) return;
    if (message is SendPort) {
      _input = message;
      for (final bytes in _waiting) {
        message.send(bytes);
      }
      _waiting.clear();
      if (_ended) message.send(null);
    } else if (message is (double?, int)) {
      _pending--;
      processedFrames += message.$2;
      final level = message.$1;
      if (level != null && !_ended) {
        onLevel(level);
        if (const bool.fromEnvironment('PEAR_ENGINE_LAB')) {
          AndroidPlaybackMeter.labLevel?.call(level);
        }
      }
    } else {
      if (_ended &&
          message is LoudnessAnalysis &&
          message.length.isFinite &&
          (_expected == null ||
              (message.length - _expected!.inMilliseconds / 1000).abs() <=
                  0.5)) {
        unawaited(LoudnessService.savePlaybackAnalysis(song, message));
      }
      close();
    }
  }

  void finish() {
    if (frames == 0) {
      close();
      return;
    }
    _ended = true;
    _expected = duration();
    _input?.send(null);
  }

  void close() {
    closed = true;
    _port.close();
    _isolate?.kill();
    _waiting.clear();
  }

  static void _process((SendPort, int, int) init) {
    final (out, rate, channels) = init;
    final meter = PlaybackPcmMeter(rate, channels);
    final input = ReceivePort();
    out.send(input.sendPort);
    input.listen((dynamic data) {
      if (const bool.fromEnvironment('PEAR_ENGINE_LAB') && data is SendPort) {
        data.send(meter.finish());
        return;
      }
      if (data == null) {
        input.close();
        out.send(meter.finish());
      } else {
        final pcm = data as Uint8List;
        out.send((meter.add(pcm), pcm.length ~/ (2 * channels)));
      }
    });
  }
}
