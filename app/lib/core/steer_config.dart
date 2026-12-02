/// Steering, pedal and tilt calibration: pure input math + persistence.
///
/// The wheel widget tracks a physical angle (degrees). [SteerConfig] maps that
/// angle to the -1..1 value sent to the PC: gain, response curve, input
/// deadzone, center offset, invert and smoothing all live here so they are
/// identical everywhere (wheel, calibration screen, tests).
///
/// Pedals and tilt have their own smaller configs. All of them persist as one
/// JSON blob in SharedPreferences via [CalibrationStore].
library;

import 'dart:convert';
import 'dart:math' as math;

import 'package:shared_preferences/shared_preferences.dart';

/// Response curve applied to normalized input magnitude.
enum WheelCurve {
  linear('Linear'),
  smooth('Smooth'),
  aggressive('Aggressive');

  const WheelCurve(this.label);
  final String label;

  /// Applies the curve to a magnitude 0..1 (sign is re-applied by caller).
  double apply(double m) => switch (this) {
        linear => m,
        smooth => m * m * (3 - 2 * m),
        aggressive => m <= 0 ? 0.0 : 1 - (1 - m) * (1 - m),
      };
}

/// Tuning for the touch steering wheel.
class SteerConfig {
  const SteerConfig({
    this.maxAngleDeg = 240,
    this.sensitivity = 1.0,
    this.deadzoneDeg = 0,
    this.centerOffsetDeg = 0,
    this.curve = WheelCurve.smooth,
    this.autoCenter = 1.0,
    this.holdOnRelease = false,
    this.invert = false,
    this.smoothingMs = 0,
    this.haptics = true,
  });

  /// Wheel rotation from center to full lock, 90..900 degrees. 240 gives
  /// about two-thirds of a turn rim-to-rim, matching common game defaults;
  /// up to 900 suits full-size truck/sim wheels (2.5 turns lock to lock).
  final double maxAngleDeg;

  /// Output gain 0.3..3.0. Above 1 the wheel reaches full lock before the
  /// rim does (twitchy); below 1 the rim can exceed the transmitted value.
  final double sensitivity;

  /// Finger movement within this band around center produces 0, 0..15 deg.
  final double deadzoneDeg;

  /// Trim for an off-center feel, -15..15 deg.
  final double centerOffsetDeg;

  final WheelCurve curve;

  /// Spring strength when the finger lifts, 0 (keep angle) .. 1 (snap fast).
  final double autoCenter;

  /// When true the wheel keeps its angle on release even with auto-center
  /// on (auto-center then only applies to the transmitted value decaying).
  final bool holdOnRelease;

  final bool invert;

  /// Exponential smoothing time constant 0..150 ms. 0 = raw tracking
  /// (recommended for the touch wheel; direct finger tracking is already
  /// smooth and every millisecond of added latency is felt).
  final int smoothingMs;

  /// Light haptic tick when hitting full lock.
  final bool haptics;

  static const SteerConfig defaults = SteerConfig();

  SteerConfig copyWith({
    double? maxAngleDeg,
    double? sensitivity,
    double? deadzoneDeg,
    double? centerOffsetDeg,
    WheelCurve? curve,
    double? autoCenter,
    bool? holdOnRelease,
    bool? invert,
    int? smoothingMs,
    bool? haptics,
  }) =>
      SteerConfig(
        maxAngleDeg: maxAngleDeg ?? this.maxAngleDeg,
        sensitivity: sensitivity ?? this.sensitivity,
        deadzoneDeg: deadzoneDeg ?? this.deadzoneDeg,
        centerOffsetDeg: centerOffsetDeg ?? this.centerOffsetDeg,
        curve: curve ?? this.curve,
        autoCenter: autoCenter ?? this.autoCenter,
        holdOnRelease: holdOnRelease ?? this.holdOnRelease,
        invert: invert ?? this.invert,
        smoothingMs: smoothingMs ?? this.smoothingMs,
        haptics: haptics ?? this.haptics,
      );

  Map<String, dynamic> toJson() => {
        'maxAngle': maxAngleDeg,
        'sens': sensitivity,
        'dead': deadzoneDeg,
        'center': centerOffsetDeg,
        'curve': curve.name,
        'autoCenter': autoCenter,
        'hold': holdOnRelease,
        'invert': invert,
        'smooth': smoothingMs,
        'haptics': haptics,
      };

  static SteerConfig fromJson(Map<String, dynamic> json) => SteerConfig(
        maxAngleDeg: _d(json['maxAngle'], 90, 900, 240),
        sensitivity: _d(json['sens'], 0.3, 3.0, 1.0),
        deadzoneDeg: _d(json['dead'], 0, 15, 0),
        centerOffsetDeg: _d(json['center'], -15, 15, 0),
        curve: WheelCurve.values
            .firstWhere((c) => c.name == json['curve'], orElse: () => WheelCurve.smooth),
        autoCenter: _d(json['autoCenter'], 0, 1, 1.0),
        holdOnRelease: json['hold'] == true,
        invert: json['invert'] == true,
        smoothingMs: _i(json['smooth'], 0, 150, 0),
        haptics: json['haptics'] is bool ? json['haptics'] as bool : true,
      );
}

/// Tuning shared by gas / brake / handbrake pedals.
class PedalConfig {
  const PedalConfig({
    this.sensitivity = 1.0,
    this.minRange = 0.0,
    this.maxRange = 1.0,
    this.curve = WheelCurve.linear,
    this.holdOnRelease = false,
  });

  /// Output gain 0.3..3.0.
  final double sensitivity;

  /// Usable travel floor, 0..0.4: finger positions below this read as 0
  /// (rests a thumb near the pedal without input).
  final double minRange;

  /// Usable travel ceiling, 0.6..1: 1.0 = the full pad is usable.
  final double maxRange;

  final WheelCurve curve;

  /// true: value persists after release (cruise-style); false (default):
  /// springs to 0 when the finger lifts, like a real pedal.
  final bool holdOnRelease;

  static const PedalConfig defaults = PedalConfig();

  PedalConfig copyWith({
    double? sensitivity,
    double? minRange,
    double? maxRange,
    WheelCurve? curve,
    bool? holdOnRelease,
  }) =>
      PedalConfig(
        sensitivity: sensitivity ?? this.sensitivity,
        minRange: minRange ?? this.minRange,
        maxRange: maxRange ?? this.maxRange,
        curve: curve ?? this.curve,
        holdOnRelease: holdOnRelease ?? this.holdOnRelease,
      );

  /// Maps a raw 0..1 finger position to the transmitted 0..1 value.
  double apply(double raw) {
    var v = (raw - minRange) / (maxRange - minRange).clamp(0.05, 1.0);
    if (v <= 0) return 0;
    if (v > 1) v = 1;
    final m = curve.apply(v) * sensitivity;
    return m.clamp(0.0, 1.0);
  }

  Map<String, dynamic> toJson() => {
        'sens': sensitivity,
        'min': minRange,
        'max': maxRange,
        'curve': curve.name,
        'hold': holdOnRelease,
      };

  static PedalConfig fromJson(Map<String, dynamic> json) => PedalConfig(
        sensitivity: _d(json['sens'], 0.3, 3.0, 1.0),
        minRange: _d(json['min'], 0, 0.4, 0),
        maxRange: _d(json['max'], 0.6, 1, 1.0),
        curve: WheelCurve.values
            .firstWhere((c) => c.name == json['curve'], orElse: () => WheelCurve.linear),
        holdOnRelease: json['hold'] is bool ? json['hold'] as bool : false,
      );
}

/// Tilt (accelerometer) steering calibration.
class TiltConfig {
  const TiltConfig({
    this.sensitivity = 1.6,
    this.invert = false,
    this.smoothingMs = 80,
    this.rangeDeg = 35,
  });

  /// Device tilt (degrees) for full lock, 15..60.
  final double rangeDeg;

  /// Gain on the normalized value 0.5..2.5.
  final double sensitivity;

  final bool invert;

  final int smoothingMs;

  static const TiltConfig defaults = TiltConfig();

  TiltConfig copyWith({
    double? sensitivity,
    bool? invert,
    int? smoothingMs,
    double? rangeDeg,
  }) =>
      TiltConfig(
        sensitivity: sensitivity ?? this.sensitivity,
        invert: invert ?? this.invert,
        smoothingMs: smoothingMs ?? this.smoothingMs,
        rangeDeg: rangeDeg ?? this.rangeDeg,
      );

  /// Raw accelerometer x (m/s^2) -> -1..1, given the calibrated zero level.
  double apply(double rawX, double zeroX) {
    var v = tiltToValue(rawX, zeroX, rangeDeg) * sensitivity;
    if (invert) v = -v;
    return v.clamp(-1.0, 1.0);
  }

  Map<String, dynamic> toJson() => {
        'sens': sensitivity,
        'invert': invert,
        'smooth': smoothingMs,
        'range': rangeDeg,
      };

  static TiltConfig fromJson(Map<String, dynamic> json) => TiltConfig(
        sensitivity: _d(json['sens'], 0.5, 2.5, 1.6),
        invert: json['invert'] == true,
        smoothingMs: _i(json['smooth'], 0, 200, 80),
        rangeDeg: _d(json['range'], 15, 60, 35),
      );
}

/// Vertical tilt (accelerometer y) pedal calibration: tilt the phone's
/// top edge up for gas, down for brake — like real tilt pedal games.
class TiltPedalConfig {
  const TiltPedalConfig({
    this.rangeDeg = 30,
    this.sensitivity = 1.0,
    this.invert = false,
    this.smoothingMs = 80,
  });

  /// Device tilt (degrees) for full gas / full brake, 15..60.
  final double rangeDeg;

  /// Gain on the normalized value 0.5..2.5.
  final double sensitivity;

  /// Swap gas and brake directions.
  final bool invert;

  final int smoothingMs;

  static const TiltPedalConfig defaults = TiltPedalConfig();

  TiltPedalConfig copyWith({
    double? rangeDeg,
    double? sensitivity,
    bool? invert,
    int? smoothingMs,
  }) =>
      TiltPedalConfig(
        rangeDeg: rangeDeg ?? this.rangeDeg,
        sensitivity: sensitivity ?? this.sensitivity,
        invert: invert ?? this.invert,
        smoothingMs: smoothingMs ?? this.smoothingMs,
      );

  /// Raw accelerometer y (m/s^2) with its calibrated zero level ->
  /// (gas, brake), each 0..1. Positive tilt = gas, negative = brake
  /// (flipped by [invert]); only one pedal is ever active, like real feet.
  (double, double) apply(double rawY, double zeroY) {
    var v = tiltToValue(rawY, zeroY, rangeDeg) * sensitivity;
    if (invert) v = -v;
    final gas = v > 0 ? v.clamp(0.0, 1.0) : 0.0;
    final brake = v < 0 ? (-v).clamp(0.0, 1.0) : 0.0;
    return (gas, brake);
  }

  Map<String, dynamic> toJson() => {
        'sens': sensitivity,
        'invert': invert,
        'smooth': smoothingMs,
        'range': rangeDeg,
      };

  static TiltPedalConfig fromJson(Map<String, dynamic> json) =>
      TiltPedalConfig(
        sensitivity: _d(json['sens'], 0.5, 2.5, 1.0),
        invert: json['invert'] == true,
        smoothingMs: _i(json['smooth'], 0, 200, 80),
        rangeDeg: _d(json['range'], 15, 60, 30),
      );
}

/// Degrees of tilt for full lock helper: 9.81 * sin(range) is the gravity
/// component on the axis at [range] degrees.
double tiltToValue(double rawX, double zeroX, double rangeDeg) {
  final span = 9.81 * math.sin(rangeDeg * math.pi / 180);
  if (span <= 0) return 0;
  return ((rawX - zeroX) / span).clamp(-1.0, 1.0);
}

/// ---------------------------------------------------------------------------
/// Wheel angle math — the interaction core of the touch steering wheel.
/// Pure and unit tested.
/// ---------------------------------------------------------------------------

class WheelMath {
  /// Normalizes an angle to -180..+180 degrees.
  static double normDeg(double deg) {
    var d = deg % 360;
    if (d > 180) d -= 360;
    if (d < -180) d += 360;
    return d;
  }

  /// Shortest signed delta from a to b, in degrees, -180..180.
  static double deltaDeg(double a, double b) => normDeg(b - a);

  /// Clamps a wheel angle to the configured range.
  static double clampAngle(double deg, double maxAngleDeg) =>
      deg.clamp(-maxAngleDeg, maxAngleDeg);

  /// Maps a wheel angle (deg) to the transmitted -1..1 value using [cfg].
  /// The angle is continuous (not normalized): a 450-degree lock range must
  /// map monotonically, so wrapping through +-180 would corrupt it.
  static double angleToValue(double deg, SteerConfig cfg) {
    final a = deg - cfg.centerOffsetDeg;
    // Input deadzone: angles within the band around the (offset) center read 0.
    if (a.abs() <= cfg.deadzoneDeg) return 0;
    final dead = cfg.deadzoneDeg;
    final range = cfg.maxAngleDeg;
    if (range <= 0) return 0;
    // Rescale so the deadzone edge maps to 0 and full lock to 1.
    final m =
        ((a.abs() - dead) / (range - dead).clamp(0.001, 900)).clamp(0.0, 1.0);
    var v = cfg.curve.apply(m) * cfg.sensitivity;
    if (v > 1) v = 1;
    if (cfg.invert) v = -v;
    return a < 0 ? -v : v;
  }

  /// Inverse of [angleToValue] without deadzone/curve (used to paint a value
  /// from the PC): value -1..1 -> angle degrees.
  static double valueToAngle(double value, SteerConfig cfg) {
    var v = value.clamp(-1.0, 1.0);
    if (cfg.invert) v = -v;
    final gain = cfg.sensitivity <= 0 ? 1 : cfg.sensitivity;
    return (v / gain) * cfg.maxAngleDeg + cfg.centerOffsetDeg;
  }

  /// One auto-center spring step. [dtMs] since the last step. Returns the new
  /// angle. strength 0 keeps the angle; 1 returns within ~250 ms.
  static double autoCenterStep(
      double deg, double dtMs, double strength, double maxAngleDeg) {
    if (strength <= 0) return deg;
    final tau = 250.0 * (1.0 - strength.clamp(0.0, 0.99)) + 25.0;
    final decay = math.exp(-dtMs / tau);
    var next = deg * decay;
    if (next.abs() < 0.15) next = 0;
    return next.clamp(-maxAngleDeg, maxAngleDeg);
  }

  /// Exponential smoothing step toward [target] with time constant [tauMs].
  static double smoothStep(double current, double target, double dtMs, int tauMs) {
    if (tauMs <= 0 || dtMs <= 0) return target;
    final decay = math.exp(-dtMs / tauMs);
    return current + (target - current) * (1 - decay);
  }

  /// Touch grab bookkeeping: on touch-down at polar angle [fingerDeg] with
  /// the wheel at [wheelDeg], the offset kept so the rim does not jump.
  static double grabOffset(double fingerDeg, double wheelDeg) =>
      normDeg(fingerDeg - wheelDeg);

  /// Simulates the widget's drag loop: the finger moves through [steps]
  /// (small polar-angle deltas, exactly what pointer events deliver) from
  /// [startFinger] while the wheel starts at [startWheel]. Returns the final
  /// wheel angle. Each step takes the shortest signed path, so sweeping
  /// across the +-180 seam stays continuous.
  static double dragWheel(double startFinger, double startWheel,
      Iterable<double> steps, double maxAngleDeg) {
    var wheel = startWheel;
    var prev = startFinger;
    for (final f in steps) {
      wheel = clampAngle(wheel + deltaDeg(prev, f), maxAngleDeg);
      prev = f;
    }
    return wheel;
  }
}

/// One packet of calibration settings, persisted together.
class Calibration {
  const Calibration({
    this.steer = SteerConfig.defaults,
    this.gas = PedalConfig.defaults,
    this.brake = PedalConfig.defaults,
    this.tilt = TiltConfig.defaults,
    this.tiltPedal = TiltPedalConfig.defaults,
  });

  final SteerConfig steer;
  final PedalConfig gas;
  final PedalConfig brake;
  final TiltConfig tilt;
  final TiltPedalConfig tiltPedal;

  Calibration copyWith({
    SteerConfig? steer,
    PedalConfig? gas,
    PedalConfig? brake,
    TiltConfig? tilt,
    TiltPedalConfig? tiltPedal,
  }) =>
      Calibration(
        steer: steer ?? this.steer,
        gas: gas ?? this.gas,
        brake: brake ?? this.brake,
        tilt: tilt ?? this.tilt,
        tiltPedal: tiltPedal ?? this.tiltPedal,
      );

  Map<String, dynamic> toJson() => {
        'v': 1,
        'steer': steer.toJson(),
        'gas': gas.toJson(),
        'brake': brake.toJson(),
        'tilt': tilt.toJson(),
        'tiltPedal': tiltPedal.toJson(),
      };

  static Calibration fromJson(Map<String, dynamic> json) {
    final s = json['steer'], g = json['gas'], b = json['brake'],
        t = json['tilt'], tp = json['tiltPedal'];
    return Calibration(
      steer: s is Map ? SteerConfig.fromJson(Map<String, dynamic>.from(s)) : SteerConfig.defaults,
      gas: g is Map ? PedalConfig.fromJson(Map<String, dynamic>.from(g)) : PedalConfig.defaults,
      brake: b is Map ? PedalConfig.fromJson(Map<String, dynamic>.from(b)) : PedalConfig.defaults,
      tilt: t is Map ? TiltConfig.fromJson(Map<String, dynamic>.from(t)) : TiltConfig.defaults,
      tiltPedal: tp is Map
          ? TiltPedalConfig.fromJson(Map<String, dynamic>.from(tp))
          : TiltPedalConfig.defaults,
    );
  }

  static Calibration tryParse(String raw) {
    try {
      final v = jsonDecode(raw);
      if (v is! Map) return const Calibration();
      return Calibration.fromJson(Map<String, dynamic>.from(v));
    } on FormatException {
      return const Calibration();
    }
  }
}

/// Loads / saves [Calibration] to SharedPreferences.
class CalibrationStore {
  Calibration _cal = const Calibration();
  static const _key = 'ringx.calibration';

  Calibration get cal => _cal;

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_key);
    _cal = raw == null ? const Calibration() : Calibration.tryParse(raw);
  }

  Future<void> save(Calibration cal) async {
    _cal = cal;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_key, jsonEncode(cal.toJson()));
  }
}

double _d(dynamic v, double min, double max, double fallback) {
  final d = v is num ? v.toDouble() : fallback;
  if (d.isNaN) return fallback;
  return d < min ? min : (d > max ? max : d);
}

int _i(dynamic v, int min, int max, int fallback) {
  final i = v is num ? v.toInt() : fallback;
  return i < min ? min : (i > max ? max : i);
}
