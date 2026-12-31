package com.ryanheise.just_audio;

import android.os.Handler;
import android.util.Log;
import androidx.annotation.Keep;
import androidx.media3.common.C;
import androidx.media3.common.Format;
import androidx.media3.common.MimeTypes;
import androidx.media3.decoder.CryptoConfig;
import androidx.media3.decoder.DecoderException;
import androidx.media3.decoder.DecoderInputBuffer;
import androidx.media3.decoder.SimpleDecoder;
import androidx.media3.decoder.SimpleDecoderOutputBuffer;
import androidx.media3.exoplayer.audio.AudioRendererEventListener;
import androidx.media3.exoplayer.audio.AudioSink;
import androidx.media3.exoplayer.audio.DecoderAudioRenderer;
import androidx.media3.exoplayer.audio.ForwardingAudioSink;
import java.nio.ByteBuffer;

/** Local MP3 playback. Same ExoPlayer clock, extractor, audio sink and PCM meter. */
@Keep
public final class PearMp3Renderer extends DecoderAudioRenderer<PearMp3Renderer.Mp3> {
    private static final class Library {
        static final boolean AVAILABLE = load();
        private static boolean load() {
            try {
                System.loadLibrary("pearmp3");
                return compatible();
            } catch (LinkageError | SecurityException unavailable) {
                return false;
            }
        }
    }
    private static native boolean compatible();
    private final AudioPlayer player;
    private final MainMethodCallHandler owner;
    private static native long open(int rate, int channels);
    private static native int decodeFrame(long h, ByteBuffer src, int offset, int size,
                                          ByteBuffer dst, boolean reset);
    private static native void close(long h);

    public PearMp3Renderer(Handler handler, AudioRendererEventListener listener, AudioSink sink,
            AudioPlayer player, MainMethodCallHandler owner) {
        this(handler, listener, new TimedSink(sink), player, owner);
    }

    private final TimedSink timedSink;
    private boolean loggedDeadline;

    private PearMp3Renderer(Handler handler, AudioRendererEventListener listener, TimedSink sink,
            AudioPlayer player, MainMethodCallHandler owner) {
        super(handler, listener, sink);
        this.player = player;
        this.owner = owner;
        timedSink = sink;
    }

    // Only a write blocked by the sink proves we have audio queued ahead.
    // Decoder lookahead is not a measure of playable data.
    private static final class TimedSink extends ForwardingAudioSink {
        long blockedPtsUs = C.TIME_UNSET;
        TimedSink(AudioSink sink) { super(sink); }

        @Override public boolean handleBuffer(ByteBuffer buffer, long ptsUs, int units)
                throws AudioSink.InitializationException, AudioSink.WriteException {
            boolean accepted = super.handleBuffer(buffer, ptsUs, units);
            blockedPtsUs = accepted ? C.TIME_UNSET : ptsUs;
            return accepted;
        }
        @Override public void flush() {
            blockedPtsUs = C.TIME_UNSET;
            super.flush();
        }
        @Override public void reset() {
            blockedPtsUs = C.TIME_UNSET;
            super.reset();
        }
    }

    @Override public long getDurationToProgressUs(long positionUs, long elapsedRealtimeUs) {
        long pts = timedSink.blockedPtsUs;
        if (getState() != STATE_STARTED || pts == C.TIME_UNSET ||
                timedSink.getSkipSilenceEnabled() || !getPlaybackParameters().equals(
                        androidx.media3.common.PlaybackParameters.DEFAULT)) return 10_000L;
        long queuedUs = pts - positionUs;
        // Fall back for discontinuities. Keep at least half the queued time
        // in reserve, and never sleep beyond the observer's 50 ms deadline.
        if (queuedUs <= 20_000L || queuedUs > 1_000_000L) return 10_000L;
        long spentUs = Math.max(0L, getClock().elapsedRealtime() * 1000L - elapsedRealtimeUs);
        long delay = Math.max(10_000L, Math.min(50_000L, queuedUs / 2 - spentUs));
        if (!loggedDeadline && delay >= 20_000L) {
            loggedDeadline = true;
            owner.deadlineUs = delay;
            Log.i("PearRoute", "Buffered schedule queuedUs=" + queuedUs + " delayUs=" + delay);
        }
        return delay;
    }

    @Override public String getName() { return "PearMp3Renderer"; }

    private static Format pcm(Format f) {
        return new Format.Builder().setSampleMimeType(MimeTypes.AUDIO_RAW)
                .setSampleRate(f.sampleRate).setChannelCount(f.channelCount)
                .setPcmEncoding(C.ENCODING_PCM_16BIT).build();
    }

    @Override protected int supportsFormatInternal(Format f) {
        return player.localMp3 && MimeTypes.AUDIO_MPEG.equals(f.sampleMimeType) && f.cryptoType == C.CRYPTO_TYPE_NONE
                && f.channelCount >= 1 && f.channelCount <= 2 && f.sampleRate > 0
                && sinkSupportsFormat(pcm(f)) && Library.AVAILABLE ? C.FORMAT_HANDLED : C.FORMAT_UNSUPPORTED_TYPE;
    }

    @Override protected Mp3 createDecoder(Format f, CryptoConfig crypto) throws DecoderException {
        long handle = open(f.sampleRate, f.channelCount);
        if (handle == 0) throw new DecoderException("Bundled MP3 decoder unavailable");
        return new Mp3(f, handle, owner);
    }

    @Override protected Format getOutputFormat(Mp3 decoder) { return decoder.output; }

    static final class Mp3 extends SimpleDecoder<DecoderInputBuffer, SimpleDecoderOutputBuffer, DecoderException> {
        final Format output;
        private long handle;
        private boolean logged;

        private final MainMethodCallHandler owner;

        Mp3(Format input, long handle, MainMethodCallHandler owner) {
            // Bound decoded lookahead to eight MP3 frames (about 209 ms at 44.1 kHz).
            super(new DecoderInputBuffer[8], new SimpleDecoderOutputBuffer[8]);
            this.owner = owner;
            this.handle = handle;
            output = pcm(input);
            setInitialInputBufferSize(4096);
        }
        @Override public String getName() { return "PearMp3"; }
        @Override protected DecoderInputBuffer createInputBuffer() {
            return new DecoderInputBuffer(DecoderInputBuffer.BUFFER_REPLACEMENT_MODE_DIRECT);
        }
        @Override protected SimpleDecoderOutputBuffer createOutputBuffer() {
            return new SimpleDecoderOutputBuffer(this::releaseOutputBuffer);
        }
        @Override protected DecoderException createUnexpectedDecodeException(Throwable cause) {
            return new DecoderException(cause);
        }
        @Override protected DecoderException decode(DecoderInputBuffer input, SimpleDecoderOutputBuffer out,
                                                     boolean reset) {
            ByteBuffer src = input.data;
            if (src == null) return new DecoderException("Missing frame");
            ByteBuffer dst = out.init(input.timeUs, 1152 * 2 * output.channelCount);
            int n = decodeFrame(handle, src, src.position(), src.remaining(), dst, reset);
            if (n <= 0) return new DecoderException("MP3 decode error " + n);
            dst.position(0);
            dst.limit(n);
            if (!logged) {
                Log.i("PearRoute", "FFmpeg mp3float PCM16 rate=" + output.sampleRate +
                        " channels=" + output.channelCount);
                logged = true;
                owner.decoded = "FFmpeg mp3float PCM16 rate=" + output.sampleRate +
                        " channels=" + output.channelCount;
            }
            return null;
        }
        @Override public void release() {
            super.release();
            close(handle);
            handle = 0;
        }
    }
}
