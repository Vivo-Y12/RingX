import 'package:flutter_test/flutter_test.dart';
import 'package:ringx/core/steer_config.dart';

void main() {
  group('WheelMath angle normalization', () {
    test('normDeg wraps to -180..180', () {
      expect(WheelMath.normDeg(0), 0);
      expect(WheelMath.normDeg(190), -170);
      expect(WheelMath.normDeg(-190), 170);
      expect(WheelMath.normDeg(360), 0);
      expect(WheelMath.normDeg(720 + 30), 30);
      expect(WheelMath.normDeg(-720 - 30), -30);
    });

    test('deltaDeg is the shortest signed path', () {
      expect(WheelMath.deltaDeg(10, 20), 10);
      expect(WheelMath.deltaDeg(20, 10), -10);
      expect(WheelMath.deltaDeg(170, -170), closeTo(20, 1e-9));
      expect(WheelMath.deltaDeg(-170, 170), closeTo(-20, 1e-9));
    });

    test('clampAngle respects the lock range', () {
      expect(WheelMath.clampAngle(500, 240), 240);
      expect(WheelMath.clampAngle(-500, 240), -240);
      expect(WheelMath.clampAngle(100, 240), 100);
    });
  });

  group('Direct-grab interaction', () {
    test('grab offset keeps the rim under the finger (no jump)', () {
      // Wheel at +30°, finger lands at polar 100°.
      expect(WheelMath.grabOffset(100, 30), 70);
      // A small 15° finger sweep moves the wheel by exactly 15°.
      expect(WheelMath.dragWheel(100, 30, [115], 240), 45);
      // Finger still on 100°: wheel stays at 30°.
      expect(WheelMath.dragWheel(100, 30, [100], 240), 30);
    });

    test('drag clamps at full lock', () {
      // Sweep the finger clockwise a full turn: the wheel clamps at 240.
      final steps = [
        for (var a = 15.0; a <= 360; a += 15) a % 360 == 0 ? 0.0 : a % 360
      ];
      expect(WheelMath.dragWheel(0, 0, steps, 240), 240);
      // Counterclockwise to full left.
      final back = [
        for (var a = -15.0; a >= -360; a -= 15) a % 360 == 0 ? 0.0 : a % 360
      ];
      expect(WheelMath.dragWheel(0, 0, back, 240), -240);
    });

    test('wrap-around tracking: finger crossing ±180°', () {
      // Grab at 170° with wheel at 0. Finger sweeps 170 -> 175 -> (seam)
      // -175: accumulated rotation is +15°, not a flip to -345.
      expect(WheelMath.dragWheel(170, 0, [175, -175], 240), 15);
      // And back down through the seam the other way:
      // +5 then -20 (seam) then -10 = -25.
      expect(WheelMath.dragWheel(-175, 0, [-170, 170, 160], 240), -25);
    });

    test('clamping does not eat rotation: easing out follows the finger', () {
      // Push to full lock, then rotate back a little.
      expect(WheelMath.dragWheel(0, 0, [90, 180, 270, 360, 300], 240), 180);
    });
  });

  group('Angle -> value mapping', () {
    test('center is zero, full lock is ±1', () {
      const cfg = SteerConfig(maxAngleDeg: 240, sensitivity: 1.0);
      expect(WheelMath.angleToValue(0, cfg), 0);
      expect(WheelMath.angleToValue(240, cfg), 1);
      expect(WheelMath.angleToValue(-240, cfg), -1);
      expect(WheelMath.angleToValue(120, cfg), closeTo(0.5, 1e-6));
    });

    test('900-degree truck range maps full lock correctly', () {
      const cfg = SteerConfig(maxAngleDeg: 900, curve: WheelCurve.linear);
      expect(WheelMath.angleToValue(0, cfg), 0);
      expect(WheelMath.angleToValue(900, cfg), 1);
      expect(WheelMath.angleToValue(-900, cfg), -1);
      expect(WheelMath.angleToValue(450, cfg), closeTo(0.5, 1e-6));
      expect(WheelMath.dragWheel(0, 0, [90, 180, 270, 360, 450, 540, 630,
            720, 810, 900 - 0.001], 900), closeTo(900, 0.01));
    });

    test('deadzone reads as zero inside the band', () {
      const cfg = SteerConfig(maxAngleDeg: 240, deadzoneDeg: 10);
      expect(WheelMath.angleToValue(5, cfg), 0);
      expect(WheelMath.angleToValue(-9, cfg), 0);
      // Just past the deadzone the output is tiny but non-zero, and full
      // lock is still exactly 1.
      expect(WheelMath.angleToValue(240, cfg), 1);
      expect(WheelMath.angleToValue(11, cfg), greaterThan(0));
    });

    test('sensitivity scales output and clamps at 1', () {
      const cfg = SteerConfig(
          maxAngleDeg: 240, sensitivity: 2.0, curve: WheelCurve.linear);
      expect(WheelMath.angleToValue(120, cfg), 1); // doubled
      expect(WheelMath.angleToValue(60, cfg), closeTo(0.5, 1e-6));
      expect(WheelMath.angleToValue(240, cfg), 1); // clamped, not 2
    });

    test('invert flips the sign', () {
      const cfg = SteerConfig(maxAngleDeg: 240, invert: true);
      expect(WheelMath.angleToValue(240, cfg), -1);
      expect(WheelMath.angleToValue(-240, cfg), 1);
    });

    test('center offset shifts the neutral point', () {
      const cfg = SteerConfig(maxAngleDeg: 240, centerOffsetDeg: 10);
      expect(WheelMath.angleToValue(10, cfg), 0);
      expect(WheelMath.angleToValue(0, cfg), lessThan(0));
    });

    test('curves are ordered linear < smooth < aggressive mid-swing', () {
      const base = SteerConfig(maxAngleDeg: 240, curve: WheelCurve.linear);
      const smooth = SteerConfig(maxAngleDeg: 240, curve: WheelCurve.smooth);
      const aggro = SteerConfig(maxAngleDeg: 240, curve: WheelCurve.aggressive);
      // 35% of the range: smooth dips below linear, aggressive rises above.
      final vLin = WheelMath.angleToValue(84, base);
      final vSmo = WheelMath.angleToValue(84, smooth);
      final vAgg = WheelMath.angleToValue(84, aggro);
      expect(vLin, closeTo(0.35, 1e-6));
      expect(vSmo, lessThan(0.35));
      expect(vAgg, greaterThan(0.35));
      // All curves meet at center and full lock.
      for (final c in [base, smooth, aggro]) {
        expect(WheelMath.angleToValue(0, c), 0);
        expect(WheelMath.angleToValue(240, c), 1);
      }
    });

    test('valueToAngle inverts angleToValue for the identity config', () {
      const cfg = SteerConfig(maxAngleDeg: 240);
      for (final v in <double>[-1, -0.5, 0, 0.5, 1]) {
        expect(WheelMath.valueToAngle(WheelMath.angleToValue(
            WheelMath.valueToAngle(v, cfg), cfg), cfg),
            closeTo(v * 240, 1e-6));
      }
    });
  });

  group('Auto-center spring', () {
    test('strength 0 keeps the angle (drift mode)', () {
      expect(WheelMath.autoCenterStep(120, 100, 0, 240), 120);
    });

    test('decays toward zero and snaps when tiny', () {
      var a = 120.0;
      for (var i = 0; i < 100; i++) {
        a = WheelMath.autoCenterStep(a, 20, 1.0, 240);
      }
      expect(a, 0);
    });

    test('softer spring keeps more angle after the same time', () {
      var hard = 120.0, soft = 120.0;
      for (var i = 0; i < 10; i++) {
        hard = WheelMath.autoCenterStep(hard, 20, 1.0, 240);
        soft = WheelMath.autoCenterStep(soft, 20, 0.3, 240);
      }
      expect(soft, greaterThan(hard));
    });

    test('never exceeds the lock range', () {
      final a = WheelMath.autoCenterStep(240, 20, 1.0, 240);
      expect(a, lessThanOrEqualTo(240));
    });
  });

  group('Smoothing', () {
    test('tau 0 passes through immediately', () {
      expect(WheelMath.smoothStep(0.2, 0.8, 20, 0), 0.8);
    });

    test('moves toward the target monotonically', () {
      var v = 0.0;
      var last = -1.0;
      for (var i = 0; i < 50; i++) {
        v = WheelMath.smoothStep(v, 1.0, 20, 60);
        expect(v, greaterThan(last));
        last = v;
      }
      expect(v, closeTo(1.0, 0.01));
    });
  });

  group('PedalConfig', () {
    test('identity by default', () {
      const cfg = PedalConfig();
      expect(cfg.apply(0), 0);
      expect(cfg.apply(0.5), closeTo(0.5, 1e-6));
      expect(cfg.apply(1), 1);
    });

    test('minRange creates a rest band', () {
      const cfg = PedalConfig(minRange: 0.2);
      expect(cfg.apply(0.19), 0);
      expect(cfg.apply(0.2), 0);
      expect(cfg.apply(0.6), closeTo(0.5, 1e-6));
    });

    test('sensitivity clamps at 1', () {
      const cfg = PedalConfig(sensitivity: 2.5);
      expect(cfg.apply(0.5), 1);
      expect(cfg.apply(0.3), closeTo(0.75, 1e-6));
    });
  });

  group('TiltConfig', () {
    test('35 degrees of tilt reaches full lock', () {
      const cfg = TiltConfig(rangeDeg: 35, sensitivity: 1.0);
      final span = 9.81 * 0.573576; // sin(35°)
      expect(cfg.apply(span, 0), closeTo(1.0, 0.01));
      expect(cfg.apply(-span, 0), closeTo(-1.0, 0.01));
      expect(cfg.apply(0, 0), 0);
    });

    test('zero level cancels a resting tilt', () {
      const cfg = TiltConfig();
      expect(cfg.apply(3.0, 3.0), 0);
    });

    test('invert flips', () {
      const cfg = TiltConfig(invert: true, sensitivity: 1.0);
      expect(cfg.apply(5, 0), lessThan(0));
    });
  });

  group('TiltPedalConfig', () {
    test('30 degrees of up-tilt is full gas, down-tilt is full brake', () {
      const cfg = TiltPedalConfig(rangeDeg: 30, sensitivity: 1.0);
      final span = 9.81 * 0.5; // sin(30°)
      final (gasUp, brakeUp) = cfg.apply(span, 0);
      final (gasDown, brakeDown) = cfg.apply(-span, 0);
      expect(gasUp, closeTo(1.0, 0.01));
      expect(brakeUp, 0);
      expect(gasDown, 0);
      expect(brakeDown, closeTo(1.0, 0.01));
    });

    test('never gas and brake together', () {
      const cfg = TiltPedalConfig(rangeDeg: 30, sensitivity: 2.5);
      for (final raw in <double>[-9, -4, -0.1, 0, 0.1, 4, 9]) {
        final (gas, brake) = cfg.apply(raw, 0);
        expect(gas == 0 || brake == 0, isTrue,
            reason: 'raw=$raw gas=$gas brake=$brake');
      }
    });

    test('zero level cancels a resting tilt and invert swaps', () {
      const cfg = TiltPedalConfig(rangeDeg: 30, sensitivity: 1.0);
      final (gas, brake) = cfg.apply(2.5, 2.5);
      expect(gas, 0);
      expect(brake, 0);
      const flipped = TiltPedalConfig(rangeDeg: 30, invert: true);
      final (gas2, brake2) = flipped.apply(5, 0);
      expect(gas2, 0);
      expect(brake2, greaterThan(0));
    });
  });

  group('Calibration JSON', () {
    test('roundtrip', () {
      const cal = Calibration(
        steer: SteerConfig(maxAngleDeg: 450, sensitivity: 1.4, invert: true),
        gas: PedalConfig(minRange: 0.1),
        brake: PedalConfig(sensitivity: 0.8),
        tilt: TiltConfig(rangeDeg: 50, invert: true),
        tiltPedal: TiltPedalConfig(rangeDeg: 25, sensitivity: 1.2, invert: true),
      );
      final back = Calibration.fromJson(cal.toJson());
      expect(back.steer.maxAngleDeg, 450);
      expect(back.steer.sensitivity, 1.4);
      expect(back.steer.invert, isTrue);
      expect(back.gas.minRange, 0.1);
      expect(back.brake.sensitivity, 0.8);
      expect(back.tilt.rangeDeg, 50);
      expect(back.tilt.invert, isTrue);
      expect(back.tiltPedal.rangeDeg, 25);
      expect(back.tiltPedal.sensitivity, 1.2);
      expect(back.tiltPedal.invert, isTrue);
    });

    test('hostile json falls back to defaults', () {
      final cal = Calibration.fromJson({
        'steer': {'maxAngle': 99999, 'sens': -5, 'curve': 'bogus'},
      });
      expect(cal.steer.maxAngleDeg, 900);
      expect(cal.steer.sensitivity, 0.3);
      expect(cal.steer.curve, WheelCurve.smooth);
      expect(cal.tiltPedal, TiltPedalConfig.defaults);
    });

    test('tryParse survives junk', () {
      expect(Calibration.tryParse('not json'), const Calibration());
      expect(Calibration.tryParse('[1,2]'), const Calibration());
      final ok = Calibration.tryParse('{"steer":{"maxAngle":300}}');
      expect(ok.steer.maxAngleDeg, 300);
    });
  });
}
