#import "nvenc_encoder.h"

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <dispatch/dispatch.h>
#import <os/log.h>
#import <pthread.h>
#import <stdlib.h>
#import <string.h>
#import <unistd.h>

static const char *kNvencVtDylibPath =
    "/Library/GPUBundles/NVMTLDriver.bundle/Contents/MacOS/libnvencvt.dylib";

typedef struct {
    VTCompressionOutputCallback orig_cb;
    void *orig_refcon;
    void (*on_kf)(void);
} SidecarNvencCbCtx;

static pthread_mutex_t g_nvenc_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t g_nvenc_pad_mu = PTHREAD_MUTEX_INITIALIZER;
static VTCompressionSessionRef g_nvenc_sess = NULL;
static int g_nvenc_w = 0;
static int g_nvenc_h = 0;
static long long g_nvenc_bps = 0;
static volatile int g_nvenc_failed = 0;
static volatile int g_nvenc_consec_err = 0;
static SidecarNvencCbCtx g_nvenc_cb_ctx = { NULL, NULL, NULL };

static CVPixelBufferPoolRef g_nvenc_pool = NULL;
static size_t g_nvenc_pool_w = 0;
static size_t g_nvenc_pool_h = 0;
static OSType g_nvenc_pool_fmt = 0;

static os_log_t nvenc_log(void) {
    static os_log_t log = NULL;
    if (!log) log = os_log_create("com.sidecar-x264.patch", "nvenc");
    return log;
}

void sidecar_align16_down(int in_w, int in_h, int *out_w, int *out_h) {
    int w = (in_w <= 0) ? 0 : ((in_w >= 16) ? (in_w & ~15) : (in_w & ~1));
    int h = (in_h <= 0) ? 0 : ((in_h >= 16) ? (in_h & ~15) : (in_h & ~1));
    if (out_w) *out_w = w;
    if (out_h) *out_h = h;
}

int sidecar_nvenc_available(void) {
    static int cached = -1;
    if (cached < 0) {
        const char *e = getenv("SIDECAR_NVENC");
        if (e && *e) {
            cached = (atoi(e) != 0) ? 1 : 0;
        } else {
            cached = (access(kNvencVtDylibPath, R_OK) == 0) ? 1 : 0;
        }
    }
    return cached;
}

int sidecar_nvenc_active(void) {
    return (sidecar_nvenc_available() && !g_nvenc_failed) ? 1 : 0;
}

static void export_nvenc_env(void) {
    setenv("NVENCVT_AMPERE_ENC", "1", 0);
    setenv("NVENCVT_REFS", "1", 0);
    setenv("NVENCVT_DPB_EXTRA", "0", 0);
}

void sidecar_nvenc_prewarm(void) {
    if (!sidecar_nvenc_available()) return;
    export_nvenc_env();
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        os_log_info(nvenc_log(), "NVENC prewarm Metal device: %{public}@",
                    dev ? dev.name : @"(null)");
    });
}

void sidecar_nvenc_reset(void) {
    pthread_mutex_lock(&g_nvenc_mu);
    VTCompressionSessionRef old = g_nvenc_sess;
    g_nvenc_sess = NULL;
    g_nvenc_w = 0;
    g_nvenc_h = 0;
    g_nvenc_bps = 0;
    g_nvenc_consec_err = 0;
    g_nvenc_failed = 0;
    pthread_mutex_unlock(&g_nvenc_mu);
    if (old) {
        VTCompressionSessionInvalidate(old);
        CFRelease(old);
    }
}

void sidecar_nvenc_set_bitrate(long long bps, long long maxBps, sidecar_vt_set_prop_fn setPropFn) {
    if (bps < 2000000LL) bps = 2000000LL;
    if (maxBps > 0 && bps > maxBps) bps = maxBps;
    pthread_mutex_lock(&g_nvenc_mu);
    g_nvenc_bps = bps;
    VTCompressionSessionRef s = g_nvenc_sess ? (VTCompressionSessionRef)CFRetain(g_nvenc_sess) : NULL;
    pthread_mutex_unlock(&g_nvenc_mu);
    if (s) {
        sidecar_vt_set_prop_fn fn = setPropFn ? setPropFn : VTSessionSetProperty;
        fn(s, kVTCompressionPropertyKey_AverageBitRate, (__bridge CFTypeRef)@(bps));
        CFRelease(s);
    }
}

static void nvenc_output_cb(
    void *outputCallbackRefCon,
    void *sourceFrameRefCon,
    OSStatus status,
    VTEncodeInfoFlags infoFlags,
    CMSampleBufferRef sampleBuffer)
{
    SidecarNvencCbCtx *ctx = (SidecarNvencCbCtx *)outputCallbackRefCon;
    BOOL dropped = (status != noErr) || !sampleBuffer || ((infoFlags & kVTEncodeInfo_FrameDropped) != 0);

    if (status != noErr) {
        int ce = __sync_add_and_fetch(&g_nvenc_consec_err, 1);
        if (ce >= 3 && !g_nvenc_failed) {
            g_nvenc_failed = 1;
            os_log_error(nvenc_log(), "NVENC callback error st=%d (x%d); switching to x264 fallback",
                         (int)status, ce);
        }
    } else if (!dropped) {
        g_nvenc_consec_err = 0;
    }

    if (!dropped) {
        CFArrayRef atts = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, true);
        if (atts && CFArrayGetCount(atts) > 0) {
            CFMutableDictionaryRef d = (CFMutableDictionaryRef)CFArrayGetValueAtIndex(atts, 0);
            CFBooleanRef ns = d ? CFDictionaryGetValue(d, kCMSampleAttachmentKey_NotSync) : NULL;
            BOOL isSync = (!ns || !CFBooleanGetValue(ns));
            if (isSync) {
                if (d && !CFDictionaryGetValue(d, kCMSampleAttachmentKey_DependsOnOthers)) {
                    CFDictionarySetValue(d, kCMSampleAttachmentKey_DependsOnOthers, kCFBooleanFalse);
                }
                if (ctx && ctx->on_kf) ctx->on_kf();
            }
        }
    }

    if (ctx && ctx->orig_cb) {
        ctx->orig_cb(ctx->orig_refcon, sourceFrameRefCon, status, infoFlags, sampleBuffer);
    }
}

static CVPixelBufferRef nvenc_prepare_frame(CVPixelBufferRef src, size_t encW, size_t encH) {
    if (!src || encW == 0 || encH == 0) return NULL;
    size_t sw = CVPixelBufferGetWidth(src);
    size_t sh = CVPixelBufferGetHeight(src);
    OSType fmt = CVPixelBufferGetPixelFormatType(src);
    size_t planes = CVPixelBufferGetPlaneCount(src);
    if (planes != 2 && !(planes == 0 && fmt == kCVPixelFormatType_32BGRA)) {
        return NULL;
    }

    pthread_mutex_lock(&g_nvenc_pad_mu);
    if (!g_nvenc_pool || g_nvenc_pool_w != encW || g_nvenc_pool_h != encH || g_nvenc_pool_fmt != fmt) {
        if (g_nvenc_pool) {
            CVPixelBufferPoolRelease(g_nvenc_pool);
            g_nvenc_pool = NULL;
        }
        NSDictionary *attrs = @{
            (__bridge NSString *)kCVPixelBufferWidthKey: @(encW),
            (__bridge NSString *)kCVPixelBufferHeightKey: @(encH),
            (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey: @(fmt),
            (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{},
        };
        NSDictionary *poolAttrs = @{
            (__bridge NSString *)kCVPixelBufferPoolMinimumBufferCountKey: @4,
        };
        CVReturn rc = CVPixelBufferPoolCreate(kCFAllocatorDefault,
            (__bridge CFDictionaryRef)poolAttrs, (__bridge CFDictionaryRef)attrs, &g_nvenc_pool);
        if (rc != kCVReturnSuccess || !g_nvenc_pool) {
            pthread_mutex_unlock(&g_nvenc_pad_mu);
            return NULL;
        }
        g_nvenc_pool_w = encW;
        g_nvenc_pool_h = encH;
        g_nvenc_pool_fmt = fmt;
    }
    CVPixelBufferRef dst = NULL;
    CVReturn prc = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, g_nvenc_pool, &dst);
    pthread_mutex_unlock(&g_nvenc_pad_mu);
    if (prc != kCVReturnSuccess || !dst) return NULL;

    if (CVPixelBufferLockBaseAddress(src, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) {
        CVPixelBufferRelease(dst);
        return NULL;
    }
    if (CVPixelBufferLockBaseAddress(dst, 0) != kCVReturnSuccess) {
        CVPixelBufferUnlockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
        CVPixelBufferRelease(dst);
        return NULL;
    }

    size_t cw = (sw < encW) ? sw : encW;
    size_t ch = (sh < encH) ? sh : encH;
    if (planes == 2) {
        const uint8_t *sy = (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(src, 0);
        uint8_t *dy = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(dst, 0);
        size_t sys = CVPixelBufferGetBytesPerRowOfPlane(src, 0);
        size_t dys = CVPixelBufferGetBytesPerRowOfPlane(dst, 0);
        if (sy && dy && ch > 0 && cw > 0) {
            for (size_t r = 0; r < ch; r++) {
                const uint8_t *sr = sy + r * sys;
                uint8_t *dr = dy + r * dys;
                memcpy(dr, sr, cw);
                if (encW > cw) memset(dr + cw, sr[cw - 1], encW - cw);
            }
            const uint8_t *lastY = dy + (ch - 1) * dys;
            for (size_t r = ch; r < encH; r++) {
                memcpy(dy + r * dys, lastY, encW);
            }
        }
        const uint8_t *suv = (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(src, 1);
        uint8_t *duv = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(dst, 1);
        size_t suvs = CVPixelBufferGetBytesPerRowOfPlane(src, 1);
        size_t duvs = CVPixelBufferGetBytesPerRowOfPlane(dst, 1);
        size_t cw_uv = cw & ~(size_t)1;
        size_t encW_uv = encW & ~(size_t)1;
        size_t ch_uv = ch / 2;
        size_t encH_uv = encH / 2;
        if (suv && duv && ch_uv > 0 && cw_uv >= 2) {
            for (size_t r = 0; r < ch_uv; r++) {
                const uint8_t *sr = suv + r * suvs;
                uint8_t *dr = duv + r * duvs;
                memcpy(dr, sr, cw_uv);
                uint8_t u = sr[cw_uv - 2], v = sr[cw_uv - 1];
                for (size_t c = cw_uv; c + 1 < encW_uv; c += 2) {
                    dr[c] = u;
                    dr[c + 1] = v;
                }
            }
            const uint8_t *lastUV = duv + (ch_uv - 1) * duvs;
            for (size_t r = ch_uv; r < encH_uv; r++) {
                memcpy(duv + r * duvs, lastUV, encW_uv);
            }
        }
    } else {
        const uint8_t *sb = (const uint8_t *)CVPixelBufferGetBaseAddress(src);
        uint8_t *db = (uint8_t *)CVPixelBufferGetBaseAddress(dst);
        size_t sbs = CVPixelBufferGetBytesPerRow(src);
        size_t dbs = CVPixelBufferGetBytesPerRow(dst);
        if (sb && db && ch > 0 && cw > 0) {
            for (size_t r = 0; r < ch; r++) {
                const uint8_t *sr = sb + r * sbs;
                uint8_t *dr = db + r * dbs;
                memcpy(dr, sr, cw * 4);
                const uint8_t *lp = sr + (cw - 1) * 4;
                for (size_t c = cw; c < encW; c++) {
                    memcpy(dr + c * 4, lp, 4);
                }
            }
            const uint8_t *lastRow = db + (ch - 1) * dbs;
            for (size_t r = ch; r < encH; r++) {
                memcpy(db + r * dbs, lastRow, encW * 4);
            }
        }
    }

    CVPixelBufferUnlockBaseAddress(dst, 0);
    CVPixelBufferUnlockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
    CVBufferPropagateAttachments(src, dst);
    return dst;
}

static VTCompressionSessionRef nvenc_open_locked(
    int encW,
    int encH,
    long long maxBps,
    int targetFps,
    int kfi,
    sidecar_vt_create_opts_fn origCreate,
    sidecar_vt_set_prop_fn setPropFn)
{
    export_nvenc_env();
    static dispatch_once_t mtlOnce;
    dispatch_once(&mtlOnce, ^{
        dispatch_sync(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
            (void)MTLCreateSystemDefaultDevice();
        });
    });

    NSDictionary *spec = @{
        (__bridge NSString *)kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: @YES,
        (__bridge NSString *)kVTVideoEncoderSpecification_EncoderID: @"org.nvenc.videoencoder.avc",
    };
    VTCompressionSessionRef s = NULL;
    OSStatus st = origCreate(
        NULL, encW, encH, kCMVideoCodecType_H264,
        (__bridge CFDictionaryRef)spec, NULL, NULL,
        nvenc_output_cb, &g_nvenc_cb_ctx, NULL, &s);
    if (st != noErr || !s) {
        os_log_error(nvenc_log(), "NVENC create org.nvenc.videoencoder.avc %dx%d failed st=%d",
                     encW, encH, (int)st);
        return NULL;
    }

    sidecar_vt_set_prop_fn fn = setPropFn ? setPropFn : VTSessionSetProperty;
    long long targetBps = (g_nvenc_bps > 0) ? g_nvenc_bps : maxBps;
    if (targetBps < 2000000LL) targetBps = 2000000LL;
    if (maxBps > 0 && targetBps > maxBps) targetBps = maxBps;
    if (targetFps < 1) targetFps = 60;
    double dur = (kfi > 0) ? ((double)kfi / 30.0) : 10.0;

    fn(s, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);
    fn(s, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);
    fn(s, kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_High_AutoLevel);
    fn(s, kVTCompressionPropertyKey_H264EntropyMode, kVTH264EntropyMode_CABAC);
    fn(s, kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue);
    fn(s, kVTCompressionPropertyKey_AverageBitRate, (__bridge CFTypeRef)@(targetBps));
    fn(s, kVTCompressionPropertyKey_ExpectedFrameRate, (__bridge CFTypeRef)@(targetFps));
    if (kfi > 0) {
        fn(s, kVTCompressionPropertyKey_MaxKeyFrameInterval, (__bridge CFTypeRef)@(kfi));
        fn(s, kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, (__bridge CFTypeRef)@(dur));
    }
    OSStatus prepSt = VTCompressionSessionPrepareToEncodeFrames(s);
    os_log_info(nvenc_log(), "NVENC opened %dx%d br=%lld fps=%d kfi=%d prep=%d",
                encW, encH, targetBps, targetFps, kfi, (int)prepSt);
    return s;
}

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
    VTEncodeInfoFlags *flagsOut)
{
    if (!src || !origCreate || !origEncode || g_nvenc_failed) return -12908;

    int inW = (int)CVPixelBufferGetWidth(src);
    int inH = (int)CVPixelBufferGetHeight(src);
    int encW = 0, encH = 0;
    sidecar_align16_down(inW, inH, &encW, &encH);
    if (encW < 16 || encH < 16) return -12908;

    BOOL needKf = forceKf;
    pthread_mutex_lock(&g_nvenc_mu);
    g_nvenc_cb_ctx.orig_cb = origCb;
    g_nvenc_cb_ctx.orig_refcon = origRefcon;
    g_nvenc_cb_ctx.on_kf = onKeyframeSent;

    if (g_nvenc_sess && (g_nvenc_w != encW || g_nvenc_h != encH)) {
        VTCompressionSessionRef old = g_nvenc_sess;
        g_nvenc_sess = NULL;
        g_nvenc_w = 0;
        g_nvenc_h = 0;
        pthread_mutex_unlock(&g_nvenc_mu);
        VTCompressionSessionInvalidate(old);
        CFRelease(old);
        needKf = YES;
        pthread_mutex_lock(&g_nvenc_mu);
    }

    if (!g_nvenc_sess && !g_nvenc_failed) {
        g_nvenc_sess = nvenc_open_locked(encW, encH, maxBps, targetFps, kfi, origCreate, setPropFn);
        if (g_nvenc_sess) {
            g_nvenc_w = encW;
            g_nvenc_h = encH;
            needKf = YES;
        } else {
            g_nvenc_failed = 1;
        }
    }
    VTCompressionSessionRef sess = g_nvenc_sess ? (VTCompressionSessionRef)CFRetain(g_nvenc_sess) : NULL;
    pthread_mutex_unlock(&g_nvenc_mu);

    if (!sess) return -12908;

    CVPixelBufferRef alignedBuf = NULL;
    CVPixelBufferRef sendBuf = src;
    if (inW != encW || inH != encH || !CVPixelBufferGetIOSurface(src)) {
        alignedBuf = nvenc_prepare_frame(src, (size_t)encW, (size_t)encH);
        if (alignedBuf) sendBuf = alignedBuf;
    }

    NSMutableDictionary *mprops = nil;
    CFDictionaryRef passProps = frameProps;
    if (needKf) {
        mprops = (frameProps && CFGetTypeID(frameProps) == CFDictionaryGetTypeID())
            ? [(__bridge NSDictionary *)frameProps mutableCopy]
            : [NSMutableDictionary dictionary];
        [mprops removeObjectForKey:@"RepeatedFrame"];
        mprops[(__bridge NSString *)kVTEncodeFrameOptionKey_ForceKeyFrame] = @YES;
        passProps = (__bridge CFDictionaryRef)mprops;
    }

    VTEncodeInfoFlags localFlags = 0;
    VTEncodeInfoFlags *fPtr = flagsOut ? flagsOut : &localFlags;
    OSStatus st = origEncode(sess, sendBuf, pts, dur, passProps, srcRefcon, fPtr);
    if (alignedBuf) CVPixelBufferRelease(alignedBuf);
    CFRelease(sess);

    if (st != noErr) {
        int ce = __sync_add_and_fetch(&g_nvenc_consec_err, 1);
        if (ce >= 3 && !g_nvenc_failed) {
            g_nvenc_failed = 1;
            os_log_error(nvenc_log(), "NVENC encode error st=%d (x%d); switching to x264 fallback",
                         (int)st, ce);
        }
    }
    return st;
}
