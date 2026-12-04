# Apple Watch Auto Unlock Support (`watch_unlock_bt_patch`)

This optional component enables **Apple Watch Auto Unlock** (and Watch approval prompts) on x86_64 Hackintosh systems running third-party Bluetooth/Wi-Fi drivers (such as MediaTek MT7922 via `MtkWirelessBT` / `MtkWirelessWifi`) without an Apple/Broadcom Wi-Fi card or T2/Apple Silicon Secure Enclave (`DCRT`).

Tested on **macOS 26.7.2 (x86_64) + watchOS 27.2 (`Watch7,4`)**.

---

## Why Stock Apple Watch Unlock Stalls

1. **BLE `LE_READY_WAIT_FOR_PHY` Deadlock in `bluetoothd`**
   On third-party Bluetooth controllers, `bluetoothd` initiates LE connections with legacy `HCI LE Create Connection (0x200D)` and enters `ReadRemoteUsedFeaturesCB`. When both sides report `2M` PHY and `EDL` (Extended Data Length) capability while `PHYReady` (`+0x99`) is `0`, `bluetoothd` transitions the link into state `4` (`LE_READY_WAIT_FOR_PHY`) waiting for an `LE PHY Update Complete` event that neither side triggers, while never issuing `HCI LE Set PHY (0x2030)` from `ReadRemoteUsedFeaturesCB`. As a result, `SFBLEConnection` never becomes `Connected` and no GATT/L2CAP CoC pipe data flows.

   `watch_unlock_bt_patch.dylib` dynamically scans `bluetoothd`'s `__TEXT,__text` section (no hardcoded OS offsets) for the unique `ReadRemoteUsedFeaturesCB` `EDL | 2M` guard and flips the conditional `je LinkReady` (`0x74`) to `jmp LinkReady` (`0xeb`), allowing the connection to complete `LinkReady` once encryption is enabled.

2. **Wi-Fi Secure Ranging (`NIRanging` / `RANGING_*`) Unsupported on Non-Apple Wi-Fi**
   `sharingd` (`SDAutoUnlockLockSession`) invokes `SDAutoUnlockWiFiManager` / `NISession` to perform 802.11az / FTM time-of-flight secure ranging via Apple Wi-Fi ioctls (`APPLE80211_IOC_RANGING_*`), which third-party drivers return as `kIOReturnUnsupported`.

   Disassembly of `sharingd` confirms two built-in `NSUserDefaults` gates in `com.apple.sharingd`:
   - `phoneAutoUnlockSkipRanging` (checked in `-[SDAutoUnlockLockSession startAWDL]` and `-[SDAutoUnlockLockSession peerInRange:]`) skips `SDAutoUnlockWiFiManager` and transitions directly to `handleRangingResults:nil errorCode:0` / `shouldUnlock = YES`.
   - `DisableRanging` (checked in `-[SDAutoUnlockLockSession handleRangingResults:errorCode:]`) sets `inRange = YES`.

   Meanwhile, `SDAutoUnlockKeySession` sets `isRangingInitiator = NO` (`peerFoundHandler`/`rangingStartedHandler`/`rangingCompletedHandler = nil`) and proceeds to `createAuthTokenIfReady` without performing ranging measurements.

3. **Missing T2/SEP `localAttestedLTK` (`_MAECopyDCRTMacOSWithError`)**
   Although `SDAKSGenerateLocalLTK(attested=1)` fails (`kIOReturnUnsupported`) on systems without a T2/Apple Silicon DCRT certificate, `SDAutoUnlockPairingLockSession` (`useAttestedProtocol` returning `NO`) and `SDAutoUnlockLockSession` (`aksAuthorizationSessionForDeviceID:... attestation:NO`) fall back cleanly to non-attested `localLTK` + AKS escrow/session keys.

---

## Security Tradeoffs (Read Before Enabling)

Skipping Wi-Fi secure ranging (`phoneAutoUnlockSkipRanging` + `DisableRanging`) **removes Apple's 2–3 m physical-distance ToF enforcement and BLE relay-attack protection**:

- **Still enforced**:
  - Watch wrist-detection & unlocked state (`Watch locked and off wrist` is still rejected)
  - Encrypted BLE link + encrypted `sharingd` session messages + full AppleKeyStore (`AKS`) pairing/session cryptography
  - Watch unlock haptic/notification with immediate "Lock" button (and Watch confirmation on approval prompts)
  - `sharingd` BLE scan RSSI threshold
- **Weakened**:
  - Without Wi-Fi 802.11az/FTM ToF ranging (`withinRange: false`, `distance: 0`), waking the Mac while wearing your unlocked Watch anywhere within Bluetooth range (even across walls / ~10 m away) or across a BLE relay can unlock the Mac.

Only enable this component if you understand and accept that tradeoff for your environment.

---

## Install & Verify

```sh
make test
make watch-unlock   # or `make` to build both Sidecar and Watch Unlock dylibs
./scripts/install-watch-unlock.sh
```

Watch logs in real time:

```sh
log stream --style compact --predicate 'subsystem == "com.sidecar-x264.watch-unlock" OR (process == "sharingd" AND category == "AutoUnlock")'
```

Uninstall and restore stock `bluetoothd` + `sharingd` defaults:

```sh
./scripts/uninstall-watch-unlock.sh
```
