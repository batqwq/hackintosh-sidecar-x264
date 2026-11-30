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
