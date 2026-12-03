/// Calibration & steering setup: live wheel preview driven by a real
/// [WheelWidget] with a drag-anywhere test pad, plus every steering, pedal
/// and tilt setting. Changes apply immediately and persist.
library;

import 'dart:async';

import 'package:flutter/material.dart';

import '../core/steer_config.dart';
import 'design.dart';
import 'elements.dart';
import 'phone_app.dart';

class CalibrationScreen extends StatefulWidget {
  const CalibrationScreen({super.key});

  @override
  State<CalibrationScreen> createState() => _CalibrationScreenState();
}

class _CalibrationScreenState extends State<CalibrationScreen> {
  late Calibration _cal;
  late ValueNotifier<double> _angle;
  bool _touched = false;
  Timer? _spring;

  @override
  void initState() {
    super.initState();
    _cal = calibrationStore.cal;
    _angle = ValueNotifier(0);
    // Auto-center the preview wheel exactly like the driving screen does.
    _spring = Timer.periodic(const Duration(milliseconds: 20), (_) {
      final cfg = _cal.steer;
      if (!_touched && !cfg.holdOnRelease && cfg.autoCenter > 0) {
        _angle.value = WheelMath.autoCenterStep(
            _angle.value, 20, cfg.autoCenter, cfg.maxAngleDeg);
      }
    });
  }

  @override
  void dispose() {
    _spring?.cancel();
    _angle.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    await calibrationStore.save(_cal);
    if (mounted) setState(() {});
  }

  void _updateSteer(SteerConfig cfg) {
    _cal = _cal.copyWith(steer: cfg);
    _save();
  }

  void _updateGas(PedalConfig cfg) {
    _cal = _cal.copyWith(gas: cfg);
    _save();
  }

  void _updateBrake(PedalConfig cfg) {
    _cal = _cal.copyWith(brake: cfg);
    _save();
  }

  void _updateTilt(TiltConfig cfg) {
    _cal = _cal.copyWith(tilt: cfg);
    _save();
  }

  void _updateTiltPedal(TiltPedalConfig cfg) {
    _cal = _cal.copyWith(tiltPedal: cfg);
    _save();
  }

  @override
  Widget build(BuildContext context) {
    final s = _cal.steer;
    return Scaffold(
      backgroundColor: kBg,
      appBar: AppBar(
        backgroundColor: kSurface,
        title: const Text('Calibration'),
        actions: [
          TextButton(
            onPressed: () async {
              _cal = const Calibration();
              await _save();
            },
            child: const Text('Reset all'),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(12),
        children: [
          _Section(
            icon: Icons.radio_button_checked,
            title: 'Steering wheel',
            child: Column(
              children: [
                SizedBox(
                  height: 210,
                  child: Row(
                    children: [
                      Expanded(
                        child: Padding(
                          padding: const EdgeInsets.all(6),
                          child: WheelWidget(
                            angleDeg: _angle,
                            config: s,
                            onGrab: () => _touched = true,
                            onRelease: () => _touched = false,
                            onAngle: (v) => _angle.value = v,
                          ),
                        ),
                      ),
                      SizedBox(
                        width: 86,
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            ValueListenableBuilder<double>(
                              valueListenable: _angle,
                              builder: (_, deg, __) => _LiveStat(
                                  label: 'ANGLE',
                                  value: '${deg.abs().round()}°'),
                            ),
                            ValueListenableBuilder<double>(
                              valueListenable: _angle,
                              builder: (_, deg, __) => _LiveStat(
                                  label: 'OUTPUT',
                                  value: WheelMath.angleToValue(deg, s)
                                      .toStringAsFixed(2)),
                            ),
                            TextButton.icon(
                              onPressed: () => _angle.value = 0,
                              icon: const Icon(Icons.restart_alt,
                                  size: 15, color: kAmber),
                              label: const Text('Center',
                                  style: TextStyle(fontSize: 11)),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 4),
                const Text(
                    'Drag the wheel to test. Release to feel auto-centering.',
                    style: TextStyle(fontSize: 11, color: kMuted)),
              ],
            ),
          ),
          _Section(
            icon: Icons.speed,
            title: 'Steering response',
            child: Column(children: [
              _Slider(
                label: 'Max rotation',
                value: s.maxAngleDeg,
                min: 90,
                max: 900,
                divisions: 27,
                display: '${s.maxAngleDeg.round()}°',
                onChanged: (v) => _updateSteer(
                    s.copyWith(maxAngleDeg: v)),
              ),
              _Slider(
                label: 'Sensitivity',
                value: s.sensitivity,
                min: 0.3,
                max: 3.0,
                divisions: 27,
                display: 'x${s.sensitivity.toStringAsFixed(1)}',
                onChanged: (v) =>
                    _updateSteer(s.copyWith(sensitivity: v)),
              ),
              _Slider(
                label: 'Deadzone',
                value: s.deadzoneDeg,
                min: 0,
                max: 15,
                divisions: 15,
                display: '${s.deadzoneDeg.round()}°',
                onChanged: (v) =>
                    _updateSteer(s.copyWith(deadzoneDeg: v)),
              ),
              _Slider(
                label: 'Center offset',
                value: s.centerOffsetDeg,
                min: -15,
                max: 15,
                divisions: 30,
                display: '${s.centerOffsetDeg.round()}°',
                onChanged: (v) =>
                    _updateSteer(s.copyWith(centerOffsetDeg: v)),
              ),
              _CurveRow(
                value: s.curve,
                onChanged: (c) => _updateSteer(s.copyWith(curve: c)),
              ),
            ]),
          ),
          _Section(
            icon: Icons.replay,
            title: 'Release behavior',
            child: Column(children: [
              _Slider(
                label: 'Auto-center strength',
                value: s.autoCenter,
                min: 0,
                max: 1,
                divisions: 20,
                display: s.autoCenter == 0
                    ? 'off'
                    : '${(s.autoCenter * 100).round()}%',
                onChanged: (v) =>
                    _updateSteer(s.copyWith(autoCenter: v)),
              ),
              _SwitchRow(
                label: 'Hold angle on release',
                subtitle: 'Keep steering when the finger lifts '
                    '(drift style); ignores auto-center.',
                value: s.holdOnRelease,
                onChanged: (v) =>
                    _updateSteer(s.copyWith(holdOnRelease: v)),
              ),
              _SwitchRow(
                label: 'Invert steering',
                value: s.invert,
                onChanged: (v) => _updateSteer(s.copyWith(invert: v)),
              ),
              _SwitchRow(
                label: 'Haptic tick at full lock',
                value: s.haptics,
                onChanged: (v) => _updateSteer(s.copyWith(haptics: v)),
              ),
              _Slider(
                label: 'Output smoothing',
                value: s.smoothingMs.toDouble(),
                min: 0,
                max: 150,
                divisions: 15,
                display: s.smoothingMs == 0
                    ? 'off (raw)'
                    : '${s.smoothingMs} ms',
                onChanged: (v) =>
                    _updateSteer(s.copyWith(smoothingMs: v.round())),
              ),
            ]),
          ),
          _Section(
            icon: Icons.keyboard_double_arrow_up,
            title: 'Throttle pedal',
            child: Column(children: [
              _Slider(
                label: 'Sensitivity',
                value: _cal.gas.sensitivity,
                min: 0.3,
                max: 3.0,
                divisions: 27,
                display: 'x${_cal.gas.sensitivity.toStringAsFixed(1)}',
                onChanged: (v) =>
                    _updateGas(_cal.gas.copyWith(sensitivity: v)),
              ),
              _Slider(
                label: 'Travel start',
                value: _cal.gas.minRange,
                min: 0,
                max: 0.4,
                divisions: 20,
                display: '${(_cal.gas.minRange * 100).round()}%',
                onChanged: (v) =>
                    _updateGas(_cal.gas.copyWith(minRange: v)),
              ),
              _SwitchRow(
                label: 'Hold value on release',
                subtitle: 'Off = spring to zero like a real pedal.',
                value: _cal.gas.holdOnRelease,
                onChanged: (v) =>
                    _updateGas(_cal.gas.copyWith(holdOnRelease: v)),
              ),
              _CurveRow(
                value: _cal.gas.curve,
                onChanged: (c) => _updateGas(_cal.gas.copyWith(curve: c)),
              ),
            ]),
          ),
          _Section(
            icon: Icons.keyboard_double_arrow_down,
            title: 'Brake pedal',
            child: Column(children: [
              _Slider(
                label: 'Sensitivity',
                value: _cal.brake.sensitivity,
                min: 0.3,
                max: 3.0,
                divisions: 27,
                display: 'x${_cal.brake.sensitivity.toStringAsFixed(1)}',
                onChanged: (v) =>
                    _updateBrake(_cal.brake.copyWith(sensitivity: v)),
              ),
              _Slider(
                label: 'Travel start',
                value: _cal.brake.minRange,
                min: 0,
                max: 0.4,
                divisions: 20,
                display: '${(_cal.brake.minRange * 100).round()}%',
                onChanged: (v) =>
                    _updateBrake(_cal.brake.copyWith(minRange: v)),
              ),
              _SwitchRow(
                label: 'Hold value on release',
                subtitle: 'Off = spring to zero like a real pedal.',
                value: _cal.brake.holdOnRelease,
                onChanged: (v) =>
                    _updateBrake(_cal.brake.copyWith(holdOnRelease: v)),
              ),
              _CurveRow(
                value: _cal.brake.curve,
                onChanged: (c) =>
                    _updateBrake(_cal.brake.copyWith(curve: c)),
              ),
            ]),
          ),
          _Section(
            icon: Icons.screen_rotation,
            title: 'Tilt steering',
            child: Column(children: [
              _Slider(
                label: 'Tilt for full lock',
                value: _cal.tilt.rangeDeg,
                min: 15,
                max: 60,
                divisions: 9,
                display: '${_cal.tilt.rangeDeg.round()}°',
                onChanged: (v) =>
                    _updateTilt(_cal.tilt.copyWith(rangeDeg: v)),
              ),
              _Slider(
                label: 'Sensitivity',
                value: _cal.tilt.sensitivity,
                min: 0.5,
                max: 2.5,
                divisions: 20,
                display: 'x${_cal.tilt.sensitivity.toStringAsFixed(1)}',
                onChanged: (v) =>
                    _updateTilt(_cal.tilt.copyWith(sensitivity: v)),
              ),
              _Slider(
                label: 'Smoothing',
                value: _cal.tilt.smoothingMs.toDouble(),
                min: 0,
                max: 200,
                divisions: 20,
                display: _cal.tilt.smoothingMs == 0
                    ? 'off'
                    : '${_cal.tilt.smoothingMs} ms',
                onChanged: (v) =>
                    _updateTilt(_cal.tilt.copyWith(smoothingMs: v.round())),
              ),
              _SwitchRow(
                label: 'Invert tilt',
                value: _cal.tilt.invert,
                onChanged: (v) =>
                    _updateTilt(_cal.tilt.copyWith(invert: v)),
              ),
            ]),
          ),
          _Section(
            icon: Icons.upgrade,
            title: 'Gyro pedals',
            child: Column(children: [
              const Text(
                  'Enable from the drive menu (⋮ → Gyro pedals). Tilt the '
                  'phone\'s top edge up for gas, down for brake.',
                  style: TextStyle(fontSize: 11, color: kMuted)),
              _Slider(
                label: 'Tilt for full',
                value: _cal.tiltPedal.rangeDeg,
                min: 15,
                max: 60,
                divisions: 9,
                display: '${_cal.tiltPedal.rangeDeg.round()}°',
                onChanged: (v) => _updateTiltPedal(
                    _cal.tiltPedal.copyWith(rangeDeg: v)),
              ),
              _Slider(
                label: 'Sensitivity',
                value: _cal.tiltPedal.sensitivity,
                min: 0.5,
                max: 2.5,
                divisions: 20,
                display: 'x${_cal.tiltPedal.sensitivity.toStringAsFixed(1)}',
                onChanged: (v) => _updateTiltPedal(
                    _cal.tiltPedal.copyWith(sensitivity: v)),
              ),
              _Slider(
                label: 'Smoothing',
                value: _cal.tiltPedal.smoothingMs.toDouble(),
                min: 0,
                max: 200,
                divisions: 20,
                display: _cal.tiltPedal.smoothingMs == 0
                    ? 'off'
                    : '${_cal.tiltPedal.smoothingMs} ms',
                onChanged: (v) => _updateTiltPedal(
                    _cal.tiltPedal.copyWith(smoothingMs: v.round())),
              ),
              _SwitchRow(
                label: 'Swap gas and brake',
                value: _cal.tiltPedal.invert,
                onChanged: (v) => _updateTiltPedal(
                    _cal.tiltPedal.copyWith(invert: v)),
              ),
            ]),
          ),
          const SizedBox(height: 20),
        ],
      ),
    );
  }
}

class _Section extends StatelessWidget {
  const _Section({required this.icon, required this.title, required this.child});

  final IconData icon;
  final String title;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: kSurface,
        borderRadius: BorderRadius.circular(kRadius),
        border: Border.all(color: kLine),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            Icon(icon, size: 16, color: kAmber),
            const SizedBox(width: 8),
            Text(title,
                style: const TextStyle(
                    fontSize: 13, fontWeight: FontWeight.w700)),
          ]),
          const SizedBox(height: 6),
          child,
        ],
      ),
    );
  }
}

class _Slider extends StatelessWidget {
  const _Slider({
    required this.label,
    required this.value,
    required this.min,
    required this.max,
    required this.divisions,
    required this.display,
    required this.onChanged,
  });

  final String label;
  final double value;
  final double min;
  final double max;
  final int divisions;
  final String display;
  final ValueChanged<double> onChanged;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        SizedBox(
            width: 110,
            child: Text(label,
                style: const TextStyle(fontSize: 11, color: kEngrave))),
        Expanded(
          child: SliderTheme(
            data: const SliderThemeData(
                trackHeight: 3,
                thumbShape: RoundSliderThumbShape(enabledThumbRadius: 7)),
            child: Slider(
              min: min,
              max: max,
              divisions: divisions,
              value: value.clamp(min, max),
              activeColor: kAmber,
              onChanged: onChanged,
            ),
          ),
        ),
        SizedBox(
            width: 52,
            child: Text(display,
                textAlign: TextAlign.end,
                style: const TextStyle(
                    fontSize: 10.5, fontWeight: FontWeight.w600))),
      ],
    );
  }
}

class _SwitchRow extends StatelessWidget {
  const _SwitchRow({
    required this.label,
    required this.value,
    required this.onChanged,
    this.subtitle,
  });

  final String label;
  final String? subtitle;
  final bool value;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    return SwitchListTile(
      value: value,
      onChanged: onChanged,
      activeThumbColor: kAmber,
      dense: true,
      contentPadding: EdgeInsets.zero,
      title: Text(label, style: const TextStyle(fontSize: 12)),
      subtitle: subtitle == null
          ? null
          : Text(subtitle!, style: const TextStyle(fontSize: 10, color: kMuted)),
    );
  }
}

class _CurveRow extends StatelessWidget {
  const _CurveRow({required this.value, required this.onChanged});

  final WheelCurve value;
  final ValueChanged<WheelCurve> onChanged;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text('Response curve',
            style: TextStyle(fontSize: 11, color: kEngrave)),
        const SizedBox(height: 4),
        SegmentedButton<WheelCurve>(
          segments: [
            for (final c in WheelCurve.values)
              ButtonSegment(value: c, label: Text(_short(c))),
          ],
          selected: {value},
          onSelectionChanged: (s) => onChanged(s.first),
          showSelectedIcon: false,
          style: ButtonStyle(
            visualDensity: VisualDensity.compact,
            textStyle: const WidgetStatePropertyAll(
                TextStyle(fontSize: 11)),
          ),
        ),
      ],
    );
  }

  static String _short(WheelCurve c) => switch (c) {
        WheelCurve.linear => 'Linear',
        WheelCurve.smooth => 'Smooth',
        WheelCurve.aggressive => 'Aggressive',
      };
}

class _LiveStat extends StatelessWidget {
  const _LiveStat({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final active = value != '0°' && value != '0.00';
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.symmetric(vertical: 4, horizontal: 4),
      padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 6),
      decoration: BoxDecoration(
        color: kBg,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: active ? kLedGreen : kLine),
      ),
      child: Column(
        children: [
          Text(label,
              style: const TextStyle(
                  fontSize: 8.5,
                  letterSpacing: 1,
                  color: kMuted)),
          Text(value,
              style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w800,
                  color: active ? kLedGreen : Colors.white70)),
        ],
      ),
    );
  }
}
