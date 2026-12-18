import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'debug_log.dart';
import 'youtube_service.dart';

/// Keeps one `yt-dlp` process pre-booted so a fetch does not pay the
/// PyInstaller startup (~2 s) on the critical path.
///
/// yt-dlp only starts working once its batch input reaches EOF, so the spare
/// is started early with `--batch-file -` and left waiting on stdin while the
/// app is idle. When a fetch needs it, the URL is written and stdin closed, so
/// the download starts immediately on an already-running process. A fresh
/// spare is booted again once the fetch finishes, off the critical path.
///
/// Measured on this machine with a local 1 MiB file: 2151 ms when spawning on
/// demand vs 1117 ms through a pre-booted spare.
class YtDlpPrewarmer {
  static final YtDlpPrewarmer instance = YtDlpPrewarmer._();

  YtDlpPrewarmer._();

  /// On Windows a spare keeps a whole interpreter resident. Start on demand
  /// unless PEERM_YTDLP_PREWARM=1 explicitly favours faster fallback calls.
  static bool get enabled => _enabled ??= _readEnabled();

  static bool? _enabled;

  static bool _readEnabled() {
    try {
      final raw = Platform.environment['PEERM_YTDLP_PREWARM']?.toLowerCase();
      if (raw == '1' || raw == 'true' || raw == 'on') return true;
      if (raw == '0' || raw == 'false' || raw == 'off') return false;
    } catch (_) {}
    return !Platform.isWindows;
  }

  @visibleForTesting
  static void setEnabledForTesting(bool? value) => _enabled = value;

  /// How long an unused spare stays alive before being killed to free memory.
  static const Duration defaultIdleTimeout = Duration(minutes: 2);

  @visibleForTesting
  static Duration idleTimeout = defaultIdleTimeout;

  Process? _spare;
  String? _spareSignature;
  int _bootGeneration = 0;
  Timer? _idleTimer;

  /// The boot in progress, if any. Overlapping calls join it instead of
  /// spawning a second spare and losing the first one (it would wait on stdin
  /// until the app exited).
  Future<void>? _booting;

  /// Test seam: replaces `Process.start` so a boot can be held open and
  /// counted without spawning a real helper.
  @visibleForTesting
  static Future<Process> Function(String bin, List<String> args)?
      debugStartProcess;

  bool get hasSpare => _spare != null;
  int? get sparePid => _spare?.pid;

  /// The stdin-fed invocation: the URL arrives later on stdin, which is why
  /// `--batch-file -` is present and no URL is passed.
  static List<String> buildStdinArgs({
    required List<String> baseArgs,
    required String outputTemplate,
  }) {
    return [...baseArgs, '-o', outputTemplate, '--batch-file', '-'];
  }

  static String _signatureOf(
    String bin,
    List<String> baseArgs,
    String outputTemplate,
  ) =>
      '$bin\u0000${baseArgs.join('\u0000')}\u0000$outputTemplate';

  /// Boots a spare if none is alive. Safe to call often; failures are logged
  /// and never thrown, because a missing spare only means the next fetch pays
  /// the startup itself.
  Future<void> prewarm({
    required String bin,
    required List<String> baseArgs,
    required String outputTemplate,
  }) {
    if (!enabled || kIsWeb || Platform.isAndroid) return Future.value();
    final signature = _signatureOf(bin, baseArgs, outputTemplate);
    if (_spare != null && _spareSignature == signature) return Future.value();
    final booting = _booting;
    if (booting != null) return booting;
    final boot = _boot(bin, baseArgs, outputTemplate, signature);
    _booting = boot;
    return boot.whenComplete(() {
      if (identical(_booting, boot)) _booting = null;
    });
  }

  Future<void> _boot(
    String bin,
    List<String> baseArgs,
    String outputTemplate,
    String signature,
  ) async {
    // Another boot may have produced the spare while this call waited for the
    // single-flight slot.
    if (_spare != null && _spareSignature == signature) return;
    killSpare();
    final gen = _bootGeneration;
    try {
      final args = buildStdinArgs(
        baseArgs: baseArgs,
        outputTemplate: outputTemplate,
      );
      final start = debugStartProcess;
      final process = start != null
          ? await start(bin, args)
          : await Process.start(bin, args);
      if (gen != _bootGeneration) {
        // killSpare() ran while Process.start was in flight: drop the spare.
        _killProcess(process);
        return;
      }
      // The process only writes a short "Reading URLs from STDIN" note while
      // idle, so the pipes are left unsubscribed; the fetch attaches its own
      // listeners when it takes over.
      _spare = process;
      _spareSignature = signature;
      _armIdleTimer();
      unawaited(process.exitCode.then((_) {
        if (identical(_spare, process)) {
          _cancelIdleTimer();
          _spare = null;
          _spareSignature = null;
        }
      }).catchError((_) {}));
      DebugLog.write('[ytdlp-prewarm] spare booted (pid ${process.pid})');
    } catch (e) {
      DebugLog.write('[ytdlp-prewarm] could not boot a spare: $e');
    }
  }

  /// Takes the spare (or spawns a fresh process) and hands it the URL, with
  /// stdin closed so yt-dlp starts immediately. Returns null when no process
  /// could be started or fed.
  Future<Process?> startFetch({
    required String url,
    required String bin,
    required List<String> baseArgs,
    required String outputTemplate,
  }) async {
    final signature = _signatureOf(bin, baseArgs, outputTemplate);

    final spare = _spare;
    if (spare != null && _spareSignature == signature) {
      _cancelIdleTimer();
      _spare = null;
      _spareSignature = null;
      if (await _feed(spare, url)) return spare;
      // The spare died before it could be used; fall through to a fresh one.
    } else if (spare != null) {
      // A spare for different arguments is of no use to this fetch.
      killSpare();
    }

    Process? fresh;
    try {
      fresh = await Process.start(
        bin,
        buildStdinArgs(baseArgs: baseArgs, outputTemplate: outputTemplate),
      );
    } catch (e) {
      DebugLog.write('[ytdlp-prewarm] spawn failed: $e');
      return null;
    }
    if (await _feed(fresh, url)) return fresh;
    _killProcess(fresh);
    return null;
  }

  Future<bool> _feed(Process process, String url) async {
    try {
      process.stdin.writeln(url);
      await process.stdin.close();
      return true;
    } catch (e) {
      DebugLog.write('[ytdlp-prewarm] could not feed the process: $e');
      return false;
    }
  }

  static void _killProcess(Process process) {
    try {
      if (debugStartProcess == null && Platform.isWindows) {
        YoutubeService.killProcessTree(process.pid);
      } else {
        process.kill();
      }
    } catch (_) {}
  }

  void _armIdleTimer() {
    _idleTimer?.cancel();
    if (idleTimeout <= Duration.zero) return;
    final expected = _spare;
    if (expected == null) return;
    _idleTimer = Timer(idleTimeout, () {
      if (identical(_spare, expected)) {
        DebugLog.write('[ytdlp-prewarm] killing idle spare after ${idleTimeout.inMinutes}m');
        killSpare();
      }
    });
  }

  void _cancelIdleTimer() {
    _idleTimer?.cancel();
    _idleTimer = null;
  }

  /// Kills the idle spare (used when it is useless or the app is shutting
  /// down). Fetch processes are owned by the caller, not by this pool.
  void killSpare() {
    _cancelIdleTimer();
    _bootGeneration++;
    final spare = _spare;
    _spare = null;
    _spareSignature = null;
    if (spare == null) return;
    _killProcess(spare);
  }
}
