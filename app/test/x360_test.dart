import 'package:flutter_test/flutter_test.dart';
import 'package:ringx/core/x360.dart';

void main() {
  group('X360 axis and trigger math', () {
    test('axis mapping is symmetric and clamped', () {
      expect(X360Report.axis(0), 0);
      expect(X360Report.axis(1), 32767);
      expect(X360Report.axis(-1), -32767); // symmetric, by design
      expect(X360Report.axis(0.5), 16384); // rounding is deterministic
      expect(X360Report.axis(-0.5), -16384);
      expect(X360Report.axis(2), 32767); // clamped, never overflows int16
      expect(X360Report.axis(-2), -32767);
      expect(X360Report.axis(double.nan), 0); // NaN reads as center
    });

    test('trigger mapping is clamped to a byte', () {
      expect(X360Report.trigger(0), 0);
      expect(X360Report.trigger(1), 255);
      expect(X360Report.trigger(0.5), 128);
      expect(X360Report.trigger(-5), 0); // clamped
      expect(X360Report.trigger(5), 255);
      expect(X360Report.trigger(double.nan), 0); // NaN reads as released
    });
  });

  group('X360Report.fromState', () {
    test('neutral state is all zeros', () {
      final r = X360Report.fromState(
          steer: 0, throttle: 0, brake: 0, buttons: const {});
      expect(r.buttons, 0);
      expect(r.leftTrigger, 0);
      expect(r.rightTrigger, 0);
      expect(r.thumbLX, 0);
      expect(r.thumbLY, 0);
    });

    test('full racing state maps every axis', () {
      final r = X360Report.fromState(
          steer: 1, throttle: 1, brake: 1, buttons: const {});
      expect(r.thumbLX, 32767); // full right
      expect(r.rightTrigger, 255); // full throttle
      expect(r.leftTrigger, 255); // full brake
      expect(r.thumbLY, -32767); // forward reads as stick-up
    });

    test('custom fader axes drive the right thumbstick', () {
      final r = X360Report.fromState(
          steer: 0, throttle: 0, brake: 0, buttons: const {},
          aux1: 0, aux2: 1);
      expect(r.thumbRX, -32767); // fader 0 = full left/up
      expect(r.thumbRY, 32767); // fader 1 = full right/down
      // Out-of-range fader values clamp before mapping.
      final clamped = X360Report.fromState(
          steer: 0, throttle: 0, brake: 0, buttons: const {},
          aux1: -5, aux2: 9);
      expect(clamped.thumbRX, -32767);
      expect(clamped.thumbRY, 32767);
      // Defaults (no custom axes) keep the right thumbstick centered.
      final d = X360Report.fromState(
          steer: 0, throttle: 0, brake: 0, buttons: const {});
      expect(d.thumbRX, 0);
      expect(d.thumbRY, 0);
    });

    test('button numbers map onto XUSB bits', () {
      final r = X360Report.fromState(steer: 0, throttle: 0, brake: 0,
          buttons: const {1, 12}); // dpad up + A
      expect(r.buttons, 0x0001 | 0x1000);
      // Numbers without an XUSB equivalent (16..128) are ignored.
      final wide = X360Report.fromState(steer: 0, throttle: 0, brake: 0,
          buttons: const {15, 64, 100});
      expect(wide.buttons, 0x8000);
    });

    test('every button 1..15 maps to a distinct bit', () {
      const mapped = 15;
      expect(x360ButtonBits.length, mapped);
      final seen = <int>{};
      for (final bit in x360ButtonBits.values) {
        expect(bit & (bit - 1), 0, reason: 'not a single bit: $bit');
        expect(seen.contains(bit), isFalse, reason: 'bit reused: $bit');
        seen.add(bit);
      }
      // XUSB defines no 0x0800 button, so the full mask is 0xF7FF.
      expect(seen.fold<int>(0, (a, b) => a | b), 0xF7FF);
    });

    test('equality and toString sanity', () {
      const a = X360Report(buttons: 1, rightTrigger: 9, thumbLX: -4);
      final b = X360Report.fromState(
          steer: -0.0001, throttle: 0.035, brake: 0, buttons: const {1});
      expect(a == a, isTrue);
      expect(a == b, isFalse);
      expect(a.toString(), contains('X360Report'));
    });
  });
}
