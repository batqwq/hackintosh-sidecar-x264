# Architecture & Root Cause Notes

This codebase contains zero hardcoded `dyld_shared_cache` addresses. Every hook resolves targets dynamically at runtime via Objective-C runtime introspection (`objc_getClass` / `class_getInstanceMethod` / `method_setImplementation`) or `dlsym` (`RTLD_DEFAULT` / `dlopen`).

## End-to-End Flow

```text
SidecarDisplayAgent                    SidecarRelay                      avconferenced
  │                                      │                                 │
  ├─ tilesPerFrame -> 1                  ├─ flags &= ~2 (drop llw0)        ├─ VCHardwareSettings flags
  ├─ ltrpEnabled -> NO                   └─ OPACK start scale 2->1         ├─ VCVideoStreamConfig clamp
  ├─ shouldApply16Aligned -> YES                                           ├─ VCMediaStream timeout noop
  └─ featureListString                                                     ├─ VTSessionSetProperty:
       strip HTS/LTR/EOD/POS/POSE/RR                                       │   strip FLS tokens
                                                                           │   drop EncoderUsage
                                                                           │   force CABAC + limits
                                                                           └─ VTCompressionSession*:
                                                                               1/2 vImage downscale
                                                                               -> single-slice x264
                                                                               -> async CMSampleBuffer
```

## Key Findings

### 1. Why `h264.sw` / `x264` Keyframes Failed with `-12909` (`SDATAEND`)

Inside `VideoProcessing.framework`, the compressed-frame callback inspects both:
1. Session `EncoderUsage == 0x2a` (42), and
2. A flag byte at `+0x21` of the object populated by the `NegotiationDetails` parser.

If any of `RVRA1`, `QS`, `CH`, `CH1`, `CR`, `FA`, `POS`, `AS`, `POSE`, `EOD`, `RR`, `QP`, `SW`, or `HTS` is enabled in `NegotiationDetails` (or in `featureListString` on `SidecarDisplayAgent`), `+0x21` becomes `1`, causing `VideoProcessing` to rewrite the tail of every compressed IDR slice assuming `ftvc` proprietary EOD framing. Stripping `HTS`, `LTR`, `EOD`, `POS`, `POSE`, and `RR` (leaving `MS:-1;LF:-1;CABAC;FLS`) disables this rewriter symmetrically on both Mac and iPad.

### 2. Single-Slice + VCL-Only Sync Samples

1. Single-slice x264 (`i_slice_count = 1`, `b_sliced_threads = 1`, `i_threads = 1`) avoids multi-slice FU-start counter pollution in AVConference's packetizer/GOB fixup while preserving zero-latency frame emission.
2. Stripping non-VCL NALUs (`SEI`/`AUD`/`SPS`/`PPS`) when building the sample `CMBlockBuffer` ensures sync samples start cleanly with the IDR slice NAL, while `CMVideoFormatDescriptionCreateFromH264ParameterSets` + `DependsOnOthers = False` lets AVConference prepend `ImgDesc` in-band.
3. Reopening the x264 context whenever incoming `CVPixelBuffer` dimensions change prevents cropping/black-bars when toggling the Sidecar sidebar (`3052x2384` ↔ `3180x2384`) or changing iPad orientation.

### 3. Safe Dynamic x86_64 Inline Hooking (`src/inline_hook.c`)

VideoToolbox C APIs are hooked via `dlsym(RTLD_DEFAULT, ...)` and a compact x86_64 instruction-length decoder (`x86_64_safe_prologue_len`) that measures `>= 12` bytes of relocatable prologue instructions (`endbr64`, `nop`, `push r64`, `mov`/`test`/`xor`/`sub`/`add`/`lea` without RIP-relative ModRM) and builds an RWX trampoline without embedding per-OS byte signatures or fixed memory offsets.

### 4. Optional Hardware NVENC Path (`src/nvenc_encoder.m`)

When `libnvencvt.dylib` is available (`org.nvenc.videoencoder.avc`), the patch unlocks full 2x Retina HiDPI (`scale=2`) and up to 60 fps (`~7–9 ms/frame` GPU encode) with three targeted fixes:

1. **Pre-warming Metal Outside VideoToolbox Stacks**: `libnvencvt.dylib` refuses to register encoders if loaded from inside `VTCompressionSessionCreate*` and gates Ampere GPUs behind `NVENCVT_AMPERE_ENC=1`. `init_avconferenced()` exports `NVENCVT_AMPERE_ENC=1` and asynchronously calls `MTLCreateSystemDefaultDevice()` on a GCD queue before any session starts, while deferring Sidecar's direct `avc1` probe (`-12908`) into the `'ftvc'` wrapper.
2. **Low-Latency Reference Configuration (`NVENCVT_REFS=1`, `NVENCVT_DPB_EXTRA=0`)**: Forces `num_ref_frames = 1` (`max_dec_frame_buffering = 1`) and `CABAC` so iPad `AppleAVD` decodes keyframes without continuous RTCP FIR requests.
3. **16-Byte Downward Alignment via IOSurface Pool**: Hardware H.264 NVENC requires widths divisible by 16 (`3180x2384` / `3052x2384` trigger `-12912` MMU faults), while rounding upward (`3184`) exceeds Sidecar's negotiated bounds and unaligned IOSurface submission triggers VideoToolbox's software scaler. Copying into a pooled IOSurface `CVPixelBuffer` aligned downward (`inW & ~15`, e.g., `3168x2384` / `3040x2384`) avoids both bottlenecks and automatically falls back to `libx264` on persistent errors.
