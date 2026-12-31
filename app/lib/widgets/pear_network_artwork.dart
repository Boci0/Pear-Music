import 'dart:collection';

import 'package:flutter/material.dart';

import '../services/artwork_service.dart';

/// Network artwork widget with automatic fallback across thumbnail qualities
/// (e.g. YouTube `sddefault.jpg` -> original URL -> `hqdefault.jpg` ->
/// `mqdefault.jpg`) and CDN headers (such as Bilibili `Referer`).
class PearNetworkArtwork extends StatefulWidget {
  const PearNetworkArtwork({
    super.key,
    required this.url,
    required this.placeholder,
    this.videoId,
    this.width,
    this.height,
    this.cacheWidth,
    this.fit = BoxFit.cover,
  });

  final String? url;
  final String? videoId;
  final Widget placeholder;
  final double? width;
  final double? height;
  final int? cacheWidth;
  final BoxFit fit;

  static const int _maxFailedUrls = 512;
  static final LinkedHashSet<String> _failedUrls = LinkedHashSet<String>();

  static void _rememberFailed(String url) {
    _failedUrls.remove(url);
    _failedUrls.add(url);
    while (_failedUrls.length > _maxFailedUrls) {
      _failedUrls.remove(_failedUrls.first);
    }
  }

  /// Exposed for tests to inspect or clear the known-failed URL cache.
  @visibleForTesting
  static void clearFailedCache() => _failedUrls.clear();

  @override
  State<PearNetworkArtwork> createState() => _PearNetworkArtworkState();
}

class _PearNetworkArtworkState extends State<PearNetworkArtwork> {
  late List<String> _candidates;
  int _attempt = 0;

  @override
  void initState() {
    super.initState();
    _rebuildCandidates();
  }

  @override
  void didUpdateWidget(covariant PearNetworkArtwork oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.url != widget.url || oldWidget.videoId != widget.videoId) {
      _rebuildCandidates();
    }
  }

  void _rebuildCandidates() {
    _candidates = ArtworkService.thumbnailCandidates(
      widget.url,
      videoId: widget.videoId,
    );
    _attempt = 0;
    // Skip URLs already known to 404/fail in this session so scrolling back
    // hits the working fallback immediately.
    while (_attempt < _candidates.length &&
        PearNetworkArtwork._failedUrls.contains(_candidates[_attempt])) {
      _attempt++;
    }
  }

  void _advanceFrom(int failedAttempt, String failedUrl) {
    PearNetworkArtwork._rememberFailed(failedUrl);
    if (!mounted || _attempt != failedAttempt) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _attempt != failedAttempt) return;
      var next = failedAttempt + 1;
      while (next < _candidates.length &&
          PearNetworkArtwork._failedUrls.contains(_candidates[next])) {
        next++;
      }
      setState(() => _attempt = next);
    });
  }

  @override
  Widget build(BuildContext context) {
    if (_attempt >= _candidates.length) {
      return widget.placeholder;
    }
    final currentAttempt = _attempt;
    final currentUrl = _candidates[currentAttempt];
    return Image.network(
      currentUrl,
      key: ValueKey('pear_art_${widget.videoId ?? widget.url ?? ''}_$currentAttempt'),
      headers: ArtworkService.imageHeadersForUrl(currentUrl),
      width: widget.width,
      height: widget.height,
      cacheWidth: widget.cacheWidth,
      fit: widget.fit,
      filterQuality: FilterQuality.low,
      gaplessPlayback: true,
      // No byte counter is displayed. Rebuild only when a frame is ready.
      frameBuilder: (_, child, frame, synchronous) =>
          synchronous || frame != null ? child : widget.placeholder,
      errorBuilder: (_, _, _) {
        _advanceFrom(currentAttempt, currentUrl);
        return widget.placeholder;
      },
    );
  }
}
