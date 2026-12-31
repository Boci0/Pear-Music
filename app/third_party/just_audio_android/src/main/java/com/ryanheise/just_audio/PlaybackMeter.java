package com.ryanheise.just_audio;

import android.os.Handler;
import android.os.Looper;
import android.util.Log;
import androidx.media3.common.C;
import androidx.media3.common.Format;
import androidx.media3.common.MimeTypes;
import androidx.media3.exoplayer.audio.AudioSink;
import androidx.media3.exoplayer.audio.ForwardingAudioSink;
import io.flutter.plugin.common.BinaryMessenger;
import io.flutter.plugin.common.MethodChannel;
import java.nio.ByteBuffer;
import java.util.Arrays;
import java.util.concurrent.atomic.AtomicInteger;

/** Observe only bytes actually accepted by the sink. Never delay audio for analysis. */
final class PlaybackMeter {
    private final Handler main = new Handler(Looper.getMainLooper());
    private final MethodChannel channel;
    private final AtomicInteger pending = new AtomicInteger();
    // All mutable capture state belongs to ExoPlayer's playback thread.
    private String id;
    private int rate, channels, used;
    private long bytes;
    private byte[] batch;

    PlaybackMeter(BinaryMessenger messenger) {
        channel = new MethodChannel(messenger, "peerm/playback_pcm");
    }

    void begin(String next) {
        finish(false);
        id = next;
        bytes = 0;
        used = 0;
        batch = null;
    }

    private void emit(String kind, byte[] data) {
        final String key = id;
        final int hz = rate, count = channels;
        pending.incrementAndGet();
        main.post(() -> {
            try {
                channel.invokeMethod(kind, Arrays.asList(key, hz, count, data));
            } finally {
                pending.decrementAndGet();
            }
        });
    }

    private void finish(boolean complete) {
        if (id == null) return;
        if (complete && used > 0) emit("pcm", Arrays.copyOf(batch, used));
        emit(complete && bytes > 0 ? "end" : "abort", null);
        id = null;
        batch = null;
        used = 0;
    }

    private void accept(ByteBuffer source, int start, int end) {
        if (end <= start) return;
        if (rate < 8000 || rate > 192000 || channels < 1 || channels > 8 ||
                pending.get() >= 6 || bytes + end - start > 1200L * rate * channels * 2) {
            finish(false);
            return;
        }
        if (bytes == 0) Log.i("PearRoute", "Playback PCM " + rate + " Hz channels=" + channels);
        ByteBuffer pcm = source.duplicate();
        pcm.limit(end);
        pcm.position(start);
        bytes += end - start;
        while (pcm.hasRemaining()) {
            if (batch == null) batch = new byte[(rate / 4) * channels * 2];
            int n = Math.min(batch.length - used, pcm.remaining());
            pcm.get(batch, used, n);
            used += n;
            if (used == batch.length) {
                emit("pcm", batch);
                used = 0;
                batch = null;
            }
        }
    }

    AudioSink wrap(AudioSink sink) {
        return new ForwardingAudioSink(sink) {
            @Override public void configure(Format f, int size, int[] map)
                    throws AudioSink.ConfigurationException {
                super.configure(f, size, map);
                int hz = MimeTypes.AUDIO_RAW.equals(f.sampleMimeType)
                        && f.pcmEncoding == C.ENCODING_PCM_16BIT ? f.sampleRate : 0;
                if (id != null && bytes > 0 && (rate != hz || channels != f.channelCount))
                    finish(false);
                rate = hz;
                channels = f.channelCount;
            }

            @Override public boolean handleBuffer(ByteBuffer buffer, long pts, int units)
                    throws AudioSink.InitializationException, AudioSink.WriteException {
                int start = buffer.position();
                boolean done = super.handleBuffer(buffer, pts, units);
                if (id != null) accept(buffer, start, buffer.position());
                return done;
            }

            @Override public void flush() {
                if (bytes > 0) finish(false);
                super.flush();
            }

            @Override public void playToEndOfStream() throws AudioSink.WriteException {
                super.playToEndOfStream();
                finish(true);
            }
        };
    }
}
