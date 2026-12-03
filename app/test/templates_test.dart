import 'package:flutter_test/flutter_test.dart';
import 'package:ringx/core/templates.dart';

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
      expect(e.button, 125);
      expect(e.stickMap, 'left');
      expect(e.axis, 'throttle');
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
      final pages = [
        for (var i = 0; i < 20; i++)
          {
            'name': 'p$i',
            'elements': [
              for (var j = 0; j < 80; j++) {'kind': 'button'},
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
      expect(panel.elements.every((e) => e.button >= 1 && e.button <= 125),
          isTrue);
    });

    test('gamepad shoulders page has PS5/Xbox triggers', () {
      final page = Template.gamepad().pages[1];
      expect(page.name, 'Shoulders');
      final labels = {for (final e in page.elements) e.label};
      for (final l in ['L1', 'R1', 'L2', 'R2', 'L3', 'R3', 'VIEW', 'START']) {
        expect(labels.contains(l), isTrue, reason: 'missing $l');
      }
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
  });
}
