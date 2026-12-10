/// Control templates: what the phone controller screen shows.
///
/// A template is pages of elements; each element is a positioned control
/// (wheel, pedals, buttons, stick, gear selector, d-pad, toggle, fader) with
/// its bindings. The same model is used by the phone editor, the phone
/// controller renderer and the PC "Templates" screen — it syncs over the wire
/// as JSON.
///
/// Schema v2 (this file): elements carry `w`/`h` (independent size as
/// fractions of the play area's short edge), `rot`, `opacity`, `locked` and
/// `hidden`. v1 payloads (single `size`) are migrated on decode, and v2 JSON
/// still writes a derived `size` so pre-v2 receivers render positions and
/// approximate sizes correctly.
///
/// Everything decoded from JSON (disk or network) is clamped and validated:
/// hand-edited or hostile payloads can only produce sane templates.
library;

import 'button_ids.dart';

/// Control kinds the phone can render.
enum ElKind {
  wheel('Steering Wheel'),
  pedalGas('Throttle Pedal'),
  pedalBrake('Brake Pedal'),
  button('Button'),
  stick('Thumbstick'),
  prnd('Gear Selector (PRND)'),
  shift('Paddle Shifters'),
  dpad('D-Pad'),
  toggle('Toggle Switch'),
  rocker('Rocker Switch'),
  slider('Fader');

  const ElKind(this.label);
  final String label;

  /// Element is positioned freely on the page (all of them are).
  bool get draggable => true;

  /// v1 geometry: width/height multipliers of `size` — also used to derive
  /// the legacy `size` field in v2 JSON for pre-v2 receivers.
  static const Map<ElKind, (double, double)> v1Aspect = {
    wheel: (1.0, 1.0),
    pedalGas: (0.75, 1.15),
    pedalBrake: (0.75, 1.15),
    button: (1.0, 1.0),
    stick: (1.0, 1.0),
    prnd: (2.6, 0.85),
    shift: (1.7, 1.5),
    dpad: (1.0, 1.0),
    toggle: (0.9, 0.55),
    rocker: (0.75, 1.0),
    slider: (2.4, 0.6),
  };
}

/// Default size (fraction of the play area's short edge) for new elements.
double defaultSizeFor(ElKind kind) => switch (kind) {
      ElKind.wheel => 0.52,
      ElKind.pedalGas || ElKind.pedalBrake => 0.26,
      ElKind.prnd => 0.16,
      ElKind.shift => 0.18,
      ElKind.dpad => 0.30,
      ElKind.toggle => 0.34,
      ElKind.rocker => 0.30,
      ElKind.slider => 0.30,
      ElKind.button => 0.16,
      ElKind.stick => 0.30,
    };

/// Valid [TplElement.axis] values for a fader: the two pedal axes plus the
/// four custom axes ('ax1'..'ax4') the receiver maps onto free vJoy axes.
const List<String> faderAxes = [
  'throttle',
  'brake',
  'ax1',
  'ax2',
  'ax3',
  'ax4',
];

/// One control on a page. `x`/`y` are fractions of the play area (center of
/// the element); `w`/`h` are fractions of the play area's short edge so the
/// same template works on any phone size.
class TplElement {
  const TplElement({
    required this.kind,
    required this.x,
    required this.y,
    this.w = 0.16,
    this.h = 0.16,
    this.rot = 0,
    this.opacity = 1.0,
    this.locked = false,
    this.hidden = false,
    this.label = '',
    this.button = 1,
    this.stickMap = 'left',
    this.axis = 'throttle',
    this.skin = '',
  });

  final ElKind kind;

  /// Center position, 0..1 of the play area.
  final double x;
  final double y;

  /// Width / height, 0.04..1.4 of the play area's short edge.
  final double w;
  final double h;

  /// Rotation in degrees, -180..180.
  final double rot;

  /// 0.15..1.0.
  final double opacity;

  /// Locked elements are visible but resist editor drags.
  final bool locked;

  /// Hidden elements stay in the layout but are not rendered while driving.
  final bool hidden;

  /// Short label shown on the control ('HORN', 'A', 'P'...). Max 12 chars.
  final String label;

  /// First vJoy button number (1..128). PRND uses `button..button+3`
  /// (P/R/N/D); paddles use `button`/`button+1` (+/-); d-pad uses
  /// `button..button+3` (up/right/down/left); rocker uses
  /// `button` (up) and `button+1` (down).
  final int button;

  /// Which stick this is when [kind] is [ElKind.stick]: 'left' or 'right'.
  final String stickMap;

  /// Which analog axis a fader drives when [kind] is [ElKind.slider]:
  /// 'throttle', 'brake' or a custom axis 'ax1'..'ax4' (the receiver maps
  /// custom axes onto free vJoy axes and the Xbox 360 right thumbstick).
  final String axis;

  /// Manual photo-skin key for this element (see element_skins.dart).
  /// Empty string means "pick automatically from label + button" — the
  /// default every built-in layout uses. Whatever the user picks here
  /// survives saves and template sync as-is.
  final String skin;

  /// How many vJoy buttons this element emits, counting up from [button]
  /// (multi-button controls claim a contiguous run). The X360 face set
  /// carries numbers 1..15 only, so a control whose run reaches past 15 is
  /// dead in that mode even when its base number still fits — the dimming
  /// logic needs the whole run, not the base (issue #3 round 4 (i)6).
  int get buttonSpan => switch (kind) {
        ElKind.prnd || ElKind.dpad => 4,
        ElKind.shift || ElKind.rocker => 2,
        _ => 1,
      };

  TplElement copyWith({
    double? x,
    double? y,
    double? w,
    double? h,
    double? rot,
    double? opacity,
    bool? locked,
    bool? hidden,
    String? label,
    int? button,
    String? stickMap,
    String? axis,
    String? skin,
  }) =>
      TplElement(
        kind: kind,
        x: x ?? this.x,
        y: y ?? this.y,
        w: w ?? this.w,
        h: h ?? this.h,
        rot: rot ?? this.rot,
        opacity: opacity ?? this.opacity,
        locked: locked ?? this.locked,
        hidden: hidden ?? this.hidden,
        label: label ?? this.label,
        button: button ?? this.button,
        stickMap: stickMap ?? this.stickMap,
        axis: axis ?? this.axis,
        skin: skin ?? this.skin,
      );

  Map<String, dynamic> toJson() {
    final (aw, ah) = ElKind.v1Aspect[kind] ?? (1.0, 1.0);
    // Legacy `size`: the base scale that reproduces w/h through the v1
    // per-kind aspect multipliers. Pre-v2 receivers clamp 0.12..0.6.
    final size = ((w / aw + h / ah) / 2).clamp(0.08, 1.0);
    return {
      'kind': kind.name,
      'x': x,
      'y': y,
      'size': size,
      'w': w,
      'h': h,
      'rot': rot,
      'op': opacity,
      'lock': locked,
      'hide': hidden,
      'label': label,
      'button': button,
      'stick': stickMap,
      'axis': axis,
      if (skin.isNotEmpty) 'skin': skin,
    };
  }

  static TplElement fromJson(Map<String, dynamic> json) {
    final kind = ElKind.values
        .firstWhere((k) => k.name == json['kind'], orElse: () => ElKind.button);
    // A non-string label (hand-edited or hostile JSON) reads as empty —
    // a bare cast would throw and take the whole load down with it
    // (issue #3 (iii)1).
    final rawLabel = json['label'];
    var label = rawLabel is String ? rawLabel : '';
    if (label.length > 12) label = label.substring(0, 12);
    final stick = json['stick'] == 'right' ? 'right' : 'left';
    final ax = json['axis'];
    final axis = ax is String && faderAxes.contains(ax) ? ax : 'throttle';
    final button = _clampInt(json['button'], 1, 128, 1);
    final rawSkin = json['skin'];
    final skin = rawSkin is String && rawSkin.length <= 32 ? rawSkin : '';
    final (aw, ah) = ElKind.v1Aspect[kind] ?? (1.0, 1.0);
    // v2 geometry when present; otherwise migrate from v1 `size`.
    final legacy = _clampFrac(json['size'], 0.04, 1.4, defaultSizeFor(kind));
    final w = json['w'] is num
        ? _clampFrac(json['w'], 0.04, 1.4, legacy * aw)
        : legacy * aw;
    final h = json['h'] is num
        ? _clampFrac(json['h'], 0.04, 1.4, legacy * ah)
        : legacy * ah;
    final rotRaw = json['rot'];
    var rot = rotRaw is num ? rotRaw.toDouble() : 0.0;
    if (rot.isNaN) rot = 0;
    if (rot > 180) rot = 180;
    if (rot < -180) rot = -180;
    return TplElement(
      kind: kind,
      x: _clampFrac(json['x'], 0.02, 0.98, 0.5),
      y: _clampFrac(json['y'], 0.02, 0.98, 0.5),
      w: w,
      h: h,
      rot: rot,
      opacity: _clampFrac(json['op'], 0.15, 1.0, 1.0),
      locked: json['lock'] == true,
      hidden: json['hide'] == true,
      label: label,
      button: button,
      stickMap: kind == ElKind.stick ? stick : 'left',
      axis: kind == ElKind.slider ? axis : 'throttle',
      skin: skin,
    );
  }
}

class TplPage {
  const TplPage({required this.name, required this.elements});

  final String name;
  final List<TplElement> elements;

  /// Max elements per page — keeps junk payloads bounded while staying
  /// effectively unlimited for real layouts.
  static const int maxElements = 96;

  TplPage copyWith({String? name, List<TplElement>? elements}) =>
      TplPage(name: name ?? this.name, elements: elements ?? this.elements);

  Map<String, dynamic> toJson() => {
        'name': name,
        'elements': elements.map((e) => e.toJson()).toList(),
      };

  static TplPage fromJson(Map<String, dynamic> json) {
    var name = json['name'] is String ? json['name'] as String : 'Page';
    if (name.isEmpty) name = 'Page';
    if (name.length > 24) name = name.substring(0, 24);
    final raw = json['elements'];
    final elements = <TplElement>[
      if (raw is List)
        for (final e in raw)
          if (e is Map) TplElement.fromJson(Map<String, dynamic>.from(e)),
    ];
    if (elements.length > maxElements) elements.length = maxElements;
    return TplPage(name: name, elements: elements);
  }
}

class Template {
  const Template({required this.name, required this.pages});

  final String name;
  final List<TplPage> pages;

  static const int maxPages = 16;

  Map<String, dynamic> toJson() => {
        'name': name,
        'pages': pages.map((p) => p.toJson()).toList(),
      };

  /// Null when the payload is not a usable template (no pages at all).
  static Template? tryParse(Map<String, dynamic> json) {
    final raw = json['pages'];
    if (raw is! List || raw.isEmpty) return null;
    return fromJson(json);
  }

  static Template fromJson(Map<String, dynamic> json) {
    var name = json['name'] is String ? json['name'] as String : 'Template';
    if (name.isEmpty) name = 'Template';
    if (name.length > 40) name = name.substring(0, 40);
    final raw = json['pages'];
    var pages = <TplPage>[
      if (raw is List)
        for (final p in raw)
          if (p is Map) TplPage.fromJson(Map<String, dynamic>.from(p)),
    ];
    if (pages.length > maxPages) pages.length = maxPages;
    if (pages.isEmpty) pages = [const TplPage(name: 'Page 1', elements: [])];
    return Template(name: name, pages: pages);
  }

  Template copyWith({String? name, List<TplPage>? pages}) =>
      Template(name: name ?? this.name, pages: pages ?? this.pages);

  // ---- Built-in layouts ----------------------------------------------------

  /// Full racing layout: wheel + pedals, PRND, paddles, horn/e-brake buttons.
  ///
  /// Every driving control sits above 15: X360 carries 1..15 only, so a
  /// HORN on button 1 reached the Xbox output as "d-pad up" (issue #3
  /// (i)1). Saved templates from before the renumber keep their old
  /// numbers; the one-time "Reset to factory?" nudge for those installs
  /// lives in the controller screen (see phone_app.dart's schema marker).
  static Template racing() => const Template(
        name: 'Racing',
        pages: [
          TplPage(
            name: 'Drive',
            elements: [
              TplElement(kind: ElKind.wheel, x: 0.30, y: 0.56, w: 0.52, h: 0.52),
              TplElement(
                  kind: ElKind.pedalGas, x: 0.87, y: 0.34, w: 0.17, h: 0.27),
              TplElement(
                  kind: ElKind.pedalBrake, x: 0.87, y: 0.74, w: 0.17, h: 0.27),
              TplElement(
                  kind: ElKind.prnd, x: 0.14, y: 0.14, w: 0.40, h: 0.13, button: 23),
              TplElement(
                  kind: ElKind.shift, x: 0.60, y: 0.40, w: 0.26, h: 0.24, button: 27),
              TplElement(
                  kind: ElKind.button,
                  x: 0.14, y: 0.42, w: 0.13, h: 0.13,
                  label: 'HORN', button: 16),
              TplElement(
                  kind: ElKind.button,
                  x: 0.14, y: 0.72, w: 0.13, h: 0.13,
                  label: 'E-BRK', button: 17),
              TplElement(
                  kind: ElKind.button,
                  x: 0.60, y: 0.86, w: 0.12, h: 0.12,
                  label: 'CAM', button: 21),
            ],
          ),
          TplPage(
            name: 'Extras',
            elements: [
              TplElement(kind: ElKind.wheel, x: 0.30, y: 0.56, w: 0.52, h: 0.52),
              TplElement(
                  kind: ElKind.pedalGas, x: 0.87, y: 0.34, w: 0.17, h: 0.27),
              TplElement(
                  kind: ElKind.pedalBrake, x: 0.87, y: 0.74, w: 0.17, h: 0.27),
              TplElement(
                  kind: ElKind.button,
                  x: 0.57, y: 0.16, w: 0.12, h: 0.12,
                  label: 'SIG L', button: 18),
              TplElement(
                  kind: ElKind.button,
                  x: 0.57, y: 0.38, w: 0.12, h: 0.12,
                  label: 'SIG R', button: 19),
              TplElement(
                  kind: ElKind.button,
                  x: 0.57, y: 0.60, w: 0.12, h: 0.12,
                  label: 'LIGHT', button: 20),
              TplElement(
                  kind: ElKind.button,
                  x: 0.57, y: 0.82, w: 0.12, h: 0.12,
                  label: 'CAM', button: 21),
              TplElement(
                  kind: ElKind.toggle,
                  x: 0.12, y: 0.50, w: 0.24, h: 0.15,
                  label: 'WIPER', button: 22),
            ],
          ),
        ],
      );

  /// Dual-thumbstick layout for non-racing games. Button numbers come from
  /// the shared face set (button_ids.dart) so the Xbox 360 output lines up:
  /// d-pad clockwise 1..4, START/VIEW 5/6, L3/R3 7/8, LB/RB 9/10, A/B/X/Y
  /// 12..15. L2/R2 have no X360 button (the analog triggers already carry
  /// them), so they ride free vJoy-only numbers 16/17.
  ///
  /// Not a const constructor call: the button numbers read the [Btn] enum's
  /// fields, and enum getters are not constant expressions — this builds
  /// once at template-list construction, which is plenty.
  static Template gamepad() => Template(
        name: 'Gamepad',
        pages: [
          TplPage(
            name: 'Pad',
            elements: [
              TplElement(
                  kind: ElKind.stick, x: 0.20, y: 0.60, w: 0.32, h: 0.32,
                  stickMap: 'left'),
              TplElement(
                  kind: ElKind.stick, x: 0.80, y: 0.60, w: 0.32, h: 0.32,
                  stickMap: 'right'),
              TplElement(
                  kind: ElKind.dpad, x: 0.20, y: 0.16, w: 0.20, h: 0.20,
                  button: Btn.dpadUp.id),
              TplElement(
                  kind: ElKind.button, x: 0.64, y: 0.22, w: 0.12, h: 0.12,
                  label: 'Y', button: Btn.y.id),
              TplElement(
                  kind: ElKind.button, x: 0.55, y: 0.40, w: 0.12, h: 0.12,
                  label: 'X', button: Btn.x.id),
              TplElement(
                  kind: ElKind.button, x: 0.73, y: 0.40, w: 0.12, h: 0.12,
                  label: 'B', button: Btn.b.id),
              TplElement(
                  kind: ElKind.button, x: 0.64, y: 0.58, w: 0.12, h: 0.12,
                  label: 'A', button: Btn.a.id),
              TplElement(
                  kind: ElKind.button, x: 0.36, y: 0.30, w: 0.11, h: 0.11,
                  label: 'LB', button: Btn.lb.id),
              TplElement(
                  kind: ElKind.button, x: 0.88, y: 0.30, w: 0.11, h: 0.11,
                  label: 'RB', button: Btn.rb.id),
              TplElement(
                  kind: ElKind.button, x: 0.64, y: 0.84, w: 0.13, h: 0.13,
                  label: 'MENU', button: Btn.start.id),
            ],
          ),
          TplPage(
            name: 'Shoulders',
            elements: [
              TplElement(
                  kind: ElKind.button, x: 0.18, y: 0.14, w: 0.13, h: 0.13,
                  label: 'VIEW', button: Btn.back.id),
              TplElement(
                  kind: ElKind.button, x: 0.82, y: 0.14, w: 0.13, h: 0.13,
                  label: 'START', button: Btn.start.id),
              TplElement(
                  kind: ElKind.button, x: 0.22, y: 0.36, w: 0.13, h: 0.13,
                  label: 'L1', button: Btn.lb.id),
              TplElement(
                  kind: ElKind.button, x: 0.78, y: 0.36, w: 0.13, h: 0.13,
                  label: 'R1', button: Btn.rb.id),
              TplElement(
                  kind: ElKind.button, x: 0.22, y: 0.60, w: 0.13, h: 0.13,
                  label: 'L2', button: 16),
              TplElement(
                  kind: ElKind.button, x: 0.78, y: 0.60, w: 0.13, h: 0.13,
                  label: 'R2', button: 17),
              TplElement(
                  kind: ElKind.button, x: 0.22, y: 0.86, w: 0.13, h: 0.13,
                  label: 'L3', button: Btn.l3.id),
              TplElement(
                  kind: ElKind.button, x: 0.78, y: 0.86, w: 0.13, h: 0.13,
                  label: 'R3', button: Btn.r3.id),
            ],
          ),
        ],
      );

  /// Truck layout: wheel + pedals + PRND + paddles + range/splitter rockers
  /// on the Cabin page, and the full switch panel (drivetrain, driving aids,
  /// lights) on the Switches page. Cabin's driving controls (PRND, LIGHT,
  /// WIPER, HAZRD, RANGE, paddles) sit above 15 like the switch panel —
  /// nothing on the Xbox face set, everything on its own vJoy number
  /// (issue #3 (i)1; the paddles ride 44/45 because their old 27/28
  /// collided with the Switches page's LIFT AX/IGN — round 3 (i)2).
  static Template truck() => const Template(
        name: 'Truck',
        pages: [
          TplPage(
            name: 'Cabin',
            elements: [
              TplElement(kind: ElKind.wheel, x: 0.30, y: 0.58, w: 0.50, h: 0.50),
              TplElement(
                  kind: ElKind.pedalGas, x: 0.88, y: 0.32, w: 0.15, h: 0.25),
              TplElement(
                  kind: ElKind.pedalBrake, x: 0.88, y: 0.72, w: 0.15, h: 0.25),
              TplElement(
                  kind: ElKind.prnd, x: 0.13, y: 0.12, w: 0.38, h: 0.12, button: 40),
              TplElement(
                  kind: ElKind.rocker, x: 0.34, y: 0.12, w: 0.16, h: 0.16,
                  label: 'RANGE', button: 35),
              TplElement(
                  kind: ElKind.rocker, x: 0.47, y: 0.12, w: 0.16, h: 0.16,
                  rot: 90, label: 'SPLIT', button: 17),
              TplElement(
                  kind: ElKind.slider, x: 0.66, y: 0.12, w: 0.26, h: 0.08,
                  label: 'RET', axis: 'brake'),
              TplElement(
                  kind: ElKind.shift, x: 0.60, y: 0.44, w: 0.24, h: 0.22, button: 44),
              TplElement(
                  kind: ElKind.toggle,
                  x: 0.13, y: 0.44, w: 0.22, h: 0.14,
                  label: 'LIGHT', button: 37),
              TplElement(
                  kind: ElKind.toggle,
                  x: 0.13, y: 0.68, w: 0.22, h: 0.14,
                  label: 'WIPER', button: 38),
              TplElement(
                  kind: ElKind.button,
                  x: 0.60, y: 0.80, w: 0.12, h: 0.12,
                  label: 'HAZRD', button: 39),
            ],
          ),
          TplPage(
            name: 'Switches',
            elements: [
              TplElement(
                  kind: ElKind.toggle, x: 0.15, y: 0.13, w: 0.22, h: 0.14,
                  label: 'AWD', button: 19),
              TplElement(
                  kind: ElKind.toggle, x: 0.38, y: 0.13, w: 0.22, h: 0.14,
                  label: '4x4', button: 20),
              TplElement(
                  kind: ElKind.toggle, x: 0.61, y: 0.13, w: 0.22, h: 0.14,
                  label: 'DIFF C', button: 21),
              TplElement(
                  kind: ElKind.toggle, x: 0.84, y: 0.13, w: 0.22, h: 0.14,
                  label: 'DIFF R', button: 22),
              TplElement(
                  kind: ElKind.toggle, x: 0.15, y: 0.37, w: 0.22, h: 0.14,
                  label: 'DIFF F', button: 23),
              TplElement(
                  kind: ElKind.toggle, x: 0.38, y: 0.37, w: 0.22, h: 0.14,
                  label: 'CRUISE', button: 24),
              TplElement(
                  kind: ElKind.toggle, x: 0.61, y: 0.37, w: 0.22, h: 0.14,
                  label: 'TRAC', button: 25),
              TplElement(
                  kind: ElKind.toggle, x: 0.84, y: 0.37, w: 0.22, h: 0.14,
                  label: 'HSA', button: 26),
              TplElement(
                  kind: ElKind.toggle, x: 0.15, y: 0.61, w: 0.22, h: 0.14,
                  label: 'LIFT AX', button: 27),
              TplElement(
                  kind: ElKind.toggle, x: 0.38, y: 0.61, w: 0.22, h: 0.14,
                  label: 'IGN', button: 28),
              TplElement(
                  kind: ElKind.toggle, x: 0.61, y: 0.61, w: 0.22, h: 0.14,
                  label: 'HIGH BM', button: 29),
              TplElement(
                  kind: ElKind.toggle, x: 0.84, y: 0.61, w: 0.22, h: 0.14,
                  label: 'FOG', button: 30),
              TplElement(
                  kind: ElKind.button, x: 0.20, y: 0.87, w: 0.12, h: 0.12,
                  label: 'SIG L', button: 31),
              TplElement(
                  kind: ElKind.button, x: 0.42, y: 0.87, w: 0.12, h: 0.12,
                  label: 'SIG R', button: 32),
              TplElement(
                  kind: ElKind.button, x: 0.64, y: 0.87, w: 0.12, h: 0.12,
                  label: 'HORN', button: 33),
              TplElement(
                  kind: ElKind.button, x: 0.86, y: 0.87, w: 0.12, h: 0.12,
                  label: 'LIGHT', button: 34),
            ],
          ),
        ],
      );

  /// Minimal layout: wheel + two pedals only.
  static Template lite() => const Template(
        name: 'Lite',
        pages: [
          TplPage(
            name: 'Drive',
            elements: [
              TplElement(kind: ElKind.wheel, x: 0.34, y: 0.55, w: 0.56, h: 0.56),
              TplElement(
                  kind: ElKind.pedalGas, x: 0.86, y: 0.34, w: 0.17, h: 0.27),
              TplElement(
                  kind: ElKind.pedalBrake, x: 0.86, y: 0.74, w: 0.17, h: 0.27),
            ],
          ),
        ],
      );

  /// All factory layouts, in menu order.
  static List<Template> presets() =>
      [racing(), gamepad(), truck(), lite()];
}

int _clampInt(dynamic v, int min, int max, int fallback) {
  // isFinite: 1e999 -> double infinity, and toInt() throws on that — the
  // load would die on a hand-edited button number (issue #3 round 4 (i)3).
  if (v is! num || !v.isFinite) return fallback;
  final i = v.toInt();
  return i < min ? min : (i > max ? max : i);
}

double _clampFrac(dynamic v, double min, double max, double fallback) {
  final d = v is num ? v.toDouble() : fallback;
  if (d.isNaN) return fallback;
  return d < min ? min : (d > max ? max : d);
}
