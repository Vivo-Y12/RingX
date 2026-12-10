# RingX

**Keyboard + phone → virtual racing controller for Windows + Android. Free, offline, no account.**

RingX turns your keyboard — or your **phone over Wi-Fi** — into a smooth analog
gamepad: steering ramps with tunable attack/decay, S-curve response, anti-deadzone,
throttle and brake pedals, and up to 128 gamepad buttons. Everything is fed to a
[vJoy](https://github.com/jshafer817/vJoy) virtual joystick, so your racing games
see real analog hardware.

> RingX is an original, clean-room implementation of the "keyboard steering"
> concept (same category as reWASD or AntiMicroX). It contains no code, assets
> or data from any other product and is not affiliated with any.

RingX ships as **two complete editions + a native phone app** — same engine
behavior across all of them:

| Piece | Folder | Runtime needs | Best for |
|---|---|---|---|
| **Receiver app** (Flutter) | `app/` (Windows build) | Nothing to install (single `ringx.exe`) | Everyday use — QR pairing, templates, calibration UI |
| **Controller APK** (Flutter) | `app/` (Android build) | Android 7+ phone | The native phone controller: QR scan, drag-drop layouts, tilt steering |
| **Portable** (Python) | `portable/` | Python 3.11+ (stdlib only, no pip) | Old laptops, easy tweaking |

The phone app pairs with any edition — receiver or portable — by **scanning
the QR code** on the PC (or "Find PC" UDP discovery on the LAN, or typing
the address plus its pairing code), then
drives it over a **fast local UDP input channel** (fire-and-forget state
frames at 100 Hz with instant button edges; a low-rate WebSocket keepalive
stays as the fallback, and the whole handshake needs no port forwarding).
Both channels are pairing-token authenticated; the WS pairing code is fixed
for one receiver run (restarting the app picks a fresh one). A
plain **browser controller page** is also served by the receiver at the same
address — so any phone works, with or without the APK (the browser uses the
WebSocket path).

## Download the ready-made builds (no build tools needed)

Every push to `main` — or a manual run — makes GitHub Actions build everything
in the cloud. Get the results:

1. Open this repo on GitHub → **Actions** tab → click the latest **Build RingX** run.
2. Scroll to **Artifacts** at the bottom of the run page.
3. Download:
   - `RingX-setup-windows` — one-click installer (`RingX-Setup-0.5.3.exe`),
     with an optional bundled vJoy driver install
   - `RingX-controller-android` — the phone controller APK (install it on
     any Android 7+ phone; allow "unknown sources" sideloading once)

Artifacts expire after 90 days — just re-run the workflow to refresh them.

> **APK update says "app not installed"?** That is Android refusing a
> signature change between builds. CI signs the APK with a stable release
> key kept in GitHub Secrets — `RINGX_KEYSTORE_B64` + `RINGX_KEYSTORE_PASS`
> (and optionally `RINGX_KEY_ALIAS`); the exact one-time commands to create
> the key are in `.github/workflows/build.yml`. Until those secrets are
> set, each run builds with a throwaway key, so upgrading means
> uninstall-once-then-install. With the secrets in place, every future
> APK installs straight over the previous one.

## Pairing a phone (60 seconds)

1. Start RingX on the PC (receiver or portable edition).
2. **Dashboard → Phone Controller** shows a big QR with
   `ws://<pc-ip>:<port>/?tk=…` plus the **pairing code** under it.
3. On the phone: install the APK → **Scan the PC QR code** → connected.
   - No APK? Open the same address (`http://<pc-ip>:<port>`) in the phone
     browser — the touch controller page loads and asks for the pairing
     code once (it is under the PC's QR). A saved/file:// copy remembers
     host + code.
   - Typing the address by hand? Type the pairing code too — it is the
     `tk=` part of the URL, shown under the QR. Pairing stops any other
     device on the Wi-Fi from driving your car.
4. Drive: touch wheel + pedals, or tilt steering; the circular button toggles
     mapping, pages switch layouts, the menu edits everything live.

### Moving pedals, buttons — changing the layout

Everything on the phone screen is a freely arranged element:

- **Menu (⋮) → Edit layout** opens the editor on the phone itself.
- **Tap** an element to select it; **drag** to move; the **corner handles**
  resize (opposite corner stays put); the **top handle** rotates.
- The **bottom palette** adds new elements (wheel, pedals, buttons, sticks,
  PRND, paddles, d-pad, toggles, rockers, faders); the **property sheet**
  sets position, size, rotation, opacity, label, button number, stick side,
  fader axis and per-element skin.
- **Undo/redo** covers every change; pages and templates get their own menu
  (top-right checklist icon): add / rename / delete pages, new / rename /
  duplicate / reset / export / import templates. Every menu and sheet
  scrolls, so nothing hides below the screen edge on landscape phones.

The controller shows a one-time tip pointing at this menu the first time it
connects.

The PC's **Templates** screen can push any layout (factory or received)
back to the phone with the send button — it lands live, is saved as
"From PC · name" and becomes active, with a confirmation on the phone.

## How to test without a game

No racing game installed yet? You can still watch RingX drive a virtual
controller end to end:

1. **Windows Game Controllers panel** — press `Win + R`, run `joy.cpl`,
   pick **vJoy Device** → **Properties**: the Test tab shows the axis
   cross/bars move live as you steer, throttle and brake, and the
   buttons row lights up 1..128.
2. **Xbox 360 emulation on?** The same panel lists "Xbox 360 Controller
   for Windows" — its Properties page tests sticks, triggers and
   vibration.
3. **Browser tester** — open `gamepad-tester.com` (or
   `hardwaretester.com/gamepad`) in Chrome/Edge on the PC: it polls every
   connected pad live — XInput (the emulated Xbox pad) and DirectInput
   (vJoy) both.
4. **Phone link** — Dashboard → Phone Controller shows live
   steering/pedal bars under the QR while you drive, no game needed.

## One-time setup (PC side)

| | |
|---|---|
| OS | Windows 10 / 11 (x64) |
| Driver | [vJoy 2.1.9+](https://github.com/jshafer817/vJoy/releases) — bundled inside the `RingX-setup-windows` installer; otherwise download and run it once, then reboot |
| Optional | [ViGEmBus 1.22](https://github.com/nefarius/ViGEmBus) — only for **Xbox 360 controller emulation** (Settings → "Xbox 360 controller emulation"); also bundled in the installer |
| vJoy device | Device 1 with X/Y/Z axes (the default) |

Installed the driver *after* starting RingX? **Settings → Driver diagnostics
→ Re-scan drivers** picks it up — no app restart needed. The same panel
shows the detected interface version and whether the DLL and driver match.

RingX picks the axis each game expects: steering → X (fallback RX), throttle →
Y (fallback RY/SL0), brake → Z (fallback RZ/SL1), and shows what it resolved
on the dashboard.

> The 11.5 MB driver installer and the vJoy SDK DLL are **not stored in git**.
> CI downloads the official vJoy 2.1.9.1 release (pinned URL, SHA-256-verified)
> and bundles it into the installer. The portable edition finds the DLL
> automatically in the installed vJoy directory, so a repo clone works too.

## Receiver app — build & run

```powershell
cd app
python -m pip install pillow
python tool\make_icon.py          # generates windows\runner\resources\app_icon.ico
flutter pub get
flutter run -d windows           # dev
flutter build windows --release  # ringx.exe under build\windows\x64\runner\Release
iscc ..\installer\RingX.iss      # optional: RingX-Setup-0.5.3.exe in ..\dist
```

Requires Flutter stable with the "Desktop development with C++" Visual Studio
workload, plus [Inno Setup 6](https://jrsoftware.org/isinfo.php) for the
installer step. Or skip all of that and download the CI artifact above.

## Controller APK — build

```bash
cd app
python tool/make_icon.py --android        # generates the mipmap launcher icons
flutter build apk --release               # app-release.apk
```

Same codebase as the receiver: one Flutter project, two faces (the phone UI
boots automatically on Android). Without an `android/key.properties` file
the release APK is debug-signed — fine for sideloading. CI signs with the
release keystore from the GitHub Secrets when they are set (see the note
above); otherwise it falls back to a throwaway key and APK updates need a
one-time uninstall.

## Portable edition — run

1. Install Python 3.11+ 64-bit ("Add python.exe to PATH" ticked).
2. Install the vJoy driver if you do not have it yet (reboot once).
3. Double-click `ringx.pyw` (or `ringx.bat`).

The dashboard should say **"vJoy device 1 acquired"** and **"keyboard hook
active"**. To connect your phone: enable the phone controller in the
Settings tab, scan the QR code, drive.

Self-check: `python tests\test_ringx.py` — 135 checks, runs on any OS with
plain Python 3. The app's Dart tests run with `cd app && flutter test`.

## Features

- **Analog steering from keys** — press-and-hold ramps to full lock; release
  eases back to center; switching sides ramps through neutral like a real wheel.
- **Native phone controller (APK)** — QR pairing, UDP "Find PC", a
  motorsport-style touch wheel (flat-bottom rim, twin spokes, hub badge,
  direct-grab finger tracking, degree readout), analog pedals, PRND gear
  selector with momentary 150 ms presses, carbon-look paddle shifters,
  thumbsticks, d-pad, latching toggle switches, rocker switches (vertical +
  horizontal momentary two-way, truck range/splitter style), faders bound to
  throttle, brake or custom axes, tilt steering **and tilt pedals** (vertical
  tilt = gas / brake) — all with calibration. Steering supports up to
  **900°** lock to lock.
- **Ultra-low-latency link** — the APK drives the receiver over a fast local
  **UDP input channel**: 100 Hz state frames, button edges sent the instant
  they happen, token-authenticated so only your paired phone counts. The
  WebSocket stays as a keepalive/fallback and carries control (toggle,
  templates, pairing).
- **Xbox 360 controller emulation** — alongside vJoy, the receiver can
  emulate a real Xbox 360 pad through ViGEm (Settings toggle; the ViGEmBus
  driver is offered by the installer). Games that only see XInput pads work
  out of the box; steering → left stick, throttle/brake → triggers. RingX
  buttons 1–15 follow the XInput face set (d-pad clockwise 1–4, START/VIEW
  5/6, L3/R3 7/8, LB/RB 9/10, GUIDE 11, A/B/X/Y 12–15 — see
  `app/lib/core/button_ids.dart`), so the Gamepad layout lines up 1:1.
  Numbers 16–128 have no X360 equivalent: they stay vJoy-only (the Racing
  and Truck layouts keep their historical vJoy numbers there) — while the
  pad is active the phone dims and disables those controls so taps
  visibly go nowhere instead of failing silently.
- **Custom axes** — every fader can drive `ax1`–`ax4` instead of throttle or
  brake. The receiver maps them onto the vJoy axes the pedals left free
  (Rx/Ry/Rz/Slider0 on a standard 8-axis device), and `ax1`/`ax2` also drive
  the Xbox 360 right thumbstick. The values ride the state frames as an
  optional `ax` array, so older receivers keep working unchanged. *(APK
  only: the browser page has no custom-axis faders — it sends plain
  throttle/brake only.)*
- **Truck switch panel** — the built-in Truck layout ships a full second
  page: AWD, 4x4, center/front/rear diff locks, cruise control, traction
  control, hill start assist, lift axle, ignition, high beams, fog lights,
  turn signals, horn, and vertical/horizontal gear-shift rockers. The Gamepad
  layout adds an L1/R1/L2/R2/L3/R3 + VIEW/START shoulder page.
- **Professional layout editor (on the phone)** — drag, resize and rotate
  every element with handles; snap-to-grid and center guides; duplicate,
  delete, lock, hide, layer ordering, 6-way alignment, element reset;
  full undo/redo; a property inspector (position, size, rotation, opacity,
  label, button, per-kind behavior); pages (add / rename / delete) and
  templates (create / rename / duplicate / delete / reset / export /
  import via clipboard). Four factory layouts (Racing / Gamepad / Truck /
  Lite) and safe schema migration — saved v1 layouts keep working.
- **Calibration screen** — steering range (90–900°), sensitivity, deadzone,
  center offset, response curve, auto-center strength, hold-on-release,
  invert, haptic lock ticks, output smoothing; per-pedal sensitivity, travel
  start and hold; tilt range/sensitivity/smoothing/invert. Every setting
  applies to the live input pipeline and persists.
- **Phone works with every edition** — same wire protocol
  (`state` / `toggle` / `stat` / `hello` / `net` / template sync), same 0.5 s
  staleness rule; APKs use the UDP fast channel when the receiver offers it
  and the WebSocket otherwise, so the browser page keeps working too.
- **Per-axis tuning** — attack time, decay time (auto-center), response curve
  (linear / smooth / aggressive), anti-deadzone floor, steering limit and
  neutral calibration offset.
- **Pedals** — throttle and brake with independent ramping.
- **Buttons** — bind any key to vJoy buttons 1–128 (handbrake, camera, ...);
  phone elements share the same button space.
- **F8 hotkey** (configurable) toggles mapping on/off from inside any game —
  from the keyboard or the phone.
- **Profiles** — readable JSON, saved atomically on every change.
- **Live dashboard** — rotating wheel gauge, pedal bars, held-key badges,
  vJoy + hook + phone status, QR panel.

## Repository layout

```
RingX/
├── app/                 Flutter app — Windows receiver + Android controller
│   ├── lib/core/        engine, shaper, profile, vJoy + ViGEm FFI, key hook,
│   │                    phone link (WS + UDP server), protocol, templates,
│   │                    QR, discovery, X360 report math
│   ├── lib/ui/          receiver screens (dashboard, templates, mappings, settings)
│   ├── lib/phone/       controller screens (connect, drive, layout editor)
│   ├── android/         Android platform (manifest, gradle; icons generated in CI)
│   ├── windows/         Windows runner (keyboard hook in C++)
│   ├── tool/            make_icon.py — .ico + Android launcher icons
│   └── test/            unit tests (protocol, templates, QR, shaper)
├── portable/            Python portable edition (stdlib only)
│   ├── ringx_app/       engine, shaper, hook, ws server + discovery,
│   │                    QR pairing code, phone.html
│   └── tests/           135-check self-test suite
├── installer/           RingX.iss — Inno Setup installer script
└── .github/workflows/   CI: tests + Windows installer + Android APK
```

## License

MIT — see [LICENSE](LICENSE), which also lists the third-party components
(Flutter Windows template, vJoy SDK, `ffi`, `qr_flutter`, `mobile_scanner`,
`sensors_plus`, `shared_preferences`).
