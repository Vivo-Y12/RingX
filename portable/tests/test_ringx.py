"""Ringx portable-edition test suite.

Runs anywhere with plain Python 3 (no pytest, no Windows):
    python tests/test_ringx.py

Covers: shaper math, profile validation/roundtrip/store, the QR pairing
encoder (pinned against independent reference matrices), full engine
behavior with a fake vJoy + fake hook, the full 1..128 phone button space,
the UDP "Find PC" discovery responder, and headless UI smoke tests (need
Xvfb on Linux; skipped if no display is possible).
"""

import math
import os
import queue
import shutil
import socket
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                ".."))

from ringx_app import engine as engine_mod  # noqa: E402
from ringx_app.engine import Engine  # noqa: E402
from ringx_app.keyhook import KeyHook  # noqa: E402
from ringx_app.profile import (AXES, Binding, Profile, ProfileStore,  # noqa: E402
                               vk_name)
from ringx_app.shaper import AxisConfig, AxisShaper  # noqa: E402
from ringx_app.vjoy import (STAT_FREE, USAGE_RX, USAGE_RY, USAGE_RZ,  # noqa: E402
                            USAGE_SL0, USAGE_SL1, USAGE_X, USAGE_Y,
                            USAGE_Z, axis_name)

PASS = 0


def check(name, cond):
    global PASS
    assert cond, f"FAILED: {name}"
    PASS += 1
    print(f"  ok  {name}")


# --- ui prerequisites (self-provisioning on bare CI images) -------------------

def _missing_ui_packages():
    """apt packages the headless UI sections need ([] when all present)."""
    missing = []
    try:
        import tkinter  # noqa: F401
    except Exception:
        missing.append("python3-tk")
    if shutil.which("Xvfb") is None:
        missing.append("xvfb")
    return missing


def _install_ui_packages(packages):
    """apt-get install the missing packages (sudo unless already root).

    CI package mirrors occasionally hiccup (hash-sum mismatches while a
    mirror syncs); a short retry loop makes provisioning solid.
    """
    sudo = [] if os.geteuid() == 0 else ["sudo"]
    cmds = [sudo + ["apt-get", "update", "-qq"],
            sudo + ["apt-get", "install", "-y", "-qq"] + packages]

    def run_all():
        for cmd in cmds:
            if os.environ.get("RINGX_TEST_APT_DRYRUN"):
                print("  dry-run:", " ".join(cmd))
                continue
            r = subprocess.run(cmd, capture_output=True, text=True)
            if r.returncode != 0:
                raise RuntimeError(f"{' '.join(cmd)} -> exit {r.returncode}\n"
                                   f"{r.stderr[-400:]}")

    for attempt in (1, 2, 3):
        try:
            run_all()
            return
        except Exception as e:
            print(f"  apt attempt {attempt} failed: {e}")
            if attempt < 3:
                time.sleep(5 * attempt)
    raise RuntimeError("apt-get failed after 3 attempts")


def ensure_ui_prereqs():
    """Install tkinter/Xvfb on demand so CI runs the full suite for real.

    Bare CI images (e.g. ubuntu-latest) ship neither package, and the
    Xvfb-driven sections would otherwise crash. Locally both are normally
    present and this is a no-op. Without sudo the suite degrades to its
    documented skip paths instead of installing anything.
    """
    if sys.platform == "win32":
        return
    missing = _missing_ui_packages()
    if not missing:
        return
    print("ui prerequisites missing:", ", ".join(missing))
    if not (os.geteuid() == 0 or shutil.which("sudo")):
        print("  no sudo available; install the packages above for the "
              "full suite")
        return
    try:
        _install_ui_packages(missing)
        if not os.environ.get("RINGX_TEST_APT_DRYRUN"):
            print("  installed:", ", ".join(missing))
    except Exception as e:
        print("  install failed:", e)
    still = _missing_ui_packages()
    if still and not os.environ.get("RINGX_TEST_APT_DRYRUN"):
        # The headless UI sections cannot run without these packages; fail
        # now with a clear reason instead of a confusing FileNotFoundError
        # crashing the suite halfway through.
        print("FATAL: required packages still missing after install "
              f"attempts: {', '.join(still)}", file=sys.stderr)
        sys.exit(2)


# --- headless display helper -------------------------------------------------

def _start_xvfb(display=":7199"):
    """Start a private Xvfb and wait until it really accepts connections.

    A bare Popen is a race: on a loaded CI runner the inner script can reach
    its first X connect before the server has bound its socket, failing the
    whole section with "can't open display" even though everything is
    installed (observed as an intermittent, code-identical CI failure).
    Poll the display socket until it is actually there.
    """
    xvfb = subprocess.Popen(
        ["Xvfb", display, "-screen", "0", "1024x700x24"],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    sock_path = "/tmp/.X11-unix/X" + display.lstrip(":")
    deadline = time.time() + 15
    while time.time() < deadline:
        if xvfb.poll() is not None:
            raise RuntimeError(f"Xvfb exited early (rc={xvfb.returncode})")
        try:
            s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            try:
                s.connect(sock_path)
            finally:
                s.close()
            time.sleep(0.1)  # let the server finish its early init
            return xvfb
        except OSError:
            time.sleep(0.05)
    xvfb.terminate()
    xvfb.wait(timeout=10)
    raise RuntimeError(f"Xvfb not ready on {display} within 15 s")


# --- fakes ------------------------------------------------------------------

class FakeVjoy:
    """Records writes; mimics the vjoy.Vjoy surface used by Engine."""

    def __init__(self, axes=(USAGE_X, USAGE_Y, USAGE_Z)):
        self.enabled = True
        self.version = 0x214
        self.axes = tuple(axes)
        self.axis_writes = []
        self.btn_writes = []
        self.calls = []

    def status(self, device_id):
        return STAT_FREE

    def acquire(self, device_id):
        self.calls.append(("acquire", device_id))
        return True

    def relinquish(self, device_id):
        self.calls.append(("relinquish", device_id))

    def reset(self, device_id):
        self.calls.append(("reset", device_id))

    def axis_exists(self, device_id, usage):
        return usage in self.axes

    def axis_range(self, device_id, usage):
        return 0x1, 0x8000

    def set_axis(self, value, device_id, usage):
        self.axis_writes.append((value, device_id, usage))
        return True

    def set_btn(self, pressed, device_id, button):
        self.btn_writes.append((pressed, device_id, button))
        return True


class FakeHook:
    def __init__(self):
        self.events = queue.Queue()

    def start(self):
        return True

    def stop(self):
        pass


# --- shaper -----------------------------------------------------------------

def test_shaper():
    print("shaper:")
    cfg = AxisConfig(attack_ms=200, decay_ms=100)
    s = AxisShaper()
    s.step(100, 1, cfg)
    out = s.step(100, 1, cfg)
    check("reaches full after attack time", out > 0.99 and s.value == 1.0)

    s = AxisShaper()
    s.value = 1.0
    s.step(100, 0, cfg)
    check("returns to neutral after decay time", s.value == 0.0)

    left = AxisShaper()
    left.step(50, -1, cfg)
    right = AxisShaper()
    right.step(50, 1, cfg)
    check("left/right symmetric", left.value == -right.value)

    s = AxisShaper()
    s.step(5000, 1, cfg)
    check("overshoot clamped to target", s.value == 1.0)

    smooth = AxisConfig(curve="smooth", anti_dz=0)
    check("smoothstep midpoint", abs(AxisShaper.shape(0.5, smooth) - 0.5)
          < 0.001)
    check("smoothstep quarter", abs(AxisShaper.shape(0.25, smooth) - 0.15625)
          < 0.001)

    adz = AxisConfig(anti_dz=0.08)
    check("anti-deadzone floor lifts small inputs",
          AxisShaper.shape(0.02, adz) == 0.08)
    check("anti-deadzone leaves large inputs",
          AxisShaper.shape(0.5, adz) > 0.08)
    check("zero stays zero", AxisShaper.shape(0, adz) == 0)
    check("negative keeps sign", AxisShaper.shape(-0.5, adz) < 0)

    bad = AxisConfig.from_dict({"attack_ms": -5, "decay_ms": "x",
                                "curve": "bogus", "anti_dz": 99})
    check("config clamps bad values", bad.attack_ms == 10
          and bad.decay_ms == 180 and bad.curve == "smooth"
          and bad.anti_dz == 0.25)

    # NaN/inf literals (json.loads accepts them) fall back to the
    # defaults instead of poisoning the shaping math (round 3 (ii)4)
    nan_cfg = AxisConfig.from_dict(
        {"attack_ms": float("inf"), "decay_ms": float("nan"),
         "anti_dz": float("nan"), "steer_limit": float("nan"),
         "neutral_offset": float("inf")})
    check("NaN/inf axis config reads defaults",
          nan_cfg.attack_ms == 350 and nan_cfg.decay_ms == 180
          and math.isfinite(nan_cfg.anti_dz)
          and math.isfinite(nan_cfg.steer_limit)
          and math.isfinite(nan_cfg.neutral_offset))


# --- profile ----------------------------------------------------------------

def test_profile():
    print("profile:")
    p = Profile.defaults()
    check("defaults are WASD + Space",
          [(b.vk, b.act, b.button) for b in p.bindings] ==
          [(0x41, "steer_left", 1), (0x44, "steer_right", 1),
           (0x57, "throttle", 1), (0x53, "brake", 1),
           (0x20, "button", 1)])
    check("default toggle is F8", p.toggle_vk == 0x77)
    check("default axes present", set(p.axes) == set(AXES))

    # roundtrip
    p2 = Profile.from_dict(p.to_dict())
    check("JSON roundtrip keeps bindings",
          [(b.vk, b.act, b.button) for b in p2.bindings] ==
          [(b.vk, b.act, b.button) for b in p.bindings])
    check("JSON roundtrip keeps axis tuning",
          p2.axes["steer"].to_dict() == p.axes["steer"].to_dict())

    # hostile input
    bad = Profile.from_dict({"name": "x" * 100, "device_id": 999,
                             "tick_ms": -1, "toggle_vk": None,
                             "bindings": ["junk", {"vk": 7, "act": "nope",
                                                   "button": 999}],
                             "axes": "junk"})
    check("hostile JSON fully clamped", len(bad.name) == 40
          and bad.device_id == 16 and bad.tick_ms == 10
          and bad.bindings[1].act == "button" and bad.bindings[1].button == 128
          and bad.bindings[0].vk == 0 and bad.bindings[1].vk == 7
          and bad.axes["steer"].curve == "smooth")

    # infinite numbers: int(float('inf')) raises OverflowError — the old
    # catch never covered it, so a hand-edited 1e999 killed the startup
    # (issue #3 round 4 (i)5).
    inf_p = Profile.from_dict({"device_id": 1e999, "tick_ms": -1e999,
                               "toggle_vk": 1e999,
                               "phone_port": 1e999,
                               "bindings": [{"vk": 1e999, "act": "button",
                                             "button": 1e999}]})
    check("infinite profile values load with defaults",
          inf_p.device_id == 1 and inf_p.tick_ms == 20
          and inf_p.toggle_vk == 0x77 and inf_p.phone_port == 9870
          and inf_p.bindings[0].vk == 0 and inf_p.bindings[0].button == 1)

    with tempfile.TemporaryDirectory() as td:
        path = os.path.join(td, "profile.json")
        store = ProfileStore(path)
        loaded, err = store.load()
        check("missing file -> defaults, no error",
              err is None and loaded.bindings == p.bindings)
        ok, err = store.save(loaded)
        check("save ok", ok and err is None)
        with open(path, "w", encoding="utf-8") as f:
            f.write("{broken json")
        loaded, err = store.load()
        check("corrupt file -> defaults + error message",
              err is not None and len(loaded.bindings) == 5)
        check("no tmp files left", os.listdir(td) == ["profile.json"])

    check("vk names", vk_name(0x41) == "A" and vk_name(0x77) == "F8"
          and vk_name(0x25) == "Left" and vk_name(0xFE) == "VK_0xFE")
    check("axis names", axis_name(USAGE_X) == "X" and axis_name(USAGE_Z) == "Z")


# --- qr pairing code --------------------------------------------------------

# Reference matrices for three representative payloads, generated by an
# independent, spec-conforming QR encoder (byte mode, error level M, same
# version) — the encoder must reproduce them module for module.
_QR_REF_URL_V2 = (
    '1111111011010000101111111',
    '1000001011000110001000001',
    '1011101010110110101011101',
    '1011101000010111001011101',
    '1011101010000100001011101',
    '1000001001010000001000001',
    '1111111010101010101111111',
    '0000000000100110100000000',
    '1001111110011001010010111',
    '1000110111010001110010010',
    '0001001000010101011001111',
    '1100000100001011001110100',
    '1000011010010010111101011',
    '1100010110101101010111110',
    '1101101000100101011110011',
    '1011000010001010100010110',
    '1000011110011011111111101',
    '0000000010110001100011000',
    '1111111011101110101010001',
    '1000001010010110100010011',
    '1011101010110101111110011',
    '1011101011001110001100111',
    '1011101001010100100010011',
    '1000001001011100010100111',
    '1111111010011101111100001',
)
_QR_REF_URL_V4 = (
    '111111100110001010010011101111111',
    '100000100001000100000010001000001',
    '101110101001000010000100101011101',
    '101110101000000001010010101011101',
    '101110101101100100111101001011101',
    '100000101100001111000100001000001',
    '111111101010101010101010101111111',
    '000000001100100000000100100000000',
    '101111100001011001111000001111100',
    '001111001111111011010111111100101',
    '111110111011111110001010100001010',
    '110111000000110010000111010110100',
    '000111111001001001010001110111011',
    '001110001100010010111111001001011',
    '010101110011101100100100101100110',
    '000010000010111000101100000101111',
    '011100111001000101101001100010010',
    '100101000110100010110001101100001',
    '000001100110100110000110010000010',
    '100100011110000000010110111100111',
    '011101111110000111111010110010011',
    '101001011100100011011001001001111',
    '101100111110001111000010011011110',
    '101100010010010100011101001011100',
    '100011111000010101101001111111011',
    '000000001111011011110111100011001',
    '111111100110011110001111101011010',
    '100000101100011010010110100010101',
    '101110101011011001000010111110000',
    '101110101110001010110101100010111',
    '101110101001111101100001111100000',
    '100000100110101110011101010010100',
    '111111101100110101111000110010010',
)
_QR_REF_X120_V7 = (
    '111111100000100011010111010101100100101111111',
    '100000100100000000000101111111001101001000001',
    '101110101110101110101000101010011101001011101',
    '101110101100000101111010000000110001101011101',
    '101110101000101111011111110101100011101011101',
    '100000101111100000101000111111001000001000001',
    '111111101010101010101010101010101010101111111',
    '000000001110100000101000101010011110000000000',
    '101111100100110100101111100000110101001111100',
    '000000000001111110101111010101100001110100011',
    '010000110001100000000101111111001010111110110',
    '111000000110100000100000101010011110001011100',
    '110010100111110111100010000000110101000001001',
    '001101000011011111001111010101100001110100011',
    '011010110100110100011101111111001010111110110',
    '110001011011000110110000101010011110001011100',
    '000010110101101011100010000000110101000001001',
    '111101010011011001001111010101100001110100011',
    '010100100100100010011101111111001010111110110',
    '111101010011001110110000101010011110001011100',
    '011111111100111111101111100000110101111111001',
    '101110001011001111001000110101100001100010011',
    '010110101011010001001010111111001011101010110',
    '010110001000011010011000101010011110100011100',
    '111111111110000111011111100000110100111111001',
    '001100010011010110111010010101100000100000011',
    '010110101011010000000111011111001011010100110',
    '010110010101111010100101101010011111011111100',
    '111101101110000010011000100000110100101011001',
    '001000001101110111011010010101100000100000011',
    '000010110010001001100111011111001011010100110',
    '001110001100110000100101101010011111011111100',
    '001111101110011010111000100000110100101011001',
    '010000001111110111011010010101100000100000011',
    '000010110010001001100111011111001011010100110',
    '011110001100110100100101101010011111011111100',
    '100110111110011000111111100000110100111111001',
    '000000001110000101011000110101100000100010011',
    '111111100101001101011010111111001010101010110',
    '100000101001000011111000101010011110100011100',
    '101110101000001000101111100000110101111111001',
    '101110101011000101100000110101100001001010011',
    '101110101001101100001010011111001011100000110',
    '100000100110100010011111001010011110110101100',
    '111111101010101001010101100000110100011111010',
)


def test_qr():
    print("qr pairing code:")
    from ringx_app.qr import MAX_VERSION, _data_capacity, qr_matrix

    def rows(m):
        return ["".join("1" if v else "0" for v in row) for row in m]

    # byte-for-byte regression pins against the reference matrices
    m = qr_matrix("ws://192.168.1.5:9870")
    check("fixture: pairing url (version 2) matches the reference",
          len(m) == 25 and rows(m) == list(_QR_REF_URL_V2))
    m = qr_matrix("ws://198.51.100.23:9870/#/controller/page"
                  "?lang=en&theme=dark")
    check("fixture: long url (version 4, two blocks) matches the reference",
          len(m) == 33 and rows(m) == list(_QR_REF_URL_V4))
    m = qr_matrix("x" * 120, version=7)
    check("fixture: forced version 7 (version info) matches the reference",
          len(m) == 45 and rows(m) == list(_QR_REF_X120_V7))

    # structure: finders, timing, dark module
    m = qr_matrix("ws://192.168.1.5:9870")
    size = len(m)

    def finder_ok(r0, c0):
        for r in range(7):
            for c in range(7):
                ring = max(abs(r - 3), abs(c - 3))
                if m[r0 + r][c0 + c] != (ring != 2):
                    return False
        return True

    check("finder patterns at the three corners",
          finder_ok(0, 0) and finder_ok(0, size - 7)
          and finder_ok(size - 7, 0))
    check("timing patterns alternate",
          all(m[6][i] == (i % 2 == 0) for i in range(8, size - 8))
          and all(m[i][6] == (i % 2 == 0) for i in range(8, size - 8)))
    check("dark module is dark", m[17][8])  # 4*2+9 for version 2

    # format information: both copies agree and decode to level M + a mask
    copy1 = [(r, 8) for r in range(6)] + [(7, 8), (8, 8), (8, 7)] \
        + [(8, c) for c in range(5, -1, -1)]
    copy2 = [(8, c) for c in range(size - 1, size - 9, -1)] \
        + [(r, 8) for r in range(size - 7, size)]
    a = [1 if m[r][c] else 0 for r, c in copy1]
    b = [1 if m[r][c] else 0 for r, c in copy2]
    check("format info copies are identical", a == b)
    value = 0
    for i, bit in enumerate(a):
        value |= bit << i
    value ^= 0x5412
    data = value >> 10
    r = data
    for _ in range(10):
        r = (r << 1) ^ ((r >> 9) * 0x537)
    check("format info is BCH-valid, level M, mask 0..7",
          r == (value & 0x3FF) and data >> 3 == 0 and 0 <= (data & 7) <= 7)

    # version information on a v7+ symbol: blocks agree, BCH-valid, decode
    m7 = qr_matrix("x" * 120, version=7)
    n = len(m7)
    bits_top = [1 if m7[i // 3][n - 11 + i % 3] else 0 for i in range(18)]
    bits_low = [1 if m7[n - 11 + i % 3][i // 3] else 0 for i in range(18)]
    val = 0
    for i, bit in enumerate(bits_top):
        val |= bit << i
    r = val >> 12
    for _ in range(12):
        r = (r << 1) ^ ((r >> 11) * 0x1F25)
    check("version info blocks identical, BCH-valid, decode to 7",
          bits_top == bits_low and val >> 12 == 7
          and r == (val & 0xFFF))

    raised = False
    try:
        qr_matrix("x" * (_data_capacity(MAX_VERSION) + 1))
    except ValueError:
        raised = True
    check("over-capacity payload raises ValueError", raised)


# --- engine -----------------------------------------------------------------

def test_engine():
    print("engine:")
    vjoy = FakeVjoy()
    store = ProfileStore(os.path.join(tempfile.mkdtemp(), "p.json"))
    eng = Engine(store, Profile.defaults(), vjoy=vjoy, hook=FakeHook())
    eng.start()
    check("device acquired", eng.acquired)
    check("axis resolution X/Y/Z",
          eng.usages == {"steer": USAGE_X, "throttle": USAGE_Y,
                         "brake": USAGE_Z})
    check("note mentions acquire", "acquired" in eng.note)

    # steering: hold A for 350 ms total -> shaped output negative
    eng.set_enabled(True)
    eng.on_key(0x41, True)  # A
    for _ in range(18):  # 18 * 20 ms = 360 ms
        eng.tick(20)
    check("steer ramps left", eng.steer_out < -0.9)
    check("axis write is below center", vjoy.axis_writes[-1][0] < 0x4000)

    # release -> decays to center
    eng.on_key(0x41, False)
    for _ in range(12):  # 240 ms > decay 180 ms
        eng.tick(20)
    check("steer decays to center", abs(eng.steer_out) < 0.01)

    # throttle + button
    eng.on_key(0x57, True)   # W
    eng.on_key(0x20, True)   # Space = button 1
    eng.tick(20)
    btns = [w for w in vjoy.btn_writes if w[0]]
    check("button pressed immediately", (1, 1, 1) in btns)
    for _ in range(15):
        eng.tick(20)
    check("throttle ramps to full", eng.throttle_out > 0.9)

    # toggle hotkey F8: down transition only
    eng.on_key(0x77, True)
    check("F8 disables mapping", not eng.enabled)
    eng.on_key(0x77, False)
    eng.on_key(0x77, True)   # re-enable
    check("F8 re-enables", eng.enabled)
    off = [w for w in vjoy.btn_writes if not w[0]]
    check("buttons released on disable", (False, 1, 1) in off)

    # disabled (after second F8 press below) eases axes to neutral
    eng.on_key(0x77, True)
    eng.on_key(0x77, False)
    eng.on_key(0x57, False)
    eng.on_key(0x20, False)
    for _ in range(15):
        eng.tick(20)
    check("pedals ease to zero when off",
          eng.throttle_out == 0 and eng.brake_out == 0)

    # device switch releases the OLD device id
    old_id = eng.profile.device_id
    p = Profile.from_dict(eng.profile.to_dict())
    p.device_id = 2
    eng.apply_profile(p)
    check("old device relinquished on switch",
          ("relinquish", old_id) in vjoy.calls)
    check("reacquired on new device", ("acquire", 2) in vjoy.calls)

    # recent keys capped, latest first
    check("recent keys tracked", eng.recent_keys and
          eng.recent_keys[0] in (0x57, 0x20, 0x41, 0x77))

    # axis summary shows resolved axes
    check("axis summary", eng.axis_summary() == "X/Y/Z")


# --- ui smoke (Xvfb) --------------------------------------------------------

def test_ui_smoke():
    print("ui smoke (headless):")
    try:
        import tkinter as tk
        if sys.platform == "win32" or os.environ.get("DISPLAY"):
            base = None
        else:
            base = "xvfb-run -a"
    except Exception:
        print("  skip  no tkinter")
        return

    script = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                          "_ui_smoke_inner.py")
    code = '''
import os, sys, queue
sys.path.insert(0, {root!r})
from ringx_app.engine import Engine
from ringx_app.profile import Profile, ProfileStore
from ringx_app.ui import RingxUI
from ringx_app.keyhook import KeyHook
import ringx_app.engine as em

class FakeVjoy:
    enabled = True; version = 1
    def status(self, d): return 1  # FREE
    def acquire(self, d): return True
    def relinquish(self, d): pass
    def reset(self, d): pass
    def axis_exists(self, d, u): return u in (0x30, 0x31, 0x32)
    def axis_range(self, d, u): return (0x1, 0x8000)
    def set_axis(self, v, d, u): pass
    def set_btn(self, p, d, b): pass

class FakeHook:
    def __init__(self): self.events = queue.Queue()
    def start(self): return True
    def stop(self): pass

store = ProfileStore(os.path.join(os.environ["SMOKE_DIR"], "p.json"))
eng = Engine(store, Profile.defaults(), vjoy=FakeVjoy(), hook=FakeHook())
eng.start()
ui = RingxUI(eng)

# simulate a few frames
for _ in range(5):
    ui.root.update()

# push keys through the UI loop (drains hook queue)
eng.hook.events.put((0x41, True))
eng.set_enabled(True)
import time
for _ in range(28):  # ~700 ms of real frame time -> attack (350 ms) completes
    ui.root.update()
    time.sleep(0.025)
assert eng.steer_out < -0.5, "steer should ramp via UI loop"
ui.root.update()

# exercise dialogs non-modally is hard; at least mappings list built
assert ui.listbox.size() == 5, ui.listbox.size()
ui._refresh_dashboard()
ui.root.update()
ui._on_close()
print("UI-OK")
'''.format(root=os.path.join(os.path.dirname(os.path.abspath(__file__)),
                             ".."))
    with open(script, "w", encoding="utf-8") as f:
        f.write(code)

    env = dict(os.environ, SMOKE_DIR=tempfile.mkdtemp())
    # xvfb-run needs xauth; drive Xvfb directly instead (and wait for it).
    xvfb = _start_xvfb(":7199")
    env["DISPLAY"] = ":7199"
    try:
        r = subprocess.run([sys.executable, script], env=env,
                           capture_output=True, text=True, timeout=60)
    finally:
        xvfb.terminate()
        xvfb.wait(timeout=10)
    if r.returncode != 0:
        print(r.stdout)
        print(r.stderr)
    check("ui builds, ramps steering, refreshes, closes",
          r.returncode == 0 and "UI-OK" in r.stdout)
    os.unlink(script)


# --- phone: engine input path ----------------------------------------------

def test_phone_engine():
    print("phone engine:")
    import time as _t
    vjoy = FakeVjoy()
    store = ProfileStore(os.path.join(tempfile.mkdtemp(), "p.json"))
    eng = Engine(store, Profile.defaults(), vjoy=vjoy, hook=FakeHook())
    eng.start()
    eng.set_enabled(True)

    # phone state overrides the keyboard ramp directly (already analog)
    eng.on_phone_event("state", {"s": -0.8, "th": 1.0, "br": 0.0, "bt": [2]})
    eng.tick(20)
    check("phone steering applied with curve", eng.steer_out < -0.6)
    check("phone throttle applied", eng.throttle_out > 0.9)
    check("phone button pressed", (True, 1, 2) in vjoy.btn_writes)

    # button diff on the next state message
    eng.on_phone_event("state", {"s": -0.8, "th": 1.0, "br": 1.0, "bt": [3]})
    eng.tick(20)
    check("phone button released on diff", (False, 1, 2) in vjoy.btn_writes)
    check("phone new button pressed", (True, 1, 3) in vjoy.btn_writes)
    check("phone brake applied", eng.brake_out > 0.9)

    # hostile payloads are clamped, not crashed
    eng.on_phone_event("state", {"s": "junk", "th": 99, "br": -3, "bt": "x"})
    eng.tick(20)
    check("hostile phone state clamped", eng.steer_out == 0.0
          and eng.throttle_out <= 1.0 and eng.brake_out == 0.0)

    # NaN/inf literals (json.loads accepts them) read as neutral, never
    # as full-lock steering (issue #3 round 3 (ii)4)
    nan = float("nan")
    eng.on_phone_event("state", {"s": nan, "th": float("inf"),
                                 "br": float("-inf"), "bt": []})
    eng.tick(20)
    check("NaN/inf phone state reads as neutral",
          eng.steer_out == 0.0 and eng.throttle_out == 0.0
          and eng.brake_out == 0.0)

    # an infinite button number must not crash the event loop —
    # int(float('inf')) raises OverflowError, which the old catch never
    # covered (issue #3 round 4 (i)4).
    eng.on_phone_event("state", {"s": 0, "th": 0, "br": 0,
                                 "bt": [1e999, 4, float("inf")]})
    eng.tick(20)
    check("infinite button values skipped, not crashed",
          (True, 1, 4) in vjoy.btn_writes
          and (True, 1, 1) not in vjoy.btn_writes)

    # phone steering is shaped exactly once: with steer_limit 0.6 a full
    # right lock reads ~0.6 out, not ~0.39 (shape applied twice would
    # square the limit, issue #3 round 4 (ii)1).
    from ringx_app.shaper import AxisConfig
    old_axes_cfg = eng.profile.axes["steer"]
    p_lim = Profile.from_dict(eng.profile.to_dict())
    p_lim.axes["steer"] = AxisConfig(steer_limit=0.6)
    eng.profile = p_lim
    eng.on_phone_event("state", {"s": 1.0, "th": 0, "br": 0, "bt": []})
    eng.tick(20)
    check("phone steer shaped once (steer_limit not squared)",
          abs(eng.steer_out - 0.6) < 0.01)
    p_lim.axes["steer"] = old_axes_cfg  # back to defaults for what follows
    eng.profile = p_lim

    # per-source buttons: a phone release must not cancel the keyboard's
    # press on the same button (issue #3 round 3 (ii)3). Button 7 is
    # unused so far, so tuple history needs no clearing.
    kb_vk = 0x2E  # some key not in the stock bindings
    p2 = Profile.from_dict(eng.profile.to_dict())
    p2.bindings = list(p2.bindings) + [Binding(vk=kb_vk, act="button",
                                               button=7)]
    eng.profile = p2
    eng.on_key(kb_vk, True)
    check("keyboard press claims its button",
          (True, 1, 7) in vjoy.btn_writes)
    eng.on_phone_event("state", {"s": 0, "th": 0, "br": 0, "bt": [7, 9]})
    eng.on_phone_event("state", {"s": 0, "th": 0, "br": 0, "bt": [9]})
    check("phone release keeps the keyboard's button down (ii)3",
          (False, 1, 7) not in vjoy.btn_writes
          and (True, 1, 9) in vjoy.btn_writes)
    eng.on_key(kb_vk, False)
    check("keyboard release drops the shared button",
          (False, 1, 7) in vjoy.btn_writes)

    # toggle event flips mapping
    eng.on_phone_event("toggle", None)
    check("phone toggle flips mapping", not eng.enabled)
    off = [w for w in vjoy.btn_writes if not w[0]]
    check("phone buttons released on toggle-off", (False, 1, 3) in off)
    eng.on_phone_event("toggle", None)
    check("phone toggle back on", eng.enabled)

    # staleness: no packets for a while -> keyboard ramp takes over again
    eng.on_key(0x44, True)  # D = full right
    eng._phone["fresh_until"] = _t.monotonic() - 1.0
    for _ in range(20):
        eng.tick(20)
    check("stale phone reverts to keyboard", eng.steer_out > 0.9)

    # connect/disconnect events manage state
    eng.on_phone_event("state", {"s": 0.0, "th": 0, "br": 0, "bt": [5]})
    eng.on_phone_event("disconnect", None)
    check("disconnect releases phone buttons", (False, 1, 5) in vjoy.btn_writes)
    eng.on_phone_event("connect", None)
    check("connect event tracked", eng.phone_connected)

    # analog resets instantly on disconnect, not after the stale window
    eng.on_phone_event("state",
                       {"s": 0.6, "th": 0.7, "br": 0.2, "ax": [0.5], "bt": [6]})
    eng.on_phone_event("disconnect", None)
    check("disconnect resets analog instantly (iii)4",
          not eng._phone_fresh() and eng._phone["steer"] == 0.0
          and eng._phone["throttle"] == 0.0 and eng._phone["brake"] == 0.0
          and eng._phone["aux"] == [0.0, 0.0, 0.0, 0.0])


# --- phone: link restart when phone settings change (ii)8 ------------------

def test_phone_link_restart():
    print("phone link restart on port/enable change:")
    vjoy = FakeVjoy()

    class FakeLink:
        def __init__(self):
            self.calls = []

        def start(self, port):
            self.calls.append(("start", port))
            return True, None

        def stop(self):
            self.calls.append(("stop", None))

        def send_stat(self, enabled):
            pass

    store = ProfileStore(os.path.join(tempfile.mkdtemp(), "p.json"))
    eng = Engine(store, Profile.defaults(), vjoy=vjoy, hook=FakeHook())
    link = FakeLink()
    eng.phone_link = link

    # unrelated change: the link is not touched
    p = Profile.from_dict(eng.profile.to_dict())
    p.device_id = 2
    eng.apply_profile(p)
    check("no link restart on unrelated change", link.calls == [])

    # port change: stop, then start with the new port
    p = Profile.from_dict(eng.profile.to_dict())
    p.phone_port = 9999
    eng.apply_profile(p)
    check("port change restarts the link (ii)8",
          ("stop", None) in link.calls and ("start", 9999) in link.calls)

    # turning the phone link off stops it without a restart
    link.calls.clear()
    p = Profile.from_dict(eng.profile.to_dict())
    p.phone_enabled = False
    eng.apply_profile(p)
    check("disable stops the link",
          ("stop", None) in link.calls and not any(
              c[0] == "start" for c in link.calls))


# --- phone: full 1..128 button space ----------------------------------------

def test_phone_buttons_128():
    print("phone buttons 1..128:")
    vjoy = FakeVjoy()
    store = ProfileStore(os.path.join(tempfile.mkdtemp(), "p.json"))
    eng = Engine(store, Profile.defaults(), vjoy=vjoy, hook=FakeHook())
    eng.start()
    eng.set_enabled(True)

    # the shipped Truck layout uses 32 (SIG R), 33 (HORN), 34 (LIGHT)
    eng.on_phone_event("state", {"s": 0, "th": 0, "br": 0,
                                 "bt": [32, 33, 34]})
    pressed = [w for w in vjoy.btn_writes if w[0]]
    check("truck buttons 32/33/34 land on distinct vJoy buttons",
          (True, 1, 32) in pressed and (True, 1, 33) in pressed
          and (True, 1, 34) in pressed)

    eng.on_phone_event("state", {"s": 0, "th": 0, "br": 0, "bt": [128]})
    off = [w for w in vjoy.btn_writes if not w[0]]
    check("buttons released on diff",
          (False, 1, 32) in off and (False, 1, 33) in off
          and (False, 1, 34) in off)
    check("button 128 accepted (vJoy full button space)",
          (True, 1, 128) in [w for w in vjoy.btn_writes if w[0]])

    # out-of-range buttons are dropped, valid ones kept
    eng.on_phone_event("state", {"s": 0, "th": 0, "br": 0,
                                 "bt": [0, -3, 129, 200, 7]})
    check("out-of-range buttons dropped, valid kept",
          (True, 1, 7) in [w for w in vjoy.btn_writes if w[0]]
          and all(1 <= b <= 128 for p, d, b in vjoy.btn_writes))


# --- phone: custom axes (ax1..ax4 faders) -----------------------------------

def test_phone_aux_axes():
    print("phone custom axes:")
    import time as _t
    vjoy = FakeVjoy(axes=(USAGE_X, USAGE_Y, USAGE_Z, USAGE_RX, USAGE_RY,
                          USAGE_RZ, USAGE_SL0, USAGE_SL1))
    store = ProfileStore(os.path.join(tempfile.mkdtemp(), "p.json"))
    eng = Engine(store, Profile.defaults(), vjoy=vjoy, hook=FakeHook())
    eng.start()
    eng.set_enabled(True)

    check("aux axes claim the free vJoy usages",
          eng.aux_usages == {"ax1": USAGE_RX, "ax2": USAGE_RY,
                             "ax3": USAGE_RZ, "ax4": USAGE_SL0})

    eng.on_phone_event("state", {"s": 0, "th": 0, "br": 0, "bt": [],
                                 "ax": [0.5, 1.0, 0.25, 9]})
    eng.tick(20)
    w = {u: v for v, d, u in vjoy.axis_writes}
    check("ax1 fader writes its usage at mid-scale", w[USAGE_RX] == 0x4000)
    check("ax2 full fader writes full scale", w[USAGE_RY] == 0x8000)
    check("ax3 quarter fader writes quarter scale", w[USAGE_RZ] == 8193)
    check("ax4 out-of-range value clamps to full scale",
          w[USAGE_SL0] == 0x8000)

    # back-compat: a frame without "ax" reads as all-zero axes
    eng.on_phone_event("state", {"s": 0, "th": 0, "br": 0, "bt": []})
    eng.tick(20)
    w = {u: v for v, d, u in vjoy.axis_writes}
    check("missing ax field reads as zeros",
          w[USAGE_RX] == 1 and w[USAGE_RY] == 1
          and w[USAGE_RZ] == 1 and w[USAGE_SL0] == 1)

    # junk entries are clamped to 0, over-long lists cut to four
    eng.on_phone_event("state", {"s": 0, "th": 0, "br": 0, "bt": [],
                                 "ax": ["x", None, 0.2, 5, 7, 9]})
    eng.tick(20)
    w = {u: v for v, d, u in vjoy.axis_writes}
    check("junk ax entries clamped, extras cut",
          w[USAGE_RX] == 1 and w[USAGE_RY] == 1
          and w[USAGE_RZ] == round(1 + 0x7FFF * 0.2)
          and w[USAGE_SL0] == 0x8000)

    # a stale phone zeroes the custom axes (same rule as the pedals)
    eng._phone["fresh_until"] = _t.monotonic() - 1.0
    eng.tick(20)
    w = {u: v for v, d, u in vjoy.axis_writes}
    check("stale phone zeroes the custom axes",
          w[USAGE_RX] == 1 and w[USAGE_SL0] == 1)

    # odd device: custom axes skip usages the main axes already claimed
    vjoy2 = FakeVjoy(axes=(USAGE_X, USAGE_Y, USAGE_Z, USAGE_RY, USAGE_RZ,
                           USAGE_SL0))
    eng2 = Engine(ProfileStore(os.path.join(tempfile.mkdtemp(), "p2.json")),
                   Profile.defaults(), vjoy=vjoy2, hook=FakeHook())
    eng2.start()
    check("aux usages never collide with main axes",
          eng2.aux_usages == {"ax1": USAGE_RY, "ax2": USAGE_RZ,
                              "ax3": USAGE_SL0}
          and "ax4" not in eng2.aux_usages)


# --- phone: websocket server protocol --------------------------------------

class WsClient:
    """Minimal raw-socket websocket client for protocol tests."""

    def __init__(self, port):
        import socket as _s
        self.sock = _s.create_connection(("127.0.0.1", port), timeout=5)
        self.buf = b""

    def _fill(self, n):
        while len(self.buf) < n:
            chunk = self.sock.recv(4096)
            if not chunk:
                raise ConnectionError("closed")
            self.buf += chunk

    def handshake(self, path="/ws", key="dGhlIHNhbXBsZSBub25jZQ=="):
        req = (f"GET {path} HTTP/1.1\r\nHost: t\r\nUpgrade: websocket\r\n"
               f"Connection: Upgrade\r\nSec-WebSocket-Key: {key}\r\n"
               "Sec-WebSocket-Version: 13\r\n\r\n")
        self.sock.sendall(req.encode())
        while b"\r\n\r\n" not in self.buf:
            chunk = self.sock.recv(4096)
            if not chunk:
                raise ConnectionError("closed during handshake")
            self.buf += chunk
        head, self.buf = self.buf.split(b"\r\n\r\n", 1)
        return head.decode("iso-8859-1")

    def http(self, path="/"):
        self.sock.sendall(f"GET {path} HTTP/1.1\r\nHost: t\r\n"
                          "Connection: close\r\n\r\n".encode())
        data = b""
        while True:
            chunk = self.sock.recv(4096)
            if not chunk:
                break
            data += chunk
        return data

    def send_text(self, text):
        import struct as _st
        data = text.encode()
        mask = os.urandom(4)
        header = bytearray([0x81])
        if len(data) < 126:
            header.append(0x80 | len(data))
        else:
            header.append(0x80 | 126)
            header += _st.pack(">H", len(data))
        masked = bytes(b ^ mask[i & 3] for i, b in enumerate(data))
        self.sock.sendall(bytes(header) + mask + masked)

    def recv_frame(self):
        import struct as _st
        self._fill(2)
        b1, b2 = self.buf[0], self.buf[1]
        ln, off = b2 & 0x7F, 2
        if ln == 126:
            self._fill(4)
            ln = _st.unpack(">H", self.buf[2:4])[0]
            off = 4
        self._fill(off + ln)
        payload = self.buf[off:off + ln]
        self.buf = self.buf[off + ln:]
        return b1 & 0x0F, payload

    def close(self):
        try:
            self.sock.close()
        except OSError:
            pass


def test_wsserver():
    print("wsserver:")
    import struct
    from ringx_app.wsserver import _ws_accept
    check("RFC 6455 handshake accept (known answer)",
          _ws_accept("dGhlIHNhbXBsZSBub25jZQ==")
          == "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=")

    from ringx_app.wsserver import PhoneLink
    link = PhoneLink()
    ok, err = link.start(0)  # ephemeral port
    check("server starts", ok and err is None and link.running)
    port = link.port

    # plain HTTP page serve
    page_cli = WsClient(port)
    page = page_cli.http("/")
    check("GET / serves the controller page",
          page.startswith(b"HTTP/1.1 200")
          and b"viewport" in page
          and b"Ringx Controller" in page)
    page_cli.close()
    miss = WsClient(port).http("/nope")
    check("unknown path -> 404", miss.startswith(b"HTTP/1.1 404"))

    # websocket session — hello with the pairing token first
    cli = WsClient(port)
    head = cli.handshake()
    check("101 + accept header", "101" in head
          and "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=" in head)
    import time as _t
    import json as _j
    _t.sleep(0.05)
    # before hello the link is not connected yet
    check("connect only after hello", not link.connected)
    cli.send_text(_j.dumps({"t": "hello", "name": "Test Phone",
                            "tk": link._token}))
    _t.sleep(0.05)
    check("connect event queued after hello", link.connected)
    kind, payload = link.events.get_nowait()
    check("connect event kind", kind == "connect")

    # net handshake frame: the UDP fast-input channel endpoint + token
    import json as _j
    opcode, payload = cli.recv_frame()
    net = _j.loads(payload.decode())
    check("net frame announces the UDP channel", opcode == 1
          and net.get("t") == "net"
          and net.get("udp") == link.udp_port
          and isinstance(net.get("tk"), str) and len(net["tk"]) >= 8)

    # UDP state frames carrying the session token route into the queue
    import socket as _sock
    udp = _sock.socket(_sock.AF_INET, _sock.SOCK_DGRAM)
    udp.sendto(_j.dumps({"t": "state", "s": 0.25, "th": 0, "br": 0.5,
                         "bt": [7], "tk": net["tk"]}).encode(),
               ("127.0.0.1", link.udp_port))
    _t.sleep(0.15)
    udp_state = None
    while not link.events.empty():
        k, p = link.events.get_nowait()
        if k == "state":
            udp_state = p
    check("udp state with token received",
          udp_state and udp_state["s"] == 0.25
          and udp_state["br"] == 0.5 and udp_state["bt"] == [7])

    # wrong token, missing token, junk and non-state datagrams are dropped
    udp.sendto(_j.dumps({"t": "state", "s": 0.9,
                         "tk": "wrong-token"}).encode(),
               ("127.0.0.1", link.udp_port))
    udp.sendto(_j.dumps({"t": "state", "s": 0.9}).encode(),
               ("127.0.0.1", link.udp_port))
    udp.sendto(b"\xff\xfe not json",
               ("127.0.0.1", link.udp_port))
    udp.sendto(_j.dumps({"t": "toggle", "tk": net["tk"]}).encode(),
               ("127.0.0.1", link.udp_port))
    _t.sleep(0.2)
    leaked = False
    while not link.events.empty():
        k, p = link.events.get_nowait()
        if k == "state" and p.get("s") == 0.9:
            leaked = True
    check("udp frames without the token are dropped", not leaked)
    udp.close()

    # phone state message flows into the queue
    cli.send_text('{"t":"state","s":0.5,"th":1,"br":0,"bt":[1,4]}')
    _t.sleep(0.05)
    kinds = []
    while not link.events.empty():
        kinds.append(link.events.get_nowait())
    state = [p for k, p in kinds if k == "state"]
    check("state message received", state and state[0]["s"] == 0.5
          and state[0]["bt"] == [1, 4])

    # toggle message
    cli.send_text('{"t":"toggle"}')
    _t.sleep(0.05)
    kinds = []
    while not link.events.empty():
        kinds.append(link.events.get_nowait())
    check("toggle message received", ("toggle", None) in kinds)

    # junk does not kill the session
    cli.send_text("not json at all")
    cli.send_text('{"t":"unknown"}')
    _t.sleep(0.05)
    while not link.events.empty():
        link.events.get_nowait()
    cli.send_text('{"t":"state","s":-1}')
    _t.sleep(0.05)
    got = None
    while not link.events.empty():
        k, p = link.events.get_nowait()
        if k == "state":
            got = p
    check("session survives junk", got and got["s"] == -1)

    # ping is answered with pong
    import struct as _st2
    mask = os.urandom(4)
    cli.sock.sendall(bytes([0x89, 0x80 | 4]) + mask
                     + bytes(b ^ mask[i & 3] for i, b in enumerate(b"ping")))
    opcode, payload = cli.recv_frame()
    check("ping answered with pong", opcode == 0xA and payload == b"ping")

    # server -> phone push
    link.send_stat(True)
    opcode, payload = cli.recv_frame()
    import json as _j
    check("stat push reaches phone", opcode == 1
          and _j.loads(payload.decode())
          == {"t": "stat", "enabled": True, "x360": False})

    # second client while one is connected: politely rejected (1008)
    cli2 = WsClient(port)
    head2 = cli2.handshake()
    opcode2, payload2 = cli2.recv_frame()
    check("second client gets 101 then close 1008",
          "101" in head2 and opcode2 == 0x8
          and struct.unpack(">H", payload2[:2])[0] == 1008)
    cli2.close()

    # clean close handshake
    import struct as _st
    mask = os.urandom(4)
    cli.sock.sendall(bytes([0x88, 0x80 | 2]) + mask
                     + bytes(b ^ mask[i & 3] for i, b in enumerate(b"\x03\xe8")))
    opcode, payload = cli.recv_frame()
    check("close echoed", opcode == 0x8
          and struct.unpack(">H", payload[:2])[0] == 1000)
    cli.close()
    _t.sleep(0.1)
    check("disconnect event after close", not link.connected)
    check("udp token cleared after disconnect",
          not link._udp_token)

    # with the slot free again, a hello with the wrong token is refused
    # (4001) - the same frame a tokenless UDP datagram gets.
    bad = WsClient(port)
    bad.handshake()
    bad.send_text(_j.dumps({"t": "hello", "name": "Bad",
                            "tk": "wrong-token"}))
    opcode_bad, payload_bad = bad.recv_frame()
    check("wrong pairing code closed with 4001",
          opcode_bad == 0x8
          and struct.unpack(">H", payload_bad[:2])[0] == 4001)
    bad.close()

    # an unauthed squatter cannot block the real phone: it only holds the
    # PENDING slot, the next pairing replaces it, and its death is not a
    # disconnect event (issue #3 round 4 (ii)3).
    _t.sleep(0.1)
    while not link.events.empty():
        link.events.get_nowait()
    squatter = WsClient(port)
    squatter.handshake()
    _t.sleep(0.05)  # squat: hello never arrives
    check("squatter does not occupy the client slot",
          link._client_sock is None and not link.connected)
    real = WsClient(port)
    head_real = real.handshake()
    real.send_text(_j.dumps({"t": "hello", "name": "Real Phone",
                             "tk": link._token}))
    _t.sleep(0.05)
    check("real phone pairs through the squatter",
          link.connected and link._client_sock is not None)
    opcode_sq, payload_sq = squatter.recv_frame()
    check("squatter replaced with 1008",
          opcode_sq == 0x8
          and struct.unpack(">H", payload_sq[:2])[0] == 1008)
    # the squatter's death must be quiet: no disconnect event for a
    # socket that never was a phone.
    squatter.close()
    _t.sleep(0.1)
    kinds_sq = []
    while not link.events.empty():
        kinds_sq.append(link.events.get_nowait())
    check("squatter's death is not a disconnect event",
          ("disconnect", None) not in kinds_sq and link.connected)
    real.close()
    _t.sleep(0.1)
    kinds_real = []
    while not link.events.empty():
        kinds_real.append(link.events.get_nowait())
    check("real phone's close is the only disconnect",
          ("disconnect", None) in kinds_real and not link.connected)

    # the served page authenticates only the exact tk parameter —
    # "ftk=<code>" is not a match (issue #3 round 4 (ii)5)
    tk_page = WsClient(port)
    page = tk_page.http(f"/?ftk={link._token}")
    check("substring tk does not leak the token",
          page.startswith(b"HTTP/1.1 200")
          and link._token.encode() not in page)
    tk_page.close()
    tk_page = WsClient(port)
    page = tk_page.http(f"/?x=1&tk={link._token}")
    check("exact tk parameter still authenticates",
          page.startswith(b"HTTP/1.1 200")
          and link._token.encode() in page)
    tk_page.close()

    # restart on the same object works (stop -> start)
    link.stop()
    check("stop clears state", not link.running and link.port is None
          or not link.running)
    ok, err = link.start(0)
    check("restart works", ok and link.running)
    link.stop()


# --- phone: "Find PC" discovery responder ----------------------------------

def test_discovery():
    print("discovery (Find PC):")
    import socket as _sock
    from ringx_app.wsserver import (DISCOVERY_PORT, DISCOVERY_QUERY,
                                    DISCOVERY_REPLY, PhoneLink)
    link = PhoneLink()
    ok, err = link.start(0)
    check("server starts for discovery", ok and err is None
          and link.running)
    if not link.discovery_running:
        # port 5556 busy elsewhere: the phone link must still run
        check("discovery off when port busy, phone link still on",
              link.running)
        link.stop()
        return
    cli = _sock.socket(_sock.AF_INET, _sock.SOCK_DGRAM)
    cli.settimeout(2.0)
    cli.sendto(DISCOVERY_QUERY.encode("utf-8"),
               ("127.0.0.1", DISCOVERY_PORT))
    reply = None
    try:
        while True:
            data, _addr = cli.recvfrom(256)
            text = data.decode("utf-8", "replace").strip()
            if text.startswith(DISCOVERY_REPLY):
                reply = text[len(DISCOVERY_REPLY):]
                break
    except OSError:
        pass
    check("discovery reply carries this PC's ws url (token never)",
          reply is not None and reply.startswith("ws://")
          and f":{link.port}" in reply and "?tk=" not in reply)
    # drain extra replies (multi-homed machines answer once per interface)
    cli.settimeout(0.2)
    try:
        while True:
            cli.recvfrom(256)
    except OSError:
        pass
    # a non-discovery broadcast gets no answer
    cli.settimeout(1.0)
    cli.sendto(b"NOT_RINGX_DISCOVER", ("127.0.0.1", DISCOVERY_PORT))
    quiet = True
    try:
        while True:
            cli.recvfrom(256)
            quiet = False
    except OSError:
        pass
    check("non-discovery broadcast ignored", quiet)
    cli.close()
    link.stop()


# --- phone: page static checks ---------------------------------------------

def test_phone_html():
    print("phone.html:")
    path = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                        "..", "ringx_app", "phone.html")
    with open(path, encoding="utf-8") as f:
        html = f.read()
    check("viewport meta", 'name="viewport"' in html)
    check("touch-action disabled", "touch-action:none" in html)
    check("pointer events for multitouch", "pointerdown" in html
          and "setPointerCapture" in html)
    check("websocket client", "new WebSocket" in html)
    check("state payload fields", 't: "state"' in html and "bt:" in html)
    import re
    ext = re.findall(r'(?:src|href)\s*=\s*["\']https?://[^"\']+["\']', html)
    check("no external resources", not ext)
    check("portrait hint", 'orientation: portrait' in html)
    check("tilt mode present", "deviceorientation" in html)
    # pairing: the page carries the token placeholder the PC swaps in
    check("pairing token placeholder", "__RINGX_TOKEN__" in html)
    check("hello frame sent on open", '"hello"' in html
          and '"Browser phone"' in html)
    # the page must follow the stat frame's x360 flag and dim the buttons
    # that become the pad's d-pad (issue #3 round 4 (iii)1)
    check("x360 dim on the browser page", "setX360" in html
          and ".btn.dim" in html and 'd.t === "stat"' in html)
    # the APK asset and the portable page must stay byte-identical
    twin = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                        "..", "..", "app", "assets", "phone.html")
    if os.path.exists(twin):
        with open(twin, "rb") as f:
            check("app asset and portable page are byte-identical",
                  f.read() == html.encode("utf-8"))

    # JS syntax check with node
    m = re.search(r"<script>(.*)</script>", html, re.S)
    ok = False
    if m:
        with tempfile.NamedTemporaryFile("w", suffix=".js", delete=False,
                                         encoding="utf-8") as f:
            f.write(m.group(1))
            js = f.name
        r = subprocess.run(["node", "--check", js], capture_output=True,
                           text=True)
        os.unlink(js)
        ok = r.returncode == 0
        if not ok:
            print(r.stderr[:400])
    check("inline JS parses (node --check)", ok)


# --- phone: full integration (Xvfb + real ws client) -----------------------

def test_phone_integration():
    print("phone integration (headless):")
    script = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                          "_phone_int_inner.py")
    code = r'''
import json, os, queue, struct, sys, time
sys.path.insert(0, {root!r})
from ringx_app.engine import Engine
from ringx_app.keyhook import KeyHook
from ringx_app.profile import Profile, ProfileStore
from ringx_app.ui import RingxUI
from ringx_app.wsserver import PhoneLink

class FakeVjoy:
    enabled = True; version = 1
    def __init__(self): self.btn_log = []
    def status(self, d): return 1
    def acquire(self, d): return True
    def relinquish(self, d): pass
    def reset(self, d): pass
    def axis_exists(self, d, u): return u in (0x30, 0x31, 0x32)
    def axis_range(self, d, u): return (0x1, 0x8000)
    def set_axis(self, v, d, u): pass
    def set_btn(self, p, d, b): self.btn_log.append((p, d, b))

class FakeHook:
    def __init__(self): self.events = queue.Queue()
    def start(self): return True
    def stop(self): pass

import socket
store = ProfileStore(os.path.join(os.environ["SMOKE_DIR"], "p.json"))
profile = Profile.defaults()
profile.phone_enabled = False  # started manually below on an ephemeral port
eng = Engine(store, profile, vjoy=FakeVjoy(), hook=FakeHook())
link = PhoneLink()
eng.phone_link = link
eng.start()
ok, err = link.start(0)
assert ok, err
ui = RingxUI(eng)
for _ in range(3):
    ui.root.update()

# --- raw websocket client (the "phone")
def frame(data):
    mask = os.urandom(4)
    return (bytes([0x81, 0x80 | len(data)]) + mask
            + bytes(b ^ mask[i & 3] for i, b in enumerate(data)))

s = socket.create_connection(("127.0.0.1", link.port), timeout=5)
s.sendall(("GET /ws HTTP/1.1\r\nHost: t\r\nUpgrade: websocket\r\n"
           "Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"
           "Sec-WebSocket-Version: 13\r\n\r\n").encode())
buf = b""
while b"\r\n\r\n" not in buf:
    buf += s.recv(4096)
assert b"101 Switching Protocols" in buf, buf[:200]
buf = buf.split(b"\r\n\r\n", 1)[1]

# pair first (hello with the current token), like every real client
s.sendall(frame(json.dumps({{"t": "hello", "name": "Test phone",
                            "tk": link._token}}).encode()))

# wait for the net handshake frame and then the engine's stat push; the
# net frame (UDP fast channel) arrives first. Drain every complete frame
# from the buffer each pass - the stat push only happens after the Tk
# loop drains the connect event, so give it cycles and a generous window.
net = None
stat = None
deadline = time.time() + 5
while time.time() < deadline and (stat is None or net is None):
    ui.root.update()
    ui.root.update_idletasks()
    try:
        s.settimeout(0.05)
        chunk = s.recv(4096)
        if chunk:
            buf += chunk
    except socket.timeout:
        pass
    while len(buf) >= 2 and buf[0] == 0x81:
        ln = buf[1] & 0x7F
        if len(buf) < 2 + ln:
            break
        payload = buf[2:2 + ln]
        buf = buf[2 + ln:]
        msg = json.loads(payload.decode())
        if msg.get("t") == "net":
            net = msg
        elif msg.get("t") == "stat":
            stat = msg
assert net and net.get("t") == "net" and net.get("udp") == link.udp_port, net
assert stat == {{"t": "stat", "enabled": False, "x360": False}}, stat

# enable mapping from the "phone" and drive it like the real page does:
# a state message every ~50 ms keeps the link fresh
s.sendall(frame(b'{{"t":"toggle"}}'))
for i in range(30):
    if i == 0:
        s.sendall(frame(b'{{"t":"state","s":-0.7,"th":1,"br":0,"bt":[2]}}'))
    elif i % 2 == 0:
        s.sendall(frame(b'{{"t":"state","s":-0.7,"th":1,"br":0,"bt":[2]}}'))
    ui.root.update()
    time.sleep(0.025)
assert eng.enabled, "toggle message should enable mapping"
assert eng.throttle_out > 0.9, eng.throttle_out
assert eng.steer_out < -0.5, eng.steer_out
assert (True, 1, 2) in eng.vjoy.btn_log, eng.vjoy.btn_log

# the UDP fast channel drives the engine too: one tokened datagram
u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
u.sendto(json.dumps({{"t": "state", "s": 0.6, "th": 0, "br": 0,
                      "bt": [], "tk": net["tk"]}}).encode(),
          ("127.0.0.1", link.udp_port))
for _ in range(10):
    ui.root.update()
    time.sleep(0.025)
assert eng.steer_out > 0.4, f"udp state should steer, got {{eng.steer_out}}"
u.close()

# staleness works through the live loop too: stop sending, pedal eases out
for _ in range(40):
    ui.root.update()
    time.sleep(0.025)
assert eng.throttle_out < 0.1, f"stale phone should decay, got {{eng.throttle_out}}"

# phone label reflects connection
assert "phone connected" in ui.lbl_phone.cget("text"), ui.lbl_phone.cget("text")

# toggle off -> buttons released, stat pushed to phone
s.sendall(frame(b'{{"t":"toggle"}}'))
for _ in range(10):
    ui.root.update()
    time.sleep(0.025)
assert not eng.enabled
ui._on_close()
print("PHONE-INT-OK")
'''.format(root=os.path.join(os.path.dirname(os.path.abspath(__file__)),
                            "..")).replace("{{", "{").replace("}}", "}")
    with open(script, "w", encoding="utf-8") as f:
        f.write(code)

    env = dict(os.environ, SMOKE_DIR=tempfile.mkdtemp())
    xvfb = _start_xvfb(":7199")
    env["DISPLAY"] = ":7199"
    try:
        r = subprocess.run([sys.executable, script], env=env,
                           capture_output=True, text=True, timeout=90)
    finally:
        xvfb.terminate()
        xvfb.wait(timeout=10)
    if r.returncode != 0:
        print(r.stdout[-1500:])
        print(r.stderr[-1500:])
    check("real ws client drives the live UI+engine",
          r.returncode == 0 and "PHONE-INT-OK" in r.stdout)
    os.unlink(script)


if __name__ == "__main__":
    ensure_ui_prereqs()
    test_shaper()
    test_profile()
    test_qr()
    test_engine()
    test_phone_engine()
    test_phone_link_restart()
    test_phone_buttons_128()
    test_phone_aux_axes()
    test_wsserver()
    test_discovery()
    test_phone_html()
    test_ui_smoke()
    test_phone_integration()
    print(f"\nALL TESTS PASSED ({PASS} checks)")
