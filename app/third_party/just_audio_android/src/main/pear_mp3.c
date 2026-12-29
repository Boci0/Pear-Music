// Link against the FFmpeg 6.0 already packaged by media_kit.
#include <jni.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <libavcodec/avcodec.h>

typedef struct {
    AVCodecContext *ctx;
    AVFrame *frame;
    AVPacket *pkt;
    int rate, channels;
} Decoder;

static void destroy(Decoder *d) {
    if (!d) return;
    avcodec_free_context(&d->ctx);
    av_frame_free(&d->frame);
    av_packet_free(&d->pkt);
    free(d);
}

JNIEXPORT jboolean JNICALL Java_com_ryanheise_just_1audio_PearMp3Renderer_compatible(
        JNIEnv *env, jclass cls) {
    return avcodec_version() == LIBAVCODEC_VERSION_INT &&
        avutil_version() == LIBAVUTIL_VERSION_INT && avcodec_find_decoder_by_name("mp3float") != NULL;
}

JNIEXPORT jlong JNICALL Java_com_ryanheise_just_1audio_PearMp3Renderer_open(
        JNIEnv *env, jclass cls, jint rate, jint channels) {
    if (avcodec_version() != LIBAVCODEC_VERSION_INT ||
        avutil_version() != LIBAVUTIL_VERSION_INT ||
        channels < 1 || channels > 2) return 0;
    const AVCodec *codec = avcodec_find_decoder_by_name("mp3float");
    if (!codec) return 0;
    Decoder *d = calloc(1, sizeof(*d));
    if (!d) return 0;
    d->ctx = avcodec_alloc_context3(codec);
    d->pkt = av_packet_alloc();
    d->frame = av_frame_alloc();
    d->rate = rate;
    d->channels = channels;
    if (!d->ctx || !d->frame || !d->pkt || avcodec_open2(d->ctx,codec,NULL) < 0) {
        destroy(d);
        return 0;
    }
    return (jlong)(intptr_t)d;
}

JNIEXPORT void JNICALL Java_com_ryanheise_just_1audio_PearMp3Renderer_close(
        JNIEnv *env, jclass cls, jlong handle) {
    destroy((Decoder *)(intptr_t)handle);
}

JNIEXPORT jint JNICALL Java_com_ryanheise_just_1audio_PearMp3Renderer_decodeFrame(
        JNIEnv *env, jclass cls, jlong handle, jobject input, jint offset, jint size,
        jobject output, jboolean reset) {
    Decoder *d = (Decoder *)(intptr_t)handle;
    if (!d || size < 4 || size > 16384 || offset < 0 ||
        (jlong)offset + size > (*env)->GetDirectBufferCapacity(env,input)) return -1;
    uint8_t *src = (*env)->GetDirectBufferAddress(env,input);
    int16_t *dst = (*env)->GetDirectBufferAddress(env,output);
    if (!src || !dst) return -2;
    if (reset) avcodec_flush_buffers(d->ctx);
    // Media3's MP3 extractor supplies exactly one complete MPEG audio frame.
    if (av_new_packet(d->pkt,size) < 0) return -3;
    memcpy(d->pkt->data,src+offset,size);
    int status = avcodec_send_packet(d->ctx,d->pkt);
    av_packet_unref(d->pkt);
    if (status < 0) return -4;
    AVFrame *f = d->frame;
    if (avcodec_receive_frame(d->ctx,f) < 0) return -5;
    if (f->format != AV_SAMPLE_FMT_FLTP || f->sample_rate != d->rate ||
        f->ch_layout.nb_channels != d->channels || f->nb_samples <= 0 ||
        f->nb_samples > 1152) return -6;
    const int bytes = f->nb_samples*d->channels*2;
    if (bytes > (*env)->GetDirectBufferCapacity(env,output)) return -7;
    // Keep source rate and channels, round to the existing PCM16 sink format.
    for (int i=0; i<f->nb_samples; ++i) {
        for (int c=0; c<d->channels; ++c) {
            float x = ((const float *)f->extended_data[c])[i] * 32768.f;
            *dst++ = (int16_t)lrintf(fmaxf(-32768.f,fminf(32767.f,x)));
        }
    }
    av_frame_unref(f);
    return bytes;
}
