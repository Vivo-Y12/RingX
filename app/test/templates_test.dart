import 'package:flutter_test/flutter_test.dart';
import 'package:ringx/core/templates.dart';
import 'package:ringx/core/x360.dart';

void main() {
  group('Template JSON roundtrip', () {
    test('presets survive encode -> decode', () {
      for (final t in Template.presets()) {
        final back = Template.fromJson(t.toJson());
        expect(back.name, t.name);
        expect(back.pages.length, t.pages.length);
        for (var i = 0; i < t.pages.length; i++) {
          expect(back.pages[i].name, t.pages[i].name);
          expect(back.pages[i].elements.length, t.pages[i].elements.length);
          for (var j = 0; j < t.pages[i].elements.length; j++) {
            final a = t.pages[i].elements[j], b = back.pages[i].elements[j];
            expect(b.x, a.x);
            expect(b.y, a.y);
            expect(b.w, a.w);
            expect(b.h, a.h);
            expect(b.rot, a.rot);
            expect(b.opacity, a.opacity);
            expect(b.label, a.label);
            expect(b.button, a.button);
          }
        }
      }
    });

    test('hostile json is clamped, not crashed', () {
      final t = Template.fromJson({
        'name': 'x' * 200,
        'pages': [
          {
            'name': 42, // wrong type -> 'Page'
            'elements': [
              {
                'kind': 'nonsense', // -> button
                'x': 99.0, // clamped
                'y': -5.0, // clamped
                'size': 0.01, // clamped to the floor
                'w': 99.0, // clamped
                'h': -1.0, // clamped
                'rot': 5000.0, // clamped to 180
                'op': 5.0, // clamped to 1.0
                'label': 'L' * 50, // trimmed to 12
                'button': 500, // clamped to 125
                'stick': 'sideways', // -> left
                'axis': 'wobble', // -> throttle
              },
              null, // skipped
              'string', // skipped
            ],
          },
        ],
      });
      expect(t.name.length, 40);
      final e = t.pages.first.elements.single;
      expect(e.kind, ElKind.button);
      expect(e.x, 0.98);
      expect(e.y, 0.02);
      expect(e.w, 1.4); // clamped to the ceiling
      expect(e.h, 0.04); // clamped to the floor
      expect(e.rot, 180);
      expect(e.opacity, 1.0);
      expect(e.label.length, 12);
      expect(e.button, 128); // clamped to the full vJoy range
      expect(e.stickMap, 'left');
      expect(e.axis, 'throttle');
      expect(e.skin, ''); // junk skin -> auto
    });

    test('manual skin survives the roundtrip', () {
      final t = Template.fromJson({
        'name': 'S',
        'pages': [
          {
            'name': 'p',
            'elements': [
              {
                'kind': 'button',
                'x': 0.5,
                'y': 0.5,
                'label': 'HORN',
                'button': 16,
                'skin': 'button-7',
              },
            ],
          },
        ],
      });
      final e = t.pages.first.elements.single;
      expect(e.skin, 'button-7');
      expect((t.toJson()['pages'] as List)
          .first['elements'].first['skin'], 'button-7');
      // Junk never passes: wrong type or oversized keys read as auto.
      final bad = Template.fromJson({
        'name': 'S',
        'pages': [
          {
            'name': 'p',
            'elements': [
              {'kind': 'button', 'x': 0.5, 'y': 0.5, 'skin': 7},
              {
                'kind': 'button',
                'x': 0.5,
                'y': 0.5,
                'skin': 'x' * 60,
              },
            ],
          },
        ],
      });
      expect(bad.pages.first.elements[0].skin, '');
      expect(bad.pages.first.elements[1].skin, '');
    });

    test('fader axis accepts custom axes, rejects junk', () {
      final t = Template.fromJson({
        'name': 'X',
        'pages': [
          {
            'name': 'p',
            'elements': [
              {'kind': 'slider', 'x': 0.5, 'y': 0.5, 'axis': 'ax3'},
              {'kind': 'slider', 'x': 0.5, 'y': 0.5, 'axis': 'wobble'},
              {'kind': 'slider', 'x': 0.5, 'y': 0.5, 'axis': 7},
            ],
          },
        ],
      });
      final elements = t.pages.first.elements;
      expect(elements[0].axis, 'ax3');
      expect(elements[1].axis, 'throttle'); // junk -> throttle
      expect(elements[2].axis, 'throttle'); // non-string -> throttle
    });

    test('tryParse rejects template-less payloads', () {
      expect(Template.tryParse({}), isNull);
      expect(Template.tryParse({'pages': []}), isNull);
      expect(Template.tryParse({'pages': 'nope'}), isNull);
      expect(
          Template.tryParse({
            'pages': [
              {'name': 'p', 'elements': []}
            ]
          }),
          isNotNull);
    });

    test('element caps: max pages, max elements per page', () {
      // Build over the caps (16 pages × 96 elements) so both truncations
      // actually fire; at exactly the cap nothing would be clamped.
      final pages = [
        for (var i = 0; i < 20; i++)
          {
            'name': 'p$i',
            'elements': [
              for (var j = 0; j < 120; j++) {'kind': 'button'},
            ],
          },
      ];
      final t = Template.fromJson({'name': 'big', 'pages': pages});
      expect(t.pages.length, Template.maxPages);
      expect(t.pages.first.elements.length, TplPage.maxElements);
    });
  });

  group('v1 -> v2 migration', () {
    test('legacy size-only payloads expand through the v1 aspects', () {
      // The old racing wheel element: size 0.52, kind wheel (aspect 1:1).
      final t = Template.fromJson({
        'name': 'Old',
        'pages': [
          {
            'name': 'p',
            'elements': [
              {'kind': 'wheel', 'x': 0.3, 'y': 0.55, 'size': 0.52},
              {'kind': 'pedalGas', 'x': 0.86, 'y': 0.38, 'size': 0.26},
              {'kind': 'prnd', 'x': 0.3, 'y': 0.14, 'size': 0.42},
            ],
          },
        ],
      });
      final els = t.pages.first.elements;
      // wheel: 1.0 x 1.0 of size
      expect(els[0].w, closeTo(0.52, 1e-9));
      expect(els[0].h, closeTo(0.52, 1e-9));
      // gas pedal: 0.75 x 1.15 of size (matches the old renderer)
      expect(els[1].w, closeTo(0.26 * 0.75, 1e-9));
      expect(els[1].h, closeTo(0.26 * 1.15, 1e-9));
      // prnd: 2.6 x 0.85 of size
      expect(els[2].w, closeTo(0.42 * 2.6, 1e-9));
      expect(els[2].h, closeTo(0.42 * 0.85, 1e-9));
      // New fields default sanely.
      for (final e in els) {
        expect(e.rot, 0);
        expect(e.opacity, 1.0);
        expect(e.locked, isFalse);
        expect(e.hidden, isFalse);
      }
    });

    test('v2 JSON still carries a legacy size for pre-v2 receivers', () {
      final t = Template.fromJson({
        'name': 'x',
        'pages': [
          {
            'name': 'p',
            'elements': [
              {'kind': 'wheel', 'x': 0.3, 'y': 0.55, 'w': 0.5, 'h': 0.5},
            ],
          },
        ],
      });
      final raw = t.toJson();
      final e = (raw['pages'] as List)
          .first as Map<String, dynamic>;
      final el = (e['elements'] as List).first as Map<String, dynamic>;
      expect(el.containsKey('size'), isTrue);
      expect(el['size'], closeTo(0.5, 1e-9)); // wheel aspect is 1:1
      expect(el['w'], 0.5);
      expect(el['h'], 0.5);
    });

    test('saved v1 layouts re-migrate identically (stable)', () {
      const v1 = {
        'name': 'Racing',
        'pages': [
          {
            'name': 'Drive',
            'elements': [
              {'kind': 'wheel', 'x': 0.30, 'y': 0.55, 'size': 0.52},
              {
                'kind': 'pedalGas',
                'x': 0.86,
                'y': 0.38,
                'size': 0.26,
              },
            ],
          },
        ],
      };
      final once = Template.fromJson(Map<String, dynamic>.from(v1));
      final twice =
          Template.fromJson(Map<String, dynamic>.from(once.toJson()));
      for (final t in [once, twice]) {
        for (final p in t.pages) {
          for (final e in p.elements) {
            expect(e.w, allOf(greaterThan(0), lessThanOrEqualTo(1.4)));
          }
        }
      }
      expect(twice.pages.first.elements.first.w,
          once.pages.first.elements.first.w);
    });
  });

  group('Presets are sane', () {
    test('racing has wheel + pedals on every page', () {
      for (final p in Template.racing().pages) {
        expect(p.elements.any((e) => e.kind == ElKind.wheel), isTrue);
        expect(p.elements.any((e) => e.kind == ElKind.pedalGas), isTrue);
        expect(p.elements.any((e) => e.kind == ElKind.pedalBrake), isTrue);
      }
    });

    test('gamepad has both sticks, buttons and a d-pad', () {
      final g = Template.gamepad().pages.first;
      expect(g.elements.where((e) => e.kind == ElKind.stick).length, 2);
      expect(g.elements.where((e) => e.kind == ElKind.button).length >= 5,
          isTrue);
      expect(g.elements.any((e) => e.kind == ElKind.dpad), isTrue);
    });

    test('truck preset uses fader + toggles', () {
      final t = Template.truck().pages.first;
      expect(t.elements.any((e) => e.kind == ElKind.slider), isTrue);
      expect(t.elements.any((e) => e.kind == ElKind.toggle), isTrue);
    });

    test('truck cabin has the range + splitter rockers', () {
      final t = Template.truck().pages.first;
      final rockers = t.elements.where((e) => e.kind == ElKind.rocker);
      expect(rockers.length, 2);
      expect(rockers.any((e) => e.label == 'RANGE' && e.rot == 0), isTrue,
          reason: 'vertical gear shifter');
      expect(rockers.any((e) => e.label == 'SPLIT' && e.rot == 90), isTrue,
          reason: 'horizontal gear shifter');
    });

    test('truck switch panel covers the full claim list', () {
      final panel = Template.truck().pages[1];
      expect(panel.name, 'Switches');
      final labels = {for (final e in panel.elements) e.label};
      // Drivetrain + differential.
      for (final l in ['AWD', '4x4', 'DIFF C', 'DIFF F', 'DIFF R']) {
        expect(labels.contains(l), isTrue, reason: 'missing $l');
      }
      // Driving aids.
      for (final l in ['CRUISE', 'TRAC', 'HSA']) {
        expect(labels.contains(l), isTrue, reason: 'missing $l');
      }
      // Lights + horn + truck specifics.
      for (final l in
          ['LIFT AX', 'IGN', 'HIGH BM', 'FOG', 'SIG L', 'SIG R', 'HORN']) {
        expect(labels.contains(l), isTrue, reason: 'missing $l');
      }
      // Everything on the panel is bound to a unique switch/button.
      expect(panel.elements.every((e) => e.button >= 1 && e.button <= 128),
          isTrue);
    });

    test('truck: every emitted button is unique across both pages (i)2', () {
      // The Cabin paddles used to emit 27/28 — the same numbers as the
      // Switches page's LIFT AX/IGN, so paddle taps toggled the lift axle
      // and ignition in-game (issue #3 round 3 (i)2).
      final emitted = <int>[];
      for (final page in Template.truck().pages) {
        for (final e in page.elements) {
          switch (e.kind) {
            // Multi-button elements emit a contiguous range from base.
            case ElKind.prnd:
            case ElKind.dpad:
              emitted.addAll([e.button, e.button + 1, e.button + 2,
                  e.button + 3]);
            case ElKind.shift:
            case ElKind.rocker:
              emitted.addAll([e.button, e.button + 1]);
            case ElKind.toggle:
            case ElKind.button:
              emitted.add(e.button);
            // Wheel/pedals/sticks/sliders carry a meaningless default
            // button field — they emit nothing.
            default:
              break;
          }
        }
      }
      expect(emitted.toSet().length, emitted.length,
          reason: 'two truck controls share one vJoy button');
    });

    test('gamepad shoulders page has PS5/Xbox triggers', () {
      final page = Template.gamepad().pages[1];
      expect(page.name, 'Shoulders');
      final labels = {for (final e in page.elements) e.label};
      for (final l in ['L1', 'R1', 'L2', 'R2', 'L3', 'R3', 'VIEW', 'START']) {
        expect(labels.contains(l), isTrue, reason: 'missing $l');
      }
    });

    test('gamepad buttons land on their real X360 meanings', () {
      // The whole reason the shared face set exists: the Gamepad preset's
      // A/B/X/Y/LB/RB/START/VIEW/d-pad must hit the XUSB bits of the same
      // physical buttons (issue #3 item 1).
      final g = Template.gamepad().pages.first;
      int byLabel(String label) => g.elements
          .firstWhere((e) => e.label == label && e.kind == ElKind.button)
          .button;
      expect(x360ButtonBits[byLabel('A')], 0x1000); // XUSB_GAMEPAD_A
      expect(x360ButtonBits[byLabel('B')], 0x2000); // XUSB_GAMEPAD_B
      expect(x360ButtonBits[byLabel('X')], 0x4000); // XUSB_GAMEPAD_X
      expect(x360ButtonBits[byLabel('Y')], 0x8000); // XUSB_GAMEPAD_Y
      expect(x360ButtonBits[byLabel('LB')], 0x0100); // XUSB_GAMEPAD_LEFT_SHOULDER
      expect(x360ButtonBits[byLabel('RB')], 0x0200); // XUSB_GAMEPAD_RIGHT_SHOULDER
      expect(x360ButtonBits[byLabel('MENU')], 0x0010); // START
      // The d-pad base is dpad-up, and the widget's clockwise order
      // (up/right/down/left) matches the face set 1..4.
      final dpad = g.elements.firstWhere((e) => e.kind == ElKind.dpad);
      expect(dpad.button, 1);
      expect(x360ButtonBits[dpad.button], 0x0001); // up
      expect(x360ButtonBits[dpad.button + 1], 0x0008); // right
      expect(x360ButtonBits[dpad.button + 2], 0x0002); // down
      expect(x360ButtonBits[dpad.button + 3], 0x0004); // left
      // L3/R3 on the shoulders page are the stick clicks.
      final sh = Template.gamepad().pages[1];
      expect(
          x360ButtonBits[sh.elements
              .firstWhere((e) => e.label == 'L3')
              .button],
          0x0040);
      expect(
          x360ButtonBits[sh.elements
              .firstWhere((e) => e.label == 'R3')
              .button],
          0x0080);
    });

    test('all preset buttons are unique per multi-button element', () {
      for (final t in Template.presets()) {
        for (final p in t.pages) {
          final used = <int>{};
          for (final e in p.elements) {
            // Only elements that actually emit buttons participate, and the
            // count matches what the widget really sends: paddles are
            // button/button+1 (up/down), rockers button/button+1 (up/down),
            // d-pads and PRND four each.
            final emits = switch (e.kind) {
              ElKind.prnd => 4,
              ElKind.dpad => 4,
              ElKind.shift || ElKind.rocker => 2,
              ElKind.button || ElKind.toggle => 1,
              _ => 0,
            };
            if (emits == 0) continue;
            final count = emits;
            for (var i = 0; i < count; i++) {
              final b = e.button + i;
              expect(used.contains(b), isFalse,
                  reason: 'button $b used twice in ${t.name}/${p.name}');
              used.add(b);
            }
          }
        }
      }
    });

    test('no preset overlaps left and right sticks', () {
      for (final t in Template.presets()) {
        for (final p in t.pages) {
          final sticks = p.elements.where((e) => e.kind == ElKind.stick);
          for (final s in sticks) {
            expect(
                p.elements.where((e) =>
                    e.kind == ElKind.stick &&
                    e.stickMap == s.stickMap &&
                    !identical(e, s)),
                isEmpty,
                reason: 'two elements claim the same stick');
          }
        }
      }
    });

    test('racing/truck driving buttons stay off the X360 face set (i)1', () {
      // Kinds that actually emit their `button` number; wheel/pedals/faders
      // never do (their default 1 is inert).
      const emitsButtons = {
        ElKind.button,
        ElKind.prnd,
        ElKind.shift,
        ElKind.dpad,
        ElKind.toggle,
        ElKind.rocker,
      };
      for (final t in [Template.racing(), Template.truck(), Template.lite()]) {
        for (final p in t.pages) {
          for (final e in p.elements.where(emitsButtons.contains)) {
            expect(e.button, greaterThan(15),
                reason: '${t.name}/${p.name} "${e.label}" rides button '
                    '${e.button}, which an X360 pad would translate into a '
                    'random face-set input');
          }
        }
      }
    });

    test('non-string label reads as empty instead of throwing (iii)1', () {
      final e = TplElement.fromJson(
          {'kind': 'button', 'x': 0.5, 'y': 0.5, 'label': 42});
      expect(e.label, '');
    });

    test('infinite button numbers read as the default (1e999)', () {
      // 1e999 -> double infinity; the clamp must reject it before toInt()
      // or the whole template load dies (issue #3 round 4 (i)3).
      final e = TplElement.fromJson(
          {'kind': 'button', 'x': 0.5, 'y': 0.5, 'button': 1e999});
      expect(e.button, 1);
    });

    test('buttonSpan covers the whole run a control emits (i)6', () {
      TplElement el(ElKind k, int b) =>
          TplElement.fromJson(
              {'kind': k.name, 'x': 0.5, 'y': 0.5, 'button': b});
      // PRND / d-pad claim four, paddles / rockers two, single controls one.
      expect(el(ElKind.prnd, 5).buttonSpan, 4);
      expect(el(ElKind.dpad, 5).buttonSpan, 4);
      expect(el(ElKind.shift, 44).buttonSpan, 2);
      expect(el(ElKind.rocker, 19).buttonSpan, 2);
      expect(el(ElKind.button, 1).buttonSpan, 1);
      expect(el(ElKind.toggle, 8).buttonSpan, 1);
      // The X360 face set ends at 15: the whole run must fit, so a PRND
      // at 14 (claiming 14..17) is vJoy-only even though its base fits.
      bool vjoyOnly(ElKind k, int b) =>
          el(k, b).button + el(k, b).buttonSpan - 1 > 15;
      expect(vjoyOnly(ElKind.prnd, 14), isTrue);
      expect(vjoyOnly(ElKind.prnd, 12), isFalse); // 12..15 fits exactly
      expect(vjoyOnly(ElKind.dpad, 15), isTrue);
      expect(vjoyOnly(ElKind.dpad, 12), isFalse);
      expect(vjoyOnly(ElKind.shift, 15), isTrue); // 15..16 straddles
      expect(vjoyOnly(ElKind.shift, 14), isFalse);
      expect(vjoyOnly(ElKind.rocker, 15), isTrue);
      expect(vjoyOnly(ElKind.button, 15), isFalse);
    });
  });
}
