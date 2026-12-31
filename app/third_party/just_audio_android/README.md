# Pear Music Android audio backend

This directory contains the Android module from just_audio 0.10.6 under its
original MIT license. Android settings.gradle.kts points the Flutter plugin
project here. Keep the Dart package, method channel protocol and this module
in sync when upgrading just_audio. No global Pub cache changes are needed.

Pear Music enables Media3 dynamic scheduling. The position observer requests
10 ms checks while stalled and up to 50 ms between checks during progress.
Media3 can wake earlier for audio, buffering, controls and other renderers.

Hardware offload is opt-in. The main player offers it to Media3 only on a
single file source, with a compatible speed, effects and user settings. The
crossfade tail never requests it. Switching on incompatible processing cancels
the request. Re-enabling offload waits for the next load. Media3 checks format
and device capabilities. A renderer failure while requested triggers one
software retry and blocks further requests for that player instance.

To check a release on a physical Android device, use a local compressed track.
Turn off Visualizer, Equalizer and Crossfade, select normal speed and enable
Hardware audio offload in Audio & Playback. Start a new track. Check logcat
for AudioTrack hardware offload=true. A request log alone proves only intent.
Repeat with each feature enabled and check the audio, pause, seek, route
switches and transitions. The emulator can verify software fallback.

## ARM64 local MP3 playback

For a single local MP3 without an offload request, Pear offers a Media3
DecoderAudioRenderer using the FFmpeg 6.0 decoder in the existing libmpv.
The platform renderer remains available for other sources and ABIs, DRM,
unsupported formats, missing libraries and version mismatches. A decoder
failure disables the custom renderer for that player and retries the load.
The same PCM analysis code observes samples accepted by each output sink.
The renderer uses the normal 10 ms deadline for uncertain timestamps, speed
or pitch changes and silence skipping. While an output write is waiting for
space it can defer work by up to 50 ms, reserving half the queued duration.

Android builds require Python 3.12 or newer and Android NDK 28.2.13676358.
Gradle runs tool/build_pear_mp3.py after the media_kit dependency task.
On first build the script checks the SHA-256 of the FFmpeg 6.0 source archive
and extracts headers into the build directory. No previously built Pear APK
is required. Recheck the library ABI and header versions on media_kit upgrades.
