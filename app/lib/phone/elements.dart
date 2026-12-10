/// Touch controls rendered from template elements: steering wheel, pedals,
/// round buttons, thumbsticks, PRND selector, paddle shifters, d-pad, toggle
/// switches and faders. Every control can also render a photo skin behind
/// its live painter (see element_skins.dart): the painter always draws the
/// live values on top, so a skin is purely a background layer.
///
/// Interaction model: every widget receives a [ValueNotifier] it owns for its
/// live value. Gesture handlers write the notifier directly — no parent
/// setState — and painters repaint through the notifier (`super(repaint:)`),
/// so finger movement paints at full frame rate while the 20 Hz network
/// timer just reads the values. Visual updates and input are decoupled.
library;

import 'dart:async' show unawaited;
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show setEquals;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/steer_config.dart';
import '../core/templates.dart';
import 'design.dart';
import 'element_skins.dart';

/// Steer -1..1 from finger rotation around the wheel center.
///
/// Interaction: on the rim the finger's polar rotation accumulates step by
/// step, so grabbing anywhere never jumps the wheel and sweeping across the
/// 12 o'clock seam stays continuous. Near the hub (inner 35%) a linear
/// horizontal drag fine-trims the angle like a small rotary knob. On release
/// the parent springs the wheel back per the configured auto-center.
class WheelWidget extends StatefulWidget {
  const WheelWidget({
    super.key,
    required this.angleDeg,
    required this.onAngle,
    required this.config,
    this.onGrab,
    this.onRelease,
    this.skin,
    this.enabled = true,
  });

  /// Live wheel angle in degrees (source of truth lives in the parent).
  final ValueNotifier<double> angleDeg;

  /// New wheel angle, already clamped to the configured range.
  final ValueChanged<double> onAngle;

  final SteerConfig config;

  /// Finger grabbed the wheel.
  final VoidCallback? onGrab;

  /// Finger lifted — the parent should start auto-centering if configured.
  final VoidCallback? onRelease;

  /// Optional photo skin key rendered behind the live wheel painter.
  final String? skin;

  final bool enabled;

  @override
  State<WheelWidget> createState() => _WheelWidgetState();
}

class _WheelWidgetState extends State<WheelWidget> {
  /// Finger polar angle at the last event (degrees), for step accumulation.
  double _lastFingerDeg = 0;
  bool _hubMode = false;
  bool _lockTickSide = false;

  void _panStart(DragStartDetails d) {
    widget.onGrab?.call();
    final size = context.size;
    if (size == null) return;
    final c = size.center(Offset.zero);
    final v = d.localPosition - c;
    final r = math.min(size.width, size.height) / 2;
    // On the rim: grab-and-turn like a real wheel. Near the hub the polar
    // angle would jump wildly for tiny movements, so switch to linear drag.
    _hubMode = v.distance < r * 0.35;
    _lastFingerDeg = _deg(math.atan2(v.dy, v.dx));
  }

  void _panUpdate(DragUpdateDetails d) {
    final size = context.size;
    if (size == null) return;
    final cfg = widget.config;
    double delta;
    if (_hubMode) {
      // Linear fine trim: horizontal pixels to degrees. Feels like a small
      // rotary knob and stays precise where polar angles would be jumpy.
      final span = math.min(size.width, size.height);
      delta = d.delta.dx * (cfg.maxAngleDeg / (span * 0.9));
    } else {
      // Rim turn: accumulate the finger's polar rotation STEP BY STEP.
      // Each pointer event is small, so the shortest-path delta is always
      // the true rotation — sweeping across the +-180 seam stays continuous
      // (a single grab->now delta would flip direction past half a turn).
      final c = size.center(Offset.zero);
      final v = d.localPosition - c;
      final finger = _deg(math.atan2(v.dy, v.dx));
      delta = WheelMath.deltaDeg(_lastFingerDeg, finger);
      _lastFingerDeg = finger;
    }
    final next =
        WheelMath.clampAngle(widget.angleDeg.value + delta, cfg.maxAngleDeg);
    _hapticLock(next, cfg);
    widget.onAngle(next);
  }

  void _hapticLock(double angle, SteerConfig cfg) {
    if (!cfg.haptics) {
      _lockTickSide = false;
      return;
    }
    final atLimit = angle.abs() >= cfg.maxAngleDeg - 0.5;
    if (atLimit && !_lockTickSide) {
      // Fire-and-forget: on devices with haptics off the platform channel
      // can reject, and an unhandled async error on every lock hit is worse
      // than a dropped tick.
      unawaited(HapticFeedback.selectionClick());
      _lockTickSide = true;
    } else if (!atLimit) {
      _lockTickSide = false;
    }
  }

  static double _deg(double rad) => rad * 180 / math.pi;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onPanStart: widget.enabled ? _panStart : null,
      onPanUpdate: widget.enabled ? _panUpdate : null,
      onPanEnd: widget.enabled ? (_) => widget.onRelease?.call() : null,
      onPanCancel:
          widget.enabled ? () => widget.onRelease?.call() : null,
      child: SkinBackdrop(
        skin: widget.skin,
        circle: true,
        child: CustomPaint(
          painter: _RacingWheelPainter(
            angle: widget.angleDeg,
            config: widget.config,
            enabled: widget.enabled,
            skinned: widget.skin != null,
          ),
          size: Size.infinite,
        ),
      ),
    );
  }
}

/// Motorsport wheel: flat-bottom rim with 10-and-2 grips, twin horizontal
/// spokes + bottom spoke, hub with metal ring and badge, red 12-o'clock
/// stripe, tick marks and a rotation arc on the backplate.
class _RacingWheelPainter extends CustomPainter {
  _RacingWheelPainter({
    required this.angle,
    required this.config,
    required this.enabled,
    this.skinned = false,
  }) : super(repaint: angle);

  final ValueNotifier<double> angle;
  final SteerConfig config;
  final bool enabled;

  /// Photo skin behind the plate: the opaque backplate is skipped so the
  /// photo shows through, and everything live still paints on top.
  final bool skinned;

  @override
  void paint(Canvas canvas, Size size) {
    final c = size.center(Offset.zero);
    final r = math.min(size.width, size.height) / 2 - 3;
    if (r <= 8) return;
    final deg = angle.value;
    final value = WheelMath.angleToValue(deg, config);

    _backplate(canvas, c, r);
    _tickMarks(canvas, c, r, deg);

    canvas.save();
    canvas.translate(c.dx, c.dy);
    canvas.rotate(deg * math.pi / 180);

    final rimR = r * 0.80;
    _rim(canvas, rimR);
    _spokes(canvas, rimR);
    _hub(canvas, rimR);
    canvas.restore();

    _rotationArc(canvas, c, r, value);
    _readout(canvas, c, r, deg, value);
  }

  void _backplate(Canvas canvas, Offset c, double r) {
    if (!skinned) {
      canvas.drawCircle(
        c,
        r,
        Paint()
          ..shader = RadialGradient(
            colors: [const Color(0xFF171B22), const Color(0xFF0C0E12)],
          ).createShader(Rect.fromCircle(center: c, radius: r)),
      );
    }
    canvas.drawCircle(
      c,
      r,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5
        ..color = kLine.withValues(alpha: enabled ? 1 : 0.5),
    );
  }

  void _tickMarks(Canvas canvas, Offset c, double r, double deg) {
    // Fixed ticks every 30 degrees; the one under the top marker shows how
    // far the wheel has rotated.
    final paint = Paint()
      ..color = const Color(0xFF3A404C)
      ..strokeWidth = 2
      ..strokeCap = StrokeCap.round;
    for (var a = 0; a < 360; a += 30) {
      final rad = (a - 90) * math.pi / 180;
      final inner = r - 10, outer = r - 4;
      canvas.drawLine(
        c + Offset(math.cos(rad) * inner, math.sin(rad) * inner),
        c + Offset(math.cos(rad) * outer, math.sin(rad) * outer),
        paint,
      );
    }
    // Top center pointer (12 o'clock reference) on the plate.
    final notch = Path()
      ..moveTo(c.dx, c.dy - r + 3)
      ..lineTo(c.dx - 5, c.dy - r + 13)
      ..lineTo(c.dx + 5, c.dy - r + 13)
      ..close();
    canvas.drawPath(notch, Paint()..color = kEngrave);
  }

  void _rim(Canvas canvas, double rimR) {
    // Flat-bottom racing silhouette: full circle with the bottom 60 degrees
    // flattened, plus bulged grips at 10 and 2 o'clock.
    const flatHalf = 32.0; // degrees of flat bottom each side of 6 o'clock
    final rimW = rimR * 0.20;
    final bandW = rimW * 0.62; // visible rim band width
    final flatY = rimR * 0.86;
    final inner = rimR - bandW;
    // Outer contour: arc from the right end of the flat bottom, up over the
    // top, down to the left end (counterclockwise on screen).
    final aR = flatHalf * math.pi / 180;
    final pR = Offset(math.sin(aR) * rimR, flatY);
    final pL = Offset(-math.sin(aR) * rimR, flatY);
    final path = Path()..moveTo(pR.dx, pR.dy);
    path.arcTo(Rect.fromCircle(center: Offset.zero, radius: rimR),
        math.pi / 2 - aR, -(360 - 2 * flatHalf) * math.pi / 180, false);
    path.lineTo(pL.dx, pL.dy);
    path.close();
    // Inner hole (drawn the other way around so nonZero winding cuts it).
    path.addOval(Rect.fromCircle(center: Offset.zero, radius: inner));
    canvas.drawPath(path, Paint()..color = _rimColor());
    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1
        ..color = Colors.white.withValues(alpha: 0.05),
    );

    // Glossy top sheen: bright arc along the middle of the upper rim band.
    final sheen = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = bandW * 0.7
      ..strokeCap = StrokeCap.round
      ..shader = SweepGradient(
        startAngle: -math.pi * 0.85,
        endAngle: -math.pi * 0.15,
        colors: [
          Colors.white.withValues(alpha: 0.0),
          Colors.white.withValues(alpha: enabled ? 0.16 : 0.05),
          Colors.white.withValues(alpha: 0.0),
        ],
        transform: const GradientRotation(-math.pi / 2),
      ).createShader(Rect.fromCircle(center: Offset.zero, radius: rimR));
    canvas.drawArc(
        Rect.fromCircle(center: Offset.zero, radius: rimR - bandW / 2),
        -math.pi * 0.82,
        math.pi * 0.64,
        false,
        sheen);

    // 12 o'clock racing stripe across the rim band.
    final stripe = Paint()
      ..color = kRed.withValues(alpha: enabled ? 0.95 : 0.4)
      ..strokeWidth = bandW * 0.9
      ..strokeCap = StrokeCap.butt;
    canvas.drawLine(
        Offset(0, -rimR), Offset(0, -rimR + bandW), stripe);

    // Grip bulges at 10 and 2 with stitching dots.
    for (final sx in <double>[-1, 1]) {
      final gx = sx * rimR * 0.62;
      final gy = -rimR * 0.78;
      canvas.drawCircle(
        Offset(gx, gy),
        rimW * 0.55,
        Paint()..color = _rimColor().withValues(alpha: 1),
      );
      final stitch = Paint()..color = kAmber.withValues(alpha: enabled ? 0.75 : 0.25);
      for (var i = 0; i < 3; i++) {
        canvas.drawCircle(
          Offset(gx + sx * rimW * (i - 1) * 0.4, gy),
          1.1,
          stitch,
        );
      }
    }
  }

  Color _rimColor() =>
      enabled ? const Color(0xFF262B34) : const Color(0xFF1B1F26);

  void _spokes(Canvas canvas, double rimR) {
    final spoke = Paint()
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: const [Color(0xFF333947), Color(0xFF1F242C)],
      ).createShader(Rect.fromCircle(center: Offset.zero, radius: rimR))
      ..strokeWidth = rimR * 0.16
      ..strokeCap = StrokeCap.round;
    // Symmetric twin lateral spokes to 10 and 2 o'clock, plus the bottom
    // spoke to the flat section. All rotate with the rim (same transform).
    for (final a in <double>[-5 * math.pi / 6, -math.pi / 6]) {
      canvas.drawLine(
        Offset(math.cos(a) * rimR * 0.20, math.sin(a) * rimR * 0.20),
        Offset(math.cos(a) * rimR * 0.95, math.sin(a) * rimR * 0.95),
        spoke,
      );
    }
    canvas.drawLine(Offset(0, rimR * 0.20), Offset(0, rimR * 0.90), spoke);
    // Spoke screws on each arm.
    final screw = Paint()..color = const Color(0xFF4A5160);
    for (final a in <double>[-5 * math.pi / 6, -math.pi / 6, math.pi / 2]) {
      canvas.drawCircle(
        Offset(math.cos(a) * rimR * 0.40, math.sin(a) * rimR * 0.40),
        rimR * 0.038,
        screw,
      );
    }
  }

  void _hub(Canvas canvas, double rimR) {
    final hubR = rimR * 0.34;
    // Spoke-junction cover so the arms meet the hub cleanly.
    canvas.drawCircle(
      Offset.zero,
      hubR * 1.06,
      Paint()..color = const Color(0xFF191D24),
    );
    canvas.drawCircle(
      Offset.zero,
      hubR,
      Paint()
        ..shader = RadialGradient(
          colors: const [Color(0xFF2A2F39), Color(0xFF191D24)],
        ).createShader(Rect.fromCircle(center: Offset.zero, radius: hubR)),
    );
    // Metal ring.
    canvas.drawCircle(
      Offset.zero,
      hubR,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = hubR * 0.16
        ..shader = SweepGradient(
          colors: const [
            Color(0xFF596273),
            Color(0xFF2E333D),
            Color(0xFF6B7488),
            Color(0xFF2E333D),
            Color(0xFF596273),
          ],
        ).createShader(Rect.fromCircle(center: Offset.zero, radius: hubR)),
    );
    // Center marker line (shows orientation at a glance).
    final mark = Paint()
      ..color = kAmber.withValues(alpha: enabled ? 0.95 : 0.35)
      ..strokeWidth = hubR * 0.14
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(Offset(0, -hubR * 0.55), Offset(0, -hubR * 0.15), mark);
  }

  void _rotationArc(Canvas canvas, Offset c, double r, double value) {
    if (value.abs() < 0.005) return;
    final arc = Paint()
      ..color = (value < 0 ? kAmber : kLedGreen).withValues(alpha: 0.85)
      ..strokeWidth = 4
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round;
    canvas.drawArc(Rect.fromCircle(center: c, radius: r - 2), -math.pi / 2,
        value < 0 ? -value * math.pi : value * math.pi, false, arc);
  }

  void _readout(
      Canvas canvas, Offset c, double r, double deg, double value) {
    final txt = '${deg.abs().round()}°';
    final tp = TextPainter(
      text: TextSpan(
        text: txt,
        style: TextStyle(
          color: value.abs() < 0.005
              ? kMuted
              : (value < 0 ? kAmber : kLedGreen),
          fontSize: r * 0.105,
          fontWeight: FontWeight.w700,
          fontFeatures: const [FontFeature.tabularFigures()],
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    // LCD-style pill on the plate just below the rim's flat section, always
    // level (drawn after the wheel transform).
    const padH = 7.0, padV = 4.0;
    final pill = RRect.fromRectAndRadius(
      Rect.fromCenter(
        center: Offset(c.dx, c.dy + r * 0.88),
        width: tp.width + padH * 2,
        height: tp.height + padV * 2,
      ),
      const Radius.circular(6),
    );
    canvas.drawRRect(pill, Paint()..color = const Color(0xFF06080B));
    canvas.drawRRect(
      pill,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1
        ..color = kLine,
    );
    tp.paint(canvas,
        Offset(c.dx - tp.width / 2, c.dy + r * 0.88 - tp.height / 2));
  }

  @override
  bool shouldRepaint(_RacingWheelPainter old) =>
      old.config != config || old.enabled != enabled || old.skinned != skinned;
}

/// Analog pedal: finger height maps to travel, hinged look with tick marks.
class PedalWidget extends StatefulWidget {
  const PedalWidget({
    super.key,
    required this.value,
    required this.onPedal,
    required this.label,
    required this.color,
    required this.config,
    this.skin,
    this.enabled = true,
  });

  final ValueNotifier<double> value;
  final ValueChanged<double> onPedal;
  final String label;
  final Color color;
  final PedalConfig config;

  /// Optional photo skin key rendered behind the live pedal painter.
  final String? skin;
  final bool enabled;

  @override
  State<PedalWidget> createState() => _PedalWidgetState();
}

class _PedalWidgetState extends State<PedalWidget> {
  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      ignoring: !widget.enabled,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onPanDown: (d) => _setFrom(d.localPosition),
        onPanUpdate: (d) => _setFrom(d.localPosition),
        onPanEnd: (_) => _release(),
        onPanCancel: () => _release(),
        child: SkinBackdrop(
          skin: widget.skin,
          radius: 12,
          child: CustomPaint(
            painter: _PedalPainter(
              value: widget.value,
              label: widget.label,
              color: widget.color,
              skinned: widget.skin != null,
            ),
            size: Size.infinite,
          ),
        ),
      ),
    );
  }

  void _setFrom(Offset p) {
    final size = context.size;
    if (size == null || size.height <= 0) return;
    final raw = (1 - p.dy / size.height).clamp(0.0, 1.0);
    widget.onPedal(widget.config.apply(raw));
  }

  void _release() {
    if (!widget.config.holdOnRelease) widget.onPedal(0);
  }
}

class _PedalPainter extends CustomPainter {
  _PedalPainter({
    required this.value,
    required this.label,
    required this.color,
    this.skinned = false,
  }) : super(repaint: value);

  final ValueNotifier<double> value;
  final String label;
  final Color color;

  /// Photo skin behind the pedal: the photo is the pedal body.
  final bool skinned;

  @override
  void paint(Canvas canvas, Size size) {
    final v = value.value.clamp(0.0, 1.0);
    final rect = Offset.zero & size;
    // Pedal plate (inset).
    final plate = rect.deflate(6);
    if (!skinned) {
      ElementSurface.paint(canvas, rect, 12);
      ElementSurface.paint(canvas, plate, 9, base: kPlastic);
    } else {
      // Skin mode: the photo is the pedal body — just frame it.
      canvas.drawRRect(
        RRect.fromRectAndRadius(rect, const Radius.circular(12)),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.5
          ..color = kLine,
      );
    }
    // Grip ribs.
    final rib = Paint()..color = const Color(0xFF2A2F38);
    for (var y = plate.top + 8; y < plate.bottom - 4; y += 7) {
      canvas.drawLine(
        Offset(plate.left + 5, y),
        Offset(plate.right - 5, y),
        rib..strokeWidth = 1.5,
      );
    }

    // Travel fill from the bottom.
    final h = plate.height * v;
    if (h > 1) {
      final fill = RRect.fromRectAndRadius(
          Rect.fromLTRB(plate.left, plate.bottom - h, plate.right, plate.bottom),
          const Radius.circular(8));
      canvas.drawRRect(
          fill, Paint()..color = color.withValues(alpha: 0.38));
      canvas.drawRRect(
        fill,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.5
          ..color = color.withValues(alpha: 0.9),
      );
    }

    // Tick marks down the side.
    final tick = Paint()
      ..color = kEngrave.withValues(alpha: 0.5)
      ..strokeWidth = 1;
    for (var i = 1; i <= 4; i++) {
      final y = plate.bottom - plate.height * i / 5;
      canvas.drawLine(
          Offset(plate.left + 1.5, y), Offset(plate.left + 5, y), tick);
    }

    ElementSurface.label(canvas, label,
        Offset(rect.center.dx, rect.top + 13),
        color: color.withValues(alpha: 0.95), size: 10);
    if (v > 0.005) {
      ElementSurface.label(
          canvas, '${(v * 100).round()}%',
          Offset(rect.center.dx, rect.bottom - 12),
          color: kLedGreen, size: 10);
    }
  }

  @override
  bool shouldRepaint(_PedalPainter old) =>
      old.label != label || old.color != color || old.skinned != skinned;
}

/// Round momentary button with a pressed glow.
class TouchButtonWidget extends StatelessWidget {
  const TouchButtonWidget({
    super.key,
    required this.pressed,
    required this.label,
    required this.onPressed,
    this.color,
    this.skin,
    this.enabled = true,
  });

  final bool pressed;
  final String label;
  final ValueChanged<bool> onPressed;
  final Color? color;

  /// Optional photo skin key rendered behind the live button painter.
  final String? skin;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final accent = color ?? kAmber;
    return IgnorePointer(
      ignoring: !enabled,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: (_) => onPressed(true),
        onTapUp: (_) => onPressed(false),
        onTapCancel: () => onPressed(false),
        child: SkinBackdrop(
          skin: skin,
          circle: true,
          child: CustomPaint(
            painter: _RoundButtonPainter(
                pressed: pressed,
                label: label,
                color: accent,
                skinned: skin != null),
            size: Size.infinite,
          ),
        ),
      ),
    );
  }
}

class _RoundButtonPainter extends CustomPainter {
  _RoundButtonPainter({
    required this.pressed,
    required this.label,
    required this.color,
    this.skinned = false,
  });

  final bool pressed;
  final String label;
  final Color color;

  /// Photo skin behind the button: the opaque machined body is skipped.
  final bool skinned;

  @override
  void paint(Canvas canvas, Size size) {
    final c = size.center(Offset.zero);
    final r = math.min(size.width, size.height) / 2 - 3;
    if (r <= 0) return;

    // Pressed glow halo.
    if (pressed) {
      canvas.drawCircle(c, r + 4, Paint()..color = color.withValues(alpha: 0.18));
    }
    // Machined body (the photo skin replaces it in skin mode).
    if (!skinned) {
      canvas.drawCircle(
        c,
        r,
        Paint()
          ..shader = RadialGradient(
            center: const Alignment(0, -0.5),
            colors: pressed
                ? [color.withValues(alpha: 0.55), color.withValues(alpha: 0.30)]
                : [const Color(0xFF232830), kPlastic],
          ).createShader(Rect.fromCircle(center: c, radius: r)),
      );
    } else if (pressed) {
      // Skin mode: a flat pressed tint keeps the press readable on the photo.
      canvas.drawCircle(
        c,
        r,
        Paint()..color = color.withValues(alpha: 0.30),
      );
    }
    // Bezel ring.
    canvas.drawCircle(
      c,
      r,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = pressed ? 2.5 : 1.5
        ..color = pressed ? color : color.withValues(alpha: 0.45),
    );
    canvas.drawCircle(
      c,
      r - 3,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1
        ..color = Colors.white.withValues(alpha: 0.05),
    );

    final tp = TextPainter(
      text: TextSpan(
          text: label,
          style: TextStyle(
              color: pressed ? Colors.white : Colors.white70,
              fontSize: (r * 0.38).clamp(9.0, 22.0),
              fontWeight: FontWeight.w800)),
      textDirection: TextDirection.ltr,
      maxLines: 1,
    )..layout(maxWidth: r * 1.7);
    tp.paint(canvas, c - Offset(tp.width / 2, tp.height / 2));
  }

  @override
  bool shouldRepaint(_RoundButtonPainter old) =>
      old.pressed != pressed ||
      old.label != label ||
      old.color != color ||
      old.skinned != skinned;
}

/// Analog thumbstick with a spring knob.
class StickWidget extends StatefulWidget {
  const StickWidget({
    super.key,
    required this.offset,
    required this.onStick,
    this.skin,
    this.enabled = true,
  });

  /// Knob offset, dx/dy in -1..1.
  final ValueNotifier<Offset> offset;

  /// New normalized (dx, dy).
  final ValueChanged<Offset> onStick;

  /// Optional photo skin key rendered behind the live stick painter.
  final String? skin;
  final bool enabled;

  @override
  State<StickWidget> createState() => _StickWidgetState();
}

class _StickWidgetState extends State<StickWidget> {
  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      ignoring: !widget.enabled,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onPanStart: (d) => _setFrom(d.localPosition),
        onPanUpdate: (d) => _setFrom(d.localPosition),
        onPanEnd: (_) => widget.onStick(Offset.zero),
        onPanCancel: () => widget.onStick(Offset.zero),
        child: SkinBackdrop(
          skin: widget.skin,
          circle: true,
          child: CustomPaint(
            painter: _StickPainter(
                offset: widget.offset, skinned: widget.skin != null),
            size: Size.infinite,
          ),
        ),
      ),
    );
  }

  void _setFrom(Offset p) {
    final size = context.size;
    if (size == null) return;
    final c = size.center(Offset.zero);
    final r = math.min(size.width, size.height) / 2;
    if (r <= 0) return;
    var v = (p - c) / r;
    final len = v.distance;
    if (len > 1) v = v / len;
    widget.onStick(Offset(v.dx.clamp(-1.0, 1.0), v.dy.clamp(-1.0, 1.0)));
  }
}

class _StickPainter extends CustomPainter {
  _StickPainter({required this.offset, this.skinned = false})
      : super(repaint: offset);

  final ValueNotifier<Offset> offset;

  /// Photo skin behind the dish: the opaque plate fill is skipped.
  final bool skinned;

  @override
  void paint(Canvas canvas, Size size) {
    final c = size.center(Offset.zero);
    final r = math.min(size.width, size.height) / 2 - 3;
    if (r <= 0) return;
    if (!skinned) {
      canvas.drawCircle(
        c,
        r,
        Paint()
          ..shader = RadialGradient(
            colors: const [Color(0xFF161A20), Color(0xFF0D1015)],
          ).createShader(Rect.fromCircle(center: c, radius: r)),
      );
    }
    canvas.drawCircle(
      c,
      r,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5
        ..color = kLine,
    );
    // Crosshair.
    final hair = Paint()
      ..color = const Color(0xFF23262E)
      ..strokeWidth = 1;
    canvas.drawLine(Offset(c.dx - r * .6, c.dy), Offset(c.dx + r * .6, c.dy), hair);
    canvas.drawLine(Offset(c.dx, c.dy - r * .6), Offset(c.dx, c.dy + r * .6), hair);
    // Knob.
    final kr = r * 0.34;
    final k = c + Offset(offset.value.dx, offset.value.dy) * (r - kr);
    canvas.drawCircle(
      k,
      kr,
      Paint()
        ..shader = RadialGradient(
          center: const Alignment(-0.3, -0.4),
          colors: const [Color(0xFF3A4150), Color(0xFF23272F)],
        ).createShader(Rect.fromCircle(center: k, radius: kr)),
    );
    canvas.drawCircle(
      k,
      kr,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2
        ..color = kAmber.withValues(alpha: 0.85),
    );
  }

  @override
  bool shouldRepaint(_StickPainter old) => old.skinned != skinned;
}

/// D-pad: four momentary directions on one dish (button mapping
/// up=base, right=+1, down=+2, left=+3 — Xbox order).
class DpadWidget extends StatefulWidget {
  const DpadWidget({
    super.key,
    required this.baseButton,
    required this.onButton,
    required this.heldButtons,
    this.skin,
    this.enabled = true,
  });

  final int baseButton;
  final ValueChanged<(int, bool)> onButton;

  /// Live held button set (for the pressed highlight).
  final Set<int> heldButtons;

  /// Optional photo skin key rendered behind the live d-pad painter.
  final String? skin;
  final bool enabled;

  @override
  State<DpadWidget> createState() => _DpadWidgetState();
}

class _DpadWidgetState extends State<DpadWidget> {
  int _pressed = -1; // direction index while the finger is down, -1 = up

  /// Direction index from a local position, or -1 outside the dish.
  int _dirAt(Offset local, Size size) {
    final v = local - size.center(Offset.zero);
    final r = math.min(size.width, size.height) / 2;
    if (r <= 0 || v.distance > r) return -1;
    return v.dx.abs() > v.dy.abs() ? (v.dx > 0 ? 1 : 3) : (v.dy > 0 ? 2 : 0);
  }

  void _moveTo(Offset local) {
    final size = context.size;
    if (size == null) return;
    final idx = _dirAt(local, size);
    if (idx == _pressed) return;
    if (_pressed >= 0) widget.onButton((widget.baseButton + _pressed, false));
    _pressed = idx;
    if (idx >= 0) widget.onButton((widget.baseButton + idx, true));
    setState(() {});
  }

  void _release() {
    if (_pressed >= 0) widget.onButton((widget.baseButton + _pressed, false));
    _pressed = -1;
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      ignoring: !widget.enabled,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onPanDown: (d) => _moveTo(d.localPosition),
        onPanUpdate: (d) => _moveTo(d.localPosition),
        onPanEnd: (_) => _release(),
        onPanCancel: _release,
        child: SkinBackdrop(
          skin: widget.skin,
          circle: true,
          child: CustomPaint(
            painter: _DpadPainter(
                baseButton: widget.baseButton,
                held: widget.heldButtons,
                skinned: widget.skin != null),
            size: Size.infinite,
          ),
        ),
      ),
    );
  }
}

class _DpadPainter extends CustomPainter {
  _DpadPainter({
    required this.baseButton,
    required this.held,
    this.skinned = false,
  });

  final int baseButton;
  final Set<int> held;

  /// Photo skin behind the dish: the opaque plate fill is skipped.
  final bool skinned;

  @override
  void paint(Canvas canvas, Size size) {
    final c = size.center(Offset.zero);
    final r = math.min(size.width, size.height) / 2 - 3;
    if (r <= 0) return;
    if (!skinned) {
      canvas.drawCircle(
        c,
        r,
        Paint()
          ..shader = RadialGradient(
            colors: const [Color(0xFF171B22), Color(0xFF0C0E12)],
          ).createShader(Rect.fromCircle(center: c, radius: r)),
      );
    }
    canvas.drawCircle(
        c, r, Paint()..style = PaintingStyle.stroke..strokeWidth = 1.5..color = kLine);

    // Cross grooves separating the four keys (Xbox-dish look).
    final groove = Paint()
      ..color = const Color(0xFF0C0E12)
      ..strokeWidth = 2.5;
    canvas.drawLine(Offset(c.dx - r * 0.92, c.dy), Offset(c.dx + r * 0.92, c.dy), groove);
    canvas.drawLine(Offset(c.dx, c.dy - r * 0.92), Offset(c.dx, c.dy + r * 0.92), groove);

    // Four wedge keys.
    for (var i = 0; i < 4; i++) {
      final start = -math.pi / 2 + i * math.pi / 2 + 0.06;
      final sweep = math.pi / 2 - 0.12;
      final active = held.contains(baseButton + i);
      final wedge = Path()
        ..moveTo(c.dx, c.dy)
        ..arcTo(Rect.fromCircle(center: c, radius: r - 6), start, sweep, false)
        ..close();
      canvas.drawPath(
        wedge,
        Paint()
          ..color = active
              ? kAmber.withValues(alpha: 0.30)
              : (skinned
                  ? const Color(0x2420242C)
                  : const Color(0xFF20242C)),
      );
      canvas.drawPath(
        wedge,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1
          ..color = active ? kAmber : kLine,
      );
      // Arrow glyph.
      final midA = start + sweep / 2;
      final g = Offset(math.cos(midA), math.sin(midA)) * r * 0.62;
      final p = c + g;
      canvas.save();
      canvas.translate(p.dx, p.dy);
      canvas.rotate(midA + math.pi / 2);
      final s = r * 0.13; // arrow size
      final arrow = Paint()
        ..color = active ? kAmber : kEngrave
        ..style = PaintingStyle.stroke
        ..strokeWidth = s * 0.40
        ..strokeCap = StrokeCap.round;
      canvas.drawLine(Offset(0, s), Offset.zero, arrow);
      canvas.drawLine(Offset(-s * 0.85, -s * 0.4), Offset.zero, arrow);
      canvas.drawLine(Offset(s * 0.85, -s * 0.4), Offset.zero, arrow);
      canvas.restore();
    }
    // Center pivot.
    canvas.drawCircle(
        c, r * 0.16, Paint()..color = const Color(0xFF232830));
    canvas.drawCircle(
      c,
      r * 0.16,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1
        ..color = kLine,
    );
  }

  @override
  bool shouldRepaint(_DpadPainter old) =>
      old.skinned != skinned || !setEquals(held, old.held);
}

/// Latching toggle switch: tap flips on/off and holds the button down while
/// on (like a real rocker). A second tap releases it.
class ToggleWidget extends StatelessWidget {
  const ToggleWidget({
    super.key,
    required this.button,
    required this.onButton,
    required this.on,
    this.label = '',
    this.skin,
    this.enabled = true,
  });

  final int button;
  final ValueChanged<bool> onButton;

  /// Latched state.
  final bool on;

  final String label;

  /// Optional photo skin key rendered behind the live toggle painter.
  final String? skin;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      ignoring: !enabled,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => onButton(!on),
        child: SkinBackdrop(
          skin: skin,
          radius: 10,
          child: CustomPaint(
            painter: _TogglePainter(
                on: on, label: label, skinned: skin != null),
            size: Size.infinite,
          ),
        ),
      ),
    );
  }
}

class _TogglePainter extends CustomPainter {
  _TogglePainter({
    required this.on,
    required this.label,
    this.skinned = false,
  });

  final bool on;
  final String label;

  /// Photo skin behind the switch: the photo is the body plate.
  final bool skinned;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    if (skinned) {
      // Skin mode: the photo is the body — frame it and tint when on.
      if (on) {
        canvas.drawRRect(
          RRect.fromRectAndRadius(rect, const Radius.circular(10)),
          Paint()..color = kLedGreen.withValues(alpha: 0.12),
        );
      }
      canvas.drawRRect(
        RRect.fromRectAndRadius(rect, const Radius.circular(10)),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.5
          ..color = on ? kLedGreen.withValues(alpha: 0.7) : kLine,
      );
    } else {
      ElementSurface.paint(
        canvas,
        rect,
        10,
        base: on ? kSurfaceHi : kPlastic,
        border: on ? kLedGreen.withValues(alpha: 0.7) : kLine,
      );
    }
    // Track + lever on the left half, label on the right.
    final trackRect = Rect.fromCenter(
      center: Offset(rect.height / 2, rect.center.dy),
      width: rect.height * 0.52,
      height: rect.height * 0.72,
    );
    final track = RRect.fromRectAndRadius(
        trackRect, Radius.circular(rect.height * 0.36));
    canvas.drawRRect(
        track, Paint()..color = on ? kLedGreen.withValues(alpha: 0.25) : const Color(0xFF11141A));
    final leverDy = on
        ? trackRect.center.dy - trackRect.height * 0.22
        : trackRect.center.dy + trackRect.height * 0.22;
    canvas.drawCircle(
      Offset(trackRect.center.dx, leverDy),
      trackRect.height * 0.30,
      Paint()..color = on ? kLedGreen : const Color(0xFF3A404C),
    );
    // LED dot.
    canvas.drawCircle(
      Offset(trackRect.center.dx, rect.top + 7),
      2.2,
      Paint()..color = on ? kLedGreen : const Color(0xFF2A2F38),
    );
    ElementSurface.label(
      canvas,
      label,
      Offset(rect.center.dx + rect.height * 0.30, rect.center.dy),
      color: on ? Colors.white : kEngrave,
      size: 11,
    );
  }

  @override
  bool shouldRepaint(_TogglePainter old) =>
      old.on != on || old.label != label || old.skinned != skinned;
}

/// Rocker switch — a two-position momentary switch on one body: the upper
/// half sends `baseButton`, the lower half `baseButton+1`, and both release
/// when the finger lifts (truck range/splitter style).
class RockerWidget extends StatefulWidget {
  const RockerWidget({
    super.key,
    required this.baseButton,
    required this.onButton,
    required this.heldButtons,
    this.label = '',
    this.skin,
    this.enabled = true,
  });

  /// Up = [baseButton], down = [baseButton] + 1.
  final int baseButton;
  final ValueChanged<(int, bool)> onButton;

  /// Live held button set (for the pressed highlight).
  final Set<int> heldButtons;

  final String label;

  /// Optional photo skin key rendered behind the live rocker painter.
  final String? skin;
  final bool enabled;

  @override
  State<RockerWidget> createState() => _RockerWidgetState();
}

class _RockerWidgetState extends State<RockerWidget> {
  int _pressed = -1; // 0 = up, 1 = down, -1 = released

  int _dirAt(Offset local, Size size) =>
      local.dy < size.height / 2 ? 0 : 1;

  void _moveTo(Offset local) {
    final size = context.size;
    if (size == null) return;
    final idx = _dirAt(local, size);
    if (idx == _pressed) return;
    if (_pressed >= 0) {
      widget.onButton((widget.baseButton + _pressed, false));
    }
    _pressed = idx;
    widget.onButton((widget.baseButton + idx, true));
    setState(() {});
  }

  void _release() {
    if (_pressed >= 0) {
      widget.onButton((widget.baseButton + _pressed, false));
    }
    _pressed = -1;
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      ignoring: !widget.enabled,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onPanDown: (d) => _moveTo(d.localPosition),
        onPanUpdate: (d) => _moveTo(d.localPosition),
        onPanEnd: (_) => _release(),
        onPanCancel: _release,
        child: SkinBackdrop(
          skin: widget.skin,
          radius: 10,
          child: CustomPaint(
            painter: _RockerPainter(
              baseButton: widget.baseButton,
              held: widget.heldButtons,
              pressedIndex: _pressed,
              label: widget.label,
              skinned: widget.skin != null),
            size: Size.infinite,
          ),
        ),
      ),
    );
  }
}

class _RockerPainter extends CustomPainter {
  _RockerPainter({
    required this.baseButton,
    required this.held,
    required this.pressedIndex,
    required this.label,
    this.skinned = false,
  });

  final int baseButton;
  final Set<int> held;

  /// Currently touched half while the finger is down (-1 none).
  final int pressedIndex;
  final String label;

  /// Photo skin behind the rocker: the photo is the body plate.
  final bool skinned;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    if (skinned) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(rect, const Radius.circular(10)),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.5
          ..color = kLine,
      );
    } else {
      ElementSurface.paint(canvas, rect, 10);
    }

    final upOn = held.contains(baseButton) || pressedIndex == 0;
    final downOn = held.contains(baseButton + 1) || pressedIndex == 1;
    final half = 6.0;
    final topHalf = Rect.fromLTRB(rect.left + half, rect.top + half,
        rect.right - half, rect.top + rect.height * 0.44);
    final botHalf = Rect.fromLTRB(rect.left + half,
        rect.bottom - rect.height * 0.44, rect.right - half, rect.bottom - half);

    _paintPad(canvas, topHalf, upOn);
    _paintPad(canvas, botHalf, downOn);

    // Direction chevrons.
    final cx = rect.center.dx;
    final cyTop = topHalf.center.dy;
    final cyBot = botHalf.center.dy;
    final upArrow = Paint()
      ..color = upOn ? Colors.white : kEngrave
      ..strokeWidth = 2.2
      ..strokeCap = StrokeCap.round
      ..style = PaintingStyle.stroke;
    final downArrow = Paint()
      ..color = downOn ? Colors.white : kEngrave
      ..strokeWidth = 2.2
      ..strokeCap = StrokeCap.round
      ..style = PaintingStyle.stroke;
    _chevron(canvas, Offset(cx, cyTop), -1, upArrow, upOn);
    _chevron(canvas, Offset(cx, cyBot), 1, downArrow, downOn);

    // Label across the middle pivot bar.
    canvas.drawLine(
      Offset(rect.left + half * 0.6, rect.center.dy),
      Offset(rect.right - half * 0.6, rect.center.dy),
      Paint()
        ..color = kLine
        ..strokeWidth = 2,
    );
    if (label.isNotEmpty) {
      ElementSurface.label(
        canvas,
        label,
        Offset(cx, rect.center.dy),
        color: kEngrave,
        size: 9,
      );
    }
  }

  void _paintPad(Canvas canvas, Rect r, bool on) {
    final rr = RRect.fromRectAndRadius(r, const Radius.circular(7));
    if (skinned) {
      if (on) {
        canvas.drawRRect(rr, Paint()..color = kAmber.withValues(alpha: 0.30));
      }
    } else {
      canvas.drawRRect(
        rr,
        Paint()..color = on
            ? kAmber.withValues(alpha: 0.30)
            : const Color(0xFF161A20),
      );
    }
    canvas.drawRRect(
      rr,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5
        ..color = on ? kAmber : kLine,
    );
  }

  void _chevron(Canvas canvas, Offset c, int dir, Paint p, bool on) {
    final w = 7.0, h = 4.0;
    final path = Path()
      ..moveTo(c.dx - w, c.dy + dir * h)
      ..lineTo(c.dx, c.dy - dir * h)
      ..lineTo(c.dx + w, c.dy + dir * h);
    canvas.drawPath(path, p);
    if (on) {
      canvas.drawCircle(c, 1.6, Paint()..color = kAmber);
    }
  }

  @override
  bool shouldRepaint(_RockerPainter old) =>
      old.pressedIndex != pressedIndex ||
      old.label != label ||
      old.baseButton != baseButton ||
      old.skinned != skinned;
}

/// Fader (slider) bound to throttle or brake: value stays where left
/// (throttle lever style) and drives the bound analog axis.
class SliderWidget extends StatefulWidget {
  const SliderWidget({
    super.key,
    required this.value,
    required this.onValue,
    required this.label,
    required this.color,
    this.skin,
    this.enabled = true,
  });

  final ValueNotifier<double> value;
  final ValueChanged<double> onValue;
  final String label;
  final Color color;

  /// Optional photo skin key rendered behind the live fader painter.
  final String? skin;
  final bool enabled;

  @override
  State<SliderWidget> createState() => _SliderWidgetState();
}

class _SliderWidgetState extends State<SliderWidget> {
  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      ignoring: !widget.enabled,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onPanDown: (d) => _setFrom(d.localPosition),
        onPanUpdate: (d) => _setFrom(d.localPosition),
        child: SkinBackdrop(
          skin: widget.skin,
          radius: 10,
          child: CustomPaint(
            painter: _SliderPainter(
                value: widget.value,
                label: widget.label,
                color: widget.color,
                skinned: widget.skin != null),
            size: Size.infinite,
          ),
        ),
      ),
    );
  }

  void _setFrom(Offset p) {
    final size = context.size;
    if (size == null || size.width <= 0) return;
    // Map across the PAINTED track, not the widget body: the track is
    // inset by 0.30 * height on both sides (_SliderPainter), so mapping
    // the full width left dead travel at each end of the fader
    // (issue #3 round 4 (ii)7).
    final inset = size.height * 0.30;
    final usable = size.width - inset * 2;
    if (usable <= 0) return;
    widget.onValue(((p.dx - inset) / usable).clamp(0.0, 1.0));
  }
}

class _SliderPainter extends CustomPainter {
  _SliderPainter({
    required this.value,
    required this.label,
    required this.color,
    this.skinned = false,
  }) : super(repaint: value);

  final ValueNotifier<double> value;
  final String label;
  final Color color;

  /// Photo skin behind the fader: the photo is the body plate.
  final bool skinned;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    if (skinned) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(rect, const Radius.circular(10)),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.5
          ..color = kLine,
      );
    } else {
      ElementSurface.paint(canvas, rect, 10);
    }
    final v = value.value.clamp(0.0, 1.0);
    final midY = rect.center.dy;

    // Track.
    final inset = rect.height * 0.30;
    final track = Rect.fromLTRB(
        rect.left + inset, midY - 3, rect.right - inset, midY + 3);
    canvas.drawRRect(
      RRect.fromRectAndRadius(track, const Radius.circular(3)),
      Paint()..color = const Color(0xFF11141A),
    );
    // Filled portion + LED thumb.
    if (v > 0.002) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(
            Rect.fromLTRB(track.left, track.top,
                track.left + track.width * v, track.bottom),
            const Radius.circular(3)),
        Paint()..color = color.withValues(alpha: 0.55),
      );
    }
    final thumbX = track.left + track.width * v;
    canvas.drawCircle(
      Offset(thumbX, midY),
      rect.height * 0.26,
      Paint()
        ..shader = RadialGradient(
          center: const Alignment(-0.3, -0.4),
          colors: const [Color(0xFF3A4150), Color(0xFF20242B)],
        ).createShader(Rect.fromCircle(
            center: Offset(thumbX, midY), radius: rect.height * 0.26)),
    );
    canvas.drawCircle(
      Offset(thumbX, midY),
      rect.height * 0.26,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2
        ..color = color,
    );
    // End labels.
    ElementSurface.label(
        canvas, label, Offset(rect.left + inset + 2, rect.top + 9), size: 9);
    if (v > 0.002) {
      ElementSurface.label(
          canvas,
          '${(v * 100).round()}%',
          Offset(rect.right - inset - 8, rect.top + 9),
          color: color,
          size: 9);
    }
  }

  @override
  bool shouldRepaint(_SliderPainter old) =>
      old.label != label || old.color != color || old.skinned != skinned;
}

/// PRND gear selector — momentary press (150 ms) per chip, so games that
/// expect single inputs work.
class PrndWidget extends StatefulWidget {
  const PrndWidget({
    super.key,
    required this.baseButton,
    required this.onButton,
    required this.activeGear,
    this.skin,
    this.enabled = true,
  });

  /// P = [baseButton], R = +1, N = +2, D = +3.
  final int baseButton;
  final ValueChanged<(int, bool)> onButton;
  final int activeGear; // 0..3, -1 none

  /// Optional photo skin key rendered behind the gear chips.
  final String? skin;
  final bool enabled;

  @override
  State<PrndWidget> createState() => _PrndWidgetState();
}

class _PrndWidgetState extends State<PrndWidget> {
  static const _labels = ['P', 'R', 'N', 'D'];

  /// Bumped on every tap; the 150 ms release callback only fires while its
  /// generation still matches — the widget (and its inputs) can be disposed
  /// while the release is pending (page switch, template change).
  int _generation = 0;

  /// Gear whose 150 ms release is still pending, -1 none. A faster re-tap
  /// of another gear cancels that timer via the generation bump — the gear
  /// is released at once instead of staying pressed (issue #3 (ii)4).
  int _heldGear = -1;

  @override
  void dispose() {
    // A tap whose 150 ms release is still pending must not die with the
    // widget — the generation bump cancels the timer, so release the held
    // gear here or the button stays pressed on the PC (issue #3 round 3
    // (i)4). Release only: the press already went out when it happened.
    final held = _heldGear;
    if (held >= 0) {
      widget.onButton((widget.baseButton + held, false));
    }
    _generation++;
    super.dispose();
  }

  void _tap(int i) {
    final held = _heldGear;
    if (held >= 0 && held != i) {
      widget.onButton((widget.baseButton + held, false));
    }
    _heldGear = i;
    widget.onButton((widget.baseButton + i, true));
    final gen = ++_generation;
    Future.delayed(const Duration(milliseconds: 150), () {
      if (!mounted || gen != _generation) return;
      if (_heldGear == i) _heldGear = -1;
      widget.onButton((widget.baseButton + i, false));
    });
  }

  @override
  Widget build(BuildContext context) {
    return SkinBackdrop(
      skin: widget.skin,
      radius: 10,
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
        children: [
          for (var i = 0; i < 4; i++)
            Expanded(
              child: _GearChip(
                label: _labels[i],
                highlight: i == widget.activeGear,
                enabled: widget.enabled,
                translucent: widget.skin != null,
                onTap: () => _tap(i),
              ),
            ),
        ],
      ),
    );
  }
}

class _GearChip extends StatelessWidget {
  const _GearChip({
    required this.label,
    required this.onTap,
    this.highlight = false,
    this.enabled = true,
    this.translucent = false,
  });

  final String label;
  final VoidCallback onTap;
  final bool highlight;
  final bool enabled;

  /// Skin mode: let the photo skin show through the chip body.
  final bool translucent;

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      ignoring: !enabled,
      child: GestureDetector(
        onTap: onTap,
        child: AspectRatio(
          aspectRatio: 1.25,
          child: Container(
            margin: const EdgeInsets.symmetric(horizontal: 3, vertical: 2),
            decoration: BoxDecoration(
              color: highlight
                  ? kAmber.withValues(alpha: 0.28)
                  : (translucent ? const Color(0x99141A22) : kSurfaceHi),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                  color: highlight ? kAmber : kLine, width: 2),
            ),
            alignment: Alignment.center,
            child: Text(
              label,
              style: TextStyle(
                color: highlight ? kAmber : Colors.white70,
                fontSize: 20,
                fontWeight: FontWeight.w800,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Paddle shifters: hold + / −.
class ShiftWidget extends StatelessWidget {
  const ShiftWidget({
    super.key,
    required this.baseButton,
    required this.onButton,
    required this.heldButtons,
    this.skin,
    this.enabled = true,
  });

  /// Up = [baseButton], down = +1.
  final int baseButton;
  final ValueChanged<(int, bool)> onButton;

  /// Live held set (pressed highlight).
  final Set<int> heldButtons;

  /// Optional photo skin key rendered behind the paddle painters.
  final String? skin;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
      children: [
        Expanded(
          child: _Paddle(
            label: '+',
            pressed: heldButtons.contains(baseButton),
            enabled: enabled,
            skin: skin,
            onHold: (down) => onButton((baseButton, down)),
          ),
        ),
        Expanded(
          child: _Paddle(
            label: '−',
            pressed: heldButtons.contains(baseButton + 1),
            enabled: enabled,
            skin: skin,
            onHold: (down) => onButton((baseButton + 1, down)),
          ),
        ),
      ],
    );
  }
}

class _Paddle extends StatelessWidget {
  const _Paddle({
    required this.label,
    required this.onHold,
    this.pressed = false,
    this.enabled = true,
    this.skin,
  });

  final String label;
  final ValueChanged<bool> onHold;
  final bool pressed;
  final bool enabled;

  /// Optional photo skin key rendered behind the live paddle painter.
  final String? skin;

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      ignoring: !enabled,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: (_) => onHold(true),
        onTapUp: (_) => onHold(false),
        onTapCancel: () => onHold(false),
        child: SkinBackdrop(
          skin: skin,
          radius: 14,
          child: CustomPaint(
            painter: _PaddlePainter(
                label: label, pressed: pressed, skinned: skin != null),
            size: Size.infinite,
          ),
        ),
      ),
    );
  }
}

class _PaddlePainter extends CustomPainter {
  _PaddlePainter({
    required this.label,
    required this.pressed,
    this.skinned = false,
  });

  final String label;
  final bool pressed;

  /// Photo skin behind the blade: the blade paints translucent over it.
  final bool skinned;

  @override
  void paint(Canvas canvas, Size size) {
    // Blade shape: rounded top, tapered tip.
    final w = size.width, h = size.height;
    final path = Path()
      ..moveTo(w * 0.5, h * 0.06)
      ..quadraticBezierTo(w * 0.97, h * 0.10, w * 0.90, h * 0.62)
      ..quadraticBezierTo(w * 0.86, h * 0.95, w * 0.5, h * 0.95)
      ..quadraticBezierTo(w * 0.14, h * 0.95, w * 0.10, h * 0.62)
      ..quadraticBezierTo(w * 0.03, h * 0.10, w * 0.5, h * 0.06)
      ..close();
    canvas.drawPath(
      path,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: pressed
              ? [kAmber.withValues(alpha: 0.55), kAmber.withValues(alpha: 0.28)]
              : skinned
                  ? const [Color(0x8C3E4656), Color(0x8C272D38)]
                  : const [Color(0xFF3E4656), Color(0xFF272D38)],
        ).createShader(Offset.zero & size),
    );
    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = pressed ? 2.5 : 1.5
        ..color = pressed ? kAmber : const Color(0xFF4A5568),
    );
    // Grooves.
    final groove = Paint()
      ..color = const Color(0xFF151A22)
      ..strokeWidth = 2.0;
    for (var i = 1; i <= 3; i++) {
      final y = h * (0.12 + i * 0.07);
      canvas.drawLine(Offset(w * 0.22, y), Offset(w * 0.78, y), groove);
    }
    final tp = TextPainter(
      text: TextSpan(
          text: label,
          style: TextStyle(
              color: pressed ? Colors.white : kAmber,
              fontSize: (h * 0.34).clamp(12.0, 30.0),
              fontWeight: FontWeight.w800)),
      textDirection: TextDirection.ltr,
    )..layout();
    tp.paint(canvas,
        Offset(w / 2 - tp.width / 2, h * 0.62 - tp.height / 2));
  }

  @override
  bool shouldRepaint(_PaddlePainter old) =>
      old.label != label || old.pressed != pressed || old.skinned != skinned;
}

/// Static mini-preview used by the editor canvas (non-interactive).
class ElementPreview extends StatelessWidget {
  const ElementPreview({super.key, required this.element, this.selected = false});

  final TplElement element;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
            color: selected ? cs.primary : kLine, width: selected ? 2 : 1),
        color: kSurfaceHi.withValues(alpha: 0.6),
      ),
      child: Center(child: _icon()),
    );
  }

  Widget _icon() {
    final (icon, text) = switch (element.kind) {
      ElKind.wheel => (Icons.radio_button_checked, element.label),
      ElKind.pedalGas => (Icons.keyboard_double_arrow_up, 'GAS'),
      ElKind.pedalBrake => (Icons.keyboard_double_arrow_down, 'BRAKE'),
      ElKind.button => (Icons.circle_outlined, element.label),
      ElKind.stick => (Icons.gamepad_outlined, element.label),
      ElKind.prnd => (Icons.view_module_outlined, 'PRND'),
      ElKind.shift => (Icons.unfold_more, 'SHFT'),
      ElKind.dpad => (Icons.gamepad, 'DPAD'),
      ElKind.toggle => (Icons.toggle_on_outlined, element.label),
      ElKind.rocker => (Icons.swap_vert, element.label),
      ElKind.slider => (Icons.linear_scale, element.label),
    };
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 16, color: kAmber),
        if (text.isNotEmpty)
          Text(text,
              style: const TextStyle(
                  fontSize: 8, color: Colors.white70,
                  fontWeight: FontWeight.w700)),
      ],
    );
  }
}
