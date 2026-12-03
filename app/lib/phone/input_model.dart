/// Live controller state shared by the driving screen's elements.
///
/// Every channel is a [ValueNotifier] the element widgets paint from
/// directly (painters subscribe via `super(repaint:)`), so finger movement
/// repaints at full frame rate with zero widget rebuilds. The 20 Hz network
/// timer (and button-edge sends) just read the current values.
library;

import 'dart:ui' show Offset;

import 'package:flutter/foundation.dart';

class ControllerInputs {
  /// Wheel angle in degrees, clamped by the wheel widget to the configured
  /// lock range.
  final ValueNotifier<double> angleDeg = ValueNotifier(0);

  /// Whether a finger is currently on the wheel.
  final ValueNotifier<bool> wheelTouched = ValueNotifier(false);

  final ValueNotifier<double> gas = ValueNotifier(0);
  final ValueNotifier<double> brake = ValueNotifier(0);
  final ValueNotifier<double> sliderGas = ValueNotifier(0);
  final ValueNotifier<double> sliderBrake = ValueNotifier(0);

  /// Gyroscope pedals: vertical tilt gas/brake (steer_config.TiltPedalConfig).
  final ValueNotifier<double> tiltGas = ValueNotifier(0);
  final ValueNotifier<double> tiltBrake = ValueNotifier(0);

  /// Custom-axis faders (ax1..ax4), each 0..1 — ride the state frame's
  /// 'ax' array to the receiver, which maps them onto free vJoy axes.
  final ValueNotifier<double> aux1 = ValueNotifier(0);
  final ValueNotifier<double> aux2 = ValueNotifier(0);
  final ValueNotifier<double> aux3 = ValueNotifier(0);
  final ValueNotifier<double> aux4 = ValueNotifier(0);

  final ValueNotifier<Offset> stickL = ValueNotifier(Offset.zero);
  final ValueNotifier<Offset> stickR = ValueNotifier(Offset.zero);

  final Set<int> buttons = <int>{};

  /// Bumped on every button change so button/paddle/d-pad/toggle widgets can
  /// rebuild their pressed highlight immediately.
  final ValueNotifier<int> buttonsVersion = ValueNotifier(0);

  void setButton(int button, bool down) {
    final changed = down ? buttons.add(button) : buttons.remove(button);
    if (changed) buttonsVersion.value++;
  }

  void clearButtons() {
    if (buttons.isEmpty) return;
    buttons.clear();
    buttonsVersion.value++;
  }

  void dispose() {
    angleDeg.dispose();
    wheelTouched.dispose();
    gas.dispose();
    brake.dispose();
    sliderGas.dispose();
    sliderBrake.dispose();
    tiltGas.dispose();
    tiltBrake.dispose();
    aux1.dispose();
    aux2.dispose();
    aux3.dispose();
    aux4.dispose();
    stickL.dispose();
    stickR.dispose();
    buttonsVersion.dispose();
  }
}
