import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui show FramePhase, FrameTiming, ImageByteFormat;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:path_provider/path_provider.dart';

import '../controllers/app_controller.dart';
import '../main.dart' show PearMusicApp;
import '../screens/explore_screen.dart';
import '../screens/home_shell.dart';
import '../screens/player_screen.dart';
import '../screens/playlist_detail_screen.dart';
import '../widgets/import_export_sheet.dart';
import '../widgets/pear_page_route.dart';
import '../widgets/pear_sheet.dart';
import '../widgets/player/equalizer_dialog.dart';
import '../widgets/player/lyric_sync_sheet.dart';
import '../widgets/player/playback_speed_dialog.dart';
import '../widgets/player/queue_bottom_sheet.dart';
import '../widgets/player/sleep_timer_dialog.dart';
import '../widgets/player/stream_quality_info_dialog.dart';
import '../widgets/player/visualizer_permission.dart';
import '../widgets/song_tile.dart';
import '../screens/home_screen.dart';
import '../screens/playlists_screen.dart';
import 'update_service.dart';
import '../widgets/player/player_artwork.dart';
import 'debug_log.dart';
import 'innertube_audio_engine.dart';
import 'video_service.dart';
import 'visualizer_feed.dart';
import 'window_occlusion.dart';
import 'youtube_search_service.dart';

/// The control port: lets an automated check drive a running build without a
/// mouse, a keyboard or a window in front.
///
/// It exists only when the app is started with BOTH
/// `--control-port=<port>` and `--control-token=<secret>` (a normal launch
/// has neither, so nothing listens). It binds to 127.0.0.1, answers only
/// requests that carry the secret in `X-Control-Token`, and refuses anything
/// that looks like a web page (an `Origin` header, or a `Host` that is not the
/// loopback address) so a browser cannot be made to call it.
///
///   /state                  what is playing (JSON)
///   /search?q=&live=0|1     search; rows are kept for /play?i=
///   /play?i=N | ?id=VIDEO   play search row N, or a video id
///   /toggle /pause /next /prev
///   /volume?v=0..1          player volume (this is the saved setting)
///   /seek?ms=
///   /liveseek?behind=S      rewind a live stream S seconds; /golive returns
///   /library                the library's songs (JSON)
///   /playlocal?i=N          play library song N (no network)
///   /import?path=           copy a file into the library (JSON: added)
///   /expand                 open the Now Playing pane, as a tap on it does
///   /remove?id=             take a song out of the library again
///   /video?on=1|0&base=URL  show or hide the picture; the reply is its state.
///                           base= points every audio file's picture at
///                           URL/v720.mp4 etc. (slow-link checks)
///   /viz?hold=1|0           what the visualizer feed saw since the last call
///                           (hold=1 keeps a client on the feed, hold=0 drops it)
///   /log?n=60               the last lines of the debug log
///   /player                 open the full player screen, as tapping the bar does
///   /tab?i=0..4             switch tab (Library, Playlists, Explore, History,
///                           Settings), as a tap on the bar does
///   /pop                    close the top page, sheet or dialog if there is
///                           one (a page inside Playlists last); never quits
///   /sheet?name=           open a menu, sheet or dialog on the current page:
///                           song|menu (x=,y=)|sort|queue|sleep|speed|playlist|import|lyrics|
///                           trackinfo|confirm|update|audio (/pop closes it)
///   /net?mode=slow|stall|stuck|normal  song downloads crawl with pauses
///                           (about 64 KB/s), stop mid-download, connect but
///                           never deliver, or run as normal
///   /quit                   exit the app
class ControlSettings {
  const ControlSettings(this.port, this.token);
  final int port;
  final String token;
}

/// Reads the two flags from the launch arguments; null unless both are valid.
ControlSettings? parseControlArgs(List<String> args) {
  int? port;
  String? token;
  for (final a in args) {
    if (a.startsWith('--control-port=')) {
      port = int.tryParse(a.substring('--control-port='.length));
    } else if (a.startsWith('--control-token=')) {
      token = a.substring('--control-token='.length);
    }
  }
  if (port == null || port < 0 || port > 65535) return null;
  if (token == null || token.length < 16) return null;
  return ControlSettings(port, token);
}

const bool _controlFileEnabled = bool.fromEnvironment('PEAR_CONTROL_FILE');

/// The launch arguments plus the control flags from `control.txt` in the
/// phone's external app folder (`port token` on one line, put there over adb),
/// since intent arguments never reach `main` there.
Future<List<String>> controlArgsWithFile(List<String> args) async {
  // Compiled in only for check builds: on older Android another app could
  // write that file, and the port can import and remove songs.
  if (!_controlFileEnabled || !Platform.isAndroid) return args;
  try {
    final dir = await getExternalStorageDirectory();
    if (dir == null) return args;
    final file = File('${dir.path}/control.txt');
    if (!await file.exists()) return args;
    final parts = (await file.readAsString()).trim().split(RegExp(r'\s+'));
    if (parts.length < 2) return args;
    return [
      ...args,
      '--control-port=${parts[0]}',
      '--control-token=${parts[1]}',
    ];
  } catch (_) {
    return args;
  }
}

/// Starts the control port when the launch arguments ask for it. Returns the
/// server (for tests and shutdown) or null when it is not enabled.
Future<HttpServer?> startTestControl(
  AppController controller,
  List<String> args, {
  VideoService? video,
}) async {
  final settings = parseControlArgs(args);
  if (settings == null) return null;
  try {
    final server = await HttpServer.bind(
      InternetAddress.loopbackIPv4,
      settings.port,
    );
    final results = <YouTubeSearchResult>[];
    var vizHeld = false;
    server.listen((req) async {
      final res = req.response;
      try {
        if (!_allowed(req, settings.token, server.port)) {
          res.statusCode = HttpStatus.forbidden;
          await res.close();
          return;
        }
        final player = controller.player;
        final q = req.uri.queryParameters;
        Object? body;
        switch (req.uri.path) {
          case '/state':
            final song = player.currentSong;
            body = {
              'song': song?.title,
              'id': song?.id,
              'playing': player.playing,
              'buffering': player.isBuffering,
              'live': player.isLive,
              'positionMs': player.position?.inMilliseconds,
              'durationMs': player.duration?.inMilliseconds,
              'volume': player.volume,
              'covered': WindowOcclusion.covered.value,
              'format': player.currentLoadedFormat,
              'route': player.currentRouteType.name,
              'loadMs': player.lastTrackLoadMs,
              'startup': player.playbackTiming,
              'rssBytes': ProcessInfo.currentRss,
              'imageBytes': PaintingBinding.instance.imageCache.currentSizeBytes,
              'queueLength': player.queue.length,
              'error': player.playbackError?.label,
              'liveBehind': player.liveBehind,
              'liveWindow': player.liveWindow,
              if (video != null) 'video': video.status,
            };
          case '/search':
            final query = q['q'] ?? '';
            final live = q['live'] == '1';
            final found = live
                ? await YouTubeSearchService.searchLive(query)
                : await YouTubeSearchService.search(
                    query,
                    limit: int.tryParse(q['limit'] ?? '') ?? 30,
                    includeLive: true,
                  );
            results
              ..clear()
              ..addAll(found);
            body = [
              for (var i = 0; i < found.length; i++)
                {
                  'i': i,
                  'id': found[i].videoId,
                  'title': found[i].title,
                  'author': found[i].author,
                  'source': found[i].displaySource,
                  'thumbnailUrl': found[i].thumbnailUrl,
                  'live': found[i].isLive,
                  'seconds': found[i].duration?.inSeconds,
                },
            ];
          case '/play':
            final index = int.tryParse(q['i'] ?? '');
            YouTubeSearchResult? pick;
            if (index != null && index >= 0 && index < results.length) {
              pick = results[index];
            } else if ((q['id'] ?? '').isNotEmpty) {
              pick = YouTubeSearchResult(
                videoId: q['id']!,
                title: q['title'] ?? q['id']!,
                author: '',
              );
            }
            if (pick == null) {
              res.statusCode = HttpStatus.badRequest;
              body = {'error': 'no such row or id'};
            } else {
              unawaited(
                player.playSong(
                  pick.toSong(),
                  queue: [pick.toSong()],
                  sourceId: 'search:streaming',
                  sourceTitle: 'Online Stream',
                ),
              );
              body = {'playing': pick.title};
            }
          case '/toggle':
            await controller.togglePlayback();
            body = {'playing': player.playing};
          case '/pause':
            await player.pause();
            body = {'playing': player.playing};
          case '/next':
            await player.next(userAction: true);
            body = {'ok': true};
          case '/prev':
            await player.previous();
            body = {'ok': true};
          case '/volume':
            final v = double.tryParse(q['v'] ?? '');
            if (v == null) {
              res.statusCode = HttpStatus.badRequest;
              body = {'error': 'v required'};
            } else {
              await player.setVolume(v.clamp(0.0, 1.0));
              body = {'volume': player.volume};
            }
          case '/seek':
            final ms = int.tryParse(q['ms'] ?? '');
            if (ms == null) {
              res.statusCode = HttpStatus.badRequest;
              body = {'error': 'ms required'};
            } else {
              await player.seek(Duration(milliseconds: ms));
              body = {'ok': true};
            }
          case '/liveseek':
            final behind = double.tryParse(q['behind'] ?? '');
            if (behind == null) {
              res.statusCode = HttpStatus.badRequest;
              body = {'error': 'behind (seconds) required'};
            } else {
              await player.seekLive(behind);
              body = {'liveBehind': player.liveBehind};
            }
          case '/golive':
            await player.goLive();
            body = {'liveBehind': player.liveBehind};
          case '/library':
            final songs = controller.library.songs;
            body = [
              for (var i = 0; i < songs.length; i++)
                {'i': i, 'title': songs[i].title, 'bytes': songs[i].size},
            ];
          case '/playlocal':
            final songs = controller.library.songs;
            final index = int.tryParse(q['i'] ?? '');
            if (index == null || index < 0 || index >= songs.length) {
              res.statusCode = HttpStatus.badRequest;
              body = {'error': 'no such library row'};
            } else {
              unawaited(player.playSong(songs[index], queue: songs));
              body = {'playing': songs[index].title};
            }
          case '/import':
            final path = q['path'];
            if (path == null || !File(path).existsSync()) {
              res.statusCode = HttpStatus.badRequest;
              body = {'error': 'no such file'};
            } else {
              final added = await controller.library.addLocalFiles([
                File(path),
              ]);
              body = {
                'added': added.length,
                'ids': [for (final s in added) s.id],
              };
            }
          case '/download':
            // A download as the Explore tab starts it; height= asks for video.
            final url = q['url'];
            if (url == null) {
              res.statusCode = HttpStatus.badRequest;
              body = {'error': 'no url'};
            } else {
              final before = controller.library.songs.map((s) => s.id).toSet();
              final error = await controller.addFromLink(
                url,
                videoHeight: int.tryParse(q['height'] ?? ''),
              );
              body = {
                'error': error,
                'added': [
                  for (final s in controller.library.songs)
                    if (!before.contains(s.id))
                      {'id': s.id, 'title': s.title, 'file': s.fileName},
                ],
              };
            }
          case '/expand':
            HomeShell.requestExpandedPane();
            body = {'expanded': true};
          case '/remove':
            // Takes out a song a check imported, so it leaves no trace.
            final known = controller.library.songs
                .where((s) => s.id == q['id'])
                .firstOrNull;
            if (known == null) {
              res.statusCode = HttpStatus.badRequest;
              body = {'error': 'no such song'};
            } else {
              await controller.library.removeSong(known.id);
              body = {'removed': known.title};
            }
          case '/video':
            if (video == null) {
              res.statusCode = HttpStatus.badRequest;
              body = {'error': 'no video service'};
            } else {
              if (q['base'] != null) VideoService.debugPictureBase = q['base'];
              if (q['on'] == '1') video.show();
              if (q['on'] == '0') video.hide();
              body = video.status;
            }
          case '/lyrics':
            // The player's Lyrics view, as its tab or button would switch it.
            if (q['on'] == '1') PlayerArtwork.showLyricsNotifier.value = true;
            if (q['on'] == '0') PlayerArtwork.closeLyrics();
            body = {'lyrics': PlayerArtwork.isLyricsShowing};
          case '/viz':
            // hold=1 stands in for a mounted visualizer widget (so capture can
            // run with no player view open); hold=0 lets it go.
            if (q['hold'] == '1' && !vizHeld) {
              VisualizerFeed.instance.acquire(player);
              vizHeld = true;
            } else if (q['hold'] == '0' && vizHeld) {
              VisualizerFeed.instance.release();
              vizHeld = false;
            }
            body = VisualizerFeed.instance.takeStats();
          case '/sparks':
            await controller.updateBeatSparks(q['on'] == '1');
            body = {'sparks': controller.identity.beatSparks};
          case '/frames':
            // Frame times over ?ms= (default 5000): how many frames, and how
            // many went over a 60 Hz budget in build or raster.
            final timings = <ui.FrameTiming>[];
            void collect(List<ui.FrameTiming> t) => timings.addAll(t);
            WidgetsBinding.instance.addTimingsCallback(collect);
            await Future<void>.delayed(
              Duration(milliseconds: int.tryParse(q['ms'] ?? '') ?? 5000),
            );
            WidgetsBinding.instance.removeTimingsCallback(collect);
            double ms(Duration d) => d.inMicroseconds / 1000;
            final build = [for (final t in timings) ms(t.buildDuration)]..sort();
            final raster = [for (final t in timings) ms(t.rasterDuration)]..sort();
            double p(List<double> v, double f) =>
                v.isEmpty ? 0 : v[((v.length - 1) * f).round()];
            // Gaps between frame starts longer than one and a half 60 Hz
            // frames: a skipped frame, seen as a jump in steady motion.
            final gaps = <double>[];
            var skips = 0;
            for (var i = 1; i < timings.length; i++) {
              final gap =
                  timings[i].timestampInMicroseconds(ui.FramePhase.vsyncStart) -
                  timings[i - 1].timestampInMicroseconds(
                    ui.FramePhase.vsyncStart,
                  );
              gaps.add(gap / 1000);
              if (gap > 25000) skips++;
            }
            gaps.sort();
            body = {
              'gapP95Ms': p(gaps, 0.95),
              'gapMaxMs': p(gaps, 1),
              'frames': timings.length,
              'skips': skips,
              'buildP50': p(build, 0.5),
              'buildP95': p(build, 0.95),
              'buildMax': p(build, 1),
              'rasterP50': p(raster, 0.5),
              'rasterP95': p(raster, 0.95),
              'rasterMax': p(raster, 1),
              'over16': timings
                  .where(
                    (t) =>
                        ms(t.buildDuration) > 16.7 ||
                        ms(t.rasterDuration) > 16.7,
                  )
                  .length,
            };
          case '/log':
            final n = int.tryParse(q['n'] ?? '') ?? 60;
            body = {'lines': await _logTail(n)};
          case '/player':
            // Opens the full player screen the way a tap on the playing bar
            // does, so a check can measure or screenshot that screen.
            final navigator = PearMusicApp.navigatorKey.currentState;
            if (navigator == null) {
              res.statusCode = HttpStatus.serviceUnavailable;
              body = {'error': 'no navigator yet'};
            } else {
              unawaited(
                navigator.push(
                  PearPageRoute(builder: (_) => const PlayerScreen()),
                ),
              );
              body = {'player': 'opened'};
            }
          case '/playlist':
            // Lists the playlists, or with ?i= opens one the way a tap on its
            // row does, so a check can screenshot the playlist page.
            final playlists = controller.playlists;
            final index = int.tryParse(q['i'] ?? '');
            final navigator = PearMusicApp.navigatorKey.currentState;
            if (index == null) {
              body = [
                for (var i = 0; i < playlists.length; i++)
                  {'i': i, 'name': playlists[i].name},
              ];
            } else if (index < 0 || index >= playlists.length) {
              res.statusCode = HttpStatus.badRequest;
              body = {'error': 'no such playlist'};
            } else if (navigator == null) {
              res.statusCode = HttpStatus.serviceUnavailable;
              body = {'error': 'no navigator yet'};
            } else {
              final id = playlists[index].id;
              unawaited(
                navigator.push(
                  PearPageRoute(
                    builder: (_) => PlaylistDetailScreen(playlistId: id),
                  ),
                ),
              );
              body = {'playlist': playlists[index].name};
            }
          case '/tab':
            final index = int.tryParse(q['i'] ?? '');
            if (index == null || index < 0 || index > 5) {
              res.statusCode = HttpStatus.badRequest;
              body = {'error': 'i must be 0 to 5 (5 is Home)'};
            } else {
              HomeShell.requestTab(index);
              body = {'tab': index};
            }
          case '/panel':
            // Wide shell: theater=1|0 and fold=1|0.
            bool? flag(String k) => q[k] == null ? null : q[k] == '1';
            HomeShell.requestPanel(
              theater: flag('theater'),
              folded: flag('fold'),
            );
            body = {'theater': flag('theater'), 'fold': flag('fold')};
          case '/pop':
            final navigator = PearMusicApp.navigatorKey.currentState;
            if (navigator != null && navigator.canPop()) {
              navigator.pop();
              body = {'popped': 'route'};
            } else if (HomeShell.popInnerPage()) {
              body = {'popped': 'page'};
            } else {
              body = {'popped': 'nothing'};
            }
          case '/sheet':
            final ctx = PearMusicApp.navigatorKey.currentContext;
            final song = player.currentSong ??
                (controller.library.songs.isEmpty
                    ? null
                    : controller.library.songs.first);
            final name = q['name'];
            if (ctx == null) {
              res.statusCode = HttpStatus.serviceUnavailable;
              body = {'error': 'no navigator yet'};
            } else if (name == null ||
                (song == null &&
                    const {'song', 'menu', 'lyrics'}.contains(name))) {
              res.statusCode = HttpStatus.badRequest;
              body = {'error': 'needs name= and, for song/lyrics, a song'};
            } else if (name == 'playlist' && controller.playlists.isEmpty) {
              res.statusCode = HttpStatus.badRequest;
              body = {'error': 'no playlist'};
            } else {
              switch (name) {
                case 'song':
                  unawaited(SongTile.showMenuFor(ctx, song!));
                case 'menu':
                  unawaited(
                    SongTile.showContextMenuFor(
                      ctx,
                      song!,
                      Offset(
                        double.tryParse(q['x'] ?? '') ?? 500,
                        double.tryParse(q['y'] ?? '') ?? 250,
                      ),
                    ),
                  );
                case 'sort':
                  showLibrarySortSheet(ctx, controller);
                case 'queue':
                  QueueSheetController.active?.expand();
                case 'sleep':
                  unawaited(showSleepTimerDialog(ctx, player));
                case 'speed':
                  unawaited(showPlaybackSpeedDialog(ctx, player));
                case 'eq':
                case 'equalizer':
                  unawaited(showEqualizerDialog(ctx, player));
                case 'playlist':
                  unawaited(
                    showPlaylistOptionsFor(ctx, controller.playlists.first),
                  );
                case 'import':
                  unawaited(showImportExportSheet(ctx, controller));
                case 'lyrics':
                  unawaited(
                    showLyricSyncSheet(ctx, song: song!, player: player),
                  );
                case 'trackinfo':
                  unawaited(StreamQualityInfoDialog.show(ctx));
                case 'confirm':
                  unawaited(
                    showDialog<bool>(
                      context: ctx,
                      builder: (c) => PearAlertDialog(
                        title: const Text('Delete "Road trip"?'),
                        content: const Text(
                          'This removes the playlist from your library.',
                        ),
                        actions: [
                          TextButton(
                            onPressed: () => Navigator.pop(c, false),
                            child: const Text('Cancel'),
                          ),
                          FilledButton(
                            onPressed: () => Navigator.pop(c, true),
                            child: const Text('Delete'),
                          ),
                        ],
                      ),
                    ),
                  );
                case 'update':
                  unawaited(
                    UpdateService.showUpdateDialogFor(
                      ctx,
                      const UpdateInfo(
                        hasUpdate: true,
                        currentVersion: '5.1.2',
                        latestVersion: '5.2.0',
                        releaseNotes: '- Example one\n- Example two',
                        htmlUrl: 'https://example.invalid',
                      ),
                    ),
                  );
                case 'audio':
                  unawaited(VisualizerPermission.showExplainFor(ctx));
                default:
                  res.statusCode = HttpStatus.badRequest;
                  body = {'error': 'unknown sheet'};
              }
              body ??= {'sheet': name};
            }
          case '/radio':
            final index = int.tryParse(q['i'] ?? '');
            if (index == null || index < 0 || index >= results.length) {
              res.statusCode = HttpStatus.badRequest;
              body = {'error': 'no such row'};
            } else {
              unawaited(player.startRadio(results[index].toSong()));
              body = {'radio': results[index].title};
            }
          case '/queue':
            body = [
              for (final s in player.queue) {'title': s.title, 'artist': s.artist},
            ];
          case '/sources':
            final id = controller.identity;
            if (q['sc'] != null) await id.setSourceSoundCloud(q['sc'] == '1');
            if (q['bili'] != null) await id.setSourceBilibili(q['bili'] == '1');
            if (q['bc'] != null) await id.setSourceBandcamp(q['bc'] == '1');
            if (q['direct'] != null) {
              await id.setSourceDirectAudio(q['direct'] == '1');
            }
            if (q['bridge'] != null) {
              await id.setSourceSpotifyBridge(q['bridge'] == '1');
            }
            final batch = int.tryParse(q['batch'] ?? '');
            if (batch != null) await id.setRecommendationBatchSize(batch);
            body = {
              'soundcloud': id.sourceSoundCloud,
              'bilibili': id.sourceBilibili,
              'bandcamp': id.sourceBandcamp,
              'directAudio': id.sourceDirectAudio,
              'spotifyBridge': id.sourceSpotifyBridge,
              'batchSize': id.recommendationBatchSize,
            };
          case '/explore':
            if (q['clear'] == '1') {
              ExploreScreen.requestClearSearch();
            } else if ((q['q'] ?? '').isNotEmpty) {
              HomeShell.requestTab(2);
              ExploreScreen.requestSearch(q['q']!);
            } else if (q['reroll'] == '1') {
              HomeShell.requestTab(2);
              ExploreScreen.requestReroll();
            }
            body = ExploreScreen.debugSnapshot() ?? {'mounted': false};
          case '/shot':
            final boundary = PearMusicApp.shotKey.currentContext
                ?.findRenderObject();
            if (boundary is! RenderRepaintBoundary) {
              res.statusCode = HttpStatus.serviceUnavailable;
              body = {'error': 'no render boundary'};
            } else {
              final ratio = (double.tryParse(q['scale'] ?? '') ?? 1.0)
                  .clamp(0.5, 2.0);
              final image = await boundary.toImage(pixelRatio: ratio);
              final data = await image.toByteData(
                format: ui.ImageByteFormat.png,
              );
              image.dispose();
              if (data == null) {
                res.statusCode = HttpStatus.internalServerError;
                body = {'error': 'encode failed'};
              } else {
                res.headers.contentType = ContentType('image', 'png');
                res.add(data.buffer.asUint8List());
                await res.close();
                return;
              }
            }
          case '/net':
            final mode = q['mode'] ?? 'normal';
            _linkStalled = mode == 'stall';
            InnerTubeAudioEngine.shapeDownload = switch (mode) {
              'slow' || 'stall' => _slowLink,
              'stuck' => (_) => Completer<List<int>>().future.asStream(),
              _ => null,
            };
            body = {'net': mode};
          case '/quit':
            res.headers.contentType = ContentType.json;
            res.write(jsonEncode({'quitting': true}));
            await res.close();
            await player.flushSavedVolume();
            exit(0);
          default:
            res.statusCode = HttpStatus.notFound;
            body = {'error': 'unknown path'};
        }
        res.headers.contentType = ContentType.json;
        res.write(jsonEncode(body));
        await res.close();
      } catch (e) {
        try {
          res.statusCode = HttpStatus.internalServerError;
          res.write(jsonEncode({'error': '$e'}));
          await res.close();
        } catch (_) {}
      }
    });
    DebugLog.write('[control] Listening on 127.0.0.1:${server.port}');
    return server;
  } catch (e) {
    DebugLog.write('[control] Could not start: $e');
    return null;
  }
}

/// A request is accepted only with the secret, from a client that is not a
/// web page, addressed to the loopback address.
bool _allowed(HttpRequest req, String token, int port) {
  if (req.headers.value('origin') != null) return false;
  final host = req.headers.host;
  if (host != '127.0.0.1') return false;
  final sent = req.headers.value('x-control-token') ?? '';
  if (sent.length != token.length) return false;
  var diff = 0;
  for (var i = 0; i < token.length; i++) {
    diff |= sent.codeUnitAt(i) ^ token.codeUnitAt(i);
  }
  return diff == 0;
}

Future<List<String>> _logTail(int n) async {
  // The in-memory ring is always current; the file is written asynchronously
  // and can trail by a while (or be shared with another running instance).
  final lines = DebugLog.recentLogs;
  return lines.length <= n ? lines : lines.sublist(lines.length - n);
}

/// About 64 KB/s in 16 KB pieces, with a 4 s pause every 512 KB: a weak
/// mobile signal that still moves.
/// Set by /net?mode=stall: slow downloads already running stop delivering
/// until the mode changes (stuck only affects downloads that start after it).
bool _linkStalled = false;

Stream<List<int>> _slowLink(Stream<List<int>> bytes) async* {
  const piece = 16 * 1024;
  const window = 512 * 1024;
  var sent = 0;
  await for (final b in bytes) {
    for (var i = 0; i < b.length; i += piece) {
      final end = i + piece < b.length ? i + piece : b.length;
      final before = sent;
      sent += end - i;
      // Paced by size: the network hands over pieces far smaller than 16 KB,
      // and a fixed wait per piece made this about 18 KB/s instead of 64.
      await Future<void>.delayed(Duration(
        microseconds: (end - i) * 1000000 ~/ (64 * 1024) +
            (before ~/ window != sent ~/ window ? 4000000 : 0),
      ));
      while (_linkStalled) {
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
      yield b.sublist(i, end);
    }
  }
}
