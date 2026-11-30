#ifndef SIDECAR_NVENC_ENCODER_H
#define SIDECAR_NVENC_ENCODER_H

/*
 * Rounds positive dimensions downward to 16-pixel alignment (`val & ~15`) for
 * NVENC hardware compatibility while staying <= negotiated session dimensions.
 * Dimensions below 16 fall back to even alignment (`val & ~1`), clamped >= 0.
 */
void sidecar_align16_down(int in_w, int in_h, int *out_w, int *out_h);

#ifndef SIDECAR_NVENC_ALIGN_ONLY

#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <VideoToolbox/VideoToolbox.h>

typedef OSStatus (*sidecar_vt_create_opts_fn)(
    CFAllocatorRef, int32_t, int32_t, CMVideoCodecType, CFDictionaryRef,
    CFDictionaryRef, CFAllocatorRef, VTCompressionOutputCallback, void *,
    CFDictionaryRef, VTCompressionSessionRef *);
typedef OSStatus (*sidecar_vt_encode_fn)(
    VTCompressionSessionRef, CVImageBufferRef, CMTime, CMTime, CFDictionaryRef,
    void *, VTEncodeInfoFlags *);
typedef OSStatus (*sidecar_vt_set_prop_fn)(VTSessionRef, CFStringRef, CFTypeRef);

/* Returns 1 if `SIDECAR_NVENC` is not 0 and `libnvencvt.dylib` is present. */
int sidecar_nvenc_available(void);

/* Returns 1 if NVENC is available and has not tripped runtime fallback. */
int sidecar_nvenc_active(void);

/*
 * Exports NVENC environment controls and pre-warms Metal outside any
 * VideoToolbox creation call stack so `org.nvenc.videoencoder.avc` registers.
 */
void sidecar_nvenc_prewarm(void);

/* Invalidates any open NVENC session and clears runtime fallback flags. */
void sidecar_nvenc_reset(void);

/* Updates target bitrate on the active NVENC session (clamped to [2Mbps, maxBps]). */
void sidecar_nvenc_set_bitrate(long long bps, long long maxBps, sidecar_vt_set_prop_fn setPropFn);

/*
 * Encodes `src` via `org.nvenc.videoencoder.avc` at 16-byte downward-aligned
 * dimensions (copying into an IOSurface-backed pixel buffer pool when needed).
 * Returns non-zero and latches runtime fallback on persistent errors.
 */
OSStatus sidecar_nvenc_encode(
    CVPixelBufferRef src,
    CMTime pts,
    CMTime dur,
    CFDictionaryRef frameProps,
    BOOL forceKf,
    long long maxBps,
    int targetFps,
    int kfi,
    sidecar_vt_create_opts_fn origCreate,
    sidecar_vt_encode_fn origEncode,
    sidecar_vt_set_prop_fn setPropFn,
    VTCompressionOutputCallback origCb,
    void *origRefcon,
    void *srcRefcon,
    void (*onKeyframeSent)(void),
    VTEncodeInfoFlags *flagsOut);

#endif /* !SIDECAR_NVENC_ALIGN_ONLY */

#endif /* SIDECAR_NVENC_ENCODER_H */
