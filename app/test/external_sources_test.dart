import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:peerm_app/controllers/app_controller.dart';
import 'package:peerm_app/models/song.dart';
import 'package:peerm_app/screens/settings_screen.dart';
import 'package:peerm_app/services/artwork_palette.dart';
import 'package:peerm_app/services/artwork_service.dart';
import 'package:peerm_app/services/external_source_service.dart';
import 'package:peerm_app/services/identity_service.dart';
import 'package:peerm_app/services/library_service.dart';
import 'package:peerm_app/services/player_service.dart';
import 'package:peerm_app/services/player_service/stream_resolver.dart';
import 'package:peerm_app/services/stream_cache_manager.dart';
import 'package:peerm_app/services/youtube_search_service.dart';
import 'package:peerm_app/services/youtube_service.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    ExternalSourceService.resetForTesting();
    YouTubeSearchService.clearCache();
    PlayerService.recommendationBatchSize =
        PlayerService.maxRecommendationsPerAppend;
  });

  tearDown(() {
    ExternalSourceService.resetForTesting();
    YouTubeSearchService.debugSearchOverride = null;
    YouTubeSearchService.clearCache();
    PlayerService.recommendationBatchSize =
        PlayerService.maxRecommendationsPerAppend;
  });

  test('detectUrl recognizes all five external source families and ignores plain queries', () {
    expect(
      ExternalSourceService.detectUrl('https://www.bilibili.com/video/BV1xx411c7mD')?.kind,
      ExternalSourceKind.bilibili,
    );
    expect(
      ExternalSourceService.detectUrl('b23.tv/abc1234')?.kind,
      ExternalSourceKind.bilibili,
    );
    expect(
      ExternalSourceService.detectUrl('https://soundcloud.com/artist/midnight-set')?.kind,
      ExternalSourceKind.soundcloud,
    );
    expect(
      ExternalSourceService.detectUrl('https://velvetfern.bandcamp.com/track/honey')?.kind,
      ExternalSourceKind.bandcamp,
    );
    expect(
      ExternalSourceService.detectUrl('https://radio.example.com/live/stream.m3u8')?.kind,
      ExternalSourceKind.directAudio,
    );
    expect(
      ExternalSourceService.detectUrl('https://cdn.example.com/tracks/demo.flac')?.kind,
      ExternalSourceKind.directAudio,
    );
    expect(
      ExternalSourceService.detectUrl('https://open.spotify.com/track/4cOdK2wGLETKBW3PvgPWqT')?.kind,
      ExternalSourceKind.spotifyBridge,
    );
    expect(
      ExternalSourceService.detectUrl('https://music.apple.com/us/album/slow-tide/123456')?.kind,
      ExternalSourceKind.spotifyBridge,
    );
    expect(ExternalSourceService.detectUrl('lo-fi chill beats'), isNull);
    expect(ExternalSourceService.detectUrl('https://www.youtube.com/watch?v=dQw4w9WgXcQ'), isNull);
  });

  test('disabled source toggles skip external URL resolution until enabled', () async {
    const scUrl = 'https://soundcloud.com/artist/night-drive';
    expect(await ExternalSourceService.resolveExternalUrl(scUrl), isNull);

    ExternalSourceService.soundcloudEnabled = true;
    ExternalSourceService.debugRunYtDlpJson = (_) async => [
      {
        'webpage_url': scUrl,
        'title': 'Night Drive',
        'uploader': 'Velvet Fern',
        'duration': 215,
        'thumbnail': 'https://img.example.com/sc.jpg',
      },
    ];
    final resolved = await ExternalSourceService.resolveExternalUrl(scUrl);
    expect(resolved, isNotNull);
    expect(resolved!.single.title, 'Night Drive');
    expect(resolved.single.author, 'Velvet Fern');
    expect(ExternalSourceService.isExternalId(resolved.single.videoId), isTrue);
    expect(StreamCacheManager.resolveTargetUrl(resolved.single.videoId), scUrl);
  });

  test('Bilibili registration attaches Referer header and resolves through StreamCacheManager', () async {
    ExternalSourceService.bilibiliEnabled = true;
    const biliUrl = 'https://www.bilibili.com/video/BV1xx411c7mD';
    ExternalSourceService.debugRunYtDlpJson = (_) async => [
      {
        'webpage_url': biliUrl,
        'title': 'Starlight Cover',
        'uploader': 'BiliSinger',
        'duration': 198,
      },
    ];

    final items = await ExternalSourceService.resolveExternalUrl(biliUrl);
    expect(items, hasLength(1));
    final id = items!.single.videoId;
    final entry = ExternalSourceService.lookup(id);
    expect(entry, isNotNull);
    expect(entry!.headers['Referer'], 'https://www.bilibili.com/');
    expect(StreamCacheManager.resolveTargetUrl(id), biliUrl);
  });

  test('direct audio and live radio URLs resolve natively via StreamPlaybackResolver', () async {
    const radioUrl = 'https://radio.example.com/lofi/live.m3u8';
    final items = await ExternalSourceService.resolveExternalUrl(radioUrl);
    expect(items, hasLength(1));
    final result = items!.single;
    expect(result.isLive, isTrue);

    final song = result.toSong();
    AudioSource? openedSource;
    final resolver = StreamPlaybackResolver(cache: _ThrowingCachePort());
    final outcome = await resolver.resolveAndOpen(
      song: song,
      library: LibraryService(),
      stopwatch: Stopwatch()..start(),
      earlyStreamOpenTimeout: const Duration(seconds: 5),
      isStale: () => false,
      openSource: (source, {timeout}) async {
        openedSource = source;
      },
      onMetadata: (_) {},
      onBuffering: ({required buffering, videoId}) {},
      onOpened: () {},
      tryOpenLive: (_) async => false,
      cachedRouteType: StreamRouteType.cached,
      directRouteType: StreamRouteType.direct,
    );

    expect(outcome, isA<StreamResolutionOpened>());
    expect(openedSource, isA<UriAudioSource>());
    expect((openedSource as UriAudioSource).uri.toString(), radioUrl);
  });

  test('Spotify embed parser and Apple Music metadata bridge score best audio match', () async {
    final embedPayload = jsonEncode({
      'props': {
        'pageProps': {
          'state': {
            'data': {
              'entity': {
                'visualIdentity': {
                  'image': [
                    {'url': 'https://i.scdn.co/image/cover1'},
                  ],
                },
                'trackList': [
                  {
                    'title': 'Slow Tide',
                    'subtitle': 'Harbor Lights',
                    'duration': 200000,
                  },
                ],
              },
            },
          },
        },
      },
    });
    final html = '<script id="__NEXT_DATA__" type="application/json">$embedPayload</script>';
    final tracks = ExternalSourceService.extractSpotifyEmbedTracks(html);
    expect(tracks, hasLength(1));
    expect(tracks.single.title, 'Slow Tide');
    expect(tracks.single.artist, 'Harbor Lights');
    expect(tracks.single.duration, const Duration(seconds: 200));

    final best = ExternalSourceService.pickBestBridgeMatch(tracks.single, [
      YouTubeSearchResult(
        videoId: 'aaaaaaaaaaa',
        title: 'Slow Tide (1 Hour Looped)',
        author: 'Random Reupload',
        duration: const Duration(hours: 1),
      ),
      YouTubeSearchResult(
        videoId: 'bbbbbbbbbbb',
        title: 'Slow Tide',
        author: 'Harbor Lights',
        duration: const Duration(seconds: 201),
      ),
    ]);
    expect(best?.videoId, 'bbbbbbbbbbb');

    // Apple Music OpenGraph fallback
    ExternalSourceService.debugFetchText = (_) async =>
        '<meta property="og:title" content="Northbound by The Quiet Hours on Apple Music">'
        '<meta property="og:image" content="https://img.apple.example/art.jpg">';
    final apple = await ExternalSourceService.parseAppleMusicMetadata(
      Uri.parse('https://music.apple.com/us/album/northbound/12345'),
    );
    expect(apple, hasLength(1));
    expect(apple.single.title, 'Northbound');
    expect(apple.single.artist, 'The Quiet Hours');
  });

  test('blendResults interleaves external tracks and deduplicates matching song keys', () {
    final primary = [
      for (var i = 0; i < 6; i++)
        YouTubeSearchResult(
          videoId: 'vid0000000$i',
          title: 'Track $i',
          author: 'Primary Artist',
        ),
    ];
    final external = [
      YouTubeSearchResult(
        videoId: 'ext_sc_000000000001',
        title: 'Track 0 (Remix)', // collides with Track 0 songKey
        author: 'Primary Artist',
      ),
      YouTubeSearchResult(
        videoId: 'ext_sc_000000000002',
        title: 'Unique SoundCloud Gem',
        author: 'Indie Act',
      ),
      YouTubeSearchResult(
        videoId: 'ext_bili_000000000003',
        title: 'Unique Bilibili Track',
        author: 'Vocaloid Cover',
      ),
    ];

    final merged = ExternalSourceService.blendResults(primary, external);
    expect(merged.map((r) => r.videoId), contains('ext_sc_000000000002'));
    expect(merged.map((r) => r.videoId), contains('ext_bili_000000000003'));
    expect(merged.map((r) => r.videoId), isNot(contains('ext_sc_000000000001')));
  });

  test('IdentityService persists external source toggles and bounded recommendation batch size', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final id = IdentityService(prefs);

    expect(id.sourceBilibili, isFalse);
    expect(id.sourceSoundCloud, isFalse);
    expect(id.sourceBandcamp, isFalse);
    expect(id.sourceDirectAudio, isTrue);
    expect(id.sourceSpotifyBridge, isTrue);
    expect(id.recommendationBatchSize, 10);

    await id.setSourceSoundCloud(true);
    await id.setSourceBilibili(true);
    await id.setSourceBandcamp(true);
    await id.setSourceDirectAudio(false);
    await id.setSourceSpotifyBridge(false);
    await id.setRecommendationBatchSize(5);

    expect(ExternalSourceService.soundcloudEnabled, isTrue);
    expect(ExternalSourceService.bilibiliEnabled, isTrue);
    expect(ExternalSourceService.bandcampEnabled, isTrue);
    expect(ExternalSourceService.directAudioEnabled, isFalse);
    expect(ExternalSourceService.spotifyBridgeEnabled, isFalse);
    expect(PlayerService.effectiveRecommendationBatchSize, 5);

    // Cap never exceeds maxRecommendationsPerAppend (10).
    await id.setRecommendationBatchSize(99);
    expect(id.recommendationBatchSize, PlayerService.maxRecommendationsPerAppend);
    expect(
      PlayerService.effectiveRecommendationBatchSize,
      PlayerService.maxRecommendationsPerAppend,
    );
  });

  testWidgets(
    'SettingsScreen exposes recommendation batch size and external source dialog toggles',
    (tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final identity = IdentityService(prefs);
      final library = LibraryService();
      final player = PlayerService(library, identity: identity);
      final controller = AppController(
        identity: identity,
        library: library,
        player: player,
        youtube: YoutubeService(),
      );

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider.value(value: controller),
            ChangeNotifierProvider.value(value: player),
          ],
          child: const MaterialApp(home: SettingsScreen()),
        ),
      );
      await tester.pumpAndSettle();

      for (final n in [5, 8, 10, 5]) {
        await tester.ensureVisible(find.text('$n tracks'));
        await tester.tap(find.text('$n tracks'));
        await tester.pumpAndSettle();
        expect(identity.recommendationBatchSize, n);
        expect(PlayerService.effectiveRecommendationBatchSize, n);
      }

      await tester.ensureVisible(find.text('External audio sources'));
      await tester.tap(find.text('External audio sources'));
      await tester.pumpAndSettle();

      expect(find.text('SoundCloud'), findsOneWidget);
      expect(find.text('Bilibili'), findsOneWidget);
      expect(find.text('Bandcamp'), findsOneWidget);
      expect(find.text('Direct audio & radio links'), findsOneWidget);
      expect(find.text('Spotify & Apple Music link bridge'), findsOneWidget);

      await tester.tap(find.text('SoundCloud'));
      await tester.pumpAndSettle();
      expect(identity.sourceSoundCloud, isTrue);
      expect(ExternalSourceService.soundcloudEnabled, isTrue);

      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      expect(find.textContaining('SoundCloud'), findsOneWidget);
    },
  );

  test(
    'ArtworkService strips signed query on sddefault upgrade, resizes SoundCloud originals, and adds Bilibili Referer',
    () {
      final candidates = ArtworkService.thumbnailCandidates(
        'https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg?sqp=abc&rs=sig',
        videoId: 'dQw4w9WgXcQ',
      );
      expect(
        candidates.first,
        'https://i.ytimg.com/vi/dQw4w9WgXcQ/sddefault.jpg',
      );
      expect(
        candidates,
        containsAllInOrder([
          'https://i.ytimg.com/vi/dQw4w9WgXcQ/sddefault.jpg',
          'https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg?sqp=abc&rs=sig',
          'https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg',
          'https://i.ytimg.com/vi/dQw4w9WgXcQ/mqdefault.jpg',
        ]),
      );

      expect(
        ArtworkService.optimizeArtworkUrl(
          'https://i1.sndcdn.com/artworks-abc-original.png',
        ),
        'https://i1.sndcdn.com/artworks-abc-t500x500.jpg',
      );

      final biliUrl = ArtworkService.optimizeArtworkUrl(
        'http://i0.hdslb.com/bfs/archive/sample.jpg',
      );
      expect(biliUrl, 'https://i0.hdslb.com/bfs/archive/sample.jpg');
      expect(
        ArtworkService.imageHeadersForUrl(biliUrl)?['Referer'],
        'https://www.bilibili.com/',
      );
      expect(
        ArtworkService.imageHeadersForUrl('https://i.ytimg.com/vi/abc/hqdefault.jpg'),
        isNull,
      );
    },
  );

  test('parseBilibiliSearchJson strips highlight HTML, normalizes thumbnails, and registers Referer', () {
    final payload = jsonEncode({
      'code': 0,
      'data': {
        'result': [
          {
            'bvid': 'BV1pc411X769',
            'title': '<em class="keyword">Arknights</em> &amp; OST',
            'author': 'ComposerA',
            'duration': '2:20',
            'pic': '//i0.hdslb.com/bfs/archive/test.jpg',
          },
        ],
      },
    });
    final items = ExternalSourceService.parseBilibiliSearchJson(payload);
    expect(items, hasLength(1));
    final first = items.single;
    expect(first.title, 'Arknights & OST');
    expect(first.author, 'ComposerA');
    expect(first.duration, const Duration(minutes: 2, seconds: 20));
    expect(first.thumbnailUrl, 'https://i0.hdslb.com/bfs/archive/test.jpg');
    expect(first.displaySource, 'Bilibili');
    expect(
      ExternalSourceService.lookup(first.videoId)?.headers['Referer'],
      'https://www.bilibili.com/',
    );
  });

  test('YouTubeSearchResult.displaySource identifies YouTube and external sources', () {
    final yt = YouTubeSearchResult(
      videoId: 'dQw4w9WgXcQ',
      title: 'Song',
      author: 'Artist',
    );
    expect(yt.displaySource, 'YouTube');
    expect(yt.isExternalSource, isFalse);

    final sc = YouTubeSearchResult(
      videoId: 'ext_sc_1234567890ab',
      title: 'Track',
      author: 'Indie',
    );
    expect(sc.displaySource, 'SoundCloud');
    expect(sc.isExternalSource, isTrue);

    final bili = YouTubeSearchResult(
      videoId: 'ext_bili_1234567890ab',
      title: 'Cover',
      author: 'Uploader',
      sourceLabel: 'Bilibili',
    );
    expect(bili.displaySource, 'Bilibili');
    expect(bili.isExternalSource, isTrue);
  });

  test('ExternalSourceService caches repeated external search queries', () async {
    ExternalSourceService.soundcloudEnabled = true;
    var calls = 0;
    ExternalSourceService.debugRunYtDlpJson = (_) async {
      calls++;
      return [
        {
          'webpage_url': 'https://soundcloud.com/a/b',
          'title': 'Cached Track',
          'uploader': 'Artist',
          'duration': 180,
        },
      ];
    };

    final first = await ExternalSourceService.searchEnabledSources('arknights');
    final second = await ExternalSourceService.searchEnabledSources('arknights');
    expect(first, hasLength(1));
    expect(second, hasLength(1));
    expect(calls, 1);
  });

  test('parseSoundCloudSearchJson captures transcoding URL, auth token, and 500px artwork', () {
    final payload = jsonEncode({
      'collection': [
        {
          'permalink_url': 'https://soundcloud.com/act/midnight',
          'title': 'Midnight Signal',
          'duration': 210000,
          'artwork_url': 'https://i1.sndcdn.com/artworks-123-large.jpg',
          'track_authorization': 'auth-token-xyz',
          'user': {'username': 'ActOne'},
          'media': {
            'transcodings': [
              {
                'url': 'https://api-v2.soundcloud.com/media/1/stream/hls',
                'format': {'protocol': 'hls'},
              },
              {
                'url': 'https://api-v2.soundcloud.com/media/1/stream/progressive',
                'format': {'protocol': 'progressive'},
              },
            ],
          },
        },
      ],
    });
    final items = ExternalSourceService.parseSoundCloudSearchJson(payload);
    expect(items, hasLength(1));
    final first = items.single;
    expect(first.title, 'Midnight Signal');
    expect(first.author, 'ActOne');
    expect(first.duration, const Duration(seconds: 210));
    expect(first.thumbnailUrl, 'https://i1.sndcdn.com/artworks-123-t500x500.jpg');
    expect(first.displaySource, 'SoundCloud');
    final entry = ExternalSourceService.lookup(first.videoId);
    expect(
      entry?.transcodingUrl,
      'https://api-v2.soundcloud.com/media/1/stream/progressive',
    );
    expect(entry?.trackAuthorization, 'auth-token-xyz');
  });

  test('parseBilibiliPlayUrlJson picks highest-bandwidth DASH audio stream', () {
    final payload = jsonEncode({
      'code': 0,
      'data': {
        'dash': {
          'audio': [
            {'bandwidth': 64000, 'baseUrl': 'https://cdn.bili.example/low.m4s'},
            {'bandwidth': 192000, 'baseUrl': 'https://cdn.bili.example/hi.m4s'},
          ],
        },
      },
    });
    expect(
      ExternalSourceService.parseBilibiliPlayUrlJson(payload),
      'https://cdn.bili.example/hi.m4s',
    );
    expect(ExternalSourceService.sourceLabelForId('stream_ext_bili_abcdef123456'), 'Bilibili');
    expect(ExternalSourceService.sourceLabelForId('stream_ext_sc_abcdef123456'), 'SoundCloud');
    expect(ExternalSourceService.sourceLabelForId('stream_dQw4w9WgXcQ'), 'YouTube');
  });

  test('external source registry persists across app restarts and recovers legacy IDs', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    ExternalSourceService.attachPersistence(prefs);

    final reg = ExternalSourceService.register(
      kind: ExternalSourceKind.soundcloud,
      url: 'https://soundcloud.com/act/midnight',
      transcodingUrl: 'https://api-v2.soundcloud.com/media/1/stream/hls',
      trackAuthorization: 'tok-99',
    );
    // Flush debounced persistence via dispose, then simulate cold restart.
    ExternalSourceService.dispose();
    ExternalSourceService.resetForTesting();
    expect(ExternalSourceService.lookup(reg.id), isNull);

    ExternalSourceService.attachPersistence(prefs);
    final restored = ExternalSourceService.lookup(reg.id);
    expect(restored, isNotNull);
    expect(restored!.url, 'https://soundcloud.com/act/midnight');
    expect(restored.kind, ExternalSourceKind.soundcloud);
    expect(restored.transcodingUrl, 'https://api-v2.soundcloud.com/media/1/stream/hls');
    expect(restored.trackAuthorization, 'tok-99');

    // Legacy ID missing from registry self-heals by querying its source.
    ExternalSourceService.debugFetchText = (_) async => jsonEncode({
      'code': 0,
      'data': {
        'result': [
          {
            'bvid': 'BV1pc411X769',
            'title': 'Legacy Bili Song',
            'author': 'BiliAct',
            'duration': '3:05',
          },
        ],
      },
    });
    final recovered = await ExternalSourceService.recoverMissingEntry(
      'ext_bili_000000000001',
      title: 'Legacy Bili Song',
      artist: 'BiliAct',
    );
    expect(recovered, isNotNull);
    expect(recovered!.url, 'https://www.bilibili.com/video/BV1pc411X769');
    expect(
      ExternalSourceService.lookup('ext_bili_000000000001')?.url,
      'https://www.bilibili.com/video/BV1pc411X769',
    );
  });

  test('supportsVideo enables YouTube and Bilibili and disables audio-only sources', () {
    expect(ExternalSourceService.supportsVideo('dQw4w9WgXcQ'), isTrue);
    expect(ExternalSourceService.supportsVideo('stream_dQw4w9WgXcQ'), isTrue);
    expect(ExternalSourceService.supportsVideo('ext_bili_1234567890ab'), isTrue);
    expect(ExternalSourceService.supportsVideo('stream_ext_bili_1234567890ab'), isTrue);
    expect(ExternalSourceService.supportsVideo('ext_sc_1234567890ab'), isFalse);
    expect(ExternalSourceService.supportsVideo('ext_bc_1234567890ab'), isFalse);
    expect(ExternalSourceService.supportsVideo('ext_url_1234567890ab'), isFalse);
    expect(ExternalSourceService.supportsVideo('ext_sp_1234567890ab'), isFalse);
  });

  test('parseBilibiliPlayUrlVideoJson prefers AVC/H.264, respects maxHeight, and sorts tallest first', () {
    final payload = jsonEncode({
      'code': 0,
      'data': {
        'dash': {
          'video': [
            {'height': 1080, 'codecid': 7, 'codecs': 'avc1.640028', 'baseUrl': 'https://cdn.bili.example/1080_avc.m4s'},
            {'height': 720, 'codecid': 12, 'codecs': 'hev1.1.6.L120.90', 'baseUrl': 'https://cdn.bili.example/720_hevc.m4s'},
            {'height': 720, 'codecid': 7, 'codecs': 'avc1.64001f', 'baseUrl': 'https://cdn.bili.example/720_avc.m4s'},
            {'height': 480, 'codecid': 7, 'codecs': 'avc1.4d401e', 'baseUrl': 'https://cdn.bili.example/480_avc.m4s'},
          ],
        },
      },
    });
    final ladder = ExternalSourceService.parseBilibiliPlayUrlVideoJson(
      payload,
      maxHeight: 720,
    );
    expect(ladder.map((v) => v.height), [720, 480]);
    expect(ladder.first.url, 'https://cdn.bili.example/720_avc.m4s');

    // Falls back to lowest available rung when all streams exceed maxHeight.
    final fallbackOnly = ExternalSourceService.parseBilibiliPlayUrlVideoJson(
      payload,
      maxHeight: 360,
    );
    expect(fallbackOnly.map((v) => v.height), [480]);
  });

  test('resolveFastVideoLinks reuses cached Bilibili playurl from audio resolution in 0 extra requests', () async {
    final entry = ExternalSourceService.register(
      kind: ExternalSourceKind.bilibili,
      url: 'https://www.bilibili.com/video/BV1pc411X769',
    );
    var hits = 0;
    ExternalSourceService.debugFetchText = (uri) async {
      hits++;
      if (uri.path.contains('pagelist')) {
        return jsonEncode({
          'code': 0,
          'data': [
            {'cid': 99887766},
          ],
        });
      }
      return jsonEncode({
        'code': 0,
        'data': {
          'dash': {
            'audio': [
              {'bandwidth': 192000, 'baseUrl': 'https://cdn.bili.example/audio.m4s'},
            ],
            'video': [
              {'height': 1080, 'codecid': 7, 'baseUrl': 'https://cdn.bili.example/v1080.m4s'},
              {'height': 720, 'codecid': 7, 'baseUrl': 'https://cdn.bili.example/v720.m4s'},
              {'height': 480, 'codecid': 7, 'baseUrl': 'https://cdn.bili.example/v480.m4s'},
            ],
          },
        },
      });
    };

    final audio = await ExternalSourceService.resolveFastStream(entry.id);
    expect(audio?.url, 'https://cdn.bili.example/audio.m4s');
    expect(hits, 2); // pagelist + playurl

    final video = await ExternalSourceService.resolveFastVideoLinks(
      entry.id,
      maxHeight: 720,
    );
    expect(video, isNotNull);
    expect(video!.ladder.map((v) => v.height), [720, 480]);
    expect(video.headers['Referer'], 'https://www.bilibili.com/');
    expect(hits, 2); // zero extra requests
  });

  test('attachPersistence restores persisted Bilibili cookie and SoundCloud client_id across restarts', () async {
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    SharedPreferences.setMockInitialValues({
      'peerm_ext_bili_cookie': 'buvid3=persisted_b3',
      'peerm_ext_bili_cookie_ts': nowMs,
      'peerm_ext_sc_client_id': 'persisted_sc_client_id_123456',
      'peerm_ext_sc_client_id_ts': nowMs,
    });
    final prefs = await SharedPreferences.getInstance();
    ExternalSourceService.attachPersistence(prefs);

    var scCalled = false;
    ExternalSourceService.debugFetchText = (uri) async {
      if (uri.host == 'api-v2.soundcloud.com') {
        scCalled = true;
        expect(uri.queryParameters['client_id'], 'persisted_sc_client_id_123456');
        return jsonEncode({'collection': []});
      }
      return null;
    };
    ExternalSourceService.soundcloudEnabled = true;
    await ExternalSourceService.searchEnabledSources('lofi');
    expect(scCalled, isTrue);
  });

  test('ArtworkService and ArtworkPalette resize Bilibili and SoundCloud thumbnails without breaking lossless fallback', () {
    final biliCandidates = ArtworkService.thumbnailCandidates(
      'http://i0.hdslb.com/bfs/archive/sample.jpg',
    );
    expect(biliCandidates, [
      'https://i0.hdslb.com/bfs/archive/sample.jpg@480w_300h_1c.webp',
      'https://i0.hdslb.com/bfs/archive/sample.jpg',
      'http://i0.hdslb.com/bfs/archive/sample.jpg',
    ]);
    expect(
      ArtworkPalette.microThumbnailUrl('https://i0.hdslb.com/bfs/archive/sample.jpg'),
      'https://i0.hdslb.com/bfs/archive/sample.jpg@120w_120h_1c.webp',
    );
    expect(
      ArtworkPalette.microThumbnailUrl('https://i1.sndcdn.com/artworks-abc-t500x500.jpg'),
      'https://i1.sndcdn.com/artworks-abc-t120x120.jpg',
    );
  });

  test('PlayerService.describeStreamFailure uses external source label instead of YouTube', () {
    final biliSong = Song(
      id: 'stream_ext_bili_1234567890ab',
      title: 'Bili Track',
      fileName: 'bili.m4a',
      size: 0,
      checksum: 'stream_ext_bili_1234567890ab',
      sourceDeviceId: 'stream',
      addedAt: DateTime(2026),
    );
    final described = PlayerService.describeStreamFailure(
      const StreamFetchFailure(
        videoId: 'ext_bili_1234567890ab',
        kind: StreamFetchFailureKind.blocked,
        detail: 'HTTP 403',
      ),
      biliSong,
    );
    expect(described.label, contains('Bilibili'));
    expect(described.label, isNot(contains('YouTube')));
    expect(described.message, contains('Bilibili'));
    expect(described.message, isNot(contains('YouTube')));
  });

  test('parseBilibiliAudioMirrors prefers Akamai CDN and compact <=220kbps streams', () {
    final payload = jsonEncode({
      'code': 0,
      'data': {
        'dash': {
          'audio': [
            {
              'bandwidth': 192000,
              'baseUrl': 'https://upos-sz-mirrorcosov.bilivideo.com/compact.m4s',
              'backupUrl': [
                'https://upos-hz-mirrorakam.akamaized.net/compact_akam.m4s',
              ],
            },
            {
              'bandwidth': 512000,
              'baseUrl': 'https://upos-sz-mirrorcosov.bilivideo.com/hires.m4s',
            },
          ],
        },
      },
    });
    final mirrors = ExternalSourceService.parseBilibiliAudioMirrors(payload);
    expect(mirrors, [
      'https://upos-hz-mirrorakam.akamaized.net/compact_akam.m4s',
      'https://upos-sz-mirrorcosov.bilivideo.com/compact.m4s',
    ]);
  });

  test('resolveFastVideoLinks sends try_look=1 and returns 1080p/720p H.264 rungs with Akamai first', () async {
    final entry = ExternalSourceService.register(
      kind: ExternalSourceKind.bilibili,
      url: 'https://www.bilibili.com/video/BV1GJ411x7h7',
    );
    Uri? playUrlUri;
    ExternalSourceService.debugFetchText = (uri) async {
      if (uri.path.contains('pagelist')) {
        return jsonEncode({
          'code': 0,
          'data': [
            {'cid': 11223344},
          ],
        });
      }
      playUrlUri = uri;
      return jsonEncode({
        'code': 0,
        'data': {
          'dash': {
            'video': [
              {
                'height': 1080,
                'codecid': 7,
                'baseUrl': 'https://upos-sz-mirrorcosov.bilivideo.com/1080.m4s',
                'backupUrl': ['https://upos-hz-mirrorakam.akamaized.net/1080_akam.m4s'],
              },
              {
                'height': 720,
                'codecid': 7,
                'baseUrl': 'https://upos-hz-mirrorakam.akamaized.net/720_akam.m4s',
              },
            ],
          },
        },
      });
    };

    final video = await ExternalSourceService.resolveFastVideoLinks(
      entry.id,
      maxHeight: 1080,
    );
    expect(playUrlUri?.queryParameters['try_look'], '1');
    expect(video, isNotNull);
    expect(video!.ladder.map((v) => v.height), [1080, 720]);
    expect(
      video.ladder.first.url,
      'https://upos-hz-mirrorakam.akamaized.net/1080_akam.m4s',
    );
  });

  test('parseHlsVodSegments extracts init.mp4 and ordered segment URIs', () {
    const m3u8 = '''
#EXTM3U
#EXT-X-VERSION:7
#EXT-X-MAP:URI="init.mp4?tok=1"
#EXTINF:10.0,
data000.m4s?tok=1
#EXTINF:10.0,
https://cdn.example/data001.m4s
''';
    final parsed = ExternalSourceService.parseHlsVodSegments(
      m3u8,
      Uri.parse('https://playback.soundcloud.cloud/abc/playlist.m3u8'),
    );
    expect(parsed.duration, const Duration(seconds: 20));
    final untimed = ExternalSourceService.parseHlsVodSegments(
      m3u8.replaceFirst('#EXTINF:10.0,', ''),
      Uri.parse('https://example.com/test.m3u8'),
    );
    expect(untimed.duration, isNull);
    expect(parsed.initUrl, 'https://playback.soundcloud.cloud/abc/init.mp4?tok=1');
    expect(parsed.segmentUrls, [
      'https://playback.soundcloud.cloud/abc/data000.m4s?tok=1',
      'https://cdn.example/data001.m4s',
    ]);
  });

  test('parseSoundCloudSearchJson prefers audio/mp4 HLS over 404 audio/mpegurl', () {
    final payload = jsonEncode({
      'collection': [
        {
          'permalink_url': 'https://soundcloud.com/act/hls-only',
          'title': 'HLS Track',
          'duration': 180000,
          'track_authorization': 'auth-hls',
          'user': {'username': 'ActHls'},
          'media': {
            'transcodings': [
              {
                'url': 'https://api-v2.soundcloud.com/media/1/abr_sq/hls',
                'preset': 'abr_sq',
                'format': {'protocol': 'hls', 'mime_type': 'audio/mpegurl'},
              },
              {
                'url': 'https://api-v2.soundcloud.com/media/1/aac_96k/hls',
                'preset': 'aac_96k',
                'format': {'protocol': 'hls', 'mime_type': 'audio/mp4; codecs="mp4a.40.2"'},
              },
              {
                'url': 'https://api-v2.soundcloud.com/media/1/aac_160k/hls',
                'preset': 'aac_160k',
                'format': {'protocol': 'hls', 'mime_type': 'audio/mp4; codecs="mp4a.40.2"'},
              },
            ],
          },
        },
      ],
    });
    final items = ExternalSourceService.parseSoundCloudSearchJson(payload);
    expect(items, hasLength(1));
    final entry = ExternalSourceService.lookup(items.single.videoId);
    expect(
      entry?.transcodingUrl,
      'https://api-v2.soundcloud.com/media/1/aac_160k/hls',
    );
  });

  test('register skips SharedPreferences rewrite when entry is unchanged', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    ExternalSourceService.attachPersistence(prefs);

    ExternalSourceService.register(
      kind: ExternalSourceKind.bilibili,
      url: 'https://www.bilibili.com/video/BV1xx411c7mD',
    );
    await Future<void>.delayed(const Duration(milliseconds: 350));
    final firstJson = prefs.getString('peerm_external_source_registry');
    expect(firstJson, isNotNull);

    // Clear the stored string in prefs to detect whether an identical register()
    // triggers a redundant write after the 250ms debounce.
    await prefs.remove('peerm_external_source_registry');
    ExternalSourceService.register(
      kind: ExternalSourceKind.bilibili,
      url: 'https://www.bilibili.com/video/BV1xx411c7mD',
    );
    await Future<void>.delayed(const Duration(milliseconds: 350));
    expect(prefs.getString('peerm_external_source_registry'), isNull);

    // Changing a field must persist again.
    ExternalSourceService.register(
      kind: ExternalSourceKind.bilibili,
      url: 'https://www.bilibili.com/video/BV1xx411c7mD',
      transcodingUrl: 'https://cdn.example/changed.m4s',
    );
    await Future<void>.delayed(const Duration(milliseconds: 350));
    expect(prefs.getString('peerm_external_source_registry'), isNotNull);
  });

  test('startHeaderedAudioStream rejects truncated transfer and cleans temp files', () async {
    await HttpOverrides.runWithHttpOverrides(() async {
      final dir = Directory.systemTemp.createTempSync('peerm_trunc_');
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        // First range serves 60 KB of a 300 KB file; subsequent ranges fail 500
        // so the transfer stops short and must be rejected without adoption.
        final range = req.headers.value(HttpHeaders.rangeHeader) ?? '';
        if (range.startsWith('bytes=0-')) {
          req.response.statusCode = HttpStatus.partialContent;
          req.response.headers.set(HttpHeaders.contentRangeHeader, 'bytes 0-59999/300000');
          req.response.headers.contentLength = 60000;
          req.response.add(List<int>.filled(60000, 7));
          await req.response.close();
        } else {
          req.response.statusCode = HttpStatus.internalServerError;
          await req.response.close();
        }
      });
      try {
        ExternalSourceService.debugMaxFastRamBytesOverride = 120 * 1024;
        final started = await ExternalSourceService.startHeaderedAudioStream(
          videoId: 'ext_bili_trunc1234',
          url: 'http://127.0.0.1:${server.port}/audio.m4s',
          ext: 'm4a',
          headers: const {},
          cacheDir: dir,
          isStale: () => false,
        );
        expect(started, isNull);
        expect(dir.listSync(), isEmpty);
      } finally {
        await server.close(force: true);
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      }
    }, _RealHttpOverrides());
  });

  test('startHeaderedAudioStream streams large files to disk once and finalizes cleanly', () async {
    await HttpOverrides.runWithHttpOverrides(() async {
      final dir = Directory.systemTemp.createTempSync('peerm_disk_stream_');
      final payload = List<int>.generate(220 * 1024, (i) => i & 0xff);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        final range = req.headers.value(HttpHeaders.rangeHeader) ?? 'bytes=0-';
        final m = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(range);
        final start = int.parse(m!.group(1)!);
        final requestedEnd = m.group(2)!.isEmpty ? payload.length - 1 : int.parse(m.group(2)!);
        final end = requestedEnd >= payload.length ? payload.length - 1 : requestedEnd;
        final slice = payload.sublist(start, end + 1);
        req.response.statusCode = HttpStatus.partialContent;
        req.response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-$end/${payload.length}',
        );
        req.response.headers.contentLength = slice.length;
        req.response.add(slice);
        await req.response.close();
      });
      try {
        ExternalSourceService.debugMaxFastRamBytesOverride = 128 * 1024;
        final started = await ExternalSourceService.startHeaderedAudioStream(
          videoId: 'ext_bili_disk1234',
          url: 'http://127.0.0.1:${server.port}/audio.m4s',
          ext: 'm4a',
          headers: const {},
          cacheDir: dir,
          isStale: () => false,
        );
        expect(started, isNotNull);
        expect(started!.ramBuffer, isNull);
        expect(started.localPath, isNotNull);
        final finalFile = await started.done;
        expect(finalFile, isNotNull);
        expect(finalFile!.existsSync(), isTrue);
        expect(finalFile.lengthSync(), payload.length);
        expect(
          dir.listSync().where((e) => e.path.contains('.tmp.')),
          isEmpty,
        );
      } finally {
        await server.close(force: true);
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      }
    }, _RealHttpOverrides());
  });
}

class _RealHttpOverrides extends HttpOverrides {}

class _ThrowingCachePort extends StreamCachePort {
  const _ThrowingCachePort();

  @override
  Future<File?> getCachedFile(String videoId) =>
      throw StateError('direct audio stream must not touch disk cache');
}
