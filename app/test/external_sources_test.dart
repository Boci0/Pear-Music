import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:peerm_app/controllers/app_controller.dart';
import 'package:peerm_app/screens/settings_screen.dart';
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

      await tester.ensureVisible(find.text('5 tracks'));
      await tester.tap(find.text('5 tracks'));
      await tester.pumpAndSettle();
      expect(identity.recommendationBatchSize, 5);
      expect(PlayerService.effectiveRecommendationBatchSize, 5);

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
}

class _ThrowingCachePort extends StreamCachePort {
  const _ThrowingCachePort();

  @override
  Future<File?> getCachedFile(String videoId) =>
      throw StateError('direct audio stream must not touch disk cache');
}
