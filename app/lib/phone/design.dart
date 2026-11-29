/// RingX phone design tokens — one dark, motorsport-inspired palette shared
/// by every controller screen (RojX-class look: near-black surfaces, subtle
/// top highlights, amber accents, LED-green readouts).
library;

import 'package:flutter/material.dart';

/// App background.
const Color kBg = Color(0xFF0B0D11);

/// Card / raised surface.
const Color kSurface = Color(0xFF14171D);

/// Brighter raised surface (controls).
const Color kSurfaceHi = Color(0xFF1A1E25);

/// Hairline border.
const Color kLine = Color(0xFF272C36);

/// Primary accent (matches the PC app).
const Color kAmber = Color(0xFFF5A524);

/// LED green for live readouts / "on" states.
const Color kLedGreen = Color(0xFF3DDC6A);

/// Standard green (success / go).
const Color kGreen = Color(0xFF46A758);

/// Brake / danger red.
const Color kRed = Color(0xFFE5484D);

/// Body plastic of controller elements.
const Color kPlastic = Color(0xFF1E222A);

/// Engraved icon / label gray.
const Color kEngrave = Color(0xFF8A8F99);

/// Muted text.
const Color kMuted = Color(0xFF7A8089);

/// Shared corner radius for cards.
const double kRadius = 14;

/// Paints the standard "machined dark surface" used by controller elements:
/// vertical gradient + hairline border, like a molded plastic part.
class ElementSurface {
  /// Draws a rounded-rect surface into [rect] with a top edge highlight.
  static void paint(Canvas canvas, Rect rect, double radius,
      {Color? base, Color? border}) {
    final rrect =
        RRect.fromRectAndRadius(rect, Radius.circular(radius));
    canvas.drawRRect(
      rrect,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            (base ?? kSurfaceHi).withValues(alpha: 1.0),
            (base ?? kPlastic),
          ],
        ).createShader(rect),
    );
    canvas.drawRRect(
      rrect.shift(const Offset(0, -0.5)),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1
        ..color = Colors.white.withValues(alpha: 0.06),
    );
    canvas.drawRRect(
      rrect,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5
        ..color = border ?? kLine,
    );
  }

  /// Small uppercase label like the engraved text on real hardware.
  static void label(Canvas canvas, String text, Offset at,
      {double size = 10, Color color = kEngrave, double letterSpacing = 1.2}) {
    if (text.isEmpty) return;
    final tp = TextPainter(
      text: TextSpan(
        text: text.toUpperCase(),
        style: TextStyle(
          color: color,
          fontSize: size,
          fontWeight: FontWeight.w700,
          letterSpacing: letterSpacing,
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    tp.paint(canvas, at - Offset(tp.width / 2, tp.height / 2));
  }
}
