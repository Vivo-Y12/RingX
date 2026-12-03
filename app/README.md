# RingX (Flutter app)

**Receiver + controller: keyboard and phone → virtual racing controller for Windows + Android. Free, offline, no account.**

One Flutter project, two faces from the same codebase: on Windows it boots
as the receiver (dashboard, templates, mappings, settings, phone link), on
Android as the phone controller (connect, drive, layout editor). It pairs
with the [Python portable edition](../portable/) over the same wire
protocol.

## Features

- **Analog steering from keys** — attack/decay ramps, S-curve response,
  anti-deadzone, per-axis tuning; throttle and brake pedals with
  independent ramping.
- **Up to 128 gamepad buttons** — keys and phone elements share one button
  space, fed to vJoy; or emulate a real Xbox 360 pad through ViGEm
  (Settings toggle).
- **Phone controller (the APK)** — QR pairing, UDP "Find PC" discovery,
  a motorsport-style touch wheel + pedals, tilt steering and tilt pedals
  with calibration, up to 900° steering, the full drag-and-drop layout
  editor (11 element kinds, pages, templates with export/import,
  undo/redo) and a truck switch panel (AWD, diff locks, cruise, lights,
  horn, range/split rockers...).
- **Low-latency link** — the APK drives the receiver over a token-checked
  UDP channel (100 Hz state frames, instant button edges) with a
  WebSocket keepalive/fallback; the browser page uses the WebSocket.
- **Profiles** — readable JSON, saved atomically in `%APPDATA%\RingX`.

## Architecture

```
keyboard ──WH_KEYBOARD_LL (C++ thread, windows/runner/keyhook.cpp)
        │      exported as ringx_hook_start/stop → Dart FFI
        ▼
Dart MapperEngine (lib/core/engine.dart)
  · key state + bindings (lib/core/profile.dart)
  · axis shaping: ramp → curve → anti-deadzone (lib/core/shaper.dart)
  · phone link: WS + UDP server (lib/core/phone_link.dart),
    protocol (lib/core/phone_proto.dart), templates sync,
    QR payload, discovery, X360 report math
        ▼ dart:ffi                    ▼ ViGEm FFI (optional)
vJoyInterface.dll              ViGEmClient.dll
(SetAxis / SetBtn 1..128)      (Xbox 360 emulation)
        ▼
virtual controller → the game
```

- The hook skips injected keystrokes (other tools' synthetic input never
  double-triggers) and never blocks — events are posted to the Dart event
  loop through a `NativeCallable`.
- Everything degrades visibly: no vJoy → dashboard note; no ViGEm →
  vJoy-only mode; no phone → keys still work.
- Runtime packages: `ffi`, `qr_flutter`, `mobile_scanner`, `sensors_plus`,
  `shared_preferences`. No telemetry, no accounts, fully offline.

## Project layout

```
lib/core/    engine.dart, profile.dart, shaper.dart, steer_config.dart,
             vjoy.dart (FFI), vigem.dart (FFI), keyhook.dart (FFI),
             phone_link.dart, phone_proto.dart, templates.dart,
             qr_payload.dart, discovery.dart, x360.dart
lib/ui/      receiver screens (dashboard, templates, mappings, settings)
lib/phone/   controller screens (connect, drive, layout editor,
             calibration)
test/        10 unit-test files (protocol, templates, QR, shaper,
             900° steering math, X360 bits, UDP token, editor history,
             wheel golden renders)
windows/     Flutter template (BSD-3) + runner/keyhook.cpp (original)
tool/        make_icon.py — .ico + Android launcher icons
```

## Build & run

```powershell
flutter config --enable-windows-desktop
python -m pip install pillow
python tool\make_icon.py    # generates windows\runner\resources\app_icon.ico
flutter pub get
flutter run -d windows          # dev
flutter build windows --release # ringx.exe under build\windows\x64\runner\Release
iscc ..\installer\RingX.iss     # optional: RingX-Setup-0.4.0.exe in ..\dist
```

Android APK: `python tool\make_icon.py --android` then
`flutter build apk --release`.

Unit tests: `flutter test` — pure logic, runs on any host. The portable
Python edition has its own suite: `python ..\portable\tests\test_ringx.py`.

## Usage

1. Install the vJoy driver and reboot; keep device 1 enabled in
   **vJoyConf** (default axes are fine).
2. Start RingX — the dashboard shows `vJoy device 1 acquired`.
3. Check bindings under **Mappings** (defaults: `A`/`D` steer, `W`
   throttle, `S` brake, `Space` button 1). Click any binding to rebind it.
4. In the game, set controls to the vJoy device — or enable Xbox 360
   emulation for XInput-only games.
5. **F8** toggles mapping from inside any game; the phone's MAP button
   does the same.

Tuning tips: raise steering attack (350→600 ms) for highway stability,
lower it for gymkhana; set anti-deadzone just above your game's inner
steering deadzone.

## License

MIT for RingX code — see [LICENSE](../LICENSE). Windows runner files come
from the Flutter template (BSD-3, The Flutter Authors); vJoy and ViGEm are
used at runtime via their public SDKs (their drivers are bundled by the
installer — see the attribution details in [LICENSE](../LICENSE)).
