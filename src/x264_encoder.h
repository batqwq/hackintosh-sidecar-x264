#ifndef SIDECAR_X264_ENCODER_H
#define SIDECAR_X264_ENCODER_H

#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <VideoToolbox/VideoToolbox.h>

/* Returns 1 if 1/2 frame downscaling is enabled (`SIDECAR_RESCALE != 0`). */
int sidecar_rescale_enabled(void);

/* Scales `src` (420v/420f/BGRA) to 16-aligned half dimensions. Caller owns returned buffer. */
CVPixelBufferRef sidecar_scale_frame_half(CVPixelBufferRef src);

/* Closes any active x264 encoder context under the lifecycle mutex. */
void sidecar_x264_reset(void);

/*
 * Encodes `imageBuffer` with single-slice libx264 (reopening automatically if
 * frame dimensions change) and asynchronously invokes `origCb`.
 */
OSStatus sidecar_x264_encode_and_dispatch(
    CVPixelBufferRef imageBuffer,
    CMTime pts,
    CMTime dur,
    BOOL forceKeyframe,
    VTCompressionOutputCallback origCb,
    void *origRefcon,
    void *sourceFrameRefCon,
    void (*onKeyframeSent)(void));

#endif /* SIDECAR_X264_ENCODER_H */
