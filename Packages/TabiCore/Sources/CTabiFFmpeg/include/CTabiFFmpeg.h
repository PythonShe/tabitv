#pragma once
#include <CoreVideo/CoreVideo.h>
#include <aribcaption/aribcaption.h>
#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/channel_layout.h>
#include <libavutil/display.h>
#include <libavutil/hwcontext.h>
#include <libavutil/hwcontext_videotoolbox.h>
#include <libavutil/imgutils.h>
#include <libavutil/mastering_display_metadata.h>
#include <libavutil/opt.h>
#include <libavutil/pixdesc.h>
#include <libswresample/swresample.h>
#include <libswscale/swscale.h>

// Macros Swift cannot import.
extern const int64_t TABI_NOPTS;
extern const int TABI_ERROR_EOF;
extern const int TABI_ERROR_AGAIN;
extern const int TABI_ERROR_EXIT;
extern const int TABI_ERROR_IO;
extern const int TABI_ERROR_INVALID;
extern const int TABI_ERROR_NOMEM;

/// FFmpeg prints URLs in its messages and ours carry credentials, so its log
/// is dropped entirely.
void tabi_silence_logs(void);

/// The pixel buffer behind a VideoToolbox frame, or NULL. Not retained.
CVPixelBufferRef _Nullable tabi_frame_pixel_buffer(const AVFrame *_Nonnull frame);

/// Lets `ctx` decode with VideoToolbox when the hardware supports the stream
/// and quietly use software when it does not.
int tabi_enable_videotoolbox(AVCodecContext *_Nonnull ctx);
