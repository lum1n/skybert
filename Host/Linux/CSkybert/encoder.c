#include <libavcodec/avcodec.h>
#include <libavutil/hwcontext.h>
#include <libavutil/opt.h>
#include <libswscale/swscale.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "shared.h"

struct sky_encoder {
    const AVCodec *codec;
    AVCodecContext *context;
    AVFrame *frame;     // what the encoder gets, unless it reads the picture itself
    AVFrame *input;     // the captured picture, without a copy
    AVFrame *uploaded;  // VAAPI: `frame` on the GPU
    AVPacket *packet;
    struct SwsContext *scaler;
    AVBufferRef *device;
    enum AVPixelFormat input_format;
    int input_width, input_height, width, height, max_fps, bitrate;
    int64_t count;
};

static void set_rate(AVCodecContext *c, int bitrate, int max_fps) {
    c->bit_rate = bitrate;
    c->rc_max_rate = (int64_t)bitrate * 3 / 2;
    // A quarter of a second: room for a keyframe, without a long queue behind it.
    c->rc_buffer_size = bitrate / 4;
}

static bool is_vaapi(const sky_encoder *e) { return strstr(e->codec->name, "vaapi") != NULL; }

static int open_context(sky_encoder *e, int bitrate) {
    AVCodecContext *c = e->context = avcodec_alloc_context3(e->codec);
    if (!c) return AVERROR(ENOMEM);
    c->width = e->width;
    c->height = e->height;
    c->time_base = (AVRational){1, 1000000};
    c->framerate = (AVRational){e->max_fps, 1};
    c->max_b_frames = 0;
    // The stream is reliable, so periodic keyframes would only cost bandwidth.
    c->gop_size = strstr(e->codec->name, "nvenc") ? -1 : 1 << 20;
    c->color_primaries = AVCOL_PRI_BT709;
    c->color_trc = AVCOL_TRC_BT709;
    set_rate(c, bitrate, e->max_fps);
    e->bitrate = bitrate;

    if (strstr(e->codec->name, "nvenc")) {
        // It converts these itself, with the older matrix, and says so in the stream.
        c->pix_fmt = e->scaler ? AV_PIX_FMT_NV12 : e->input_format;
        av_opt_set(c->priv_data, "preset", "p4", 0);
        av_opt_set(c->priv_data, "tune", "ull", 0);
        av_opt_set(c->priv_data, "rc", "vbr", 0);
        av_opt_set(c->priv_data, "spatial-aq", "1", 0);
        av_opt_set(c->priv_data, "zerolatency", "1", 0);
        av_opt_set(c->priv_data, "delay", "0", 0);
        av_opt_set(c->priv_data, "forced-idr", "1", 0);
    } else if (is_vaapi(e)) {
        c->pix_fmt = AV_PIX_FMT_VAAPI;
        av_opt_set(c->priv_data, "async_depth", "1", 0);
        AVBufferRef *frames = av_hwframe_ctx_alloc(e->device);
        if (!frames) return AVERROR(ENOMEM);
        AVHWFramesContext *f = (AVHWFramesContext *)frames->data;
        f->format = AV_PIX_FMT_VAAPI;
        f->sw_format = AV_PIX_FMT_NV12;
        f->width = e->width;
        f->height = e->height;
        f->initial_pool_size = 8;
        int status = av_hwframe_ctx_init(frames);
        if (status < 0) {
            av_buffer_unref(&frames);
            return status;
        }
        c->hw_frames_ctx = frames;
    } else {
        c->pix_fmt = AV_PIX_FMT_NV12;
        av_opt_set(c->priv_data, "preset", "veryfast", 0);
        av_opt_set(c->priv_data, "tune", "zerolatency", 0);
        av_opt_set(c->priv_data, "forced-idr", "1", 0);
    }
    if (c->pix_fmt == AV_PIX_FMT_NV12 || c->pix_fmt == AV_PIX_FMT_VAAPI) {
        c->colorspace = AVCOL_SPC_BT709;
        c->color_range = AVCOL_RANGE_MPEG;
    }
    return avcodec_open2(c, e->codec, NULL);
}

// The capture owns its pictures.
static void keep(void *opaque, uint8_t *data) {}

static bool open_scaler(sky_encoder *e) {
    struct SwsContext *s = sws_alloc_context();
    if (!s) return false;
    av_opt_set_int(s, "srcw", e->input_width, 0);
    av_opt_set_int(s, "srch", e->input_height, 0);
    av_opt_set_int(s, "src_format", e->input_format, 0);
    av_opt_set_int(s, "dstw", e->width, 0);
    av_opt_set_int(s, "dsth", e->height, 0);
    av_opt_set_int(s, "dst_format", AV_PIX_FMT_NV12, 0);
    av_opt_set_int(s, "sws_flags", SWS_AREA, 0);
    av_opt_set_int(s, "threads", 0, 0);  // as many as there are cores
    if (sws_init_context(s, NULL, NULL) < 0) {
        sws_freeContext(s);
        return false;
    }
    const int *bt709 = sws_getCoefficients(SWS_CS_ITU709);
    sws_setColorspaceDetails(s, bt709, 1, bt709, 0, 0, 1 << 16, 1 << 16);
    e->scaler = s;
    e->frame = av_frame_alloc();
    e->frame->format = AV_PIX_FMT_NV12;
    e->frame->width = e->width;
    e->frame->height = e->height;
    return av_frame_get_buffer(e->frame, 0) == 0;
}

static sky_encoder *try_open(
    const AVCodec *codec, const char *gpu, const sky_picture *input, int width, int height, int max_fps, int bitrate,
    int *status) {
    sky_encoder *e = calloc(1, sizeof *e);
    e->codec = codec;
    e->input_format = input->format;
    e->input_width = input->width;
    e->input_height = input->height;
    e->width = width;
    e->height = height;
    e->max_fps = max_fps;
    e->packet = av_packet_alloc();
    e->input = av_frame_alloc();
    *status = 0;
    if (is_vaapi(e)) *status = av_hwdevice_ctx_create(&e->device, AV_HWDEVICE_TYPE_VAAPI, gpu, NULL, 0);
    bool direct = strstr(codec->name, "nvenc") && width == input->width && height == input->height
        && (input->format == AV_PIX_FMT_BGR0 || input->format == AV_PIX_FMT_RGB0);
    if (*status == 0 && !direct && !open_scaler(e)) *status = AVERROR(EINVAL);
    if (*status == 0) *status = open_context(e, bitrate);
    if (*status == 0) return e;
    sky_encoder_close(e);
    return NULL;
}

sky_encoder *sky_encoder_open(
    bool hevc, const sky_picture *input, int width, int height, int max_fps, int bitrate, char *error) {
    // No x265: H.264 in software is much quicker, and every client takes it.
    static const char *const hevc_names[] = {"hevc_nvenc", "hevc_vaapi", NULL};
    static const char *const h264_names[] = {"h264_nvenc", "h264_vaapi", "libx264", NULL};
    const char *only = getenv("SKYBERT_ENCODER");
    sky_fail(error, "no %s encoder", hevc ? "HEVC" : "H.264");
    // An encoder that isn't there is no news; the error says so if none is.
    av_log_set_level(AV_LOG_FATAL);
    sky_encoder *found = NULL;
    for (const char *const *name = hevc ? hevc_names : h264_names; *name && !found; name++) {
        if (only && *only && strcmp(only, *name)) continue;
        const AVCodec *codec = avcodec_find_encoder_by_name(*name);
        if (!codec) continue;
        int status = 0;
        if (strstr(*name, "vaapi")) {
            // With several GPUs, the first may only decode.
            for (int i = 128; i < 136 && !found; i++) {
                char gpu[32];
                snprintf(gpu, sizeof gpu, "/dev/dri/renderD%d", i);
                if (access(gpu, R_OK | W_OK) == 0)
                    found = try_open(codec, gpu, input, width, height, max_fps, bitrate, &status);
            }
            if (!found && status == 0) continue;
        } else {
            found = try_open(codec, NULL, input, width, height, max_fps, bitrate, &status);
        }
        if (!found) sky_fail(error, "%s can't encode %dx%d: %s", *name, width, height, av_err2str(status));
    }
    av_log_set_level(AV_LOG_ERROR);
    return found;
}

const char *sky_encoder_name(const sky_encoder *e) { return e->codec->name; }

bool sky_encoder_encode(
    sky_encoder *e, const sky_picture *p, bool keyframe, int bitrate, const uint8_t **data, size_t *size,
    bool *is_keyframe) {
    if (p->width != e->input_width || p->height != e->input_height || p->format != (int)e->input_format) return false;
    if (bitrate != e->bitrate) {
        if (is_vaapi(e)) {
            // It can't change while running. A new one starts with a keyframe, so not for every little step.
            if (abs(bitrate - e->bitrate) > e->bitrate / 4) {
                avcodec_free_context(&e->context);
                if (open_context(e, bitrate) < 0) return false;
            }
        } else {
            set_rate(e->context, bitrate, e->max_fps);
            e->bitrate = bitrate;
        }
    }
    av_packet_unref(e->packet);

    AVFrame *in = e->input;
    av_frame_unref(in);
    in->format = p->format;
    in->width = p->width;
    in->height = p->height;
    in->data[0] = (uint8_t *)p->data;
    in->linesize[0] = p->stride;
    AVFrame *out = in;
    if (e->scaler) {
        // The encoder may still hold the last one.
        if (av_frame_make_writable(e->frame) < 0 || sws_scale_frame(e->scaler, e->frame, in) < 0) return false;
        out = e->frame;
        out->colorspace = AVCOL_SPC_BT709;
        out->color_range = AVCOL_RANGE_MPEG;
    } else {
        // Without an owner, libavcodec would copy it; the encoder is done with it when this returns.
        in->buf[0] = av_buffer_create(
            (uint8_t *)p->data, (size_t)p->stride * p->height, keep, NULL, AV_BUFFER_FLAG_READONLY);
        if (!in->buf[0]) return false;
    }
    if (is_vaapi(e)) {
        if (!e->uploaded) e->uploaded = av_frame_alloc();
        av_frame_unref(e->uploaded);
        if (av_hwframe_get_buffer(e->context->hw_frames_ctx, e->uploaded, 0) < 0
            || av_hwframe_transfer_data(e->uploaded, out, 0) < 0)
            return false;
        out = e->uploaded;
    }
    out->pts = e->count++ * (1000000 / e->max_fps);
    out->pict_type = keyframe ? AV_PICTURE_TYPE_I : AV_PICTURE_TYPE_NONE;

    int status = avcodec_send_frame(e->context, out);
    if (status == 0) status = avcodec_receive_packet(e->context, e->packet);
    if (status < 0) return false;
    *data = e->packet->data;
    *size = e->packet->size;
    *is_keyframe = e->packet->flags & AV_PKT_FLAG_KEY;
    return true;
}

void sky_encoder_close(sky_encoder *e) {
    avcodec_free_context(&e->context);
    av_frame_free(&e->frame);
    av_frame_free(&e->input);
    av_frame_free(&e->uploaded);
    av_packet_free(&e->packet);
    sws_freeContext(e->scaler);
    av_buffer_unref(&e->device);
    free(e);
}

uint8_t *sky_png(const uint8_t *bgra, int stride, int width, int height, size_t *size) {
    const AVCodec *codec = avcodec_find_encoder(AV_CODEC_ID_PNG);
    AVCodecContext *c = codec ? avcodec_alloc_context3(codec) : NULL;
    AVFrame *f = av_frame_alloc();
    AVPacket *packet = av_packet_alloc();
    uint8_t *png = NULL;
    if (!c || !f || !packet) goto done;
    c->width = f->width = width;
    c->height = f->height = height;
    c->pix_fmt = f->format = AV_PIX_FMT_RGBA;
    c->time_base = (AVRational){1, 1};
    if (avcodec_open2(c, codec, NULL) < 0 || av_frame_get_buffer(f, 0) < 0) goto done;
    for (int y = 0; y < height; y++) {
        const uint8_t *in = bgra + (size_t)y * stride;
        uint8_t *out = f->data[0] + (size_t)y * f->linesize[0];
        for (int x = 0; x < width; x++, in += 4, out += 4) {
            int a = in[3];
            for (int i = 0; i < 3; i++) {
                int value = a ? (in[2 - i] * 255 + a / 2) / a : 0;
                out[i] = value > 255 ? 255 : value;
            }
            out[3] = a;
        }
    }
    if (avcodec_send_frame(c, f) < 0 || avcodec_send_frame(c, NULL) < 0 || avcodec_receive_packet(c, packet) < 0)
        goto done;
    if ((png = malloc(packet->size))) {
        memcpy(png, packet->data, packet->size);
        *size = packet->size;
    }
done:
    avcodec_free_context(&c);
    av_frame_free(&f);
    av_packet_free(&packet);
    return png;
}

uint8_t *sky_picture_png(
    const sky_picture *p, int x, int y, int width, int height, int output_width, int output_height, size_t *size) {
    if (x < 0 || y < 0 || width < 1 || height < 1 || x + width > p->width || y + height > p->height) return NULL;
    int stride = output_width * 4;
    uint8_t *scaled = malloc((size_t)stride * output_height), *png = NULL;
    struct SwsContext *scaler = sws_getContext(
        width, height, p->format, output_width, output_height, AV_PIX_FMT_BGRA, SWS_AREA | SWS_ACCURATE_RND, NULL, NULL,
        NULL);
    if (scaled && scaler) {
        // Every format we capture has four bytes per pixel.
        const uint8_t *in[] = {p->data + (size_t)y * p->stride + (size_t)x * 4};
        uint8_t *out[] = {scaled};
        if (sws_scale(scaler, in, &p->stride, 0, height, out, &stride) == output_height) {
            // The screen has no alpha, whatever the compositor left there.
            for (size_t i = 3; i < (size_t)stride * output_height; i += 4) scaled[i] = 255;
            png = sky_png(scaled, stride, output_width, output_height, size);
        }
    }
    sws_freeContext(scaler);
    free(scaled);
    return png;
}
