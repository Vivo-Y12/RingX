/// Ringx mapping engine: keyboard hook -> shaped analog axes / buttons ->
/// vJoy device. Owns the tick loop and all live state shown in the UI.
library;

import 'dart:async';

import 'package:flutter/foundation.dart';

import 'discovery.dart';
import 'keyhook.dart';
import 'phone_link.dart';
import 'phone_proto.dart';
import 'profile.dart';
import 'shaper.dart';
import 'vigem.dart';
import 'vjoy.dart';
import 'x360.dart';

/// vJoy usage candidates per Ringx axis; the first one the configured device
/// actually has wins. Defaults match a standard 8-axis vJoy device.
const Map<AxisId, List<int>> _axisCandidates = {
  AxisId.steer: [hidUsageX, hidUsageRx],
  AxisId.throttle: [hidUsageY, hidUsageRy, hidUsageSl0],
  AxisId.brake: [hidUsageZ, hidUsageRz, hidUsageSl1],
};

/// Custom-axis (fader) vJoy usage candidates by index (ax1..ax4 = 0..3).
/// Resolved after the three main axes and skipping any usage already
/// claimed, so custom axes never collide with steer/throttle/brake (or each
/// other) on odd devices. ax1/ax2 also drive the X360 right thumbstick.
const Map<int, List<int>> _auxCandidates = {
  0: [hidUsageRx, hidUsageRy],
  1: [hidUsageRy, hidUsageRz],
  2: [hidUsageRz, hidUsageSl0],
  3: [hidUsageSl0, hidUsageSl1],
};

class MapperEngine extends ChangeNotifier {
  MapperEngine({required this.store, Future<List<int>?> Function()? phonePageLoader})
      : profile = Profile.defaults(),
        _phonePageLoader = phonePageLoader;

  final ProfileStore store;
  Profile profile;
  final Future<List<int>?> Function()? _phonePageLoader;

  final KeyHook _hook = KeyHook();
  Vjoy? _vjoy;

  // ---- Xbox 360 emulation (ViGEm) ----------------------------------------

  Vigem? _vigem;
  X360Target? _x360;
  String _x360Note = '';

  Timer? _timer;
  StreamSubscription<RawKeyEvent>? _keySub;

  // ---- Phone controller (WS link + live state) ---------------------------

  PhoneLink? _phoneLink;
  DiscoveryResponder? _discovery;
  StreamSubscription<PhoneMsg>? _phoneSub;
  StreamSubscription<bool>? _phoneClientSub;
  final _templatesFromPhone =
      StreamController<Map<String, dynamic>>.broadcast();
  String? _phoneError;

  double _phoneSteer = 0;
  double _phoneTh = 0;
  double _phoneBr = 0;
  final Set<int> _phoneButtons = {};

  /// Buttons the phone source is currently holding (its own claim — the
  /// union with the keyboard's decides what reaches the device).
  final Set<int> _phonePressed = {};
  int _phoneLastSeenMs = -100000;

  final Map<AxisId, AxisShaper> _shapers = {
    for (final a in AxisId.values) a: AxisShaper(),
  };

  /// Resolved vJoy usage per axis (null when the device lacks it).
  final Map<AxisId, int> _usage = {};
  final Map<AxisId, (int, int)> _range = {};

  /// Custom-axis (fader) usages by index 0..3 (ax1..ax4), resolved after the
  /// main axes so they never collide with them.
  final Map<int, int> _auxUsage = {};
  final Map<int, (int, int)> _auxRange = {};

  /// Latest custom-axis values from the phone (ax1..ax4, each 0..1).
  final List<double> _phoneAux = [0, 0, 0, 0];

  /// Which custom axes the phone is actively driving: true for every
  /// fader that exists on its active page. An axis with no fader centers
  /// the X360 right thumbstick instead of jamming it hard left.
  final List<bool> _phoneAuxActive = [false, false, false, false];

  /// Templates pushed by the phone, newest first (raw JSON). Cached here so
  /// the Templates screen survives tab switches; the broadcast stream
  /// stays for live listeners.
  final List<Map<String, dynamic>> _phoneTemplates = [];

  final Set<int> _held = {};

  /// Buttons the keyboard source is currently holding (its own claim — a
  /// phone release must never cancel a key still being held, and vice
  /// versa; only the union of both sources reaches the device).
  final Set<int> _kbPressed = {};

  /// Buttons currently held down (phone + keyboard sources combined).
  final Set<int> _pressedButtons = {};
  final List<int> _recentKeys = [];

  bool _enabled = false;
  bool _acquired = false;
  bool _hookOk = false;
  int _lastNotifyMs = 0;
  String _vjoyNote = '';

  // ---- Live state for the UI --------------------------------------------

  /// True when the keyboard hook is installed (Windows runner only).
  bool get hookRunning => _hookOk;

  /// Raw key events, for the press-to-capture fields in the editors.
  Stream<RawKeyEvent> get keyEvents => _hook.events;

  /// True when a vJoy device is acquired and receives output.
  bool get acquired => _acquired;

  /// Human-readable vJoy state ('driver missing', 'device busy', ...).
  String get vjoyNote => _vjoyNote;

  /// vJoy interface version (0 when the driver is missing/disabled) — for
  /// the Settings diagnostics line.
  int get vjoyDriverVersion => _vjoy?.driverVersion ?? 0;

  /// True when the vJoy interface DLL and driver versions match — a
  /// mismatch is the classic "weird inputs after an update" cause.
  bool get vjoyDriverMatches => _vjoy?.driverMatches ?? false;

  /// Re-opens the vJoy/ViGEm libraries and re-acquires the devices — the
  /// "installed the driver while the app was running" fix (no restart
  /// needed).
  void rescanDevices() {
    _vjoy = Vjoy.tryOpen();
    _applyDevice();
    _vigem = Vigem.tryOpen();
    _applyX360();
    // The X360 pad may have come or gone with the rescan — a live phone
    // needs the fresh flag or its vJoy-only dimming goes stale (issue #3
    // round 4 (ii)4).
    _broadcastStat();
    notifyListeners();
  }

  /// Human-readable X360 emulation state ('', 'driver missing', ...).
  String get x360Note => _x360Note;

  /// Mapping active? (the F8 hotkey toggles this).
  bool get enabled => _enabled;

  /// Shaped outputs, -1..1 steer / 0..1 pedals.
  double get steerOut => AxisShaper.shape(_shapers[AxisId.steer]!.value,
      profile.axes[AxisId.steer] ?? const AxisConfig());
  double get throttleOut => AxisShaper.shape(_shapers[AxisId.throttle]!.value,
      profile.axes[AxisId.throttle] ?? const AxisConfig());
  double get brakeOut => AxisShaper.shape(_shapers[AxisId.brake]!.value,
      profile.axes[AxisId.brake] ?? const AxisConfig());

  /// Currently held virtual-key codes.
  Set<int> get heldKeys => Set.unmodifiable(_held);

  /// Last key-downs, newest first, capped for the dashboard badges.
  List<int> get recentKeys => List.unmodifiable(_recentKeys);

  /// Resolved vJoy usage per axis (for the status chips).
  Map<AxisId, int> get axisUsages => Map.unmodifiable(_usage);

  /// True when a phone is connected over the WebSocket link.
  bool get phoneConnected => _phoneLink?.connected ?? false;

  /// Phone label from its hello message ('Redmi Note 12', ...).
  String get phoneName => _phoneLink?.phoneName ?? 'Phone';

  /// Bound phone-link port (may differ from the requested one).
  int? get phonePort => _phoneLink?.port;

  /// True when the phone server is listening.
  bool get phoneServerRunning => _phoneLink?.running ?? false;

  /// The current pairing token ('' while the phone link is off). Rides the
  /// QR code; the phone must echo it in hello.
  String get phonePairingToken => _phoneLink?.pairingToken ?? '';

  /// Last phone-link startup error, if any.
  String? get phoneError => _phoneError;

  /// Templates pushed by the phone (raw JSON, validated by the screen).
  Stream<Map<String, dynamic>> get templatesFromPhone =>
      _templatesFromPhone.stream;

  /// The cached, newest-first list the Templates screen renders.
  List<Map<String, dynamic>> get phoneTemplates =>
      List.unmodifiable(_phoneTemplates);

  /// Forgets one template the phone pushed (Templates screen button).
  void forgetPhoneTemplate(Map<String, dynamic> raw) {
    _phoneTemplates.remove(raw);
    notifyListeners();
  }

  /// Pushes one template back to the connected phone (Templates screen
  /// "Send to phone"). The phone saves it as "From PC · <name>" and makes
  /// it active. Returns false when no phone is connected.
  bool sendTemplateToPhone(Map<String, dynamic> raw) {
    final link = _phoneLink;
    if (link == null || !link.connected) return false;
    link.send(TemplateMsg(raw));
    return true;
  }

  // ---- Lifecycle ---------------------------------------------------------

  /// Boots the engine: hook on, vJoy open + acquire, tick loop running.
  /// Safe to call on machines without vJoy (UI shows the note).
  void start() {
    _hookOk = _hook.available && _hook.start();
    if (_hookOk) _keySub = _hook.events.listen(_onKey);
    _vjoy = Vjoy.tryOpen();
    _applyDevice();
    _vigem = Vigem.tryOpen();
    _applyX360();
    _restartTimer();
    if (profile.phoneEnabled) unawaited(_startPhone());
    notifyListeners();
  }

  /// Live custom-axis outputs (ax1..ax4, each 0..1). Zero when mapping is
  /// off, the phone went stale or the axis has no fader on the active
  /// phone page — the same rule as the phone pedals.
  List<double> get auxOut => [
        for (var i = 0; i < 4; i++)
          _enabled && _phoneFresh() && _phoneAuxActive[i]
              ? _phoneAux[i].clamp(0.0, 1.0)
              : 0,
      ];

  /// True when the phone actively drives custom axis [i] (a fader for it
  /// exists on its current page).
  bool auxActive(int i) =>
      _enabled && _phoneFresh() && _phoneAuxActive[i];

  @override
  void dispose() {
    _timer?.cancel();
    _keySub?.cancel();
    _hook.dispose();
    _releaseDevice();
    _releaseX360();
    unawaited(_stopPhone());
    _templatesFromPhone.close();
    super.dispose();
  }

  /// Swaps the profile, re-acquiring the device or re-timing the loop when
  /// needed, and persists it. Returns (ok, error) from the save.
  (bool, String?) applyProfile(Profile next) {
    final old = profile;
    if (next.deviceId != old.deviceId) {
      _releaseDevice(old.deviceId); // release the OLD id before switching
    }
    profile = next;
    if (next.deviceId != old.deviceId) _applyDevice();
    if (next.tickMs != old.tickMs) _restartTimer();
    if (next.x360Enabled != old.x360Enabled) {
      _applyX360();
      // The phone dims its vJoy-only controls on this flag — tell a live
      // one the pad just plugged in/out (issue #3 round 3 (iii)4).
      _broadcastStat();
    }
    if (next.phoneEnabled != old.phoneEnabled) {
      next.phoneEnabled ? unawaited(_startPhone()) : unawaited(_stopPhone());
    } else if (next.phonePort != old.phonePort) {
      // A new port needs a new server: stop first (awaited) so _startPhone
      // doesn't return early while the old link is still around.
      unawaited(_stopPhone().then((_) => _startPhone()));
    }
    _resetOutputs();
    notifyListeners();
    return store.save(next);
  }

  /// (Re)acquires the configured vJoy device.
  void _applyDevice() {
    _releaseDevice();
    final vjoy = _vjoy;
    _usage.clear();
    _range.clear();
    _auxUsage.clear();
    _auxRange.clear();
    if (vjoy == null) {
      _vjoyNote = 'vJoy driver not found (install vJoy 2.1.9+).';
      return;
    }
    if (!vjoy.driverEnabled) {
      _vjoyNote = 'vJoy driver is not enabled.';
      return;
    }
    final id = profile.deviceId;
    final status = vjoy.deviceStatus(id);
    switch (status) {
      case VjdStat.own || VjdStat.free:
        if (!vjoy.acquire(id)) {
          _vjoyNote = 'vJoy device $id could not be acquired.';
          return;
        }
        _acquired = true;
        vjoy.reset(id);
        _vjoyNote = 'vJoy device $id acquired.';
        for (final e in _axisCandidates.entries) {
          for (final usage in e.value) {
            if (vjoy.axisExists(id, usage)) {
              _usage[e.key] = usage;
              _range[e.key] = vjoy.axisRange(id, usage);
              break;
            }
          }
        }
        // Custom axes claim whatever the main axes left free.
        for (final e in _auxCandidates.entries) {
          for (final usage in e.value) {
            if (_usage.containsValue(usage) ||
                _auxUsage.containsValue(usage)) {
              continue;
            }
            if (vjoy.axisExists(id, usage)) {
              _auxUsage[e.key] = usage;
              _auxRange[e.key] = vjoy.axisRange(id, usage);
              break;
            }
          }
        }
      case VjdStat.busy:
        _vjoyNote = 'vJoy device $id is owned by another app.';
      case VjdStat.miss:
        _vjoyNote = 'vJoy device $id is missing (enable it in vJoyConf).';
      case VjdStat.unkn:
        _vjoyNote = 'vJoy device $id status unknown.';
    }
  }

  void _releaseDevice([int? deviceId]) {
    if (_acquired) {
      _resetOutputs();
      _vjoy?.relinquish(deviceId ?? profile.deviceId);
      _acquired = false;
    }
  }

  void _restartTimer() {
    _timer?.cancel();
    _timer = Timer.periodic(Duration(milliseconds: profile.tickMs), (_) {
      _tick(profile.tickMs.toDouble());
    });
  }

  // ---- Input routing -----------------------------------------------------

  void _onKey(RawKeyEvent ev) {
    final vk = ev.vk;
    if (vk == profile.toggleVk) {
      // Only the down-transition toggles; auto-repeat must not spam it.
      if (ev.down && !_held.contains(vk)) setEnabled(!enabled);
      if (ev.down) _held.add(vk);
      if (!ev.down) _held.remove(vk);
      return;
    }
    if (ev.down && !_held.contains(vk)) {
      _recentKeys.insert(0, vk);
      if (_recentKeys.length > 12) _recentKeys.removeLast();
    }
    ev.down ? _held.add(vk) : _held.remove(vk);
    for (final b in profile.bindings) {
      if (b.vk != vk || b.act != Act.button) continue;
      // Keyboard bookkeeping is source-local; only the union write is
      // gated on mapping being on (issue #3 (iii)3).
      ev.down ? _kbPressed.add(b.button) : _kbPressed.remove(b.button);
      if (_enabled && (_acquired || _x360 != null)) _applyBtn(b.button);
    }
    _notifyThrottled(force: true);
  }

  /// Toggles mapping; when turning off, all buttons release and axes ease to
  /// neutral on the next ticks.
  void setEnabled(bool value) {
    if (_enabled == value) return;
    _enabled = value;
    if (!_enabled) _releaseAllButtons();
    notifyListeners();
    _broadcastStat();
  }

  /// One stat frame to the connected phone: mapping state + whether the
  /// X360 pad is live (the phone dims vJoy-only controls on it — issue #3
  /// round 3 (iii)4).
  void _broadcastStat() {
    _phoneLink?.send(StatMsg(enabled: _enabled, x360: _x360 != null));
  }

  /// Union-writes one button: down while EITHER source (keyboard, phone)
  /// still holds it — one source's release can never cancel the other's
  /// press (issue #3 (iii)3).
  void _applyBtn(int button) {
    final vjoy = _vjoy;
    final canVjoy = vjoy != null && _acquired;
    if (!canVjoy && _x360 == null) return; // no output device at all
    final want =
        _kbPressed.contains(button) || _phonePressed.contains(button);
    if (want == _pressedButtons.contains(button)) return;
    if (canVjoy) vjoy.setBtn(want, profile.deviceId, button);
    want ? _pressedButtons.add(button) : _pressedButtons.remove(button);
    _updateX360();
  }

  /// Drops every source's claim on every button (mapping off, profile
  /// swap) and releases them on the device.
  void _releaseAllButtons() {
    _kbPressed.clear();
    _phonePressed.clear();
    for (final btn in _pressedButtons.toList()) {
      _applyBtn(btn);
    }
  }

  /// Neutralizes outputs immediately (buttons off, axes centered).
  void _resetOutputs() {
    _releaseAllButtons();
    for (final s in _shapers.values) {
      s.reset();
    }
    final aux = auxOut;
    _writeAxes(aux);
    _updateX360(aux);
  }

  /// Public reset used by the dashboard button: neutral + reset vJoy device.
  void centerAndReset() {
    _resetOutputs();
    _vjoy?.reset(profile.deviceId);
    notifyListeners();
  }

  // ---- Tick --------------------------------------------------------------

  void _tick(double dtMs) {
    if (_enabled) {
      if (_phoneFresh()) {
        // A live phone is a real wheel: it reports position, not key state,
        // so its values bypass the keyboard ramp (curve/limit still apply).
        _shapers[AxisId.steer]!.value = _phoneSteer;
        _shapers[AxisId.throttle]!.value = _phoneTh;
        _shapers[AxisId.brake]!.value = _phoneBr;
        _applyPhoneButtons();
      } else {
        _releasePhoneButtons();
        _shapers[AxisId.steer]!
            .step(dtMs, _steerTarget(), _axisCfg(AxisId.steer));
        _shapers[AxisId.throttle]!
            .step(dtMs, _keyTarget(Act.throttle), _axisCfg(AxisId.throttle));
        _shapers[AxisId.brake]!
            .step(dtMs, _keyTarget(Act.brake), _axisCfg(AxisId.brake));
      }
    } else {
      // Ease back to neutral so the wheel visibly returns to center.
      for (final a in AxisId.values) {
        _shapers[a]!.step(dtMs, 0, _axisCfg(a));
      }
      _releasePhoneButtons();
    }
    // One aux list per tick, shared by both writers — the getter stays
    // for the UI, which reads it at its own (throttled) pace (issue #3
    // (i)6).
    final aux = auxOut;
    _writeAxes(aux);
    _updateX360(aux);
    _notifyThrottled();
  }

  // ---- Phone controller ---------------------------------------------------

  /// A phone is "fresh" for 0.5 s after its last state packet; after that
  /// the keyboard takes over again (same rule as the Python edition).
  bool _phoneFresh() => _nowMs() - _phoneLastSeenMs < 500;

  static int _nowMs() => DateTime.now().millisecondsSinceEpoch;

  void _onPhoneMsg(PhoneMsg msg) {
    switch (msg) {
      case PhoneStateMsg(
          :final steer,
          :final throttle,
          :final brake,
          :final buttons,
          :final aux):
        _phoneSteer = steer;
        _phoneTh = throttle;
        _phoneBr = brake;
        for (var i = 0; i < 4; i++) {
          _phoneAux[i] = i < aux.length ? aux[i] : 0;
          _phoneAuxActive[i] = i < aux.length;
        }
        _phoneButtons
          ..clear()
          ..addAll(buttons);
        _phoneLastSeenMs = _nowMs();
        // Buttons apply at once — no waiting for the next tick (up to
        // tickMs of extra latency on every tap).
        if (_enabled && (_acquired || _x360 != null)) {
          _applyPhoneButtons();
        }
      case ToggleMsg():
        setEnabled(!enabled);
      case HelloMsg():
        notifyListeners(); // name lands on the dashboard
      case StatMsg():
        break; // phone-bound; the receiver ignores it
      case NetMsg():
        break; // phone-bound; the UDP channel is handled inside PhoneLink
      case TemplateMsg(:final template):
        _templatesFromPhone.add(template);
        _phoneTemplates
          ..removeWhere((t) => t['name'] == template['name'])
          ..insert(0, template);
        notifyListeners();
    }
  }

  /// Presses fresh phone buttons and releases the ones it let go of. The
  /// phone owns its own claim: a button still held by the keyboard stays
  /// down when the phone releases it (issue #3 (iii)3).
  void _applyPhoneButtons() {
    final affected = {..._phonePressed, ..._phoneButtons};
    _phonePressed
      ..clear()
      ..addAll(_phoneButtons);
    for (final btn in affected) {
      _applyBtn(btn);
    }
  }

  /// Releases the phone's claims (stale phone, link off). Buttons the
  /// keyboard still holds stay down — the union decides, not the source.
  void _releasePhoneButtons() {
    final affected = _phonePressed.toList();
    _phonePressed.clear();
    for (final btn in affected) {
      _applyBtn(btn);
    }
  }

  Future<void> _startPhone() async {
    if (_phoneLink != null) return;
    // A port change restarts the link even while the server is OFF —
    // without this guard that path started the server while the
    // dashboard switch still read OFF (issue #3 round 4 (ii)2).
    if (!profile.phoneEnabled) return;
    final link = PhoneLink(pageLoader: _phonePageLoader);
    final (ok, err) = await link.start(profile.phonePort);
    if (!ok) {
      _phoneError = err;
      notifyListeners();
      return;
    }
    _phoneError = null;
    _phoneLink = link;
    _phoneSub = link.events.listen(_onPhoneMsg);
    _phoneClientSub = link.clientChanges.listen((up) {
      if (up) {
        // Confirm the pairing at once: the phone waits for this stat
        // before swapping to the controller, so a wrong code can never
        // flash the driving screen open-and-closed (issue #3 (i)2).
        _broadcastStat();
      } else {
        // Confirmed disconnect: release the buttons AND neutralize the
        // analog state at once — waiting for the 500 ms freshness timeout
        // lets the last wheel angle keep driving the car.
        _phoneButtons.clear();
        _phoneSteer = 0;
        _phoneTh = 0;
        _phoneBr = 0;
        for (var i = 0; i < 4; i++) {
          _phoneAux[i] = 0;
          _phoneAuxActive[i] = false;
        }
        _phoneLastSeenMs = -100000; // stale immediately
        _releasePhoneButtons();
        // Reset the shapers too and write their neutral output now: the
        // last shaped angle would otherwise keep riding vJoy until the
        // keyboard ramp eases it back (issue #3 round 3 (ii)6).
        for (final s in _shapers.values) {
          s.reset();
        }
        final aux = auxOut;
        _writeAxes(aux);
        _updateX360(aux);
      }
      notifyListeners();
    });
    // UDP discovery is optional: QR pairing works even when 5556 is taken.
    // Replies carry the address only, never the live pairing token — the
    // phone connects and presents the code itself (issue #3 (ii)6).
    final disco = DiscoveryResponder();
    final (dok, derr) = await disco.start(
        wsPortProvider: () => _phoneLink?.port ?? 0);
    if (dok) {
      _discovery = disco;
    } else {
      await disco.stop();
      _phoneError = derr;
    }
    notifyListeners();
  }

  Future<void> _stopPhone() async {
    await _phoneSub?.cancel();
    await _phoneClientSub?.cancel();
    _phoneSub = null;
    _phoneClientSub = null;
    _phoneButtons.clear();
    _phoneSteer = 0;
    _phoneTh = 0;
    _phoneBr = 0;
    for (var i = 0; i < 4; i++) {
      _phoneAux[i] = 0;
      _phoneAuxActive[i] = false;
    }
    _releasePhoneButtons();
    // Same rule as a phone disconnect: neutralize the shaped output now
    // (issue #3 round 3 (ii)6).
    for (final s in _shapers.values) {
      s.reset();
    }
    _writeAxes();
    _updateX360();
    await _discovery?.stop();
    _discovery = null;
    final link = _phoneLink;
    _phoneLink = null;
    await link?.stop();
    _phoneError = null;
    notifyListeners();
  }

  /// Toggles the phone server live (and persists it in the profile).
  (bool, String?) setPhoneEnabled(bool value) =>
      applyProfile(profile.copyWith(phoneEnabled: value));

  /// Toggles Xbox 360 emulation (and persists it in the profile).
  (bool, String?) setX360Enabled(bool value) =>
      applyProfile(profile.copyWith(x360Enabled: value));

  AxisConfig _axisCfg(AxisId a) => profile.axes[a] ?? const AxisConfig();

  double _steerTarget() {
    var t = 0.0;
    for (final b in profile.bindings) {
      if (!_held.contains(b.vk)) continue;
      if (b.act == Act.steerLeft) t -= 1;
      if (b.act == Act.steerRight) t += 1;
    }
    return t.clamp(-1.0, 1.0);
  }

  double _keyTarget(Act act) {
    for (final b in profile.bindings) {
      if (b.act == act && _held.contains(b.vk)) return 1;
    }
    return 0;
  }

  /// Writes the main + custom axes; [auxValues] lets a tick pass its one
  /// shared aux list instead of the getter building a fresh one per
  /// writer (issue #3 (i)6).
  void _writeAxes([List<double>? auxValues]) {
    final vjoy = _vjoy;
    if (vjoy == null || !_acquired) return;
    final id = profile.deviceId;
    _writeAxis(vjoy, id, AxisId.steer, steerOut, centered: true);
    _writeAxis(vjoy, id, AxisId.throttle, throttleOut, centered: false);
    _writeAxis(vjoy, id, AxisId.brake, brakeOut, centered: false);
    final aux = auxValues ?? auxOut;
    for (var i = 0; i < aux.length; i++) {
      _writeAuxAxis(vjoy, id, i, aux[i]);
    }
  }

  /// Custom axis (phone fader): 0..1 across the usage's own range.
  void _writeAuxAxis(Vjoy vjoy, int id, int index, double out) {
    final usage = _auxUsage[index];
    final range = _auxRange[index];
    if (usage == null || range == null) return;
    final (min, max) = range;
    final span = (max - min).toDouble();
    vjoy.setAxis((min + span * out.clamp(0.0, 1.0)).round(), id, usage);
  }

  // ---- Xbox 360 emulation ------------------------------------------------

  /// Plugs the virtual pad in/out per the profile. Missing ViGEmClient.dll
  /// or the ViGEmBus driver leaves a note for the UI and changes nothing
  /// else — vJoy keeps working either way.
  void _applyX360() {
    _releaseX360();
    if (!profile.x360Enabled) {
      _x360Note = '';
      return;
    }
    final vigem = _vigem;
    if (vigem == null) {
      _x360Note = 'ViGEm client not found (ViGEmBus driver not installed).';
      return;
    }
    final (target, why) = X360Target.connect(vigem);
    if (target == null) {
      _x360Note = why ?? 'Xbox 360 emulation unavailable.';
      return;
    }
    _x360 = target;
    _x360Note = 'Xbox 360 pad active (ViGEm).';
    _updateX360();
  }

  void _releaseX360() {
    final target = _x360;
    _x360 = null;
    if (target != null) {
      try {
        target.dispose();
      } on ArgumentError {
        // DLL was torn down underneath us; nothing to release
      }
    }
  }

  /// Pushes one full report to the virtual pad from the live state.
  /// [auxValues] lets a tick pass its one shared aux list (issue #3 (i)6).
  void _updateX360([List<double>? auxValues]) {
    final target = _x360;
    if (target == null) return;
    final aux = auxValues ?? auxOut;
    final fields = X360Report.fromState(
      steer: steerOut,
      throttle: throttleOut,
      brake: brakeOut,
      buttons: _pressedButtons,
      // Custom faders center the right thumbstick when nothing drives
      // them — 0 would mean "stuck hard up-left" (issue #3).
      aux1: auxActive(0) ? aux[0] : 0.5,
      aux2: auxActive(1) ? aux[1] : 0.5,
    );
    target.update(X360Update(
      buttons: fields.buttons,
      leftTrigger: fields.leftTrigger,
      rightTrigger: fields.rightTrigger,
      thumbLX: fields.thumbLX,
      thumbLY: fields.thumbLY,
      thumbRX: fields.thumbRX,
      thumbRY: fields.thumbRY,
    ));
  }

  void _writeAxis(Vjoy vjoy, int id, AxisId axis, double out,
      {required bool centered}) {
    final usage = _usage[axis];
    final range = _range[axis];
    if (usage == null || range == null) return;
    final (min, max) = range;
    final span = (max - min).toDouble();
    final v = centered
        ? (min + span * (out + 1) / 2).round()
        : (min + span * out.clamp(0.0, 1.0)).round();
    vjoy.setAxis(v, id, usage);
  }

  /// UI notifies coalesced to ~30 Hz so 100 Hz ticks don't rebuild widgets.
  void _notifyThrottled({bool force = false}) {
    final now = DateTime.now().millisecondsSinceEpoch;
    if (force || now - _lastNotifyMs >= 33) {
      _lastNotifyMs = now;
      notifyListeners();
    }
  }
}
