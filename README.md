# hackintosh-sidecar-x264

Userspace `DYLD_INSERT_LIBRARIES` patch that enables **wireless Sidecar** on x86_64 Hackintosh systems without Intel Quick Sync / AppleGVA / `ftvc` hardware encoding (e.g., AMD/NVIDIA dGPU-only desktops & laptops).

Replaces Apple's non-functional/incompatible Sidecar encoder path with single-slice **`libx264`** (`veryfast` / `zerolatency` / High Profile / CABAC) and strips incompatible VideoProcessing feature tokens so iPadOS `AppleAVD` hardware-decodes frames cleanly without `-12909` (`SDATAEND`) errors.

---

## Why Wireless Sidecar Shows "Connecting..." or Black Screen Without AppleGVA

1. **Missing `ftvc` / AppleGVA Encoder & Multi-Tile Overhead**
   macOS Sidecar requests multi-tile `ftvc` encoding and large full-resolution keyframes (`>300 KB`), which fail or stall over AWDL without Intel Quick Sync / T2 hardware encoding.
2. **`VideoProcessing` Trailer Rewriter (`AppleAVD -12909` / `SDATAEND`)** *(Root Cause)*
   Disassembly of `VideoProcessing.framework` shows that when `EncoderUsage == 42` and the parsed `NegotiationDetails` feature flag byte (`+0x21`) is `1` (set by any of `EOD`, `POS`, `POSE`, `RR`, `HTS`, or `LTR`), VideoProcessing's encoder callback rewrites the trailing bytes of compressed slice NALs for `ftvc` EOD framing. On non-`ftvc` H.264 streams (`h264.sw` / `x264`), this truncates 1–4 real CABAC trailing bytes from every keyframe slice, causing iPadOS `AppleAVD` to reject every IDR frame (`err -12909`, `SDATAEND`).
3. **Multi-Slice GOP Fixup & VCL-Only Sync Samples**
   The receiver's AVConference RTP depacketizer assumes single-slice keyframes beginning directly at the VCL IDR NAL. Emitting single-slice x264 frames, omitting leading SEI/AUD NALs from samples, and explicitly marking `DependsOnOthers = False` / `NotSync = False` ensures `AddImgDescToBitstream` attaches SPS/PPS and every IDR decodes with zero errors.
4. **Non-Apple Wi-Fi Driver `llw0` Interface Flag**
   `SidecarRelay` sets stream flag bit `0x2` expecting an Apple `llw0` low-latency interface. Clearing this bit allows Sidecar UDP transport to negotiate over standard `awdl0`.

See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for the full technical breakdown.

---

## Prerequisites

- **x86_64 macOS** (tested on macOS 26.7.2 + iPadOS 27.3)
- **SIP disabled (`csrutil disable`) & AMFI library validation disabled** (`amfi_get_out_of_my_way=1` or equivalent) so `launchctl debug --environment DYLD_INSERT_LIBRARIES=...` can inject into system LaunchAgents (`avconferenced`, `SidecarDisplayAgent`, `SidecarRelay`)
- **Working `awdl0` + BLE** (Continuity/Handoff discovery)
- **Xcode Command Line Tools** (`xcrun clang`, `codesign`) and **`x264`** (`brew install x264 pkg-config`)

---

## Build & Test

```sh
brew install x264 pkg-config
make test
make
```

If `x264` is installed in a custom prefix:

```sh
X264_PREFIX=/path/to/x264 make test all
```

Build output: `build/sidecar_x264_patch.dylib` (ad-hoc signed `x86_64`).

---

## Install & Run

Install the dylib and the LaunchDaemon helper (`com.sidecar-x264.agent`):

```sh
./scripts/install.sh
```

Check logs in real time:

```sh
log stream --style compact --predicate 'subsystem == "com.sidecar-x264.patch"'
```

To uninstall and restore stock Sidecar daemons:

```sh
./scripts/uninstall.sh
```

---

## Environment Knobs

| Variable | Default | Description |
| --- | --- | --- |
| `SIDECAR_RESCALE` | `1` | Halve & 16-align capture resolution (>2000px wide) before encode so IDRs fit wireless jitter budgets (`0` = full resolution) |
| `SIDECAR_OPACK_SCALE` | `1` | Rewrite Sidecar `start` OPACK `scale` from `2` to `1` when `width`/`height` are present (`0` = keep original) |
| `SIDECAR_BITRATE_KBPS` | `2800` | Target `libx264` bitrate in kbps |
| `SIDECAR_MAX_BITRATE_KBPS` | `3200` | `libx264` VBV max bitrate in kbps |
| `SIDECAR_MAX_KBPS` | `4000` | AVConference session `txMaxBitrate` clamp in kbps |
| `SIDECAR_MIN_KBPS` | `800` | AVConference session `txMinBitrate` clamp in kbps |
| `SIDECAR_FPS` | `30` | Target framerate |
| `SIDECAR_KFI` | `300` | Keyframe interval (frames) |

---

## Known Limitations

- **Software encoding**: Uses CPU `libx264` at half-resolution (`(w/2)&~15 × (h/2)&~15`) by default (~15–28 fps depending on CPU load), not native AppleGVA hardware encoding.
- **No hardcoded dyld-cache offsets**: Unlike exploratory builds, this repository uses only Objective-C runtime swizzling and `dlsym`-resolved VideoToolbox symbols (`VTCompressionSession*` / `VTSessionSetProperty*`) with dynamic x86_64 prologue length decoding, avoiding hardcoded per-OS memory addresses.
- **Display arrangement**: Your choice of **Main Display**, **Extended Display**, **Mirror**, and **Show/Hide Sidebar** in System Settings is respected (the x264 encoder automatically reopens when capture dimensions change).

---

## License

GNU General Public License v2.0 or later ([LICENSE](LICENSE)), required by linkage against `libx264`.
