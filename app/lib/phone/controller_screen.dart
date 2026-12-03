/// The driving screen: landscape, renders the active template's elements,
/// aggregates wheel/pedals/sticks/tilt into one state and pushes it to the
/// PC at ~20 Hz. Button edges are also sent immediately so taps land with
/// no 50 ms quantization.
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:sensors_plus/sensors_plus.dart';

import '../core/phone_proto.dart';
import '../core/steer_config.dart';
import '../core/templates.dart';
import 'calibration_screen.dart';
import 'design.dart';
import 'editor_screen.dart';
import 'element_skins.dart';
import 'elements.dart';
import 'input_model.dart';
import 'phone_app.dart';

class ControllerScreen extends StatefulWidget {
  const ControllerScreen({super.key});

  @override
  State<ControllerScreen> createState() => _ControllerScreenState();
}

class _ControllerScreenState extends State<ControllerScreen> {
  final inputs = ControllerInputs();

  Template? _tpl;
  int _page = 0;
  int _activeGear = -1;

  Calibration _cal = const Calibration();
  bool _tiltOn = false;
  bool _pedalsOn = false;
  double _tiltZero = 0;
  double _tiltRawX = 0;
  double _tiltFiltered = 0;
  double _tiltSteer = 0;
  double _pedalZero = 0;
  double _pedalRawY = 0;
  double _pedalFiltered = 0;
  StreamSubscription<AccelerometerEvent>? _tiltSub;

  Timer? _sendTimer;
  int _lastTickMs = 0;
  int _tickCount = 0;
  int _sendPeriodMs = 20;

  @override
  void initState() {
    super.initState();
    _cal = calibrationStore.cal;
    _tpl = templatePrefs.active;
    SystemChrome.setPreferredOrientations([
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
    phoneSession.addListener(_onSession);
    _lastTickMs = DateTime.now().millisecondsSinceEpoch;
    _restartSendTimer();
  }

  /// Send cadence: 20 ms on the WebSocket, 10 ms (100 Hz) once the UDP
  /// fast channel is up — button edges still go out immediately on top.
  void _restartSendTimer() {
    _sendPeriodMs = phoneSession.udpActive ? 10 : 20;
    _sendTimer?.cancel();
    _sendTimer =
        Timer.periodic(Duration(milliseconds: _sendPeriodMs), (_) => _send());
  }

  @override
  void dispose() {
    phoneSession.removeListener(_onSession);
    _tiltSub?.cancel();
    _sendTimer?.cancel();
    inputs.dispose();
    SystemChrome.setPreferredOrientations(DeviceOrientation.values);
    super.dispose();
  }

  void _onSession() {
    if (!phoneSession.connected && mounted) {
      Navigator.of(context).pop();
      return;
    }
    // Cadence follows the channel: faster ticks once UDP is carrying the
    // hot loop, back to 20 ms when only the WebSocket is available.
    final wanted = phoneSession.udpActive ? 10 : 20;
    if (wanted != _sendPeriodMs) _restartSendTimer();
  }

  // ---- aggregation ---------------------------------------------------------

  void _send() {
    final now = DateTime.now().millisecondsSinceEpoch;
    final dt = (now - _lastTickMs).clamp(1, 200).toDouble();
    _lastTickMs = now;

    final cfg = _cal.steer;

    // Auto-center: spring the wheel back when no finger holds it.
    if (!inputs.wheelTouched.value && !cfg.holdOnRelease && cfg.autoCenter > 0) {
      inputs.angleDeg.value = WheelMath.autoCenterStep(
          inputs.angleDeg.value, dt, cfg.autoCenter, cfg.maxAngleDeg);
    }

    // Wheel value (raw or smoothed) + tilt + sticks.
    var wheel = WheelMath.angleToValue(inputs.angleDeg.value, cfg);
    if (cfg.smoothingMs > 0 && !inputs.wheelTouched.value) {
      wheel = WheelMath.smoothStep(
          _lastWheelValue, wheel, dt, cfg.smoothingMs);
    }
    _lastWheelValue = wheel;

    final steer =
        (wheel + _tiltSteer + inputs.stickL.value.dx + inputs.stickR.value.dx)
            .clamp(-1.0, 1.0);
    final thr = _max5(inputs.gas.value, inputs.sliderGas.value,
            inputs.tiltGas.value, _up(inputs.stickL.value),
            _up(inputs.stickR.value))
        .clamp(0.0, 1.0);
    final brk = _max5(inputs.brake.value, inputs.sliderBrake.value,
            inputs.tiltBrake.value, _down(inputs.stickL.value),
            _down(inputs.stickR.value))
        .clamp(0.0, 1.0);
    _lastSteerSent = steer;
    _tickCount++;
    final aux = _auxValues();
    if (phoneSession.udpActive && _tickCount % 25 != 0) {
      // Hot loop: fire-and-forget UDP. Every 25th tick (~250 ms) one frame
      // still rides the WebSocket, keeping the fallback path warm in case
      // UDP is silently blocked.
      phoneSession.sendState(steer, thr, brk, inputs.buttons, aux);
    } else {
      phoneSession.sendStateWs(steer, thr, brk, inputs.buttons, aux);
    }
  }

  double _lastWheelValue = 0;
  double _lastSteerSent = 0;

  static double _up(Offset s) => s.dy < 0 ? -s.dy : 0;
  static double _down(Offset s) => s.dy > 0 ? s.dy : 0;
  static double _max4(double a, double b, double c, double d) {
    var m = a;
    if (b > m) m = b;
    if (c > m) m = c;
    if (d > m) m = d;
    return m;
  }

  static double _max5(double a, double b, double c, double d, double e) {
    var m = _max4(a, b, c, d);
    if (e > m) m = e;
    return m;
  }

  void _setButton(int btn, bool down) {
    inputs.setButton(btn, down);
    // Button edges go out immediately — no 50 ms quantization on taps.
    if (phoneSession.connected) {
      phoneSession.sendState(_lastSteerSent, inputs.gas.value,
          inputs.brake.value, inputs.buttons, _auxValues());
    }
  }

  /// Live custom-axis fader values (ax1..ax4), each 0..1.
  List<double> _auxValues() => [
        inputs.aux1.value,
        inputs.aux2.value,
        inputs.aux3.value,
        inputs.aux4.value,
      ];

  // ---- tilt ----------------------------------------------------------------

  /// One accelerometer subscription serves both tilt steering (x axis) and
  /// gyro pedals (y axis); it runs only while at least one is enabled.
  void _ensureSensor() {
    _tiltSub?.cancel();
    _tiltSub = null;
    _tiltSteer = 0;
    _tiltFiltered = 0;
    _pedalFiltered = 0;
    inputs.tiltGas.value = 0;
    inputs.tiltBrake.value = 0;
    if (_tiltOn) {
      _tiltZero = _tiltRawX; // recalibrate on enable
    }
    if (_pedalsOn) {
      _pedalZero = _pedalRawY;
    }
    if (_tiltOn || _pedalsOn) {
      _tiltSub = accelerometerEventStream().listen((e) {
        _tiltRawX = e.x;
        _pedalRawY = e.y;
        if (_tiltOn) {
          final cfg = _cal.tilt;
          _tiltFiltered = cfg.smoothingMs > 0
              ? WheelMath.smoothStep(
                  _tiltFiltered, e.x, 20, cfg.smoothingMs)
              : e.x;
          _tiltSteer = cfg.apply(_tiltFiltered, _tiltZero);
        }
        if (_pedalsOn) {
          final cfg = _cal.tiltPedal;
          _pedalFiltered = cfg.smoothingMs > 0
              ? WheelMath.smoothStep(
                  _pedalFiltered, e.y, 20, cfg.smoothingMs)
              : e.y;
          final (gas, brake) = cfg.apply(_pedalFiltered, _pedalZero);
          inputs.tiltGas.value = gas;
          inputs.tiltBrake.value = brake;
        }
      });
    }
  }

  void _toggleTilt(bool on) {
    _tiltOn = on;
    _ensureSensor();
    setState(() {});
  }

  void _togglePedals(bool on) {
    _pedalsOn = on;
    _ensureSensor();
    setState(() {});
  }

  // ---- UI ------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final tpl = _tpl;
    final pages = tpl?.pages ?? const <TplPage>[];
    if (_page >= pages.length) _page = 0;
    final page = pages.isEmpty ? null : pages[_page];

    return Scaffold(
      backgroundColor: kBg,
      body: SafeArea(
        child: Column(
          children: [
            _TopBar(
              session: phoneSession,
              templateName: tpl?.name ?? 'No template',
              pages: pages,
              page: _page,
              onPage: (i) => setState(() => _page = i),
              onMenu: _openMenu,
            ),
            Expanded(
              child: page == null
                  ? const Center(
                      child: Text('No template selected.',
                          style: TextStyle(color: kMuted)))
                  : LayoutBuilder(
                      builder: (context, cons) {
                        final w = cons.maxWidth;
                        final h = cons.maxHeight;
                        final short = w < h ? w : h;
                        return Stack(
                          clipBehavior: Clip.none,
                          children: [
                            for (final e in page.elements)
                              if (!e.hidden)
                                () {
                                  final bw = e.w * short;
                                  final bh = e.h * short;
                                  final child = _elementWidget(e);
                                  final body = e.rot != 0
                                      ? Transform.rotate(
                                          angle: e.rot * 3.141592653589793 / 180,
                                          child: child,
                                        )
                                      : child;
                                  return Positioned(
                                    left: e.x * w - bw / 2,
                                    top: e.y * h - bh / 2,
                                    width: bw,
                                    height: bh,
                                    child: e.opacity < 1.0
                                        ? Opacity(
                                            opacity: e.opacity, child: body)
                                        : body,
                                  );
                                }(),
                          ],
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }

  /// Fader target per axis value: (live notifier, default label, color).
  (ValueNotifier<double>, String, Color) _faderTarget(String axis) {
    switch (axis) {
      case 'brake':
        return (inputs.sliderBrake, 'BRK', kRed);
      case 'ax1':
        return (inputs.aux1, 'AX 1', kAmber);
      case 'ax2':
        return (inputs.aux2, 'AX 2', kAmber);
      case 'ax3':
        return (inputs.aux3, 'AX 3', kAmber);
      case 'ax4':
        return (inputs.aux4, 'AX 4', kAmber);
      default:
        return (inputs.sliderGas, 'THR', kGreen);
    }
  }

  Widget _elementWidget(TplElement e) {
    switch (e.kind) {
      case ElKind.wheel:
        return WheelWidget(
          angleDeg: inputs.angleDeg,
          config: _cal.steer,
          onGrab: () => inputs.wheelTouched.value = true,
          onRelease: () => inputs.wheelTouched.value = false,
          onAngle: (v) => inputs.angleDeg.value = v,
          skin: ElementSkins.skinFor(e),
        );
      case ElKind.pedalGas:
        return PedalWidget(
          value: inputs.gas,
          onPedal: (v) => inputs.gas.value = v,
          label: 'GAS',
          color: kGreen,
          config: _cal.gas,
          skin: ElementSkins.skinFor(e),
        );
      case ElKind.pedalBrake:
        return PedalWidget(
          value: inputs.brake,
          onPedal: (v) => inputs.brake.value = v,
          label: 'BRAKE',
          color: kRed,
          config: _cal.brake,
          skin: ElementSkins.skinFor(e),
        );
      case ElKind.stick:
        final isLeft = e.stickMap == 'left';
        return StickWidget(
          offset: isLeft ? inputs.stickL : inputs.stickR,
          onStick: (o) => (isLeft ? inputs.stickL : inputs.stickR).value = o,
          skin: ElementSkins.skinFor(e),
        );
      case ElKind.prnd:
        return PrndWidget(
          baseButton: e.button,
          onButton: (b) {
            _setButton(b.$1, b.$2);
            if (b.$2) {
              setState(() => _activeGear = b.$1 - e.button);
            }
          },
          activeGear: _activeGear,
          skin: ElementSkins.skinFor(e),
        );
      case ElKind.shift:
        return ValueListenableBuilder<int>(
          valueListenable: inputs.buttonsVersion,
          builder: (_, __, ___) => ShiftWidget(
            baseButton: e.button,
            onButton: (b) => _setButton(b.$1, b.$2),
            heldButtons: inputs.buttons,
            skin: ElementSkins.skinFor(e),
          ),
        );
      case ElKind.dpad:
        return ValueListenableBuilder<int>(
          valueListenable: inputs.buttonsVersion,
          builder: (_, __, ___) => DpadWidget(
            baseButton: e.button,
            onButton: (b) => _setButton(b.$1, b.$2),
            heldButtons: inputs.buttons,
            skin: ElementSkins.skinFor(e),
          ),
        );
      case ElKind.toggle:
        return ValueListenableBuilder<int>(
          valueListenable: inputs.buttonsVersion,
          builder: (_, __, ___) => ToggleWidget(
            button: e.button,
            on: inputs.buttons.contains(e.button),
            label: e.label,
            onButton: (down) => _setButton(e.button, down),
            skin: ElementSkins.skinFor(e),
          ),
        );
      case ElKind.rocker:
        return ValueListenableBuilder<int>(
          valueListenable: inputs.buttonsVersion,
          builder: (_, __, ___) => RockerWidget(
            baseButton: e.button,
            onButton: (b) => _setButton(b.$1, b.$2),
            heldButtons: inputs.buttons,
            label: e.label,
            skin: ElementSkins.skinFor(e),
          ),
        );
      case ElKind.slider:
        final (notifier, fallbackLabel, color) = _faderTarget(e.axis);
        return SliderWidget(
          value: notifier,
          onValue: (v) => notifier.value = v,
          label: e.label.isEmpty ? fallbackLabel : e.label,
          color: color,
          skin: ElementSkins.skinFor(e),
        );
      case ElKind.button:
        final color = switch (e.label) {
          'HORN' => kAmber,
          'E-BRK' => kRed,
          'SIG L' || 'SIG R' => kGreen,
          _ => kAmber,
        };
        return ValueListenableBuilder<int>(
          valueListenable: inputs.buttonsVersion,
          builder: (_, __, ___) => TouchButtonWidget(
            pressed: inputs.buttons.contains(e.button),
            label: e.label,
            color: color,
            onPressed: (down) => _setButton(e.button, down),
            skin: ElementSkins.skinFor(e),
          ),
        );
    }
  }

  Future<void> _openMenu() async {
    final action = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: kSurface,
      shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(18))),
      builder: (sheet) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Padding(padding: EdgeInsets.all(10)),
            _menuTile(Icons.screen_rotation, 'Tilt steering',
                trailing: Switch(value: _tiltOn, onChanged: _toggleTilt)),
            _menuTile(Icons.straighten, 'Re-center tilt',
                onTap: () => _tiltZero = _tiltRawX),
            _menuTile(Icons.upgrade, 'Gyro pedals (tilt = gas/brake)',
                trailing: Switch(value: _pedalsOn, onChanged: _togglePedals)),
            _menuTile(Icons.vertical_align_center, 'Re-center pedals',
                onTap: () => _pedalZero = _pedalRawY),
            const Divider(color: kLine),
            _menuTile(Icons.tune, 'Calibration & steering setup',
                onTap: () => Navigator.of(sheet).pop('cal')),
            _menuTile(Icons.edit_outlined, 'Edit layout', onTap: () {
              Navigator.of(sheet).pop('edit');
            }),
            _menuTile(Icons.dashboard_outlined, 'Switch template', onTap: () {
              Navigator.of(sheet).pop('templates');
            }),
            _menuTile(Icons.send_outlined, 'Send template to PC', onTap: () {
              Navigator.of(sheet).pop('send');
            }),
            const Divider(color: kLine),
            _menuTile(Icons.link_off, 'Disconnect', onTap: () {
              Navigator.of(sheet).pop('disconnect');
            }),
            const Padding(padding: EdgeInsets.all(10)),
          ],
        ),
      ),
    );
    if (!mounted) return;
    switch (action) {
      case 'cal':
        await Navigator.of(context).push(
            MaterialPageRoute(builder: (_) => const CalibrationScreen()));
        if (mounted) {
          setState(() => _cal = calibrationStore.cal);
        }
      case 'edit':
        await Navigator.of(context)
            .push(MaterialPageRoute(builder: (_) => const EditorScreen()));
        if (mounted) {
          setState(() => _tpl = templatePrefs.active);
        }
      case 'templates':
        await _pickTemplate();
      case 'send':
        _sendTemplateToPc();
      case 'disconnect':
        phoneSession.disconnect();
    }
  }

  Widget _menuTile(IconData icon, String label,
      {Widget? trailing, VoidCallback? onTap}) {
    return ListTile(
      leading: Icon(icon, color: kAmber, size: 20),
      title: Text(label, style: const TextStyle(fontSize: 14)),
      trailing: trailing,
      // Trailing-switch tiles pass no onTap; keep the tile enabled-looking.
      onTap: onTap ?? () {},
      dense: true,
    );
  }

  Future<void> _pickTemplate() async {
    final list = templatePrefs.templates;
    final name = await showDialog<String>(
      context: context,
      builder: (d) => SimpleDialog(
        title: const Text('Switch template'),
        children: [
          for (final t in list)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(d, t.name),
              child: Text(t.name),
            ),
        ],
      ),
    );
    if (name != null) {
      await templatePrefs.setActive(name);
      setState(() {
        _tpl = templatePrefs.active;
        _page = 0;
      });
    }
  }

  void _sendTemplateToPc() {
    final t = _tpl;
    if (t == null) return;
    phoneSession.send(TemplateMsg(t.toJson()));
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('Template sent to the PC (Templates screen).'),
        behavior: SnackBarBehavior.floating,
        duration: Duration(seconds: 2),
      ));
    }
  }
}

class _TopBar extends StatelessWidget {
  const _TopBar({
    required this.session,
    required this.templateName,
    required this.pages,
    required this.page,
    required this.onPage,
    required this.onMenu,
  });

  final PhoneSession session;
  final String templateName;
  final List<TplPage> pages;
  final int page;
  final ValueChanged<int> onPage;
  final VoidCallback onMenu;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 50,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10),
        child: Row(
          children: [
            // Engine toggle — START/STOP style.
            GestureDetector(
              onTap: session.toggleMapping,
              child: Container(
                width: 42,
                height: 42,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: session.mappingEnabled
                      ? kLedGreen.withValues(alpha: 0.22)
                      : kSurfaceHi,
                  border: Border.all(
                      color: session.mappingEnabled ? kLedGreen : kLine,
                      width: 2.5),
                ),
                child: Icon(
                  session.mappingEnabled ? Icons.stop : Icons.play_arrow,
                  color: session.mappingEnabled ? kLedGreen : kEngrave,
                  size: 24,
                ),
              ),
            ),
            const SizedBox(width: 10),
            Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(children: [
                  Container(
                    width: 6,
                    height: 6,
                    decoration:
                        BoxDecoration(shape: BoxShape.circle, color: kLedGreen),
                  ),
                  const SizedBox(width: 5),
                  const Text('PC linked',
                      style: TextStyle(fontSize: 10, color: kMuted)),
                ]),
                Text(
                  session.mappingEnabled ? 'MAPPING ON' : 'mapping off',
                  style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      color:
                          session.mappingEnabled ? kLedGreen : kMuted),
                ),
              ],
            ),
            const Spacer(),
            // Page pill ("Page 1 v").
            if (pages.length > 1)
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                decoration: BoxDecoration(
                  color: kSurfaceHi,
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(color: kLine),
                ),
                child: DropdownButtonHideUnderline(
                  child: DropdownButton<int>(
                    value: page,
                    style: const TextStyle(
                        fontSize: 11, color: Colors.white),
                    dropdownColor: kSurface,
                    icon: const Icon(Icons.expand_more,
                        size: 16, color: kAmber),
                    items: [
                      for (var i = 0; i < pages.length; i++)
                        DropdownMenuItem(
                            value: i, child: Text(pages[i].name)),
                    ],
                    onChanged: (i) {
                      if (i != null) onPage(i);
                    },
                  ),
                ),
              )
            else
              Text(templateName,
                  style: const TextStyle(fontSize: 11, color: kMuted)),
            const SizedBox(width: 6),
            IconButton(
              icon: const Icon(Icons.more_vert, size: 22, color: kEngrave),
              onPressed: onMenu,
            ),
          ],
        ),
      ),
    );
  }
}
