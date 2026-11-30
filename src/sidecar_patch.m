#import "fls_strip.h"
#import "inline_hook.h"
#import "nvenc_encoder.h"
#import "x264_encoder.h"

#import <CoreFoundation/CoreFoundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <VideoToolbox/VideoToolbox.h>
#import <dlfcn.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <os/log.h>
#import <stdlib.h>
#import <string.h>

static os_log_t patch_log(void) {
    static os_log_t log = NULL;
    if (!log) log = os_log_create("com.sidecar-x264.patch", "core");
    return log;
}

static BOOL ret_yes(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return YES;
}

static BOOL ret_no(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return NO;
}

static void ret_void_noop(id self, SEL _cmd) {
    (void)self; (void)_cmd;
}

static unsigned long long ret_u64_1(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return 1ULL;
}

static void patch_bool_prop(Class cls, BOOL val, const char *selName) {
    if (!cls) return;
    SEL sel = sel_registerName(selName);
    IMP imp = val ? (IMP)ret_yes : (IMP)ret_no;
    Method m = class_getInstanceMethod(cls, sel);
    if (m) method_setImplementation(m, imp);
    Method cm = class_getClassMethod(cls, sel);
    if (cm) method_setImplementation(cm, imp);
}

static IMP patch_or_add_method(Class cls, const char *selName, IMP imp, const char *fallbackTypes) {
    if (!cls) return NULL;
    SEL sel = sel_registerName(selName);
    Method m = class_getInstanceMethod(cls, sel);
    IMP orig = m ? method_getImplementation(m) : NULL;
    const char *enc = (m && method_getTypeEncoding(m)) ? method_getTypeEncoding(m) : fallbackTypes;
    if (class_addMethod(cls, sel, imp, enc)) {
        return orig;
    }
    if (m) {
        return method_setImplementation(m, imp);
    }
    return orig;
}

static long long get_env_ll(const char *name, long long defval, long long minval, long long maxval) {
    const char *v = getenv(name);
    if (!v || !*v) return defval;
    long long val = atoll(v);
    if (val < minval) val = minval;
    if (val > maxval) val = maxval;
    return val;
}

/* ============================================================================
 * SidecarDisplayAgent: single-tile negotiation + FLS token sanitization
 * ============================================================================ */

static id (*g_orig_neg_fls)(id, SEL) = NULL;

static id my_neg_fls(id self, SEL _cmd) {
    id orig = g_orig_neg_fls ? g_orig_neg_fls(self, _cmd) : nil;
    if (!orig || ![orig isKindOfClass:[NSDictionary class]]) return orig;

    NSMutableDictionary *md = [(NSDictionary *)orig mutableCopy];
    for (id key in [(NSDictionary *)orig allKeys]) {
        id val = ((NSDictionary *)orig)[key];
        if ([val isKindOfClass:[NSString class]]) {
            md[key] = sidecar_strip_fls_tokens((NSString *)val);
        }
    }
    static int logged = 0;
    if (!logged) {
        logged = 1;
        NSString *sample = md[@123];
        os_log_info(patch_log(), "SidecarDisplayAgent FLS stripped (123='%{public}@')",
                    sample ? sample : @"nil");
    }
    return md;
}

static void init_sidecar_display_agent(void) {
    dlopen("/System/Library/PrivateFrameworks/AVConference.framework/AVConference", RTLD_LAZY);
    Class c_sec = objc_getClass("VCVideoRuleCollectionsScreenSecondary");
    if (c_sec) {
        Method mt = class_getClassMethod(c_sec, sel_registerName("tilesPerFrame"));
        if (mt) {
            method_setImplementation(mt, (IMP)ret_u64_1);
        }
    }
    const char *clsNames[3] = {
        "AVCMediaStreamNegotiatorSettingsiPadCompanion",
        "AVCMediaStreamNegotiatorSettingsNearbyScreenSharing",
        "AVCMediaStreamNegotiatorSettings"
    };
    for (int i = 0; i < 3; i++) {
        Class c_neg = objc_getClass(clsNames[i]);
        if (!c_neg) continue;
        patch_or_add_method(c_neg, "tilesPerFrame", (IMP)ret_u64_1, "Q@:");
        patch_or_add_method(c_neg, "ltrpEnabled", (IMP)ret_no, "B@:");
        patch_or_add_method(c_neg, "shouldApply16AlignedAdjustment", (IMP)ret_yes, "B@:");
        IMP o_fls = patch_or_add_method(c_neg, "featureListString", (IMP)my_neg_fls, "@@:");
        if (o_fls && o_fls != (IMP)my_neg_fls && !g_orig_neg_fls) {
            g_orig_neg_fls = (id (*)(id, SEL))o_fls;
        }
    }
    os_log_info(patch_log(), "initialized SidecarDisplayAgent hooks");
}

/* ============================================================================
 * SidecarRelay: strip llw0 flag bit + optional OPACK scale=2 -> 1 rewrite
 * ============================================================================ */

typedef CFTypeRef (*opack_dec_fn)(CFDataRef, uint32_t, int *);
typedef CFDataRef (*opack_enc_fn)(CFTypeRef, uint32_t, int *);
static opack_dec_fn g_opack_dec = NULL;
static opack_enc_fn g_opack_enc = NULL;

static IMP g_orig_relay_listen = NULL;
static IMP g_orig_relay_connect = NULL;
static IMP g_orig_relay_send_opack = NULL;
static IMP g_orig_rp_sess_setflags = NULL;
static IMP g_orig_rp_srv_setflags = NULL;

static void my_relay_listen(id self, SEL _cmd, int64_t sess, int64_t stype, uint64_t flags,
                            NSString *ident, uint64_t puid, id completion) {
    uint64_t new_flags = flags & ~2ULL;
    ((void (*)(id, SEL, int64_t, int64_t, uint64_t, id, uint64_t, id))g_orig_relay_listen)(
        self, _cmd, sess, stype, new_flags, ident, puid, completion);
}

static void my_relay_connect(id self, SEL _cmd, int64_t sess, int64_t stype, uint64_t flags,
                             NSString *ident, uint64_t puid, id completion) {
    uint64_t new_flags = flags & ~2ULL;
    ((void (*)(id, SEL, int64_t, int64_t, uint64_t, id, uint64_t, id))g_orig_relay_connect)(
        self, _cmd, sess, stype, new_flags, ident, puid, completion);
}

static void my_rp_sess_setflags(id self, SEL _cmd, uint32_t flags) {
    ((void (*)(id, SEL, uint32_t))g_orig_rp_sess_setflags)(self, _cmd, flags & ~2U);
}

static void my_rp_srv_setflags(id self, SEL _cmd, uint32_t flags) {
    ((void (*)(id, SEL, uint32_t))g_orig_rp_srv_setflags)(self, _cmd, flags & ~2U);
}

static int opack_scale_rewrite_enabled(void) {
    static int cached = -2;
    if (cached == -2) {
        const char *e = getenv("SIDECAR_OPACK_SCALE");
        cached = (e && *e) ? (atoi(e) != 0 ? 1 : 0) : -1;
    }
    return (cached >= 0) ? cached : (sidecar_nvenc_available() ? 0 : 1);
}

static NSData *rewrite_opack_scale_inner(NSData *inner) {
    if (!g_opack_dec || !g_opack_enc || !inner || inner.length == 0) return nil;
    int err = 0;
    id iobj = CFBridgingRelease(g_opack_dec((__bridge CFDataRef)inner, 0, &err));
    if (![iobj isKindOfClass:[NSDictionary class]]) return nil;
    NSDictionary *idict = (NSDictionary *)iobj;
    NSNumber *scale = idict[@"scale"];
    if (![scale isKindOfClass:[NSNumber class]] || scale.intValue <= 1) return nil;
    if (!idict[@"width"] || !idict[@"height"]) return nil;

    NSMutableDictionary *md = [idict mutableCopy];
    md[@"scale"] = @1;
    CFDataRef re = g_opack_enc((__bridge CFTypeRef)md, 0, &err);
    return re ? CFBridgingRelease(re) : nil;
}

static void my_relay_send_opack(id self, SEL _cmd, int64_t sess, NSData *data, id completion) {
    NSData *useData = data;
    if (opack_scale_rewrite_enabled() && data && [data isKindOfClass:[NSData class]]) {
        if (!g_opack_dec || !g_opack_enc) {
            void *cu = dlopen("/System/Library/PrivateFrameworks/CoreUtils.framework/CoreUtils", RTLD_LAZY);
            if (cu) {
                if (!g_opack_dec) g_opack_dec = (opack_dec_fn)dlsym(cu, "OPACKDecodeData");
                if (!g_opack_enc) g_opack_enc = (opack_enc_fn)dlsym(cu, "OPACKEncoderCreateData");
            }
        }
        int err = 0;
        id obj = g_opack_dec ? CFBridgingRelease(g_opack_dec((__bridge CFDataRef)data, 0, &err)) : nil;
        if ([obj isKindOfClass:[NSDictionary class]]) {
            NSDictionary *d = (NSDictionary *)obj;
            id p4 = d[@4];
            if ([p4 isKindOfClass:[NSDictionary class]]) {
                NSData *inner = ((NSDictionary *)p4)[@0];
                if ([inner isKindOfClass:[NSData class]]) {
                    NSData *rewritten = rewrite_opack_scale_inner(inner);
                    if (rewritten && g_opack_enc) {
                        NSMutableDictionary *od = [d mutableCopy];
                        NSMutableDictionary *p4m = [(NSDictionary *)p4 mutableCopy];
                        p4m[@0] = rewritten;
                        od[@4] = p4m;
                        CFDataRef newOuter = g_opack_enc((__bridge CFTypeRef)od, 0, &err);
                        if (newOuter) {
                            useData = CFBridgingRelease(newOuter);
                            os_log_info(patch_log(), "SidecarRelay: OPACK scale 2 -> 1 rewritten");
                        }
                    }
                }
            }
        }
    }
    ((void (*)(id, SEL, int64_t, id, id))g_orig_relay_send_opack)(self, _cmd, sess, useData, completion);
}

static void init_sidecar_relay(void) {
    Class rp = objc_getClass("RPStreamSession");
    if (!rp) {
        dlopen("/System/Library/PrivateFrameworks/Rapport.framework/Rapport", RTLD_LAZY);
        rp = objc_getClass("RPStreamSession");
    }
    if (rp) {
        Method mf = class_getInstanceMethod(rp, sel_registerName("setStreamFlags:"));
        if (mf) g_orig_rp_sess_setflags = method_setImplementation(mf, (IMP)my_rp_sess_setflags);
    }
    Class rpsrv = objc_getClass("RPStreamServer");
    if (rpsrv) {
        Method msf = class_getInstanceMethod(rpsrv, sel_registerName("setStreamFlags:"));
        if (msf) g_orig_rp_srv_setflags = method_setImplementation(msf, (IMP)my_rp_srv_setflags);
    }
    Class srClient = objc_getClass("_TtC12SidecarRelay6Client");
    if (srClient) {
        Method ml = class_getInstanceMethod(srClient, sel_registerName("relaySession:listenStreamType:flags:identifier:processUniqueID:completion:"));
        if (ml) g_orig_relay_listen = method_setImplementation(ml, (IMP)my_relay_listen);
        Method mc = class_getInstanceMethod(srClient, sel_registerName("relaySession:connectStreamType:flags:identifier:processUniqueID:completion:"));
        if (mc) g_orig_relay_connect = method_setImplementation(mc, (IMP)my_relay_connect);
        Method mo = class_getInstanceMethod(srClient, sel_registerName("relaySession:sendOPACKData:completion:"));
        if (mo) g_orig_relay_send_opack = method_setImplementation(mo, (IMP)my_relay_send_opack);
    }
    os_log_info(patch_log(), "initialized SidecarRelay hooks");
}

/* ============================================================================
 * avconferenced: VCVideoStreamConfig + VideoToolbox H.264 / x264 transplant
 * ============================================================================ */

typedef OSStatus (*vt_comp_create_opts_fn)(
    CFAllocatorRef, int32_t, int32_t, CMVideoCodecType, CFDictionaryRef,
    CFDictionaryRef, CFAllocatorRef, VTCompressionOutputCallback, void *,
    CFDictionaryRef, VTCompressionSessionRef *);
typedef OSStatus (*vt_comp_encode_fn)(
    VTCompressionSessionRef, CVImageBufferRef, CMTime, CMTime, CFDictionaryRef,
    void *, VTEncodeInfoFlags *);
typedef OSStatus (*vt_sess_set_prop_fn)(VTSessionRef, CFStringRef, CFTypeRef);
typedef OSStatus (*vt_sess_set_props_fn)(VTSessionRef, CFDictionaryRef);

static vt_comp_create_opts_fn g_orig_VTCompCreateOpts = NULL;
static vt_comp_encode_fn g_orig_VTCompEncodeFrame = NULL;
static vt_sess_set_prop_fn g_orig_VTSessSetProp = NULL;
static vt_sess_set_prop_fn g_orig_VTCompSessSetProp = NULL;
static vt_sess_set_props_fn g_orig_VTSessSetProps = NULL;

static VTCompressionSessionRef g_sidecar_sess = NULL;
static VTCompressionOutputCallback g_orig_enc_cb = NULL;
static void *g_orig_enc_refcon = NULL;
static volatile int g_kf_pending = 0;
static volatile double g_last_kf_ts = 0.0;
static _Thread_local int g_tl_in_setprop = 0;

static void note_keyframe_sent(void) {
    g_kf_pending = 0;
    g_last_kf_ts = CFAbsoluteTimeGetCurrent();
    __sync_synchronize();
}

static long long get_max_bps(void) {
    long long def_kbps = sidecar_nvenc_active() ? 16000 : 4000;
    return get_env_ll("SIDECAR_MAX_KBPS", def_kbps, 400, 40000) * 1000LL;
}

static int get_target_fps(void) {
    long long def_fps = sidecar_nvenc_active() ? 60 : 30;
    return (int)get_env_ll("SIDECAR_FPS", def_fps, 5, 120);
}

static int get_kfi(void) {
    return (int)get_env_ll("SIDECAR_KFI", 300, 30, 600);
}

static NSArray *make_data_rate_limits(long long bps) {
    long long bytes_per_half_sec = (bps * 11LL) / 80LL;
    if (bytes_per_half_sec < 25000LL) bytes_per_half_sec = 25000LL;
    return @[ @(bytes_per_half_sec), @(0.5) ];
}

static OSStatus handle_set_property(
    vt_sess_set_prop_fn orig_fn,
    VTSessionRef session,
    CFStringRef propertyKey,
    CFTypeRef propertyValue)
{
    if (g_tl_in_setprop || !session || session != g_sidecar_sess) {
        return orig_fn(session, propertyKey, propertyValue);
    }

    g_tl_in_setprop = 1;
    NSString *k = (__bridge NSString *)propertyKey;
    CFTypeRef passVal = propertyValue;
    NSString *adjStr = nil;
    NSNumber *adjNum = nil;
    NSArray *extraDrl = nil;

    if (k && [k isEqualToString:@"NegotiationDetails"]) {
        if (propertyValue && [(__bridge id)propertyValue isKindOfClass:[NSString class]]) {
            adjStr = sidecar_strip_fls_tokens((__bridge NSString *)propertyValue);
            passVal = (__bridge CFTypeRef)adjStr;
        }
    } else if (k && ([k isEqualToString:@"EncoderUsage"] || [k isEqualToString:@"usage"])) {
        /* Drop post-creation EncoderUsage=1/42 writes so h264.sw cannot lock to CAVLC. */
        if (propertyValue && [(__bridge id)propertyValue isKindOfClass:[NSNumber class]]) {
            g_tl_in_setprop = 0;
            return noErr;
        }
    } else if (k && [k isEqualToString:(__bridge NSString *)kVTCompressionPropertyKey_H264EntropyMode]) {
        passVal = kVTH264EntropyMode_CABAC;
    } else if (k && propertyValue && [(__bridge id)propertyValue isKindOfClass:[NSNumber class]]) {
        if ([k isEqualToString:(__bridge NSString *)kVTCompressionPropertyKey_AverageBitRate]) {
            long long bps = [(__bridge NSNumber *)propertyValue longLongValue];
            long long maxBps = get_max_bps();
            if (bps > maxBps) bps = maxBps;
            if (bps < 100000) bps = 100000;
            adjNum = @(bps);
            passVal = (__bridge CFTypeRef)adjNum;
            extraDrl = make_data_rate_limits(bps);
            if (sidecar_nvenc_active()) {
                sidecar_nvenc_set_bitrate(bps, maxBps, orig_fn);
            }
        } else if ([k isEqualToString:(__bridge NSString *)kVTCompressionPropertyKey_MaxKeyFrameInterval]) {
            int kfi = get_kfi();
            long long v = [(__bridge NSNumber *)propertyValue longLongValue];
            if (v <= 0 || v > kfi) {
                adjNum = @(kfi);
                passVal = (__bridge CFTypeRef)adjNum;
            }
        } else if ([k isEqualToString:(__bridge NSString *)kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration]) {
            int kfi = get_kfi();
            double dur = (double)kfi / 30.0;
            double d = [(__bridge NSNumber *)propertyValue doubleValue];
            if (d <= 0.0 || d > dur) {
                adjNum = @(dur);
                passVal = (__bridge CFTypeRef)adjNum;
            }
        } else if ([k isEqualToString:(__bridge NSString *)kVTCompressionPropertyKey_RealTime]) {
            const char *rtEnv = getenv("SIDECAR_RT");
            int defRT = sidecar_nvenc_active() ? 1 : 0;
            int wantRT = (rtEnv && *rtEnv) ? (atoi(rtEnv) != 0 ? 1 : 0) : defRT;
            adjNum = @(wantRT);
            passVal = (__bridge CFTypeRef)adjNum;
        }
    }

    OSStatus st = orig_fn(session, propertyKey, passVal);
    if (extraDrl) {
        (void)orig_fn(session, kVTCompressionPropertyKey_DataRateLimits, (__bridge CFTypeRef)extraDrl);
    }
    g_tl_in_setprop = 0;
    return st;
}

static OSStatus my_VTSessionSetProperty(VTSessionRef s, CFStringRef k, CFTypeRef v) {
    return handle_set_property(g_orig_VTSessSetProp, s, k, v);
}

static OSStatus my_VTCompressionSessionSetProperty(VTSessionRef s, CFStringRef k, CFTypeRef v) {
    return handle_set_property(g_orig_VTCompSessSetProp, s, k, v);
}

static OSStatus my_VTSessionSetProperties(VTSessionRef session, CFDictionaryRef propertyDictionary) {
    if (g_tl_in_setprop || !session || session != g_sidecar_sess ||
        !propertyDictionary || CFGetTypeID(propertyDictionary) != CFDictionaryGetTypeID()) {
        return g_orig_VTSessSetProps(session, propertyDictionary);
    }

    g_tl_in_setprop = 1;
    NSDictionary *orig = (__bridge NSDictionary *)propertyDictionary;
    NSMutableDictionary *mut = nil;
    if (orig[@"EncoderUsage"] || orig[@"usage"]) {
        mut = [orig mutableCopy];
        [mut removeObjectForKey:@"EncoderUsage"];
        [mut removeObjectForKey:@"usage"];
    }
    NSString *entKey = (__bridge NSString *)kVTCompressionPropertyKey_H264EntropyMode;
    if (orig[entKey]) {
        if (!mut) mut = [orig mutableCopy];
        mut[entKey] = (__bridge NSString *)kVTH264EntropyMode_CABAC;
    }
    CFDictionaryRef pass = mut ? (__bridge CFDictionaryRef)mut : propertyDictionary;
    OSStatus st = g_orig_VTSessSetProps(session, pass);
    g_tl_in_setprop = 0;
    return st;
}

static OSStatus my_VTCompressionSessionCreateWithOptions(
    CFAllocatorRef allocator,
    int32_t width,
    int32_t height,
    CMVideoCodecType codecType,
    CFDictionaryRef encoderSpecification,
    CFDictionaryRef sourceImageBufferAttributes,
    CFAllocatorRef compressedDataAllocator,
    VTCompressionOutputCallback outputCallback,
    void *outputCallbackRefCon,
    CFDictionaryRef options,
    VTCompressionSessionRef *compressionSessionOut)
{
    if (sidecar_nvenc_active() && codecType == kCMVideoCodecType_H264 && width >= 2000) {
        os_log_info(patch_log(), "NVENC deferring direct 'avc1' %dx%d to 'ftvc' aligned wrapper",
                    width, height);
        return -12908;
    }
    if (codecType != 'ftvc') {
        return g_orig_VTCompCreateOpts(
            allocator, width, height, codecType, encoderSpecification,
            sourceImageBufferAttributes, compressedDataAllocator,
            outputCallback, outputCallbackRefCon, options, compressionSessionOut);
    }

    int32_t orig_w = width, orig_h = height;
    const char *rescaleEnv = getenv("SIDECAR_RESCALE");
    int wantRescale = (rescaleEnv && *rescaleEnv)
        ? (atoi(rescaleEnv) != 0 ? 1 : 0)
        : (sidecar_nvenc_active() ? 0 : 1);
    if (wantRescale && width >= 2000) {
        width = (width / 2) & ~15;
        height = (height / 2) & ~15;
    }

    NSMutableDictionary *mspec = (encoderSpecification &&
                                  CFGetTypeID(encoderSpecification) == CFDictionaryGetTypeID())
        ? [(__bridge NSDictionary *)encoderSpecification mutableCopy]
        : [NSMutableDictionary dictionary];

    if (orig_w >= 2000) {
        [mspec removeObjectForKey:@"EncoderUsage"];
        [mspec removeObjectForKey:@"usage"];
        [mspec removeObjectForKey:@"decodingOrderBase"];
    }
    mspec[(__bridge NSString *)kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder] = @NO;
    mspec[(__bridge NSString *)kVTVideoEncoderSpecification_EncoderID] = @"com.apple.videotoolbox.videoencoder.h264";
    mspec[@"H264EntropyMode"] = @"CABAC";

    if (orig_w >= 2000 && outputCallback != NULL) {
        sidecar_nvenc_reset();
        sidecar_x264_reset();
        g_orig_enc_cb = outputCallback;
        g_orig_enc_refcon = outputCallbackRefCon;
        g_kf_pending = 1;
        g_last_kf_ts = 0.0;
    }

    OSStatus st = g_orig_VTCompCreateOpts(
        allocator, width, height, kCMVideoCodecType_H264,
        (__bridge CFDictionaryRef)mspec,
        sourceImageBufferAttributes, compressedDataAllocator,
        outputCallback, outputCallbackRefCon, options, compressionSessionOut);

    if (st == noErr && compressionSessionOut && *compressionSessionOut) {
        vt_sess_set_prop_fn setProp = g_orig_VTSessSetProp ? g_orig_VTSessSetProp : VTSessionSetProperty;
        const char *rtEnv = getenv("SIDECAR_RT");
        int wantRT = (rtEnv && *rtEnv) ? (atoi(rtEnv) ? 1 : 0)
                   : (sidecar_nvenc_active() ? 1 : ((width < 2000) ? 1 : 0));
        setProp(*compressionSessionOut, kVTCompressionPropertyKey_RealTime, wantRT ? kCFBooleanTrue : kCFBooleanFalse);
        setProp(*compressionSessionOut, kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanFalse);

        if (orig_w >= 2000) {
            g_sidecar_sess = *compressionSessionOut;
            __sync_synchronize();
            long long bps = get_max_bps();
            int kfi = get_kfi();
            setProp(*compressionSessionOut, kVTCompressionPropertyKey_MaxKeyFrameInterval, (__bridge CFNumberRef)@(kfi));
            setProp(*compressionSessionOut, kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration,
                    (__bridge CFNumberRef)@((double)kfi / 30.0));
            setProp(*compressionSessionOut, kVTCompressionPropertyKey_DataRateLimits,
                    (__bridge CFArrayRef)make_data_rate_limits(bps));
            setProp(*compressionSessionOut, kVTCompressionPropertyKey_AverageBitRate, (__bridge CFNumberRef)@(bps));
            setProp(*compressionSessionOut, kVTCompressionPropertyKey_H264EntropyMode, kVTH264EntropyMode_CABAC);
        }
    }

    os_log_info(patch_log(), "VTCompressionSessionCreateWithOptions 'ftvc' %dx%d -> %dx%d h264.sw st=%d",
                orig_w, orig_h, width, height, (int)st);
    return st;
}

static OSStatus my_VTCompressionSessionEncodeFrame(
    VTCompressionSessionRef session,
    CVImageBufferRef imageBuffer,
    CMTime presentationTimeStamp,
    CMTime duration,
    CFDictionaryRef frameProperties,
    void *sourceFrameRefCon,
    VTEncodeInfoFlags *infoFlagsOut)
{
    if (!imageBuffer || !session || session != g_sidecar_sess) {
        return g_orig_VTCompEncodeFrame(
            session, imageBuffer, presentationTimeStamp, duration,
            frameProperties, sourceFrameRefCon, infoFlagsOut);
    }

    double now = CFAbsoluteTimeGetCurrent();
    if (frameProperties && CFGetTypeID(frameProperties) == CFDictionaryGetTypeID()) {
        id kv = ((__bridge NSDictionary *)frameProperties)[@"EncoderForceKeyframe"];
        if ([kv isKindOfClass:[NSNumber class]] && [kv intValue] != 0 &&
            (g_last_kf_ts <= 0.0 || (now - g_last_kf_ts) >= 2.0)) {
            g_kf_pending = 1;
        }
    }

    OSType pf = CVPixelBufferGetPixelFormatType(imageBuffer);
    BOOL is420 = (pf == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
                  pf == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange);

    const char *rescaleEnv = getenv("SIDECAR_RESCALE");
    BOOL forceRescale = (rescaleEnv && *rescaleEnv && atoi(rescaleEnv) != 0);
    BOOL wantKf = g_kf_pending ? YES : NO;

    OSStatus st = noErr;
    BOOL encoded = NO;
    if (sidecar_nvenc_active() && !forceRescale && is420 && g_orig_enc_cb) {
        vt_sess_set_prop_fn setProp = g_orig_VTSessSetProp ? g_orig_VTSessSetProp : VTSessionSetProperty;
        OSStatus nvSt = sidecar_nvenc_encode(
            imageBuffer, presentationTimeStamp, duration, frameProperties, wantKf,
            get_max_bps(), get_target_fps(), get_kfi(),
            g_orig_VTCompCreateOpts, g_orig_VTCompEncodeFrame, setProp,
            g_orig_enc_cb, g_orig_enc_refcon, sourceFrameRefCon,
            note_keyframe_sent, infoFlagsOut);
        if (nvSt == noErr) {
            st = noErr;
            encoded = YES;
        }
    }

    CVPixelBufferRef scaledBuf = NULL;
    if (!encoded && is420 && g_orig_enc_cb) {
        if ((sidecar_rescale_enabled() || !sidecar_nvenc_active()) &&
            CVPixelBufferGetWidth(imageBuffer) > 2000) {
            scaledBuf = sidecar_scale_frame_half(imageBuffer);
            if (scaledBuf) imageBuffer = scaledBuf;
        }
        st = sidecar_x264_encode_and_dispatch(
            imageBuffer, presentationTimeStamp, duration, wantKf,
            g_orig_enc_cb, g_orig_enc_refcon, sourceFrameRefCon, note_keyframe_sent);
        encoded = YES;
    }

    if (!encoded) {
        st = g_orig_VTCompEncodeFrame(
            session, imageBuffer, presentationTimeStamp, duration,
            frameProperties, sourceFrameRefCon, infoFlagsOut);
    }

    if (scaledBuf) CVPixelBufferRelease(scaledBuf);
    return st;
}

static BOOL (*g_orig_vc_applyClientDict)(id, SEL, id) = NULL;
static BOOL (*g_orig_vc_applyXpcDict)(id, SEL, void *) = NULL;

static void clamp_vc_config(id cfg, BOOL forcedSidecar) {
    if (!cfg) return;
    Class cls = object_getClass(cfg);
    Method mt  = class_getInstanceMethod(cls, sel_registerName("tilesPerFrame"));
    Method smt = class_getInstanceMethod(cls, sel_registerName("setTilesPerFrame:"));
    Method mx  = class_getInstanceMethod(cls, sel_registerName("txMaxBitrate"));
    Method mf  = class_getInstanceMethod(cls, sel_registerName("framerate"));
    Method mw  = class_getInstanceMethod(cls, sel_registerName("customWidth"));
    Method smx = class_getInstanceMethod(cls, sel_registerName("setTxMaxBitrate:"));
    Method smn = class_getInstanceMethod(cls, sel_registerName("setTxMinBitrate:"));
    Method srx = class_getInstanceMethod(cls, sel_registerName("setRxMaxBitrate:"));
    Method srn = class_getInstanceMethod(cls, sel_registerName("setRxMinBitrate:"));
    Method sf  = class_getInstanceMethod(cls, sel_registerName("setFramerate:"));
    Method sti = class_getInstanceMethod(cls, sel_registerName("setTxInitialBitrate:"));
    Method skf = class_getInstanceMethod(cls, sel_registerName("setKeyFrameInterval:"));
    Method slt = class_getInstanceMethod(cls, sel_registerName("setLtrpEnabled:"));
    Method sfir = class_getInstanceMethod(cls, sel_registerName("setRtcpPSFB_FIREnabled:"));
    if (!mt || !mx || !mf) return;

    typedef unsigned long long (*u64_get_fn)(id, SEL);
    typedef void (*u64_set_fn)(id, SEL, unsigned long long);
    typedef void (*bool_set_fn)(id, SEL, BOOL);

    unsigned long long tiles = ((u64_get_fn)method_getImplementation(mt))(cfg, sel_registerName("tilesPerFrame"));
    unsigned long long txMax = ((u64_get_fn)method_getImplementation(mx))(cfg, sel_registerName("txMaxBitrate"));
    unsigned long long fps   = ((u64_get_fn)method_getImplementation(mf))(cfg, sel_registerName("framerate"));
    unsigned long long width = mw ? ((u64_get_fn)method_getImplementation(mw))(cfg, sel_registerName("customWidth")) : 0;

    if (forcedSidecar || tiles >= 2 || (width >= 2000ULL && txMax >= 15000000ULL)) {
        BOOL nvOn = sidecar_nvenc_active() ? YES : NO;
        unsigned long long newMin  = (unsigned long long)get_env_ll("SIDECAR_MIN_KBPS", nvOn ? 2000 : 800, 100, 10000) * 1000ULL;
        unsigned long long newMax  = (unsigned long long)get_max_bps();
        unsigned long long newInit = (unsigned long long)get_env_ll("SIDECAR_INIT_KBPS", nvOn ? 8000 : 2500, 200, 20000) * 1000ULL;
        unsigned long long newFps  = (unsigned long long)get_target_fps();
        unsigned long long newKfi  = (unsigned long long)get_kfi();

        if (smt) ((u64_set_fn)method_getImplementation(smt))(cfg, sel_registerName("setTilesPerFrame:"), 1ULL);
        if (smn) ((u64_set_fn)method_getImplementation(smn))(cfg, sel_registerName("setTxMinBitrate:"), newMin);
        if (smx) ((u64_set_fn)method_getImplementation(smx))(cfg, sel_registerName("setTxMaxBitrate:"), newMax);
        if (srn) ((u64_set_fn)method_getImplementation(srn))(cfg, sel_registerName("setRxMinBitrate:"), newMin);
        if (srx) ((u64_set_fn)method_getImplementation(srx))(cfg, sel_registerName("setRxMaxBitrate:"), newMax);
        if (sf && fps > newFps) ((u64_set_fn)method_getImplementation(sf))(cfg, sel_registerName("setFramerate:"), newFps);
        if (sti) ((u64_set_fn)method_getImplementation(sti))(cfg, sel_registerName("setTxInitialBitrate:"), newInit);
        if (skf) ((u64_set_fn)method_getImplementation(skf))(cfg, sel_registerName("setKeyFrameInterval:"), newKfi);
        if (slt) ((bool_set_fn)method_getImplementation(slt))(cfg, sel_registerName("setLtrpEnabled:"), NO);
        if (sfir) ((bool_set_fn)method_getImplementation(sfir))(cfg, sel_registerName("setRtcpPSFB_FIREnabled:"), YES);
    }
}

static BOOL my_vc_applyClientDict(id self, SEL _cmd, id dict) {
    id useDict = dict;
    BOOL isSidecar = NO;
    if (dict && [dict isKindOfClass:[NSDictionary class]]) {
        NSDictionary *d = (NSDictionary *)dict;
        id tpf = d[@"vcMediaStreamTilesPerFrame"];
        id tmax = d[@"vcMediaStreamTXMaxBitrate"];
        id cw = d[@"vcMediaStreamCustomWidth"];
        BOOL multiTile = ([tpf isKindOfClass:[NSNumber class]] && [(NSNumber *)tpf intValue] >= 2);
        BOOL highRes   = ([cw isKindOfClass:[NSNumber class]] && [(NSNumber *)cw intValue] >= 2000);
        BOOL highRate  = ([tmax isKindOfClass:[NSNumber class]] && [(NSNumber *)tmax longLongValue] >= 15000000LL);
        if ((multiTile && (highRate || highRes)) || (highRes && highRate)) {
            isSidecar = YES;
            BOOL nvOn = sidecar_nvenc_active() ? YES : NO;
            unsigned long long newMin = (unsigned long long)get_env_ll("SIDECAR_MIN_KBPS", nvOn ? 2000 : 800, 100, 10000) * 1000ULL;
            unsigned long long newMax = (unsigned long long)get_max_bps();
            unsigned long long newFps = (unsigned long long)get_target_fps();
            unsigned long long newKfi = (unsigned long long)get_kfi();

            NSMutableDictionary *md = [d mutableCopy];
            md[@"vcMediaStreamTXMinBitrate"] = @(newMin);
            md[@"vcMediaStreamTXMaxBitrate"] = @(newMax);
            md[@"vcMediaStreamRXMinBitrate"] = @(newMin);
            md[@"vcMediaStreamRXMaxBitrate"] = @(newMax);
            md[@"vcMediaStreamFramerate"] = @(newFps);
            md[@"vcMediaStreamTilesPerFrame"] = @1;
            md[@"vcMediaStreamKeyFrameInterval"] = @(newKfi);
            md[@"vcMediaStreamIsltrpEnabled"] = @NO;
            md[@"vcMediaStreamRtcpPSFB_FIREnabled"] = @YES;

            id txv = d[@"vcMediaStreamTxCodecFeatureListString"];
            id rxv = d[@"vcMediaStreamRxCodecFeatureListString"];
            if ([txv isKindOfClass:[NSString class]]) {
                md[@"vcMediaStreamTxCodecFeatureListString"] = sidecar_strip_fls_tokens((NSString *)txv);
            }
            if ([rxv isKindOfClass:[NSString class]]) {
                md[@"vcMediaStreamRxCodecFeatureListString"] = sidecar_strip_fls_tokens((NSString *)rxv);
            }
            useDict = md;
        }
    }
    BOOL ok = g_orig_vc_applyClientDict ? g_orig_vc_applyClientDict(self, _cmd, useDict) : NO;
    if (ok) clamp_vc_config(self, isSidecar);
    return ok;
}

static BOOL my_vc_applyXpcDict(id self, SEL _cmd, void *xpcDict) {
    BOOL ok = g_orig_vc_applyXpcDict ? g_orig_vc_applyXpcDict(self, _cmd, xpcDict) : NO;
    if (ok) clamp_vc_config(self, NO);
    return ok;
}

static void init_avconferenced(void) {
    dlopen("/System/Library/PrivateFrameworks/AVConference.framework/AVConference", RTLD_LAZY);
    dlopen("/System/Library/Frameworks/VideoToolbox.framework/VideoToolbox", RTLD_LAZY);
    sidecar_nvenc_prewarm();

    inline_hook_install(dlsym(RTLD_DEFAULT, "VTCompressionSessionCreateWithOptions"),
                        (void *)my_VTCompressionSessionCreateWithOptions,
                        (void **)&g_orig_VTCompCreateOpts,
                        "VTCompressionSessionCreateWithOptions");
    inline_hook_install(dlsym(RTLD_DEFAULT, "VTCompressionSessionEncodeFrame"),
                        (void *)my_VTCompressionSessionEncodeFrame,
                        (void **)&g_orig_VTCompEncodeFrame,
                        "VTCompressionSessionEncodeFrame");
    inline_hook_install(dlsym(RTLD_DEFAULT, "VTSessionSetProperty"),
                        (void *)my_VTSessionSetProperty,
                        (void **)&g_orig_VTSessSetProp,
                        "VTSessionSetProperty");
    inline_hook_install(dlsym(RTLD_DEFAULT, "VTCompressionSessionSetProperty"),
                        (void *)my_VTCompressionSessionSetProperty,
                        (void **)&g_orig_VTCompSessSetProp,
                        "VTCompressionSessionSetProperty");
    inline_hook_install(dlsym(RTLD_DEFAULT, "VTSessionSetProperties"),
                        (void *)my_VTSessionSetProperties,
                        (void **)&g_orig_VTSessSetProps,
                        "VTSessionSetProperties");

    Class hs = objc_getClass("VCHardwareSettings");
    Class hm = objc_getClass("VCHardwareSettingsMac");
    if (hm) {
        const char *disable_sels[] = {
            "canDoHEVC", "canDoHiDefDecoding", "canDoHiDefEncoding",
            "supports1080pDecoding", "supports1080pEncoding",
            "supportsMultiway1080pStream", "supportHEVC"
        };
        for (size_t i = 0; i < sizeof(disable_sels) / sizeof(disable_sels[0]); i++) {
            patch_bool_prop(hm, NO, disable_sels[i]);
        }
        patch_bool_prop(hm, YES, "supportsHEVCDecoding");
    }
    if (hs) {
        patch_bool_prop(hs, YES, "supportsHEVCDecoding");
        patch_bool_prop(hs, NO, "supportHEVC");
    }

    Class vcCfg = objc_getClass("VCVideoStreamConfig");
    if (vcCfg) {
        Method m1 = class_getInstanceMethod(vcCfg, sel_registerName("applyVideoStreamClientDictionary:"));
        if (m1) g_orig_vc_applyClientDict = (BOOL (*)(id, SEL, id))method_setImplementation(m1, (IMP)my_vc_applyClientDict);
        Method m2 = class_getInstanceMethod(vcCfg, sel_registerName("applyVideoStreamXPCDictionary:"));
        if (m2) g_orig_vc_applyXpcDict = (BOOL (*)(id, SEL, void *))method_setImplementation(m2, (IMP)my_vc_applyXpcDict);
    }

    Class vcMS = objc_getClass("VCMediaStream");
    if (vcMS) {
        patch_or_add_method(vcMS, "isRTCPTimeoutEnabled", (IMP)ret_no, "B@:");
        patch_or_add_method(vcMS, "isRTPTimeoutEnabled", (IMP)ret_no, "B@:");
        patch_or_add_method(vcMS, "onRTCPTimeout", (IMP)ret_void_noop, "v@:");
        patch_or_add_method(vcMS, "onRTPTimeout", (IMP)ret_void_noop, "v@:");
    }
    os_log_info(patch_log(), "initialized avconferenced hooks");
}

__attribute__((constructor))
static void sidecar_patch_init(void) {
    const char *pn = getprogname();
    if (!pn) return;
    if (strcmp(pn, "SidecarDisplayAgent") == 0) {
        init_sidecar_display_agent();
    } else if (strcmp(pn, "SidecarRelay") == 0) {
        init_sidecar_relay();
    } else if (strcmp(pn, "avconferenced") == 0) {
        init_avconferenced();
    }
}
