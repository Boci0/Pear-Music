import 'dart:async';
import 'dart:io' show HandshakeException, HttpException, SocketException;
import '../theme/glass.dart';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http show ClientException;
import 'package:provider/provider.dart';

import '../controllers/app_controller.dart';
import '../services/debug_log.dart';
import '../services/external_source_service.dart';
import '../services/player_service.dart';
import '../services/recommendation_service.dart';
import '../services/youtube_search_service.dart';
import '../widgets/explore_discovery.dart';

/// Local examples for Gallery. Opening a preview must not start online lookups.
class ExplorePreview {
  const ExplorePreview(this.tracks, {this.query = ''});
  final List<YouTubeSearchResult> tracks;
  final String query;
}

/// Middle section: Explore music with YouTube search, stream playback,
/// mood/genre pills, and dynamic recommended music feeds.
class ExploreScreen extends StatefulWidget {
  final bool isActive;
  const ExploreScreen({super.key, this.isActive = true});

  static String _pendingQuery = '';
  static final _searchRequests = ValueNotifier<int>(0);
  static final ValueNotifier<int> _rerollRequests = ValueNotifier(0);
  static final ValueNotifier<int> _clearRequests = ValueNotifier(0);
  static Map<String, Object?> Function()? _snapshotReader;

  /// Searches online for [query] as typing it here does. Library's "Search
  /// online" row calls this, then switches to this tab.
  static void requestSearch(String query) {
    _pendingQuery = query.trim();
    _searchRequests.value++;
  }

  /// Triggers a Quick Radio Mix re-roll (used by the control port).
  static void requestReroll() => _rerollRequests.value++;

  /// Clears any active Explore search (used by the control port).
  static void requestClearSearch() => _clearRequests.value++;

  /// Live diagnostic snapshot of the mounted Explore tab (used by the control port).
  static Map<String, Object?>? debugSnapshot() => _snapshotReader?.call();

  @override
  State<ExploreScreen> createState() => _ExploreScreenState();
}

class _ExploreScreenState extends State<ExploreScreen> {
  final TextEditingController _searchController = TextEditingController();
  final FocusNode _searchFocusNode = FocusNode();
  List<YouTubeSearchResult> _results = [];
  List<YouTubeSearchResult> _recommendedResults = [];
  bool _isLoading = false;
  bool _isLoadingRecommendations = false;
  String? _error;
  String _lastQuery = '';

  /// Whether the last search was the live-streams-only one.
  bool _lastSearchLive = false;

  /// Search for streams that are on right now.
  bool _liveOnly = false;
  Timer? _debounceTimer;
  int _searchToken = 0;
  int _recommendationToken = 0;
  int? _lastRecommendationLoadMs;
  int? _lastSearchLoadMs;
  String? _selectedGenre;
  String _recommendationSeedLabel = 'Trending Mix';
  String? _lastRecommendationSeedTitle;

  static const List<String> _genres = [
    'Trending',
    'Chill & Lofi',
    'Synthwave',
    'Indie & Rock',
    'Electronic',
    'Acoustic',
    'Gaming',
    'Jazz',
    'Pop',
    'Hip Hop',
  ];

  static const Map<String, String> _genreSearchQueries = {
    'Trending': 'Trending Music Songs',
    'Chill & Lofi': 'Lofi Chill Beats',
    'Synthwave': 'Synthwave Retro Music',
    'Indie & Rock': 'Indie Rock Hits',
    'Electronic': 'Electronic Dance Hits',
    'Acoustic': 'Acoustic Guitar Hits',
    'Gaming': 'Gaming OST Music',
    'Jazz': 'Jazz Classics',
    'Pop': 'Popular Pop Songs',
    'Hip Hop': 'Hip Hop Hits',
  };

  @override
  void initState() {
    super.initState();
    ExploreScreen._searchRequests.addListener(_onSearchRequest);
    ExploreScreen._rerollRequests.addListener(_onRerollRequest);
    ExploreScreen._clearRequests.addListener(_onClearRequest);
    ExploreScreen._snapshotReader = _buildSnapshot;
    final preview = context.read<ExplorePreview?>();
    if (ExploreScreen._pendingQuery.isNotEmpty) {
      _onSearchRequest();
    } else if (preview != null && preview.query.isNotEmpty) {
      _searchController.text = preview.query;
      _performSearch(preview.query);
    }
    if (widget.isActive) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _searchController.text.isEmpty) _loadRecommendations();
      });
    }
  }

  @override
  void didUpdateWidget(covariant ExploreScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.isActive && !oldWidget.isActive) {
      if (_searchController.text.isEmpty &&
          _recommendedResults.isEmpty &&
          !_isLoadingRecommendations) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _loadRecommendations();
        });
      }
    }
  }

  @override
  void dispose() {
    ExploreScreen._searchRequests.removeListener(_onSearchRequest);
    ExploreScreen._rerollRequests.removeListener(_onRerollRequest);
    ExploreScreen._clearRequests.removeListener(_onClearRequest);
    if (identical(ExploreScreen._snapshotReader, _buildSnapshot)) {
      ExploreScreen._snapshotReader = null;
    }
    _debounceTimer?.cancel();
    _searchController.dispose();
    _searchFocusNode.dispose();
    super.dispose();
  }

  void _onRerollRequest() {
    if (!mounted) return;
    _loadRecommendations();
  }

  void _onClearRequest() {
    if (!mounted) return;
    _clearSearch();
  }

  Map<String, Object?> _buildSnapshot() {
    final activeItems = _results.isNotEmpty ? _results : _recommendedResults;
    return {
      'query': _searchController.text.trim(),
      'seedLabel': _recommendationSeedLabel,
      'isSearching': _isLoading,
      'isLoadingRecommendations': _isLoadingRecommendations,
      'lastRecommendationLoadMs': _lastRecommendationLoadMs,
      'lastSearchLoadMs': _lastSearchLoadMs,
      'resultsCount': _results.length,
      'recommendedCount': _recommendedResults.length,
      'items': [
        for (var i = 0; i < activeItems.length; i++)
          {
            'i': i,
            'id': activeItems[i].videoId,
            'title': activeItems[i].title,
            'author': activeItems[i].author,
            'source': activeItems[i].displaySource,
            'thumbnailUrl': activeItems[i].thumbnailUrl,
          },
      ],
    };
  }

  Future<void> _loadRecommendations() async {
    if (_isLoadingRecommendations) return;
    final preview = context.read<ExplorePreview?>();
    if (preview != null) {
      final tracks = preview.tracks;
      final offset = tracks.isEmpty
          ? 0
          : (_recommendationToken++ * 3) % tracks.length;
      setState(() {
        _recommendedResults = [...tracks.skip(offset), ...tracks.take(offset)];
        _recommendationSeedLabel = tracks.isEmpty
            ? 'Trending Mix'
            : 'Based on "${tracks[offset].title}"';
      });
      return;
    }
    final token = ++_recommendationToken;
    final sw = Stopwatch()..start();
    setState(() {
      _isLoadingRecommendations = true;
    });
    DebugLog.write('[explore] re-roll start');

    try {
      final controller = context.read<AppController>();
      final librarySongs = controller.songs;
      final random = Random();
      List<YouTubeSearchResult> items = [];
      String source = 'none';
      String seedLabel = 'Trending Mix';

      final candidateLibrary = librarySongs
          .where((s) => s.title != _lastRecommendationSeedTitle)
          .toList();
      // Always follow a library song when one is available. The search-based
      // fallback feeds return far fewer items (about 15) than a radio mix
      // (about 50), and that size jump on re-roll read as the list growing.
      final useLibrary = candidateLibrary.isNotEmpty;
      String? externalQueryHint;
      Future<List<YouTubeSearchResult>>? externalFuture;

      Future<List<YouTubeSearchResult>> startExternalFor(String rawQuery) {
        final extQuery = rawQuery
            .replaceAll('Based on "', '')
            .replaceAll('"', '')
            .trim()
            .split(RegExp(r'\s+'))
            .where((w) => w.isNotEmpty)
            .take(4)
            .join(' ');
        if (extQuery.isEmpty) return Future.value(const []);
        return ExternalSourceService.searchEnabledSources(
          extQuery,
          perSourceLimit: 4,
        ).timeout(
          const Duration(milliseconds: 2500),
          onTimeout: () => const [],
        );
      }

      if (useLibrary) {
        final seed = candidateLibrary[random.nextInt(candidateLibrary.length)];
        seedLabel = 'Based on "${seed.title}"';
        _lastRecommendationSeedTitle = seed.title;
        externalQueryHint = RecommendationService.cleanSongQuery(seed);
        if (ExternalSourceService.hasExternalSearchSources) {
          externalFuture = startExternalFor(
            externalQueryHint.isNotEmpty ? externalQueryHint : seed.title,
          );
        }

        try {
          final batch = await RecommendationService.fetchRadio(seed);
          if (batch.items.isNotEmpty) {
            source = 'radio';
            items = batch.items
                .map(
                  (item) => YouTubeSearchResult(
                    videoId: item.videoId,
                    title: item.title,
                    author: item.artist,
                    duration: item.duration,
                    thumbnailUrl: item.thumbnailUrl,
                  ),
                )
                .toList();
          }
        } catch (e) {
          DebugLog.write('[explore] recommendations failed: $e');
        }

        if (items.isEmpty) {
          try {
            final clean = RecommendationService.cleanSongQuery(seed);
            items = await YouTubeSearchService.search(
              '$clean songs',
              limit: 30,
            );
            if (items.isNotEmpty) source = 'radio-search';
          } catch (e) {
            DebugLog.write('[explore] radio search failed: $e');
          }
        }
      }

      if (items.isEmpty) {
        const curatedSeeds = [
          'Top Hits 2026',
          'Trending Music',
          'Chill Lo-Fi Beats',
          'Synthwave Chill',
          'Indie Pop Hits',
          'Acoustic Chill',
          'Electronic Dance',
          'Midnight Jazz',
        ];
        final remaining = curatedSeeds
            .where((s) => s != _lastRecommendationSeedTitle)
            .toList();
        final pool = remaining.isNotEmpty ? remaining : curatedSeeds;
        final chosen = pool[random.nextInt(pool.length)];
        seedLabel = chosen;
        _lastRecommendationSeedTitle = chosen;
        if (ExternalSourceService.hasExternalSearchSources &&
            externalFuture == null) {
          externalFuture = startExternalFor(chosen);
        }
        items = await YouTubeSearchService.search(chosen, limit: 30);
        source = 'curated';
      }

      // Await the concurrently running external search (bounded to 900ms after
      // primary completes) and blend once so all sources appear together.
      if (items.isNotEmpty && externalFuture != null) {
        final extra = await externalFuture.timeout(
          const Duration(milliseconds: 900),
          onTimeout: () => const [],
        );
        if (extra.isNotEmpty) {
          items = ExternalSourceService.blendResults(
            items,
            extra,
            startAt: 4,
            maxExternal: 6,
          );
        }
      }

      if (mounted && token == _recommendationToken) {
        final previousCount = _recommendedResults.length;
        final totalMs = sw.elapsedMilliseconds;
        setState(() {
          _recommendedResults = items;
          _recommendationSeedLabel = seedLabel;
          _isLoadingRecommendations = false;
          _lastRecommendationLoadMs = totalMs;
        });
        DebugLog.write(
          '[explore] re-roll done: source=$source seed="$seedLabel" '
          'items=${items.length} previous=$previousCount ms=$totalMs',
        );
      }
    } catch (e) {
      DebugLog.write('[explore] re-roll failed: $e');
      if (mounted) {
        setState(() {
          _isLoadingRecommendations = false;
        });
      }
    }
  }

  void _onSearchRequest() {
    final query = ExploreScreen._pendingQuery;
    if (query.isEmpty || !mounted) return;
    ExploreScreen._pendingQuery = '';
    _selectedGenre = null;
    _liveOnly = false;
    _lastQuery = '';
    _searchController.text = query;
    _performSearch(query);
  }

  void _onQueryChanged(String query) {
    _debounceTimer?.cancel();
    final trimmed = query.trim();
    if (trimmed.isEmpty) {
      _clearSearch();
      return;
    }
    // Invalidate the previous request immediately, including during debounce.
    _searchToken++;
    if (_selectedGenre != null ||
        _results.isNotEmpty ||
        _error != null ||
        _isLoading != (trimmed.length >= 2)) {
      setState(() {
        _selectedGenre = null;
        _results = [];
        _error = null;
        _isLoading = trimmed.length >= 2;
      });
    }
    if (trimmed.length < 2) {
      if (_lastQuery.isNotEmpty) setState(() => _lastQuery = '');
      return;
    }
    _debounceTimer = Timer(const Duration(milliseconds: 400), () {
      _performSearch(trimmed);
    });
  }

  static String _friendlySearchError(Object e) {
    if (e is SocketException ||
        e is HandshakeException ||
        e is http.ClientException ||
        e is HttpException) {
      return 'Could not reach the server. Check your internet connection.';
    }
    if (e is TimeoutException) {
      return 'Search timed out. Check your connection and try again.';
    }
    return 'Could not complete search. Try again.';
  }

  Future<void> _performSearch(String query) async {
    _debounceTimer?.cancel();
    final trimmed = query.trim();
    if (trimmed.isEmpty) return;
    final live = _liveOnly;
    final isDirectLink =
        YouTubeSearchService.extractDirectVideoId(trimmed) != null ||
        ExternalSourceService.detectUrl(trimmed) != null;
    if (trimmed == _lastQuery &&
        live == _lastSearchLive &&
        _results.isNotEmpty) {
      return;
    }
    final preview = context.read<ExplorePreview?>();
    if (preview != null) {
      final q = trimmed.toLowerCase();
      setState(() {
        _lastQuery = trimmed;
        _lastSearchLive = live;
        _isLoading = false;
        _error = null;
        _results = preview.tracks
            .where(
              (t) =>
                  (!live || t.isLive) &&
                  (_selectedGenre != null ||
                      q == 'live radio' ||
                      '${t.title} ${t.author}'.toLowerCase().contains(q)),
            )
            .toList();
      });
      return;
    }
    _lastQuery = trimmed;
    _lastSearchLive = live;
    final token = ++_searchToken;
    final sw = Stopwatch()..start();

    setState(() {
      _results = [];
      _isLoading = true;
      _error = null;
    });

    try {
      // Load primary, live, and enabled external sources concurrently and paint
      // the unified blended list in one atomic update (no mid-scroll jumps).
      final results = live && !isDirectLink
          ? await YouTubeSearchService.searchLive(trimmed, throwOnError: true)
          : await YouTubeSearchService.search(
              trimmed,
              limit: 30,
              includeLive: true,
              throwOnError: true,
            );
      if (mounted && token == _searchToken) {
        setState(() {
          _results = results;
          _isLoading = false;
          _lastSearchLoadMs = sw.elapsedMilliseconds;
        });
      }
    } catch (e) {
      DebugLog.write('[explore] search failed: $e');
      if (mounted && token == _searchToken) {
        setState(() {
          _results = [];
          _error = _friendlySearchError(e);
          _isLoading = false;
        });
      }
    }
  }

  void _toggleLive() {
    setState(() => _liveOnly = !_liveOnly);
    final typed = _searchController.text.trim();
    if (typed.isNotEmpty) {
      _performSearch(typed);
    } else if (_liveOnly) {
      _performSearch('live radio');
    } else {
      _clearSearch();
    }
  }

  void _toggleGenre(String genre) {
    final selected = _selectedGenre != genre;
    setState(() {
      _selectedGenre = selected ? genre : null;
    });
    if (selected) {
      final term = _genreSearchQueries[genre] ?? genre;
      _searchController.text = term;
      _performSearch(term);
    } else {
      _clearSearch();
    }
  }

  void _clearSearch() {
    _debounceTimer?.cancel();
    _searchToken++; // drop a search still in flight so it cannot refill the page
    if (_searchController.text.isNotEmpty) _searchController.clear();
    if (widget.isActive && _recommendedResults.isEmpty) _loadRecommendations();
    setState(() {
      _results = [];
      _lastQuery = '';
      _selectedGenre = null;
      _liveOnly = false;
      _isLoading = false;
      _error = null;
    });
  }

  Future<void> _playQuickMix(PlayerService player) async {
    final queue = PlayerService.quickMixBatch(
      _recommendedResults.map((r) => r.toSong()),
    );
    if (queue.isEmpty) return;
    await player.playSong(
      queue.first,
      queue: queue,
      sourceId: 'explore:quickmix',
      sourceTitle: 'Explore: $_recommendationSeedLabel',
    );
  }

  bool _hadTypedQuery = false;

  Widget _buildPage(PlayerService player, String? currentSongId) {
    final scheme = Theme.of(context).colorScheme;
    final fieldRadius = BorderRadius.circular(PearGlassTokens.r(14));
    _hadTypedQuery = _searchController.text.trim().isNotEmpty;
    final preview = context.read<ExplorePreview?>() != null;
    final searchField = TextField(
      controller: _searchController,
      focusNode: _searchFocusNode,
      onChanged: (q) {
        _onQueryChanged(q);
        // Only rebuild when transitioning between discovery and search mode;
        // subsequent debounced search triggers update the results list.
        final hasQuery = q.trim().isNotEmpty;
        if (hasQuery != _hadTypedQuery) {
          setState(() => _hadTypedQuery = hasQuery);
        }
      },
      textInputAction: TextInputAction.search,
      onSubmitted: _performSearch,
      decoration: InputDecoration(
        hintText: 'Songs, artists or a link',
        prefixIcon: const Icon(Icons.search_rounded),
        suffixIcon: ValueListenableBuilder<TextEditingValue>(
          valueListenable: _searchController,
          builder: (context, value, _) => value.text.isEmpty
              ? const SizedBox.shrink()
              : IconButton(
                  tooltip: 'Clear search',
                  icon: const Icon(Icons.clear_rounded),
                  onPressed: _clearSearch,
                ),
        ),
        filled: true,
        fillColor: PearSection.explore.panel,
        border: OutlineInputBorder(
          borderRadius: fieldRadius,
          borderSide: BorderSide.none,
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: fieldRadius,
          borderSide: BorderSide.none,
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: fieldRadius,
          borderSide: BorderSide(color: scheme.primary.withValues(alpha: 0.55)),
        ),
      ),
    );
    return Scaffold(
      body: SafeArea(
        bottom: false,
        child: ExploreDiscoveryView(
          searchField: searchField,
          preview: preview,
          waitingForInput:
              _searchController.text.trim().length == 1 && _lastQuery.isEmpty,
          genres: _genres,
          selectedGenre: _selectedGenre,
          liveOnly: _liveOnly,
          onGenreTap: _toggleGenre,
          onLiveTap: _toggleLive,
          query: _liveOnly && _searchController.text.trim().isEmpty
              ? 'live radio'
              : _searchController.text.trim(),
          isSearching: _isLoading,
          error: _error,
          onRetry: () => _performSearch(
            _lastQuery.isNotEmpty ? _lastQuery : _searchController.text.trim(),
          ),
          results: _results,
          recommended: _recommendedResults,
          isLoadingRecommendations: _isLoadingRecommendations,
          seedLabel: _recommendationSeedLabel,
          onPlayMix: preview
              ? () => ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(
                    content: Text('Sample tracks are for preview only.'),
                  ),
                )
              : () => _playQuickMix(player),
          onReroll: _loadRecommendations,
          currentSongId: currentSongId,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final player = context.read<PlayerService>();
    final currentSongId = context.select<PlayerService, String?>(
      (p) => p.currentSong?.id,
    );

    return CallbackShortcuts(
      bindings: {
        // Ctrl+F focuses the Explore search box on desktop.
        const SingleActivator(LogicalKeyboardKey.keyF, control: true): () =>
            _searchFocusNode.requestFocus(),
        // Ctrl+R re-rolls the Quick Radio Mix without touching the mouse.
        const SingleActivator(LogicalKeyboardKey.keyR, control: true): () {
          if (_searchController.text.trim().isEmpty) {
            _loadRecommendations();
          }
        },
      },
      child: _buildPage(player, currentSongId),
    );
  }
}
