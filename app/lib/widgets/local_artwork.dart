import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

/// A paused Android surface has no more vsyncs. Flush the removal of local
/// artwork once, without submitting an empty frame to the platform.
class AndroidArtworkBinding extends WidgetsFlutterBinding {
  @override
  bool get sendFramesToEngine =>
      super.sendFramesToEngine &&
      !LocalArtwork._parked.value &&
      LocalArtwork._waiting.isEmpty;
}

/// Retain the source of a still JPEG while the Android UI is stopped. The
/// ordinary Image widget remains responsible for decoding, fitting and errors.
class LocalArtwork extends StatefulWidget {
  const LocalArtwork._(this.image);

  final Image image;

  static Widget memory(
    Uint8List bytes, {
    Key? key,
    required double width,
    required double height,
    required int cacheWidth,
    required BoxFit fit,
    Alignment alignment = Alignment.center,
    bool gaplessPlayback = false,
    required ImageErrorWidgetBuilder errorBuilder,
  }) {
    final image = Image.memory(
      bytes,
      key: key,
      width: width,
      height: height,
      cacheWidth: cacheWidth,
      fit: fit,
      alignment: alignment,
      gaplessPlayback: gaplessPlayback,
      errorBuilder: errorBuilder,
    );
    if (defaultTargetPlatform != TargetPlatform.android ||
        bytes.length < 3 ||
        bytes[0] != 0xff ||
        bytes[1] != 0xd8 ||
        bytes[2] != 0xff) {
      return image;
    }
    return LocalArtwork._(image);
  }

  static final _parked = _Parked();
  static final _waiting = <_LocalArtworkState>{};
  static Timer? _pause;
  static Timer? _deadline;
  static final _observer = _ArtworkObserver();

  @override
  State<LocalArtwork> createState() => _LocalArtworkState();
}

class _Parked extends ValueNotifier<bool> {
  _Parked() : super(false);
  bool get active => hasListeners;
}

class _ArtworkObserver with WidgetsBindingObserver {
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused) {
      LocalArtwork._pause?.cancel();
      LocalArtwork._pause = Timer(const Duration(milliseconds: 350), () {
        final binding = WidgetsBinding.instance;
        if (binding.lifecycleState != AppLifecycleState.paused ||
            !LocalArtwork._parked.active) {
          return;
        }
        LocalArtwork._waiting.clear();
        LocalArtwork._parked.value = true;
        binding.scheduleWarmUpFrame();
      });
    } else if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.resumed) {
      LocalArtwork._pause?.cancel();
      if (!LocalArtwork._parked.value) return;
      LocalArtwork._parked.value = false;
      // Never hold up the UI on a corrupt image or a stalled decoder.
      LocalArtwork._deadline?.cancel();
      LocalArtwork._deadline = Timer(const Duration(milliseconds: 120), () {
        if (LocalArtwork._waiting.isEmpty) return;
        LocalArtwork._waiting.clear();
        WidgetsBinding.instance.scheduleFrame();
      });
    }
  }
}

class _LocalArtworkState extends State<LocalArtwork> {
  @override
  void initState() {
    super.initState();
    if (!LocalArtwork._parked.active) {
      WidgetsBinding.instance.addObserver(LocalArtwork._observer);
    }
    LocalArtwork._parked.addListener(_changed);
  }

  void _changed() {
    if (!LocalArtwork._parked.value) {
      LocalArtwork._waiting.add(this);
    }
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final image = widget.image;
    if (LocalArtwork._parked.value) {
      return SizedBox(width: image.width, height: image.height);
    }
    if (!LocalArtwork._waiting.contains(this)) return image;
    // Covered routes keep their image listeners paused. They must never
    // delay the first frame of the visible route.
    if (!TickerMode.valuesOf(context).enabled) {
      LocalArtwork._waiting.remove(this);
      return image;
    }
    return Image(
      key: image.key,
      image: image.image,
      width: image.width,
      height: image.height,
      fit: image.fit,
      alignment: image.alignment,
      gaplessPlayback: image.gaplessPlayback,
      frameBuilder: (_, child, frame, _) {
        if (frame != null) LocalArtwork._waiting.remove(this);
        return child;
      },
      errorBuilder: (context, error, stack) {
        LocalArtwork._waiting.remove(this);
        return image.errorBuilder!(context, error, stack);
      },
    );
  }

  @override
  void dispose() {
    LocalArtwork._waiting.remove(this);
    LocalArtwork._parked.removeListener(_changed);
    if (!LocalArtwork._parked.active) {
      WidgetsBinding.instance.removeObserver(LocalArtwork._observer);
      LocalArtwork._pause?.cancel();
      LocalArtwork._deadline?.cancel();
      LocalArtwork._parked.value = false;
    }
    super.dispose();
  }
}
