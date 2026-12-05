/// Pure XUSB (Xbox 360) report math — shared by the ViGEm feeder, the
/// engine and the tests. No FFI here: everything is plain, clamped and
/// unit-testable.
///
/// RingX button numbers map onto XUSB gamepad buttons through the shared
/// face set in button_ids.dart (d-pad clockwise, start/back, stick clicks,
/// shoulders, guide, A/B/X/Y). Numbers 16..128 have no XUSB equivalent and
/// are ignored (the vJoy output still carries them).
library;

import 'button_ids.dart';

/// XUSB button bitmask per RingX button number (1..15), derived from the
/// single face-set table in [Btn] (bits from XUSB_GAMEPAD_* in xinput.h /
/// ViGEm Common.h). Numbers above 15 never appear here: X360 carries the
/// 15 face buttons only, everything else is vJoy-only by design.
///
/// A plain final map, not const: the entries come from the [Btn] enum's
/// fields, and enum getters are not constant expressions in Dart. The
/// value is fixed at first use, which is all the hot path needs.
final Map<int, int> x360ButtonBits = <int, int>{
  for (final b in Btn.values)
    if (b.xusbBit != null) b.id: b.xusbBit!,
};

/// One XUSB report: everything an Xbox 360 pad can report. Field order and
/// sizes match `_XUSB_REPORT` in ViGEm's Common.h (buttons, triggers,
/// thumbs).
class X360Report {
  const X360Report({
    this.buttons = 0,
    this.leftTrigger = 0,
    this.rightTrigger = 0,
    this.thumbLX = 0,
    this.thumbLY = 0,
    this.thumbRX = 0,
    this.thumbRY = 0,
  });

  /// Bitmask of [x360ButtonBits] values.
  final int buttons;

  /// Left trigger (brake), 0..255.
  final int leftTrigger;

  /// Right trigger (throttle), 0..255.
  final int rightTrigger;

  /// Left stick X (steering), -32768..32767.
  final int thumbLX;

  /// Left stick Y: forward (throttle) reads as up (negative), like pushing
  /// a stick forward, -32768..32767.
  final int thumbLY;

  /// Right stick X, -32768..32767.
  final int thumbRX;

  /// Right stick Y, -32768..32767.
  final int thumbRY;

  /// Maps RingX state to one report: steering -> left stick X, throttle ->
  /// right trigger + forward stick Y, brake -> left trigger, held button
  /// numbers -> XUSB bits (unmapped numbers are ignored). The custom fader
  /// axes [aux1]/[aux2] (0..1, default 0.5 = centered) drive the right
  /// thumbstick: 0 = up/left, 1 = down/right.
  static X360Report fromState({
    required double steer,
    required double throttle,
    required double brake,
    required Set<int> buttons,
    double aux1 = 0.5,
    double aux2 = 0.5,
  }) {
    var bits = 0;
    for (final b in buttons) {
      bits |= x360ButtonBits[b] ?? 0;
    }
    final thr = throttle.clamp(0.0, 1.0);
    return X360Report(
      buttons: bits & 0xFFFF,
      leftTrigger: trigger(brake),
      rightTrigger: trigger(thr),
      thumbLX: axis(steer),
      thumbLY: axis(-thr),
      thumbRX: axis(aux1.clamp(0.0, 1.0) * 2 - 1),
      thumbRY: axis(aux2.clamp(0.0, 1.0) * 2 - 1),
    );
  }

  /// -1..1 double -> signed 16-bit axis value (NaN reads as center).
  static int axis(double v) {
    if (v.isNaN) return 0;
    final d = v.clamp(-1.0, 1.0) * 32767;
    return d.round().clamp(-32768, 32767);
  }

  /// 0..1 double -> 0..255 trigger byte (NaN reads as released).
  static int trigger(double v) {
    if (v.isNaN) return 0;
    return (v.clamp(0.0, 1.0) * 255).round().clamp(0, 255);
  }

  @override
  bool operator ==(Object other) =>
      other is X360Report &&
      other.buttons == buttons &&
      other.leftTrigger == leftTrigger &&
      other.rightTrigger == rightTrigger &&
      other.thumbLX == thumbLX &&
      other.thumbLY == thumbLY &&
      other.thumbRX == thumbRX &&
      other.thumbRY == thumbRY;

  @override
  int get hashCode =>
      Object.hash(buttons, leftTrigger, rightTrigger, thumbLX, thumbLY,
          thumbRX, thumbRY);

  @override
  String toString() =>
      'X360Report(btn=0x${buttons.toRadixString(16)}, lt=$leftTrigger, '
      'rt=$rightTrigger, lx=$thumbLX, ly=$thumbLY)';
}
