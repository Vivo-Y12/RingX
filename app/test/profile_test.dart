/// Malformed-profile robustness: a hand-edited or corrupt profile file must
/// never prevent the app from starting — bad values take sane defaults
/// (issue #3 (iii)2).
library;

import 'package:flutter_test/flutter_test.dart';

import 'package:ringx/core/profile.dart';
import 'package:ringx/core/shaper.dart';

void main() {
  test('Profile.fromJson survives wrong-typed fields', () {
    final p = Profile.fromJson({
      'name': 42, // non-string name must not throw
      'deviceId': 'one', // junk -> default
      'tickMs': true, // junk -> default
      'phoneEnabled': 'yes', // non-bool -> default
      'axes': {
        'steer': {
          'attackMs': 'fast', // junk -> default
          'antiDeadzone': '0.1', // string where a number belongs
          'steeringLimit': null, // null -> default
        },
        'throttle': 'not-a-map', // junk axis -> AxisConfig defaults
      },
      'bindings': [
        {'vk': 0x41, 'act': 'steerLeft'},
        'junk', // skipped
      ],
    });
    expect(p.name, 'Default Racing');
    expect(p.deviceId, 1);
    expect(p.tickMs, 10);
    expect(p.phoneEnabled, isTrue);
    expect(p.axes[AxisId.steer]!.attackMs, 350);
    expect(p.axes[AxisId.steer]!.antiDeadzone, 0.05);
    expect(p.axes[AxisId.steer]!.steeringLimit, 1.0);
    expect(p.axes[AxisId.throttle]!.attackMs, 250);
    expect(p.bindings.length, 1);
  });

  test('AxisConfig.fromJson takes defaults for string/NaN values', () {
    final c = AxisConfig.fromJson({
      'antiDeadzone': 'high',
      'steeringLimit': double.nan,
      'neutralOffset': 0.15,
    });
    expect(c.antiDeadzone, 0.05);
    expect(c.steeringLimit, 1.0);
    expect(c.neutralOffset, 0.15);
  });

  test('infinite integer fields load with defaults (1e999)', () {
    // 1e999 -> double infinity; an unguarded toInt() throws
    // UnsupportedError, which load()'s TypeError catch never covers — the
    // app would not start (issue #3 round 4 (i)2).
    final p = Profile.fromJson({
      'deviceId': 1e999,
      'tickMs': -1e999,
      'phonePort': 1e999,
      'bindings': [
        {'vk': 1e999, 'act': 'button', 'button': 1e999},
      ],
    });
    expect(p.deviceId, 1);
    expect(p.tickMs, 10);
    expect(p.phonePort, 9870);
    expect(p.bindings.single.vk, 0);
    expect(p.bindings.single.button, 1);
    // AxisConfig integer fields follow the same rule.
    final c = AxisConfig.fromJson({
      'attackMs': 1e999,
      'decayMs': -1e999,
    });
    expect(c.attackMs, 350);
    expect(c.decayMs, 180);
  });

  test('valid profiles survive the roundtrip untouched', () {
    final p = Profile.fromJson({
      'name': 'My Rig',
      'deviceId': 2,
      'tickMs': 20,
      'phoneEnabled': false,
      'axes': {
        'steer': {'attackMs': 400, 'antiDeadzone': 0.1},
      },
      'bindings': [
        {'vk': 0x41, 'act': 'steerLeft', 'button': 60},
      ],
    });
    expect(p.name, 'My Rig');
    expect(p.deviceId, 2);
    expect(p.tickMs, 20);
    expect(p.phoneEnabled, isFalse);
    expect(p.axes[AxisId.steer]!.attackMs, 400);
    expect(p.axes[AxisId.steer]!.antiDeadzone, 0.1);
    expect(p.bindings.single.button, 60);
  });
}
