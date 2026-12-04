/// Single source of truth for the button numbers RingX shares across the
/// built-in layouts and both output backends.
///
/// Button numbers are plain vJoy numbers (1..128) on the wire, but the
/// Gamepad layout, the Xbox 360 table and the docs each used to carry their
/// own copy of "what number means what" — which is how A ended up sending a
/// d-pad tap (issue #3). The shared face-set mapping now lives here once:
/// layouts and the X360 backend derive their numbers from it.
///
/// Numbers 1..15 are the XInput face set: each carries an XUSB bit and
/// reaches the Xbox 360 output. Layout-specific numbers above 15 (the racing
/// HORN at 16, the truck switch panel at 19+…) are vJoy-only — X360 carries
/// 15 buttons, so those are silently dropped there by design.
library;

/// The shared XInput face-set buttons (1..15).
enum Btn {
  dpadUp(1, 0x0001, 'D-pad up'),
  dpadRight(2, 0x0008, 'D-pad right'),
  dpadDown(3, 0x0002, 'D-pad down'),
  dpadLeft(4, 0x0004, 'D-pad left'),
  start(5, 0x0010, 'START / MENU'),
  back(6, 0x0020, 'BACK / VIEW'),
  l3(7, 0x0040, 'L3 (left stick click)'),
  r3(8, 0x0080, 'R3 (right stick click)'),
  lb(9, 0x0100, 'LB / L1'),
  rb(10, 0x0200, 'RB / R1'),
  guide(11, 0x0400, 'GUIDE / PS'),
  a(12, 0x1000, 'A / cross'),
  b(13, 0x2000, 'B / circle'),
  x(14, 0x4000, 'X / square'),
  y(15, 0x8000, 'Y / triangle');

  const Btn(this.id, this.xusbBit, this.label);

  /// vJoy button number — the wire value every layout uses.
  final int id;

  /// XUSB bit when this button exists on the Xbox 360 face set, null for
  /// vJoy-only numbers.
  final int? xusbBit;

  /// Short human label.
  final String label;
}
