# Stillframe — Phase 0: Investigation & Implementation Plan

Status: **awaiting approval**. No application code has been written.
Date: 2026-12-17. Build machine: Apple M5, macOS 27.0.1, Xcode 27.3 (macOS 27.3 / iOS 27.3 SDKs).

---

## 1. How the camera claims were verified

| Source | What it can prove |
|---|---|
| **SDK headers** (`AVCaptureDevice.h`, `AVCapturePhotoOutput.h` in the macOS 27.3 and iOS 27.3 SDKs) | Whether an API *exists* on a platform: its `API_AVAILABLE` / `API_UNAVAILABLE(macos)` markings. This is definitive. |
| **Apple WWDC22 session 10018**, "Bring Continuity Camera to your macOS app" | What Apple says Continuity Camera does: resolutions, requirements, behaviour. |
| **Real hardware** | Whether a feature works at runtime on a given iPhone (`isExposureModeSupported(.locked)` etc.). **No iPhone was attached during Phase 0, so none of this is verified yet.** M1 starts with a capability probe that logs every one of these values on your phone. |

---

## 2. Connection options investigated

### Option A — Continuity Camera (the iPhone as a native macOS camera)

The iPhone appears as an `AVCaptureDevice` on the Mac. It needs no companion app and works over USB or wirelessly.

**Verified from the headers (macOS SDK):**

- `AVCaptureDeviceTypeContinuityCamera`: macOS 14+. It needs the `NSCameraUseContinuityCameraDeviceType` Info.plist key.
- `AVCapturePhotoOutput.maxPhotoDimensions` / `supportedMaxPhotoDimensions`: macOS 13+. `photoQualityPrioritization`: macOS 13+.
- Mode-level controls exist on macOS: `focusMode`, `exposureMode` and `whiteBalanceMode`, each of which can be set to `.locked`. Each must be checked at runtime with `isXModeSupported:`.
- **Marked `API_UNAVAILABLE(macos)`:** `setExposureModeCustomWithDuration:ISO:`, `exposureDuration`, `ISO`, `minISO`/`maxISO`, `setFocusModeLockedWithLensPosition:`, `lensPosition`, `setWhiteBalanceModeLockedWithDeviceWhiteBalanceGains:`, the temperature/tint conversion functions, `setExposureTargetBias:`, all RAW and Apple ProRAW APIs, and bracketed capture.

**Apple-stated (WWDC22), not yet verified on hardware:**

- Photos up to **12 MP** (macOS 13+). Video formats go up to 1920×1440 (4:3) and 1080p, at 30 or 60 fps.
- Requirements: same Apple ID with two-factor authentication, and Bluetooth plus Wi-Fi on (or a USB connection). Works in all four phone orientations.
- When the camera disconnects, `userPreferredCamera` falls back to another camera, and `systemPreferredCamera` can be observed with KVO.
- Apple says nothing about manual exposure, focus or white-balance control for Continuity Camera.

**Conclusion:** Continuity Camera can **never** set ISO, shutter speed, focus distance or white-balance values on macOS, because those APIs don't exist on the platform. At best it can freeze whatever the auto-exposure chose (`.locked`), if the device supports that at runtime. It also caps photos at 12 MP, so a 48 MP iPhone 14 Pro or later can't use its full sensor. It does not meet the manual-control requirement.

### Option B — USB tethering via ImageCaptureCore / PTP

The iPhone appears to ImageCaptureCore only as a storage device for importing photos. It doesn't support tethered "take picture" or live view. **Rejected.**

### Option C — Dedicated iOS companion app ("Stillframe Camera") ✅ recommended

This is a small iPhone app that runs the camera with the full iOS AVFoundation API and talks to the Mac over a link.

**Verified from the headers (iOS SDK):**

- Custom exposure: `setExposureModeCustomWithDuration:ISO:`, with `min/maxExposureDuration` and `min/maxISO` from the active format.
- Focus lock at an exact lens position: `setFocusModeLockedWithLensPosition:`, gated by `isLockingFocusWithCustomLensPositionSupported`.
- White balance locked to exact gains: `setWhiteBalanceModeLockedWithDeviceWhiteBalanceGains:`, plus temperature/tint conversion.
- Exposure bias, `maxPhotoDimensions` (full native resolution, including 48 MP where the sensor has it), HEIC/HEVC photo codec, and Apple ProRAW (`isAppleProRAWSupported`, only on Pro models from the iPhone 12 Pro onward).
- Networking: Network.framework `nw_parameters_set_include_peer_to_peer` is present (peer-to-peer Wi-Fi, which needs no shared router). VideoToolbox `VTCompressionSession` is present for low-latency preview encoding.
- iOS 27 supports the iPhone 11 and newer (Apple, WWDC 2026), so the whole required device range can run the app.

**Transport — two paths behind one protocol:**

1. **USB (primary, when cabled):** this goes through `usbmuxd`, the same channel Xcode and Finder use. The socket exists on this Mac (`/var/run/usbmuxd`). The protocol is *undocumented* but stable and widely used. We implement it ourselves in about 300 lines, with no third-party dependency. Benefits: lowest latency, no dependence on Wi-Fi, and the phone charges throughout a long shoot.
2. **Network.framework over Wi-Fi or peer-to-peer, with Bonjour discovery (fallback, documented API):** used automatically if USB isn't available, or if Apple ever changes usbmuxd.

**Trade-offs, stated plainly:**

- The iOS app must stay in the foreground. iOS interrupts camera sessions in the background. The app keeps the screen awake and dims it itself.
- To install your own build on the phone, you need an Apple ID in Xcode. With a **free** account the app expires after **7 days** and must be reinstalled. A paid Developer Program membership ($99/yr) removes that.
- The phone needs Developer Mode turned on.

### Option D — Mock camera ✅ (required, built first)

This is a `CameraSource` that reads a folder of images in sequence. It can also synthesise a moving test pattern. It reports fake capabilities, so the UI, storage, playback and export can all be built and tested without the phone. It can also inject failures (disconnects, slow captures) to test reconnection.

### Decision

**Companion app over USB, with Wi-Fi as fallback, is the main path. Continuity Camera is supported as a secondary "quick start" source, with whatever locks it supports at runtime. The mock source is for development.** All three sit behind one `CameraSource` protocol, and the UI greys out controls a source doesn't support.

---

## 3. Requirement-by-requirement report

| Requirement | Companion app (USB / Wi-Fi) | Continuity Camera | Workaround / note |
|---|---|---|---|
| Responsive live preview | Supported in the API. Planned as a 1080p H.264/HEVC real-time stream over USB, targeting under 100 ms. **To be measured in M1.** | Supported (native preview layer) | — |
| Full-resolution stills | ✅ Verified in the API: `maxPhotoDimensions` up to the sensor maximum (12 MP on iPhone 11–13, 48 MP on 14 Pro and later) | ⚠️ Up to 12 MP (Apple-stated). Not native on 48 MP phones. | The still is captured separately from the preview, at full resolution, then transferred as a file. |
| Manual exposure (ISO and shutter) | ✅ Verified in the API | ❌ Not available on macOS (header) | Use the companion app. |
| Manual focus | ✅ Verified (lens position 0–1) | ❌ No lens position. ⚠️ `.locked` mode possible at runtime. | Use the companion app. Continuity offers "lock current focus" if supported. |
| White balance | ✅ Verified (gains, temperature/tint) | ❌ No values. ⚠️ `.locked` mode possible at runtime. | As above. |
| Per-property locks | ✅ Each property can be held independently | ⚠️ Lock or auto only, if supported | — |
| No flicker between frames | ✅ Achievable with everything locked (see §4) | ⚠️ Smart processing may still vary | See §4. |
| Connection and reconnection | Planned: heartbeat, auto-reconnect, and a capture queue that is never lost (see §4) | KVO on device connection notifications | Status chip in the UI. Captures are never "half-taken". |
| RAW / ProRAW | ✅ iPhone 12 Pro and later Pro models only | ❌ Not available on macOS | Optional per-project setting (see §6). |

Every "✅ in the API" item still needs runtime confirmation on your phone in M1. The probe writes a capability report to the project folder.

---

## 4. Consistency and reliability design (companion app)

**Anti-flicker capture profile.** This is applied once the user locks the camera, and it is stored in the project so the next session can restore it:

- Use **one physical lens** only (`builtInWideAngleCamera`), never a virtual multi-camera device. This stops the phone switching lenses.
- Fix exposure with custom duration and ISO. Offer shutter presets that are multiples of the mains frequency (1/50 or 1/100 s on 50 Hz, 1/60 or 1/120 s on 60 Hz) to avoid banding from LED and fluorescent lights.
- Fix focus with a locked lens position, and fix white balance with locked gains.
- Turn off adaptive processing that varies between shots: `photoQualityPrioritization = .speed`, which avoids multi-frame fusion with its different tone per shot. Also turn off video HDR and auto-HDR, and turn off global tone mapping where the device offers it. The exact set is confirmed per device in M1.
- Disable geometric distortion correction, so the framing is identical frame to frame.

**Capture transaction:**

1. The Mac sends a capture request with an ID.
2. The phone captures at full resolution and keeps the file until it is acknowledged.
3. The phone streams the file to the Mac with a SHA-256 checksum.
4. The Mac writes it to a temp file, checks it, then renames it atomically into the take. Only then does the UI show the frame.
5. The Mac acknowledges, and the phone deletes its copy.

If the link drops mid-transfer, the phone resends on reconnect, so no capture is lost or duplicated.

**Link health:** heartbeats every 500 ms. The UI states are: *Connected (USB)*, *Connected (Wi-Fi)*, *Reconnecting…*, *Disconnected*, *Mock*. The capture key is disabled, with a clear message, while the link is down.

**Thermal and battery:** the phone reports its thermal state and battery level, and the Mac shows a warning when either is low or hot.

---

## 5. Architecture

**Xcode project with local Swift packages.** No third-party dependencies.

```
Stillframe.xcodeproj
├─ App-macOS/            SwiftUI app shell, windows, menus, commands, keyboard handling
├─ App-iOS/              "Stillframe Camera" companion app
└─ Packages/
   ├─ StillframeCore     Models (Project/Scene/Take/Frame, stable UUIDs), command pattern + UndoManager integration
   ├─ CameraKit          CameraSource protocol, CameraCapabilities, MockCameraSource, ContinuitySource, CompanionSource
   ├─ LinkProtocol       Shared Mac/iOS wire protocol: framing, message types, file transfer, checksums (used by both apps)
   ├─ LinkTransport      usbmuxd client (macOS), Network.framework listener/browser (both)
   ├─ ProjectStore       Folder layout, JSON metadata, atomic writes, journal, reconciliation, Trash, history
   ├─ FrameCache         ImageIO thumbnail + display-size decoding, LRU memory cache, prefetching
   ├─ Playback           Display-link clock, frame scheduling, loop/return-to-start behaviour
   ├─ Compositing        Onion skin and live/reference blending (Core Image on a Metal-backed view)
   └─ Export             Image sequences (ImageIO), video (AVAssetWriter: ProRes 422 HQ / HEVC / H.264)
```

- **UI:** SwiftUI for the panels, inspector, explorer and menus. AppKit, wrapped in SwiftUI, where performance or precision matters: the camera canvas (a layer-backed Metal view), the frame strip (an `NSCollectionView`, for smooth scrolling and zooming over thousands of thumbnails), and key handling.
- **Keyboard:** handled through the menu and command system (`.commands`), so every shortcut shows in the menu bar, and standard macOS shortcuts (⌘W, ⌘Q, ⌘Z, ⌘⇧Z, ⌘C/⌘V, ⌘,) keep their system meanings. Proposed defaults: **←/→** step frames, **Home/End** jump to first frame or live, **Space** play/pause from the selection, **Return** capture, **⌥Return** retake the selected frame, **0** (or **L**) return to live. Arrow keys and Space are ignored while a text field (such as a rename) has focus.
- **Undo/redo:** every frame and scene operation is a reversible command registered with the window's `UndoManager`. Undoing a delete restores the file from the Trash (`FileManager.trashItem` returns the file's location in the Trash). If the Trash has since been emptied, the undo reports that clearly instead of failing silently.

---

## 6. Storage decisions

### Still format: **HEIC (default)**, with optional ProRAW (DNG) on supported phones

| | HEIC | JPEG | ProRAW (DNG) |
|---|---|---|---|
| Quality | 8-bit, or 10-bit where supported. Better than JPEG at equal size. | 8-bit, more artefacts at equal size | Highest: 12-bit linear, full latitude |
| Size per 12 MP frame (typical) | ~2–4 MB | ~4–8 MB | ~25 MB (12 MP) / ~75 MB (48 MP) |
| 1 min at 12 fps (720 frames) | ~2–3 GB | ~3–6 GB | ~18–54 GB |
| Mac decoding and export | Native in ImageIO, Core Image and AVFoundation (hardware decode) | Native | Native, but slower (RAW pipeline) |
| On iPhone 11 | ✅ | ✅ | ❌ (Pro models from the 12 Pro only) |

Sizes are typical figures, to be measured in M1.

HEIC gives the best quality per byte. It also decodes with hardware help on Apple silicon, which matters for smooth playback, and it works on every supported phone. ProRAW is offered as a per-project "archive quality" switch on capable phones. The app then still generates a HEIC proxy for the strip and playback. Exports convert to PNG, TIFF or JPEG when needed.

### Metadata: **JSON**, not SQLite

- **The files on disk are the source of truth.** Metadata is a thin, rebuildable index. JSON keeps it human-readable, editable and friendly to git or backups.
- Metadata is split **one file per level** (`project.json`, `scene.json`, `take.json`). A corrupted or conflicting file affects only its own take, and the take can be rebuilt from its folder.
- Writes are atomic: write a temp file, `fsync`, then rename. Previous versions are kept as rolling backups.
- The data is small (thousands of frames per take at most), with no queries or concurrency that would justify SQLite. SQLite would also make "the disk wins" reconciliation harder to reason about.

### Folder layout

```
MyFilm/
  project.json                     project settings, camera profile, export presets
  Scenes/
    Opening/
      scene.json                   stable ID, display name, take order
      takes/
        take_01/
          take.json                fps, onion settings, frame notes
          frame_0001.heic
          frame_0002.heic
          .history/
            frame_0002__2026-12-17T14-03-22.heic    previous version kept by a retake
        take_02/
  .stillframe/
    journal/                       pending multi-step operations (crash recovery)
    backups/                       rolling metadata snapshots
    cache/                         thumbnails (disposable; rebuilt if missing)
    camera-capabilities.json       M1 probe report
```

**Frame operations:**

- **Order = filename number.** Inserting or deleting in the middle renumbers the files that follow. This uses a **journaled two-phase rename**: record the plan in the journal, rename the affected files to temporary names, rename them to their final names, then clear the journal. A crash at any point is completed or rolled back on the next open.
- **Retake:** the old file moves to `.history/` with a timestamp, and the new capture takes its exact filename.
- **Duplicate:** an independent copy (APFS clone, so it is instant and costs no space until edited, but it is a separate file).
- **Delete:** moved to the macOS Trash.
- **Reconciliation on open:** scan each take folder and compare it with `take.json`. If they differ, rebuild from disk and show a report: files that appeared, entries with no file, numbering gaps.
- **Autosave:** every mutation persists immediately, with no "Save" step. Captures are on disk before they appear in the UI.
- **Backup:** rolling metadata snapshots, plus an optional "mirror captures to a second folder or drive" setting (M4).
- **New takes** are new folders. Existing takes are never touched.

### Minimum macOS: **14 (Sonoma)**, as requested, and justified

macOS 14 brings `AVCaptureDeviceTypeContinuityCamera`, `@Observable` (the Observation framework), `NSView.displayLink` for frame-accurate playback, and modern SwiftUI inspector and panel APIs. Nothing we need requires 15 or later.

**Caveat:** this Mac runs macOS 27, so testing will happen on 27 only unless you have a 14 machine. I'll avoid APIs newer than 14, and the compiler enforces that through the deployment target.

### Companion app minimum: **iOS 17**

This covers every iPhone 11 and later, even ones not updated to 26 or 27. It also brings zero-shutter-lag and responsive-capture APIs. Newer-only features are gated with `#available`.

---

## 7. Milestones (Phase 1)

Each milestone ends with automated tests where they make sense, plus a hands-on check in the running app. I stop for your review between milestones if you want, or proceed if not.

| # | Scope | Done when |
|---|---|---|
| **M1** | Xcode project, package skeleton, `CameraSource` protocol. Mock source. Companion app with USB and Wi-Fi link, live preview and one full-resolution capture saved to disk. Capability probe report for your phone. Continuity source (basic). | On your iPhone: live preview on the Mac, a capture lands as a full-resolution HEIC with its pixel dimensions confirmed, and the capability report is written. The mock path works with no phone. |
| **M2** | ProjectStore (single take), frame files, atomic writes, frame strip (thumbnails, numbers, selection, zoom, live slot at the end). Select, duplicate, delete (Trash), retake (history). Undo/redo. | Unit tests for renumbering (including injected crashes), Trash and undo. Manual: 500+ frames scroll smoothly. |
| **M3** | FrameCache, playback (space, from selection, fps, loop, return to start), onion skin (opacity, frame count), the three canvas modes clearly distinguished. | Playback at 24 fps over 500 frames with no dropped frames (measured). Onion skinning works live and on a selected frame. |
| **M4** | Scenes and takes explorer (create, rename, duplicate, delete), full folder layout, journal and crash recovery, reconciliation report, backups. | Tests: kill the app mid-operation and reopen cleanly. Hand-edit the folder and get a correct discrepancy report. |
| **M5** | Properties panel: fps, camera ISO/shutter/focus/WB/exposure bias with per-property locks (greyed out where a source doesn't support them), onion and playback settings. Camera profile saved and restored per project. | Locked settings survive a reconnect and an app restart. 50 captures under fixed light show no measurable brightness variance (luminance check). |
| **M6** | Export: single frames, numbered sequences (PNG/TIFF/JPEG/HEIC), quick preview video, final video (ProRes 422 HQ / HEVC / H.264, chosen fps and resolution). | Exported files verified for frame count, fps and dimensions with `AVAsset` inspection in tests. |
| **M7** | Visual polish and usability pass: typography, spacing, colour, empty and error states, onboarding for phone pairing, accessibility labels, performance profiling. | Full shoot-to-export walkthrough with no rough edges. Instruments pass. |

---

## 8. What I need from you

1. **Accept the Xcode licence.** It isn't accepted yet, which blocks every build. This needs your password, so please run it yourself: `sudo xcodebuild -license accept`
2. **GitHub:** the `gh` CLI isn't installed here. Either approve me running `brew install gh`, or install it yourself. Then run `gh auth login` yourself (it's interactive and asks for your credentials). Also tell me the **repo name and visibility** (private recommended), and I'll create it and push.
3. **Your iPhone model**, so I know whether 48 MP and ProRAW apply.
4. **Apple developer account:** free (7-day app expiry) or paid. Add it in Xcode → Settings → Accounts.
5. When we reach M1: connect the iPhone by USB, trust the Mac, and turn on Developer Mode (Settings → Privacy & Security → Developer Mode).
6. **Approve this plan,** or tell me what to change. Specific points to confirm: the companion app as the primary camera path, HEIC as default, JSON metadata, and the proposed shortcuts (Return to capture, ⌥Return to retake).

---

## 9. Decisions confirmed (2026-12-17)

- **Still format:** HEIC by default. Capture format is a per-project setting behind a `StillFormat` enum (HEIC now; JPEG and ProRAW/DNG can be added later without changing storage or the UI).
- **Camera sources:** both Continuity Camera and the companion app ship as first-class sources, plus the mock source.
- **Test devices:** iPhone 11 (12 MP, no ProRAW) and iPhone 15 Pro (48 MP, ProRAW capable).
- **Apple account:** free. The companion app must be reinstalled from Xcode every 7 days; the Mac app is unaffected.
- **Repository:** this folder, `StillFrame`, to be pushed to GitHub.

## 10. Verified on hardware (2026-12-17)

- **Continuity Camera, iPhone 11, macOS 27.0.1:** 8 formats, all 420v, the largest 1920×1440 at up to 60 fps. On **every** format `supportedMaxPhotoDimensions` equals the video size, so stills top out at **1920×1440 (2.8 MP)**. Apple's WWDC22 "up to 12 MP" does not hold on this configuration. Codecs: JPEG and HEVC. `maxPhotoQualityPrioritization`: quality.
  → Continuity Camera stays supported as a quick-start and preview source, labelled with its real still size. **Full-resolution capture requires the Stillframe Camera companion app.**
