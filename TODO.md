# TODO

Work from the top. Tick items in the same commit that finishes them. Milestone exit criteria live in
[MILESTONES.md](MILESTONES.md).

## Next up
- [x] Released v0.1.14 with the M10 vcam pacing fix (v0.1.13 was tagged before it)
- [x] Installed the v0.1.14 MSI on the desktop (2026-10-16)
- [ ] M11 wireless: Linux verified with the real iPhone (pair over USB, Avahi discovery, unplug → Wi-Fi in 9 ms, 1080p60 at 20 Mbps, perf.md). Left: replug → USB, Forget, Wireless off, glass-to-glass vs USB, the Windows host with the phone; then commit `M11: wireless transport`
- [ ] The Streamlabs latency spot check with the real iPhone (perf.md, same method as 2026-10-13)
- [ ] M9 Linux host: `sudo apt install ./linux/build/rel/Tethercam-*.deb`, log out/in, check the service + tray autostart; then a real iPhone on Linux (Q7 pairing, Firefox/Chromium/OBS/Zoom rows in compat.md)
- [x] Synchronized quality menus on iPhone, Windows preview and tray: Auto, 1080p30/60, 4K30/60; capture overrides, persistence and capability fallback
- [ ] Build the updated iPhone app on macOS/CI and validate quality switching on the iPhone 15 Pro Max front camera; local Swift protocol checks pass, UIKit/AVFoundation build pending
- [x] App installed via the AltStore source; permission prompt, preview, auto-rotation, Camera-app UI verified (0.1.4)
- [x] Real-device streaming through the virtual camera; lens memory across replug
- [ ] Direct Teams, Zoom and OBS checks; complete the format matrix in `docs/compat.md` (Camera, Edge and Streamlabs spot checks recorded)
- [ ] Retest 4K60 with iPhone app 0.1.9 or newer, then record 30-minute thermals and 4K30 latency in `docs/perf.md`
- [ ] Rerun the 1-hour soak: the first attempt ran 26 min (12 min live, clean) before the setup changed (see `docs/perf.md`). PC sleep/resume and two independent camera clients remain unverified
- [x] Camera registered machine-wide; Frame Server path verified (2026-10-13)
- [x] iPhone visible over USB (`type=USB`, product 0x12a8) after Trust; usbmuxd Connect reaches the phone
- [x] GitHub repo public, CI green (Windows + iOS)

## M11: Wireless (Wi-Fi) transport
Plan: TECH_SPEC §14, PROTOCOL § Wireless transport. One or two items per session, in order.
- [x] Docs and scope change (PRODUCT, TECH_SPEC, PROTOCOL, MILESTONES)
- [x] Vendor Monocypher 4.0.2 in `third_party/monocypher/` (license in CONTRIBUTING); `Link`/`PlainLink` in `common/`, both engines' `RunSession` + `live_link_` on `Link`
- [x] Noise NNpsk0 (`common/noise`) + record layer + `SecureLink`; cacophony vector, fuzz tests; fakephone Wi-Fi port (`--wifi-port`, `--wireless-off`, `--advertise`); agent `--wifi host[:port]` (tcprobe `--wifi` not done)
- [x] `WifiPair` (0x40) / `WifiPaired` (0x41) in the C++/Swift codecs + golden vectors in `v1.txt`; host sends it in every USB session; pairing store (Windows DPAPI, Linux 0600, `--pairing-file`); fakephone answers it
- [x] Discovery: `windows/agent/discovery.cpp` (DnsServiceBrowse, verified with fakephone), `linux/agent/discovery.cpp` (Avahi, optional; .deb recommends avahi-daemon; unverified); reported/manual address; USB preference + 2 s usbmux check during Wi-Fi sessions (unverified without a phone)
- [x] Tray/GTK Wireless submenu: paired phone, editable address (Win32 in-memory dialog / GTK dialog), Forget; Status API `transport`; Auto quality caps at 1080p over Wi-Fi
- [ ] iOS (Mac/CI): Monocypher via bridging header in `project.yml`, `Net/Noise.swift` + `Net/WifiChannel.swift` (checked with swiftc on Windows: cacophony vector, records, refusals), `Net/WifiPairings.swift` (Keychain), Wi-Fi listener + Bonjour in `Server.swift`, `WifiPair` in `Session` (USB only), Wireless sheet, Info.plist keys, `NoiseTests.swift`. Written; needs the CI build
- [ ] Device: pair over USB, unplug, stream over Wi-Fi, USB handover, latency/frame loss (perf.md); then user docs, commit `M11: wireless transport`

## M10: Under-load performance + GPU path
- [x] vcam: FrameReady wait + 2 ms late-frame grace, capture-clock sample times, discontinuity edges, single-copy fill
- [x] vcam: interval-window pacing (deliver on arrival, repeat only at the interval's end) replaces the free-running timer + grace (R10)
- [x] Shared memory: global frame sequence + `PeekLatest` (fresh vs repeat, exactly)
- [x] Agent: MMCSS media thread, host-clock (QPC) PTS, GPU scale via `Nv12Scaler` (`DecodedFrame` surfaces, CPU fallback)
- [x] Linux: 750 ms hold-the-frame stall policy, non-blocking v4l2 writes, SSE2 YUYV pack, two-thread resample, priority attempts
- [x] Windows build + tests + MSI green in CI (MSVC Debug/Release; v0.1.12)
- [x] Windows load harness script: `windows\scripts\load-test.ps1` (fakephone → agent → Frame Server `vcamcheck read`, idle + load phases, one command)
- [x] Run it in the Windows boot: ≤ 10 % frame loss at load24 (0–0.2 %, perf.md)
- [ ] Streamlabs latency spot check with the real iPhone after the pacing change
- [ ] `vcamcheck` sample-time check on Windows (the plan's `--check-pts`, deferred)

## M9: Linux host
- [x] Move `windows/common` → `common/`; POSIX paths in `net`/`log`/`usbmux`; Linux CI job runs the unit tests (shm stays Windows-only)
- [x] Q6 answered (`/proc` opener scan); Q7 needs a real iPhone
- [x] `linux/agent`: usbmux over Unix socket, session loop mirroring Windows (status types/JSON/server shared)
- [x] FFmpeg decoder (VA-API + software) and NV12/YUYV writer to v4l2loopback; black frames while idle
- [x] Status API server on 4790 (moved to `common/`, contract test)
- [x] SNI tray + systemd user unit, single-instance lock
- [x] `.deb`/`.rpm` (CPack) per distro target with `v4l2loopback-dkms`/`usbmuxd` deps and modprobe config; release assets
- [x] USER_GUIDE/DEVELOPMENT/README Linux sections
- [ ] Compat matrix rows for Linux apps (device)
- [ ] Later: one engine shared by both hosts (today `linux/agent/engine.cpp` mirrors the Windows one)

## M1: Risk spikes
- [x] usbmuxd client (`common/usbmux`) + `tcprobe list` against Apple Devices 1.1540
- [x] `tcprobe echo` (Windows side of the echo spike)
- [x] USB transport verified with real-device `tcprobe stream`; separate echo spike superseded (M1)
- [x] Media source DLL (WRL) with placeholder and live frames; verified in-process
- [x] Register/remove via `MFCreateVirtualCamera` (`tethercam-agent --install/--uninstall/--session-camera`)
- [x] Frame Server loads the DLL; the Windows Camera app shows live iPhone video (2026-10-13)
- [x] Shared memory + events with SDDL (fixed: GX for SYNCHRONIZE)

## M2: Stream
- [x] Golden protocol vectors in `docs/protocol-vectors/v1.txt`
- [x] C++ protocol codec + tests (incl. fuzz)
- [x] C++ minimal plist + usbmux client + tests
- [x] Swift protocol codec + tests on the same vectors (macOS CI)
- [x] iOS `CameraController`: lens discovery, caps, format selection, rotation/mirror
- [x] iOS `H264Encoder`: VideoToolbox low-latency, forced IDR, Annex-B, SPS/PPS
- [x] iOS `Session`: state machine, heartbeat, status, backpressure, thermal policy, background pause
- [x] iOS UI: preview, status pill, lens menu, hide-preview toggle, idle timer off
- [x] `tcprobe stream` (usbmuxd or `--tcp`, stats, `--dump`, `--decode`, `--snapshot`)
- [x] `fakephone`: device simulator with live H.264 test pattern, two fake cameras

## M3: Decode + preview
- [x] Agent session loop (Hello, Caps, SetCamera/SetFormat/Start, reconnect)
- [x] MF H.264 decoder with D3D11 hardware path + software fallback, low-latency mode
- [x] Decode errors → flush + RequestKeyframe
- [x] 1080p30 latency measurement with a real iPhone: mean ~101 ms, range 89–112 ms (`docs/perf.md`); 4K30 pending

## M4: Webcam MVP
- [x] `windows/vcam`: Activator / MediaSource / MediaStream, pacing, allocator support
- [x] Shared-memory layout v1 with seqlock + tests
- [x] Agent shm writer; vcam reader with staleness → placeholder
- [x] Placeholder rendering (GDI → NV12), text per agent status
- [x] Demand-driven Start/Stop via the control block
- [x] Tray icon + menu (status, lens, mirror, rotate, logs, quit)
- [ ] Camera app / Teams / Zoom (admin, device) → fill `docs/compat.md`

## M5: Full resolution
- [x] 10 advertised media types; format chooser (exact / covering / largest)
- [x] CPU scaling + letterbox (GPU path landed in M10)
- [x] Bitrate table shared by C++ and Swift
- [x] Lens, mirror, rotation from the tray via `SetCamera` / `SetOptions`
- [x] iOS thermal policy (serious: half bitrate, ≤30 fps; critical: stop)
- [ ] 4K30/4K60 on a device; Lightning vs USB-C numbers

## M6: Robustness
- [x] Agent restart recovery; 3-minute soak with flat memory
- [x] Polling hot-plug (1 s); reconnect on 3 s silence
- [ ] Device: unplug/replug, lock/unlock, background/foreground timings
- [ ] PC sleep/resume
- [ ] Two consumers at once (admin)
- [ ] 1-hour soak with the iPhone

## M7: Release v0.1
- [x] WiX 5 MSI (`windows/installer`), built locally; CI job builds it
- [x] User guide, streaming/app guide, developer guide and README navigation; design and status API aligned with source
- [x] Install/uninstall/reinstall test (fixed: launch condition used msiexec's Windows 8.1 compat version)
- [ ] Code signing decision (unsigned MSI triggers SmartScreen)
- [ ] iOS distribution decision (Q5: TestFlight needs a paid account)
- [x] Release workflow with checksums (MSI + unsigned IPA); pre-release tag v0.1.0-alpha.1

## Session log
- 2026-12-24: Released 0.3.0 from `rework/4k-hevc`. Verified by the user on iPhone 13 Pro + RTX 3060 laptop: 4K60 over HEVC (~70 Mbps) stable without noticeable delay, OBS at 4K. Minimize now goes to the tray. Open: 30-minute thermal run, PCs without an HEVC decoder.
- 2026-12-24: Branch `rework/4k-hevc` (not merged): 4K over HEVC (needs "HEVC Video Extensions" on Windows, else H.264), app renamed "Tethercam HEVC", branch builds versioned 0.2.<run>. H.264 4K60 had stopped at about 50 fps. Not yet tested on a device.
- 2026-12-23: 4K work on branch `rework/4k-flow-control` (not merged): FrameAck pacing, GPU scaling fixed, SPS rewrite (decoder delay 5 frames to 0), 4K encoder pipelining above 30 fps and phone-side timing in the PC log. iPhone 13 Pro: 4K30 29-30 fps; 4K60 40-53 fps before the pipelining change, which is not yet measured (perf.md).
- 2026-11-02: Docs refresh. README, USER_GUIDE FAQ and MILESTONES (M9/M11 rows, discovery + iOS criteria) now say Wi-Fi is verified with the real iPhone on Linux, not yet on Windows; README notes mirror/quality memory. Portfolio `project.json` now covers Linux and Wi-Fi (tagline, summary, platforms, stack, highlights). Windows Wi-Fi smoke test in CI (`windows/scripts/wifi-smoke.ps1`, branch `ci/wifi-smoke`): on the runner fakephone pairs over `--tcp`, a fresh agent finds it by Bonjour and connects encrypted (`transport: wifi`) and frames reach the camera; Wi-Fi first ran at 1.0 new fps vs 30.0 over the plain link on the same runner: the 2 s USB-takeover `ListDevices` ran on the session thread, and a refused loopback connect on Windows takes the whole 2 s timeout (R13). Fixed with `usbmux::UsbWatch` (own thread, both engines, 2 unit tests); CI now 30.0 vs 30.0 new fps, 62 Windows / 54 Linux tests pass.
- 2026-10-19 (4): The iPhone app builds on Linux with xtool (`Package.swift`, `xtool.yml`, `ios/xtool/Info.plist`; Monocypher as a SwiftPM C target, `canImport` in Noise.swift), installed on the iPhone with `xtool dev run`. Mirror is now remembered and shared: the phone saves mirror and Hide preview, announces mirror after `Hello` and on toggle (`SetOptions` device → host); both hosts adopt it unless their own change is pending (`MirrorPending`) and send options only after `Caps`. Linux 52 tests pass; Windows changes need CI; not yet checked on the phone.
- 2026-10-19 (3): M11 on Linux with the real iPhone (app 0.1.15 via xtool). Linux builds and passes 52 tests with and without Avahi; pairs over USB (0600 file), finds the phone by Avahi, switches to Wi-Fi 9 ms after unplug, Release agent streams 1080p60 at 20.2 Mbps with 3–4 ms average frame lag (perf.md). "Slow Wi-Fi" turned out to be the Debug agent (session thread at 100 % CPU, 2–3 MB backlog in the socket buffer). Fixed: VA-API decode picked CUDA first ("Invalid setup for format cuda" on AMD); the .deb lost its `avahi-daemon` Recommends (overwritten by a second `set`), .rpm now recommends `avahi`. Added a `--verbose` frame-lag line (Linux). iOS: the Wi-Fi listener uses `serviceClass = .interactiveVideo`. Reviewed IMPROVEMENTS.md (another agent's plan): P0/P1 still apply, most of P1 checks out on Linux already.
- 2026-10-19 (2): Implemented M11 (Wi-Fi, pair once over USB). Common: Monocypher 4.0.2 vendored; `noise` (NNpsk0, BLAKE2b HMAC/HKDF, ChaChaPoly with Noise nonces), `link` (`Link`/`PlainLink`/`SecureLink` records, preamble, `ConnectHost`/`AcceptDevice`), `pairing` (store, DPAPI/0600, candidates), `discovery.h`; protocol 0x40 `WifiPair` / 0x41 `WifiPaired` + vectors; Status API `transport`. Windows: engine on `Link`, key offer in every USB/`--tcp` session, Wi-Fi fallback with 3 s retry, USB takeover check, Auto ≤ 1080p over Wi-Fi, DnsServiceBrowse discovery, tray Wireless submenu + address prompt, `--wifi`/`--pairing-file`; fakephone Wi-Fi port + Bonjour advert. Linux: same engine changes, Avahi discovery (optional), GTK Wireless submenu, CI/packaging deps. iOS: Noise/WifiChannel/WifiPairings, Wi-Fi listener + Bonjour, Session pairing, Wireless sheet. Verified: 60 Windows tests (cacophony vector, links, pairing, engine pair-then-Wi-Fi); end to end fakephone → agent pairs over `--tcp`, a fresh agent finds it by Bonjour and streams 1080p30 through `vcamcheck direct` at 30.0 new fps, no gaps > 50 ms, `"transport":"wifi"`; Swift Noise/WifiChannel pass the same vector with swiftc on Windows. Not verified: Linux build, iOS app build, real iPhone, USB takeover, menus by eye. The installed agent was stopped for the test and restarted. Not committed (milestone open).
- 2026-10-19: Planned M11 wireless transport (user decisions: pair once over USB then use Wi-Fi, no codes (changed the same day from code pairing), Bonjour + manual address, Windows + Linux, opt-in on the phone, USB preferred). Documented the scope change in PRODUCT, TECH_SPEC (F10–F12, N4/N5, §14, R11–R12, Q8–Q9) and PROTOCOL (`WifiPair` 0x40 over USB, preamble `TCWF` + host ID, Noise NNpsk0 sessions, records); MILESTONES M11 + TODO. Docs only; README/USER_GUIDE keep describing shipped (USB-only) behavior until M11 lands.
- 2026-10-16 (3): Fixed R10. `RequestSample` gives each sample a one-interval window on a fixed cadence and sends it as soon as `FrameSource::WaitForFresh` sees an undelivered frame (FrameReady or the interval's high-res timer, 4 ms re-check because the auto-reset event is shared), repeating only at the window's end; the 2 ms grace is gone. Through Frame Server: idle 60.0 new fps (0 repeats), load24 59.9–60.0 fps, 0–0.2 % loss, two runs. 43 tests pass. M10 done.
- 2026-10-16 (2): First Windows load-harness run. Fixed three harness blockers: it waited for `video:` before opening the camera (the phone only streams once a consumer exists), `--console` reopened the agent's redirected stderr onto a console (now kept when redirected), and "delivered fps" counted repeats/black (`vcamcheck` now reports new frames, gaps > 50 ms and the longest gap; the script checks sample clock, idle and load24). Release build + 43 tests pass locally. Result: misses the target, idle 42–53 new fps and load24 13–16 % loss through Frame Server vs 59.2 fps in-process: the vcam's free-running timer beats against the frame cadence (R10).
- 2026-10-16: Under-load performance + GPU path (M10). Windows: vcam samples wait on the agent's FrameReady event (2 ms late-frame grace) and carry the agent's capture timestamp (monotonic; foreign clock domains ignored; `MFSampleExtension_Discontinuity` on live/placeholder edges); `Fill` writes straight into the sample buffer; shared memory gets a global frame sequence + `PeekLatest`; the agent's media thread runs under MMCSS "Capture" (above-normal fallback) and stamps PTS from QPC anchored to `MFGetSystemTime()`; `Nv12Scaler` scales/letterboxes with `VideoProcessorBlt` on the decode device and the mapped result goes straight into shared memory (the decoded D3D11 surface is offered via `DecodedFrame`; a CPU view downloads lazily only when needed), CPU fallback on any failure. Linux: a ≤750 ms stall repeats the last frame instead of flickering black, v4l2 writes are non-blocking (drop, never stall the session), the YUYV pack is SSE2 and `image` resamples on two threads, plus `setpriority(-5)` where allowed and `CPUWeight=500` in the user unit. Verified: 37 Linux tests pass; load24 A/B 31.3 → 34.1 fps and gaps > 50 ms 9.8 % → 7.0 % (perf.md); SIGSTOP stall test holds the picture then goes black; idle 60.00 fps. Windows side builds green in CI after three MSVC fix rounds (`wil` raw-pointer assignment, `MFGetSystemTime` is in `mfidl.h`, nested `FrameSource::FillResult`, `avrt` for the agent tests); v0.1.12 published.
- 2026-10-15 (3): Linux preview window (GTK3, `linux/agent/preview.cpp`): live feed letterboxed, lens/mirror/rotate/quality toolbar, tray "Open Tethercam" and `--preview`; engine got `SetPreview`/`CopyPreview` and treats an open preview as a consumer. Verified with fakephone (streams, no GTK warnings); window not seen by eye.
- 2026-10-15 (2): GPU preference for decode: Linux tries dGPU then iGPU (VA-API, NVDEC on NVIDIA, `TETHERCAM_HW_DEVICE` override), verified on RX 9070 XT + Raphael with fakephone; Windows picks the adapter via `EnumAdapterByGpuPreference(HIGH_PERFORMANCE)` with an H.264 VLD check (needs a Windows build). Linux app icon fixed (hicolor has no 1024 dir; ship 16–512) and tray falls back to the app icon.
- 2026-10-15: Linux host planned as M9 (TECH_SPEC §13, R8–R9, Q6–Q7; PLAN phase 9; MILESTONES; PRODUCT). Moved the core to `common/`, made sockets/logging/usbmux portable (Unix-socket usbmuxd, `UNIX:` addresses), added `linux/` CMake root and `linux.yml` CI. Then the Linux agent: FFmpeg VA-API/software decode, v4l2loopback output with `/proc` opener detection, settings file, AppIndicator tray, flock single instance, fakephone on Linux, CPack .deb/.rpm per distro + CI matrix. Verified: fakephone → agent → /dev/video42 → v4l2-ctl at 29.6 fps 1080p (VA-API) and 4K30 NV12 (software), start/stop on open/close, status API live/connected; 37 tests pass on Ubuntu 24.04, 26.04 (GCC 15) and Fedora containers. Package install/uninstall verified in clean Ubuntu 26.04 and Fedora containers. Not verified: Windows build (CI), install on this desktop (needs sudo), real iPhone on Linux.
- 2026-10-13 (3): OBS/Streamlabs scene switches no longer stop the iPhone (vcam re-asserts `consumer_active`; v0.1.11). Streamlabs latency measured at ~135 ms glass-to-glass (perf.md); sync fix is on the Streamlabs side. Long USB cable caused drops. Open: measure VDO.Ninja the same way; the remaining ~20–30 ms (vcam pacing phase, 4K encoder frame delay) if worth it.
- 2026-10-13 (5): Added capture quality controls to both apps and a backward-compatible SetQuality protocol message. Added per-lens availability, reconnect policy, source-format reporting and stale capture-completion guards. Windows Debug build and 37 tests pass, including actual engine-loop synchronization/reconnect tests; Swift 6 standalone protocol check passes all 18 golden vectors and quality validation, and changed UI/session files pass syntax parsing. Release companion built at `build/quality-release/agent/Release/tethercam-agent.exe` because the usual Release executable is locked by a running process. Device/UI testing and full iOS build remain pending. Changes are local, uncommitted and not installed/published.
- 2026-10-13 (4): Resumed Claude session 7aa00575-0b51-4328-807d-61ebfe13eca4 after its documentation pass was interrupted. Completed USER_GUIDE, STREAMING, DEVELOPMENT and README; corrected DESIGN and STATUS_API against source and CI. Reconciled recorded latency/app checks without treating Edge as a Teams test or preview demand as a second virtual-camera client. 4K60 retest, 1-hour soak result and sleep/resume remain open. Documentation/link checks only; no new hardware tests.
- 2026-10-13 (3): Real iPhone 15 Pro Max verified over USB (1080p30/60, 4K30 through Frame Server). Fixed: AltStore install (ad-hoc signed IPA), permission prompt, phone preview, upside-down image (auto-rotation), lens reset on reconnect (Status.camera_id + saved choice). Added: Windows preview window with Camera-app controls (Fluent icons, eased motion), Camera-app-style iPhone UI, AltStore source, releases marked Latest.
- 2026-10-13 (2): One `ci` workflow builds Windows + iOS; when both pass on main it tags the next vX.Y.Z (patch bump, `[minor]`/`[major]` in the commit message) and publishes MSI + IPA + checksums; docs-only pushes skip CI. Version is stamped into the binaries, MSI and IPA. Replaces the manual-tag release.yml.
- 2026-10-13: Camera registered (elevated) and verified through Frame Server; MSI install/uninstall verified; repo published, CI green incl. Swift build + tests; CI builds a sideloadable unsigned IPA; release workflow added.
- 2026-10-12 (2): Built the whole Windows side (common, media, vcam, agent, tools, installer) and the iOS app code. Verified the Windows pipeline end to end with fakephone: hardware decode, 720p–4K negotiation, live frames through the media source, agent restart recovery, 3-minute soak. Blocked on: iPhone only visible over Wi-Fi (not trusted over USB), no admin rights for machine-wide camera registration (UAC was declined), no Mac for the iOS build.
- 2026-10-12: Windows skeleton builds with VS 2026; iOS skeleton and CI written. M0 committed (iOS build + CI run still to verify).
- 2026-10-12: Project planned.
