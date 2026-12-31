#include "CTabiFFmpeg.h"

const int64_t TABI_NOPTS = AV_NOPTS_VALUE;
const int TABI_ERROR_EOF = AVERROR_EOF;
const int TABI_ERROR_AGAIN = AVERROR(EAGAIN);
const int TABI_ERROR_EXIT = AVERROR_EXIT;
const int TABI_ERROR_IO = AVERROR(EIO);
const int TABI_ERROR_INVALID = AVERROR_INVALIDDATA;
const int TABI_ERROR_NOMEM = AVERROR(ENOMEM);

static void drop_log(void *ctx, int level, const char *format, va_list args) {
    (void)ctx; (void)level; (void)format; (void)args;
}

void tabi_silence_logs(void) {
    av_log_set_callback(drop_log);
}

CVPixelBufferRef tabi_frame_pixel_buffer(const AVFrame *frame) {
    return frame->format == AV_PIX_FMT_VIDEOTOOLBOX ? (CVPixelBufferRef)frame->data[3] : NULL;
}

static enum AVPixelFormat choose_format(AVCodecContext *ctx, const enum AVPixelFormat *formats) {
    for (const enum AVPixelFormat *f = formats; *f != AV_PIX_FMT_NONE; f++)
        if (*f == AV_PIX_FMT_VIDEOTOOLBOX) return *f;
    return avcodec_default_get_format(ctx, formats);
}

int tabi_enable_videotoolbox(AVCodecContext *ctx) {
    ctx->get_format = choose_format;
    return av_hwdevice_ctx_create(&ctx->hw_device_ctx, AV_HWDEVICE_TYPE_VIDEOTOOLBOX, NULL, NULL, 0);
}
