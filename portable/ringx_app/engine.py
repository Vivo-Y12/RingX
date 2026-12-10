"""Ringx mapping engine: keyboard + phone state -> shaped analog axes /
buttons -> vJoy device. Owns live state; the UI drives the loop and reads
the getters. UI-free so it can be tested headless with a fake Vjoy.
"""

import math
import time

from .keyhook import KeyHook
from .profile import AXES, Profile, ProfileStore
from .shaper import AxisShaper
from .vjoy import (STAT_BUSY, STAT_FREE, STAT_MISS, STAT_OWN, USAGE_RX,
                   USAGE_RY, USAGE_RZ, USAGE_SL0, USAGE_SL1, USAGE_X, USAGE_Y,
                   USAGE_Z, Vjoy, axis_name)

# vJoy usage candidates per Ringx axis; the first one the device actually has
# wins. Defaults match a standard 8-axis vJoy device.
AXIS_CANDIDATES = {
    "steer": [USAGE_X, USAGE_RX],
    "throttle": [USAGE_Y, USAGE_RY, USAGE_SL0],
    "brake": [USAGE_Z, USAGE_RZ, USAGE_SL1],
}

# Custom-axis (fader) usage candidates (ax1..ax4), resolved after the three
# main axes and skipping any usage already claimed, so custom axes never
# collide with steer/throttle/brake (or each other) on odd devices.
AUX_CANDIDATES = {
    "ax1": [USAGE_RX, USAGE_RY],
    "ax2": [USAGE_RY, USAGE_RZ],
    "ax3": [USAGE_RZ, USAGE_SL0],
    "ax4": [USAGE_SL0, USAGE_SL1],
}

# A phone is considered still connected for this long without packets.
PHONE_STALE_S = 0.5


def _finite(v, default=0.0):
    """float(v) with NaN/inf rejected (json.loads accepts both literals) —
    invalid numbers read as the neutral default (issue #3 round 3 (ii)4)."""
    try:
        f = float(v)
    except (TypeError, ValueError):
        return default
    return f if math.isfinite(f) else default


def _clamp01(v):
    f = _finite(v)
    return 0.0 if f < 0 else 1.0 if f > 1 else f


class Engine:
    def __init__(self, store: ProfileStore, profile: Profile,
                 vjoy=None, hook=None):
        self.store = store
        self.profile = profile
        self.vjoy = vjoy
        self.hook = hook or KeyHook()
        self.enabled = False
        self.acquired = False
        self.hook_running = False
        self.note = ""
        self.usages = {}   # axis -> vJoy usage
        self.ranges = {}   # axis -> (min, max)
        self.aux_usages = {}  # "ax1".."ax4" -> vJoy usage (phone faders)
        self.aux_ranges = {}  # "ax1".."ax4" -> (min, max)
        self.held = set()
        self.pressed_buttons = set()
        # Per-source button claims: the device write is the union, so a
        # phone release can never cancel a button the keyboard still
        # holds, and vice versa (issue #3 round 3 (ii)3, receiver-app
        # parity).
        self._kb_buttons = set()
        self.recent_keys = []
        self._shapers = {a: AxisShaper() for a in AXES}
        # Phone controller state (fed by the WS server via on_phone_event).
        self.phone_link = None
        self.phone_connected = False
        self._phone = {"fresh_until": 0.0, "steer": 0.0, "throttle": 0.0,
                       "brake": 0.0, "aux": [0.0, 0.0, 0.0, 0.0]}
        self._phone_buttons = set()

    # ---- lifecycle ---------------------------------------------------------

    def start(self):
        """Boot: hook on, vJoy open + acquire, phone server if enabled."""
        self.hook_running = self.hook.start()
        self.vjoy = self.vjoy if self.vjoy is not None else Vjoy.open()
        self._apply_device()
        if self.phone_link is not None and self.profile.phone_enabled:
            self.phone_link.start(self.profile.phone_port)

    def stop(self):
        self.hook.stop()
        if self.phone_link is not None:
            self.phone_link.stop()
        self._release_device()

    def apply_profile(self, profile):
        """Swap profile (re-acquire device if needed), persist, return (ok, err)."""
        old = self.profile
        if profile.device_id != old.device_id:
            self._release_device(old.device_id)  # release the OLD id first
        self.profile = profile
        if profile.device_id != old.device_id:
            self._apply_device()
        # A port or enable change needs a new server, same as the receiver
        # app: restart the link so the new port answers without a restart.
        if (profile.phone_port != old.phone_port
                or profile.phone_enabled != old.phone_enabled):
            if self.phone_link is not None:
                self.phone_link.stop()
                if profile.phone_enabled:
                    self.phone_link.start(profile.phone_port)
        self._reset_outputs()
        return self.store.save(profile)

    def _apply_device(self):
        self._release_device()
        self.usages.clear()
        self.ranges.clear()
        self.aux_usages.clear()
        self.aux_ranges.clear()
        vjoy, dev = self.vjoy, self.profile.device_id
        if vjoy is None:
            self.note = ("vJoy driver not found - run drivers\\vJoySetup.exe "
                         "once, then restart Ringx.")
            return
        if not vjoy.enabled:
            self.note = "vJoy driver is not enabled."
            return
        status = vjoy.status(dev)
        if status in (STAT_OWN, STAT_FREE):
            if not vjoy.acquire(dev):
                self.note = f"vJoy device {dev} could not be acquired."
                return
            self.acquired = True
            vjoy.reset(dev)
            self.note = f"vJoy device {dev} acquired."
            for axis, candidates in AXIS_CANDIDATES.items():
                for usage in candidates:
                    if vjoy.axis_exists(dev, usage):
                        self.usages[axis] = usage
                        self.ranges[axis] = vjoy.axis_range(dev, usage)
                        break
            # Custom axes claim whatever the main axes left free.
            for axis, candidates in AUX_CANDIDATES.items():
                for usage in candidates:
                    if (usage in self.usages.values()
                            or usage in self.aux_usages.values()):
                        continue
                    if vjoy.axis_exists(dev, usage):
                        self.aux_usages[axis] = usage
                        self.aux_ranges[axis] = vjoy.axis_range(dev, usage)
                        break
        elif status == STAT_BUSY:
            self.note = f"vJoy device {dev} is owned by another app."
        elif status == STAT_MISS:
            self.note = (f"vJoy device {dev} is missing "
                         f"(enable it in vJoyConf).")
        else:
            self.note = f"vJoy device {dev} status unknown."

    def _release_device(self, device_id=None):
        if self.acquired and self.vjoy is not None:
            self._reset_outputs()
            self.vjoy.relinquish(
                self.profile.device_id if device_id is None else device_id)
            self.acquired = False

    # ---- input -------------------------------------------------------------

    def on_key(self, vk, down):
        if vk == self.profile.toggle_vk:
            # Only the down-transition toggles; auto-repeat must not spam it.
            if down and vk not in self.held:
                self.set_enabled(not self.enabled)
            self.held.add(vk) if down else self.held.discard(vk)
            return
        if down and vk not in self.held:
            self.recent_keys.insert(0, vk)
            del self.recent_keys[12:]
        self.held.add(vk) if down else self.held.discard(vk)
        if self.enabled and self.acquired:
            for b in self.profile.bindings:
                if b.vk == vk and b.act == "button":
                    if down:
                        self._kb_buttons.add(b.button)
                    else:
                        self._kb_buttons.discard(b.button)
                    self._refresh_button(b.button)

    def set_enabled(self, value):
        if self.enabled == value:
            return
        self.enabled = value
        if not value:
            # Mapping off drops every source's claim (receiver-app parity).
            self._kb_buttons.clear()
            self._phone_buttons.clear()
            for btn in list(self.pressed_buttons):
                self._refresh_button(btn)
        else:
            # Buttons already held on the phone (if it is live) come through.
            if self._phone_fresh():
                for btn in sorted(self._phone_buttons):
                    self._refresh_button(btn)
        self._push_stat()

    # ---- phone controller --------------------------------------------------

    def on_phone_event(self, kind, payload):
        """Single entry point for phone-link events (drained by the UI loop)."""
        if kind == "state":
            self._apply_phone_state(payload if isinstance(payload, dict)
                                    else {})
        elif kind == "toggle":
            self.set_enabled(not self.enabled)
        elif kind == "connect":
            self.phone_connected = True
            self._push_stat()
        elif kind == "disconnect":
            self.phone_connected = False
            # Same instant-reset rule as the receiver app: analog values and
            # freshness drop now, not after the stale window lapses.
            self._phone["fresh_until"] = 0.0
            self._phone["steer"] = 0.0
            self._phone["throttle"] = 0.0
            self._phone["brake"] = 0.0
            self._phone["aux"] = [0.0, 0.0, 0.0, 0.0]
            self._release_phone_buttons()
            # Reset the shapers too and write their neutral output now —
            # the last phone angle would otherwise keep riding vJoy until
            # the keyboard ramp eases it off (issue #3 round 3 (ii)6).
            for s in self._shapers.values():
                s.reset()
            self._write_axes()

    def _apply_phone_state(self, msg):
        # NaN/inf never reach the shapers (json.loads accepts the literals,
        # and NaN steering would clamp to full-right) — invalid numbers
        # read as neutral (issue #3 round 3 (ii)4).
        steer = max(-1.0, min(1.0, _finite(msg.get("s", 0))))
        self._phone["steer"] = steer
        self._phone["throttle"] = _clamp01(msg.get("th"))
        self._phone["brake"] = _clamp01(msg.get("br"))
        # Custom-axis faders (ax1..ax4): absent field -> all zero, junk
        # entries -> 0, over-long lists cut to four (same clamping rule as
        # the receiver app).
        aux = [0.0, 0.0, 0.0, 0.0]
        if isinstance(msg.get("ax"), list):
            for i, v in enumerate(msg["ax"][:4]):
                aux[i] = _clamp01(v)
        self._phone["aux"] = aux
        self._phone["fresh_until"] = time.monotonic() + PHONE_STALE_S
        buttons = set()
        if isinstance(msg.get("bt"), list):
            for b in msg["bt"]:
                try:
                    n = int(b)
                # OverflowError: int(float('inf')) — json.loads accepts the
                # 1e999 literal, and it must not kill the event loop
                # (issue #3 round 4 (i)4).
                except (TypeError, ValueError, OverflowError):
                    continue
                # vJoy's full button space; same 1..128 rule as the receiver
                # app, so the Truck layout's HORN (33) / LIGHT (34) and every
                # other button land on their own vJoy button.
                if 1 <= n <= 128:
                    buttons.add(n)
        affected = buttons | self._phone_buttons
        self._phone_buttons = buttons
        if self.enabled and self.acquired:
            for btn in affected:
                self._refresh_button(btn)

    def _release_phone_buttons(self):
        affected = self._phone_buttons
        self._phone_buttons = set()
        for btn in affected:
            self._refresh_button(btn)

    def _refresh_button(self, button):
        """One device write from the union of both sources — a release
        from one side cannot cancel a press the other still holds (issue
        #3 round 3 (ii)3)."""
        if self.vjoy is None or not self.acquired:
            return
        want = button in self._kb_buttons or button in self._phone_buttons
        if want == (button in self.pressed_buttons):
            return
        self.vjoy.set_btn(want, self.profile.device_id, button)
        self.pressed_buttons.add(button) if want \
            else self.pressed_buttons.discard(button)

    def _phone_fresh(self):
        return time.monotonic() < self._phone["fresh_until"]

    def set_phone_enabled(self, value):
        """Start/stop the phone server live; returns (ok, error_or_None)."""
        self.profile.phone_enabled = bool(value)
        ok, err = self.store.save(self.profile)
        if self.phone_link is not None:
            if value:
                ok2, err2 = self.phone_link.start(self.profile.phone_port)
                if not ok2:
                    return False, err2
            else:
                self.phone_link.stop()
        return ok, err

    def _push_stat(self):
        if self.phone_link is not None:
            self.phone_link.send_stat(self.enabled)

    def center_reset(self):
        self._reset_outputs()
        if self.vjoy is not None and self.acquired:
            self.vjoy.reset(self.profile.device_id)

    def _reset_outputs(self):
        self._kb_buttons.clear()
        self._phone_buttons.clear()
        for btn in list(self.pressed_buttons):
            self._refresh_button(btn)
        for s in self._shapers.values():
            s.reset()
        self._write_axes()

    # ---- tick --------------------------------------------------------------

    def tick(self, dt_ms):
        phone_live = self.enabled and self._phone_fresh()
        if phone_live:
            # Raw phone values — steer_out shapes each axis exactly once
            # (matching throttle/brake here and the receiver app's tick).
            # Storing an already-shaped steer doubled the curve, squared
            # steer_limit and doubled neutral_offset (issue #3 round 4 (ii)1).
            self._shapers["steer"].value = self._phone["steer"]
            self._shapers["throttle"].value = self._phone["throttle"]
            self._shapers["brake"].value = self._phone["brake"]
        elif self.enabled:
            self._shapers["steer"].step(dt_ms, self._steer_target(),
                                        self.profile.axes["steer"])
            self._shapers["throttle"].step(dt_ms, self._act_target("throttle"),
                                           self.profile.axes["throttle"])
            self._shapers["brake"].step(dt_ms, self._act_target("brake"),
                                        self.profile.axes["brake"])
        else:
            for axis in AXES:
                self._shapers[axis].step(dt_ms, 0, self.profile.axes[axis])
        if not self._phone_fresh() and self._phone_buttons:
            self._release_phone_buttons()
        self._write_axes()

    def _steer_target(self):
        t = 0
        for b in self.profile.bindings:
            if b.vk in self.held:
                if b.act == "steer_left":
                    t -= 1
                elif b.act == "steer_right":
                    t += 1
        return max(-1, min(1, t))

    def _act_target(self, act):
        for b in self.profile.bindings:
            if b.act == act and b.vk in self.held:
                return 1
        return 0

    # ---- output ------------------------------------------------------------

    @property
    def steer_out(self):
        return AxisShaper.shape(self._shapers["steer"].value,
                                 self.profile.axes["steer"])

    @property
    def throttle_out(self):
        return AxisShaper.shape(self._shapers["throttle"].value,
                                self.profile.axes["throttle"])

    @property
    def brake_out(self):
        return AxisShaper.shape(self._shapers["brake"].value,
                                self.profile.axes["brake"])

    @property
    def aux_out(self):
        """Custom fader axes (ax1..ax4, 0..1 each). Zero when mapping is off
        or the phone went stale - same rule as the phone pedals."""
        if not (self.enabled and self._phone_fresh()):
            return [0.0, 0.0, 0.0, 0.0]
        return [max(0.0, min(1.0, v)) for v in self._phone["aux"]]

    def _write_axes(self):
        vjoy, dev = self.vjoy, self.profile.device_id
        if vjoy is None or not self.acquired:
            return
        self._write_axis(vjoy, dev, "steer", self.steer_out, centered=True)
        self._write_axis(vjoy, dev, "throttle", self.throttle_out,
                         centered=False)
        self._write_axis(vjoy, dev, "brake", self.brake_out, centered=False)
        aux = self.aux_out
        for i, axis in enumerate(AUX_CANDIDATES):
            self._write_aux_axis(vjoy, dev, axis, aux[i])

    def _write_aux_axis(self, vjoy, dev, axis, out):
        """Custom axis (phone fader): 0..1 across the usage's own range."""
        usage = self.aux_usages.get(axis)
        rng = self.aux_ranges.get(axis)
        if usage is None or rng is None:
            return
        lo, hi = rng
        v = round(lo + (hi - lo) * max(0.0, min(1.0, out)))
        vjoy.set_axis(v, dev, usage)

    def _write_axis(self, vjoy, dev, axis, out, centered):
        usage = self.usages.get(axis)
        rng = self.ranges.get(axis)
        if usage is None or rng is None:
            return
        lo, hi = rng
        span = hi - lo
        if centered:
            v = round(lo + span * (out + 1) / 2)
        else:
            v = round(lo + span * max(0.0, min(1.0, out)))
        vjoy.set_axis(v, dev, usage)

    def axis_summary(self):
        """For the dashboard status line, e.g. 'X/Y/Z'."""
        return "/".join(axis_name(self.usages[a]) if a in self.usages else "-"
                        for a in AXES)
