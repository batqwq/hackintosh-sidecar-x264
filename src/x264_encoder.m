#import "x264_encoder.h"

#import <Accelerate/Accelerate.h>
#import <Foundation/Foundation.h>
#import <dispatch/dispatch.h>
#import <os/log.h>
#import <pthread.h>
#import <stdlib.h>
#import <string.h>
#import <x264.h>

typedef struct {
    x264_t *enc;
    x264_param_t param;
    int width;
    int height;
    int64_t frame_count;
    uint8_t *sps;
    size_t sps_len;
    uint8_t *pps;
    size_t pps_len;
} SidecarX264Ctx;

static os_log_t enc_log(void) {
    static os_log_t log = NULL;
    if (!log) log = os_log_create("com.sidecar-x264.patch", "x264");
    return log;
}

static int env_int_default(const char *name, int defval, int minval, int maxval) {
    const char *v = getenv(name);
    if (!v || !*v) return defval;
    int val = atoi(v);
    if (val < minval) val = minval;
    if (val > maxval) val = maxval;
    return val;
}

int sidecar_rescale_enabled(void) {
    static int cached = -1;
    if (cached < 0) {
        const char *e = getenv("SIDECAR_RESCALE");
        cached = (e && *e && atoi(e) == 0) ? 0 : 1;
    }
    return cached;
}

static CVPixelBufferPoolRef g_rs_pool = NULL;
static size_t g_rs_pool_w = 0;
static size_t g_rs_pool_h = 0;
static OSType g_rs_pool_fmt = 0;
static pthread_mutex_t g_rs_mu = PTHREAD_MUTEX_INITIALIZER;

CVPixelBufferRef sidecar_scale_frame_half(CVPixelBufferRef src) {
    if (!src) return NULL;
    size_t sw = CVPixelBufferGetWidth(src);
    size_t sh = CVPixelBufferGetHeight(src);
    OSType fmt = CVPixelBufferGetPixelFormatType(src);
    size_t planes = CVPixelBufferGetPlaneCount(src);

    int supported = 0;
    if (fmt == kCVPixelFormatType_32BGRA && planes == 0) {
        supported = 1;
    } else if (planes == 2 && (fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
                               fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)) {
        supported = 2;
    }
    if (!supported) return NULL;

    size_t dw = (sw / 2) & ~(size_t)15;
    size_t dh = (sh / 2) & ~(size_t)15;
    if (dw == 0) dw = (sw / 2) & ~(size_t)1;
    if (dh == 0) dh = (sh / 2) & ~(size_t)1;
    if (dw < 16 || dh < 16) return NULL;

    pthread_mutex_lock(&g_rs_mu);
    if (!g_rs_pool || g_rs_pool_w != dw || g_rs_pool_h != dh || g_rs_pool_fmt != fmt) {
        if (g_rs_pool) {
            CVPixelBufferPoolRelease(g_rs_pool);
            g_rs_pool = NULL;
        }
        NSDictionary *attrs = @{
            (__bridge NSString *)kCVPixelBufferWidthKey: @(dw),
            (__bridge NSString *)kCVPixelBufferHeightKey: @(dh),
            (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey: @(fmt),
            (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{},
        };
        NSDictionary *poolAttrs = @{
            (__bridge NSString *)kCVPixelBufferPoolMinimumBufferCountKey: @4,
        };
        CVReturn rc = CVPixelBufferPoolCreate(kCFAllocatorDefault,
                                              (__bridge CFDictionaryRef)poolAttrs,
                                              (__bridge CFDictionaryRef)attrs,
                                              &g_rs_pool);
        if (rc != kCVReturnSuccess) {
            pthread_mutex_unlock(&g_rs_mu);
            return NULL;
        }
        g_rs_pool_w = dw;
        g_rs_pool_h = dh;
        g_rs_pool_fmt = fmt;
    }
    CVPixelBufferRef dst = NULL;
    CVReturn rc = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, g_rs_pool, &dst);
    pthread_mutex_unlock(&g_rs_mu);
    if (rc != kCVReturnSuccess || !dst) return NULL;

    if (CVPixelBufferLockBaseAddress(src, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) {
        CVPixelBufferRelease(dst);
        return NULL;
    }
    if (CVPixelBufferLockBaseAddress(dst, 0) != kCVReturnSuccess) {
        CVPixelBufferUnlockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
        CVPixelBufferRelease(dst);
        return NULL;
    }

    vImage_Error err = kvImageNoError;
    if (planes == 0) {
        vImage_Buffer sv = {
            .data = CVPixelBufferGetBaseAddress(src),
            .height = sh,
            .width = sw,
            .rowBytes = CVPixelBufferGetBytesPerRow(src),
        };
        vImage_Buffer dv = {
            .data = CVPixelBufferGetBaseAddress(dst),
            .height = dh,
            .width = dw,
            .rowBytes = CVPixelBufferGetBytesPerRow(dst),
        };
        err = vImageScale_ARGB8888(&sv, &dv, NULL, kvImageNoFlags);
    } else {
        for (size_t p = 0; p < planes && err == kvImageNoError; p++) {
            vImage_Buffer sv = {
                .data = CVPixelBufferGetBaseAddressOfPlane(src, p),
                .height = CVPixelBufferGetHeightOfPlane(src, p),
                .width = CVPixelBufferGetWidthOfPlane(src, p),
                .rowBytes = CVPixelBufferGetBytesPerRowOfPlane(src, p),
            };
            vImage_Buffer dv = {
                .data = CVPixelBufferGetBaseAddressOfPlane(dst, p),
                .height = CVPixelBufferGetHeightOfPlane(dst, p),
                .width = CVPixelBufferGetWidthOfPlane(dst, p),
                .rowBytes = CVPixelBufferGetBytesPerRowOfPlane(dst, p),
            };
            err = (p == 1) ? vImageScale_CbCr8(&sv, &dv, NULL, kvImageNoFlags)
                           : vImageScale_Planar8(&sv, &dv, NULL, kvImageNoFlags);
        }
    }

    CVPixelBufferUnlockBaseAddress(dst, 0);
    CVPixelBufferUnlockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
    if (err != kvImageNoError) {
        CVPixelBufferRelease(dst);
        return NULL;
    }
    return dst;
}

static SidecarX264Ctx *g_x264_ctx = NULL;
static pthread_mutex_t g_x264_mu = PTHREAD_MUTEX_INITIALIZER;

static void x264_close_locked(void) {
    if (!g_x264_ctx) return;
    SidecarX264Ctx *c = g_x264_ctx;
    g_x264_ctx = NULL;
    if (c->enc) x264_encoder_close(c->enc);
    free(c->sps);
    free(c->pps);
    free(c);
}

void sidecar_x264_reset(void) {
    pthread_mutex_lock(&g_x264_mu);
    x264_close_locked();
    pthread_mutex_unlock(&g_x264_mu);
}

static SidecarX264Ctx *x264_open_locked(int width, int height) {
    SidecarX264Ctx *c = calloc(1, sizeof(*c));
    if (!c) return NULL;

    x264_param_t *p = &c->param;
    if (x264_param_default_preset(p, "veryfast", "zerolatency") < 0) {
        free(c);
        return NULL;
    }

    int bitrate = env_int_default("SIDECAR_BITRATE_KBPS", 2800, 400, 12000);
    int vbv_max = env_int_default("SIDECAR_MAX_BITRATE_KBPS", 3200, bitrate, 16000);
    int fps = env_int_default("SIDECAR_FPS", 30, 5, 60);
    int kfi = env_int_default("SIDECAR_KFI", 90, 15, 600);

    p->i_width = width;
    p->i_height = height;
    p->i_csp = X264_CSP_I420;
    p->i_fps_num = (uint32_t)fps;
    p->i_fps_den = 1;
    p->rc.i_bitrate = bitrate;
    p->rc.i_vbv_max_bitrate = vbv_max;
    p->rc.i_vbv_buffer_size = vbv_max / 2;
    p->i_keyint_max = kfi;
    p->i_keyint_min = 1;
    p->b_intra_refresh = 0;
    p->b_annexb = 0;          /* AVCC 4-byte length-prefixed NALs */
    p->b_repeat_headers = 0;  /* AVConference prepends parameter sets via AddImgDesc */
    p->i_slice_count = 1;     /* Single slice required by receiver GOB length fixup */
    p->b_sliced_threads = 1;  /* Required for zero-latency emit without buffering */
    p->i_threads = 1;         /* 1 thread so sliced_threads stays 1 slice */

    if (x264_param_apply_profile(p, "high") < 0) {
        free(c);
        return NULL;
    }

    c->enc = x264_encoder_open(p);
    if (!c->enc) {
        free(c);
        return NULL;
    }

    x264_nal_t *nals = NULL;
    int nnal = 0;
    if (x264_encoder_headers(c->enc, &nals, &nnal) >= 0) {
        for (int i = 0; i < nnal; i++) {
            int t = nals[i].i_type;
            if (t == NAL_SPS && !c->sps && nals[i].i_payload > 4) {
                c->sps_len = (size_t)nals[i].i_payload - 4;
                c->sps = malloc(c->sps_len);
                if (c->sps) memcpy(c->sps, nals[i].p_payload + 4, c->sps_len);
            } else if (t == NAL_PPS && !c->pps && nals[i].i_payload > 4) {
                c->pps_len = (size_t)nals[i].i_payload - 4;
                c->pps = malloc(c->pps_len);
                if (c->pps) memcpy(c->pps, nals[i].p_payload + 4, c->pps_len);
            }
        }
    }

    c->width = width;
    c->height = height;
    os_log_info(enc_log(), "X264: encoder opened %dx%d sps=%zu pps=%zu",
                width, height, c->sps_len, c->pps_len);
    return c;
}

static BOOL is_non_vcl_nal(int nal_type) {
    return (nal_type == NAL_SEI || nal_type == NAL_SPS ||
            nal_type == NAL_PPS || nal_type == NAL_AUD);
}

OSStatus sidecar_x264_encode_and_dispatch(
    CVPixelBufferRef imageBuffer,
    CMTime pts,
    CMTime dur,
    BOOL forceKeyframe,
    VTCompressionOutputCallback origCb,
    void *origRefcon,
    void *sourceFrameRefCon,
    void (*onKeyframeSent)(void))
{
    if (!imageBuffer || !origCb) return -1;

    int xw = (int)CVPixelBufferGetWidth(imageBuffer) & ~1;
    int xh = (int)CVPixelBufferGetHeight(imageBuffer) & ~1;
    if (xw < 16 || xh < 16) return -1;

    pthread_mutex_lock(&g_x264_mu);
    if (g_x264_ctx && (g_x264_ctx->width != xw || g_x264_ctx->height != xh)) {
        os_log_info(enc_log(), "X264: resolution changed %dx%d -> %dx%d, reopening encoder",
                    g_x264_ctx->width, g_x264_ctx->height, xw, xh);
        x264_close_locked();
        forceKeyframe = YES;
    }
    if (!g_x264_ctx) {
        g_x264_ctx = x264_open_locked(xw, xh);
        if (!g_x264_ctx) {
            pthread_mutex_unlock(&g_x264_mu);
            os_log_error(enc_log(), "X264: encoder open FAILED (%dx%d)", xw, xh);
            return -2;
        }
        forceKeyframe = YES;
    }

    SidecarX264Ctx *c = g_x264_ctx;
    int w = c->width;
    int hgt = c->height;

    if (CVPixelBufferLockBaseAddress(imageBuffer, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) {
        pthread_mutex_unlock(&g_x264_mu);
        return -3;
    }

    uint8_t *i420 = malloc((size_t)w * (size_t)hgt * 3 / 2);
    if (!i420) {
        CVPixelBufferUnlockBaseAddress(imageBuffer, kCVPixelBufferLock_ReadOnly);
        pthread_mutex_unlock(&g_x264_mu);
        return -4;
    }

    size_t sw = CVPixelBufferGetWidth(imageBuffer);
    size_t sh = CVPixelBufferGetHeight(imageBuffer);
    const uint8_t *srcY = CVPixelBufferGetBaseAddressOfPlane(imageBuffer, 0);
    const uint8_t *srcUV = CVPixelBufferGetBaseAddressOfPlane(imageBuffer, 1);
    size_t strideY = CVPixelBufferGetBytesPerRowOfPlane(imageBuffer, 0);
    size_t strideUV = CVPixelBufferGetBytesPerRowOfPlane(imageBuffer, 1);

    uint8_t *dstY = i420;
    uint8_t *dstU = i420 + (size_t)w * (size_t)hgt;
    uint8_t *dstV = dstU + ((size_t)w / 2) * ((size_t)hgt / 2);

    size_t copyW = sw < (size_t)w ? sw : (size_t)w;
    size_t copyH = sh < (size_t)hgt ? sh : (size_t)hgt;
    for (size_t row = 0; row < copyH; row++) {
        memcpy(dstY + row * (size_t)w, srcY + row * strideY, copyW);
    }
    for (size_t row = 0; row < copyH / 2; row++) {
        const uint8_t *s = srcUV + row * strideUV;
        uint8_t *du = dstU + row * ((size_t)w / 2);
        uint8_t *dv = dstV + row * ((size_t)w / 2);
        size_t cw = copyW / 2;
        for (size_t x = 0; x < cw; x++) {
            du[x] = s[2 * x];
            dv[x] = s[2 * x + 1];
        }
    }
    CVPixelBufferUnlockBaseAddress(imageBuffer, kCVPixelBufferLock_ReadOnly);

    x264_picture_t pic_in, pic_out;
    x264_picture_init(&pic_in);
    pic_in.img.i_csp = X264_CSP_I420;
    pic_in.img.i_plane = 3;
    pic_in.img.i_stride[0] = w;
    pic_in.img.i_stride[1] = w / 2;
    pic_in.img.i_stride[2] = w / 2;
    pic_in.img.plane[0] = dstY;
    pic_in.img.plane[1] = dstU;
    pic_in.img.plane[2] = dstV;
    pic_in.i_pts = c->frame_count++;
    pic_in.i_type = forceKeyframe ? X264_TYPE_IDR : X264_TYPE_AUTO;

    x264_nal_t *nals = NULL;
    int nnal = 0;
    int frame_bytes = x264_encoder_encode(c->enc, &nals, &nnal, &pic_in, &pic_out);
    free(i420);

    if (frame_bytes <= 0 || nnal <= 0) {
        pthread_mutex_unlock(&g_x264_mu);
        return (frame_bytes < 0) ? -5 : noErr;
    }

    BOOL isKey = (pic_out.b_keyframe != 0) || forceKeyframe;

    /* Copy VCL NALs only so sync frames start directly at the IDR slice NAL. */
    size_t total = 0;
    for (int i = 0; i < nnal; i++) {
        if (is_non_vcl_nal(nals[i].i_type)) continue;
        total += (size_t)nals[i].i_payload;
    }
    if (total == 0) {
        for (int i = 0; i < nnal; i++) total += (size_t)nals[i].i_payload;
    }

    uint8_t *out = CFAllocatorAllocate(kCFAllocatorDefault, (CFIndex)total, 0);
    if (!out) {
        pthread_mutex_unlock(&g_x264_mu);
        return -6;
    }
    uint8_t *wp = out;
    BOOL skipped_nonvcl = (total > 0);
    (void)skipped_nonvcl;
    size_t vcl_sum = 0;
    for (int i = 0; i < nnal; i++) {
        if (!is_non_vcl_nal(nals[i].i_type)) vcl_sum += (size_t)nals[i].i_payload;
    }
    for (int i = 0; i < nnal; i++) {
        if (vcl_sum > 0 && is_non_vcl_nal(nals[i].i_type)) continue;
        memcpy(wp, nals[i].p_payload, (size_t)nals[i].i_payload);
        wp += nals[i].i_payload;
    }
    size_t out_len = (size_t)(wp - out);

    CMFormatDescriptionRef fmt = NULL;
    if (c->sps && c->pps) {
        const uint8_t *pset[2] = { c->sps, c->pps };
        size_t psz[2] = { c->sps_len, c->pps_len };
        CMVideoFormatDescriptionCreateFromH264ParameterSets(
            kCFAllocatorDefault, 2, pset, psz, 4, &fmt);
    }
    pthread_mutex_unlock(&g_x264_mu);

    if (!fmt) {
        CFAllocatorDeallocate(kCFAllocatorDefault, out);
        return -7;
    }

    CMBlockBufferRef bb = NULL;
    OSStatus st = CMBlockBufferCreateWithMemoryBlock(
        NULL, out, out_len, kCFAllocatorDefault, NULL, 0, out_len, 0, &bb);
    if (st != noErr || !bb) {
        CFAllocatorDeallocate(kCFAllocatorDefault, out);
        CFRelease(fmt);
        return -8;
    }

    size_t sizeArr[1] = { out_len };
    CMSampleTimingInfo timing[1];
    timing[0].duration = (CMTIME_IS_VALID(dur) && CMTIME_IS_NUMERIC(dur)) ? dur : CMTimeMake(1, 30);
    timing[0].presentationTimeStamp = pts;
    timing[0].decodeTimeStamp = pts;

    CMSampleBufferRef sb = NULL;
    st = CMSampleBufferCreateReady(NULL, bb, fmt, 1, 1, timing, 1, sizeArr, &sb);
    CFRelease(bb);
    CFRelease(fmt);
    if (st != noErr || !sb) return -9;

    CFArrayRef atts = CMSampleBufferGetSampleAttachmentsArray(sb, true);
    if (atts && CFArrayGetCount(atts) > 0) {
        CFMutableDictionaryRef d = (CFMutableDictionaryRef)CFArrayGetValueAtIndex(atts, 0);
        if (isKey) {
            CFDictionarySetValue(d, kCMSampleAttachmentKey_NotSync, kCFBooleanFalse);
            CFDictionarySetValue(d, kCMSampleAttachmentKey_DependsOnOthers, kCFBooleanFalse);
        } else {
            CFDictionarySetValue(d, kCMSampleAttachmentKey_NotSync, kCFBooleanTrue);
            CFDictionarySetValue(d, kCMSampleAttachmentKey_DependsOnOthers, kCFBooleanTrue);
        }
    }

    if (isKey && onKeyframeSent) {
        onKeyframeSent();
    }

    static dispatch_queue_t s_cbq = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        s_cbq = dispatch_queue_create("com.sidecar-x264.cb", DISPATCH_QUEUE_SERIAL);
    });

    CFRetain(sb);
    dispatch_async(s_cbq, ^{
        origCb(origRefcon, sourceFrameRefCon, noErr, 0, sb);
        CFRelease(sb);
    });
    CFRelease(sb);
    return noErr;
}
