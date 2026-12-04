# hackintosh-sidecar-x264

Userspace `DYLD_INSERT_LIBRARIES` patch that enables **wireless Sidecar** on x86_64 Hackintosh systems without Intel Quick Sync / AppleGVA / `ftvc` hardware encoding (e.g., AMD/NVIDIA dGPU-only desktops & laptops).

Automatically uses **hardware NVENC H.264 encoding (`org.nvenc.videoencoder.avc`, e.g., NullMoth NVIDIA driver) at native 2x Retina HiDPI and up to 60 fps** when `libnvencvt.dylib` is present, and falls back seamlessly to single-slice **`libx264`** software encoding on AMD/other systems or when `SIDECAR_NVENC=0`. Strips incompatible VideoProcessing feature tokens on both backends so iPadOS `AppleAVD` hardware-decodes frames cleanly without `-12909` (`SDATAEND`) errors.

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

Build outputs:
- `build/sidecar_x264_patch.dylib` (ad-hoc signed `x86_64`, wireless Sidecar)
- `build/watch_unlock_bt_patch.dylib` (ad-hoc signed `x86_64`, optional Apple Watch Auto Unlock BLE `LinkReady` fix)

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

## Optional: Apple Watch Auto Unlock (`watch_unlock_bt_patch`)

Also included is an optional userspace patch for **Apple Watch Auto Unlock** on x86_64 Hackintosh systems with third-party Bluetooth/Wi-Fi drivers (e.g., MediaTek MT7922 via `MtkWirelessBT` / `MtkWirelessWifi`) without an Apple Wi-Fi card or T2/SEP `DCRT` (tested on macOS 26.7.2 + watchOS 27.2).

- **`watch_unlock_bt_patch.dylib`**: Dynamically scans `bluetoothd` `__TEXT,__text` (no hardcoded OS offsets) to bypass the `ReadRemoteUsedFeaturesCB` `LE_READY_WAIT_FOR_PHY` stall (`0x74 -> 0xeb`) so `SFBLEConnection` / GATT / L2CAP CoC connects cleanly.
- **`sharingd` ranging-skip defaults** (`phoneAutoUnlockSkipRanging = YES`, `DisableRanging = YES`): Bypasses Apple `NIRanging` / 802.11az Wi-Fi ToF ranging when third-party Wi-Fi drivers return `kIOReturnUnsupported` for `RANGING_*` ioctls.

Install / uninstall separately from Sidecar:

```sh
make test
make watch-unlock   # builds only watch_unlock_bt_patch.dylib (does not require x264)
./scripts/install-watch-unlock.sh
./scripts/uninstall-watch-unlock.sh
```

See [docs/WATCH-UNLOCK.md](docs/WATCH-UNLOCK.md) for the full protocol breakdown and **important physical-proximity security tradeoffs** (wrist-unlock, BLE encryption, and AKS crypto remain active, but Wi-Fi 2–3 m distance enforcement and BLE relay protection are bypassed).

---

## Environment Knobs

| Variable | Default | Description |
| --- | --- | --- |
| `SIDECAR_NVENC` | auto (`1` if `libnvencvt.dylib` exists) | Enable hardware NVENC (`org.nvenc.videoencoder.avc`) with 2x HiDPI (`0` = force `libx264` software fallback) |
| `SIDECAR_RESCALE` | `0` (NVENC) / `1` (x264) | Halve & 16-align capture resolution (>2000px wide) before `x264` encode (`0` = full resolution) |
| `SIDECAR_OPACK_SCALE` | `0` (NVENC) / `1` (x264) | Rewrite Sidecar `start` OPACK `scale` from `2` to `1` (`0` = keep native 2x HiDPI) |
| `SIDECAR_BITRATE_KBPS` | `2800` | Target `libx264` bitrate in kbps (fallback mode) |
| `SIDECAR_MAX_BITRATE_KBPS` | `3200` | `libx264` VBV max bitrate in kbps (fallback mode) |
| `SIDECAR_MAX_KBPS` | `16000` (NVENC) / `4000` (x264) | AVConference session `txMaxBitrate` & NVENC rate limit in kbps |
| `SIDECAR_MIN_KBPS` | `2000` (NVENC) / `800` (x264) | AVConference session `txMinBitrate` in kbps |
| `SIDECAR_FPS` | `60` (NVENC) / `30` (x264) | Target framerate |
| `SIDECAR_KFI` | `300` | Keyframe interval (frames) |

---

## Known Limitations

- **Hardware NVENC requirements & crop**: Auto-detected NVENC mode relies on `org.nvenc.videoencoder.avc` (`libnvencvt.dylib`), sets `NVENCVT_REFS=1` / `NVENCVT_DPB_EXTRA=0` to keep `max_dec_frame_buffering=1`, and rounds non-16-aligned capture widths downward (`3180 -> 3168`, `3052 -> 3040`) to stay within GA10x NVENC alignment and negotiated stream bounds (cropping up to 12 physical pixels on the right edge).
- **Sidecar display scaling**: macOS Display Settings does not expose arbitrary HiDPI modes for Sidecar; logical resolution & scaling follow the iPad's **Display Zoom** setting in iPadOS (*Settings → Display & Brightness → Display Zoom*).
- **Software fallback (`libx264`)**: On AMD/non-NVENC systems (or `SIDECAR_NVENC=0`), encoding uses CPU `libx264` at half-resolution (`(w/2)&~15 × (h/2)&~15`) (~15–28 fps depending on CPU load).
- **No hardcoded dyld-cache offsets**: Unlike exploratory builds, this repository uses only Objective-C runtime swizzling and `dlsym`-resolved VideoToolbox symbols (`VTCompressionSession*` / `VTSessionSetProperty*`) with dynamic x86_64 prologue length decoding, avoiding hardcoded per-OS memory addresses.
- **Display arrangement**: Your choice of **Main Display**, **Extended Display**, **Mirror**, and **Show/Hide Sidebar** in System Settings is respected (both NVENC and x264 sessions automatically reopen when capture dimensions change).

---

## License

GNU General Public License v2.0 or later ([LICENSE](LICENSE)), required by linkage against `libx264`.
