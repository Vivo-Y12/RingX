/// TemplatePrefs schema-marker test: saved templates from before the
/// 0.5.1 button renumber must keep their numbers (the game mappings users
/// bound to those buttons keep working) — issue #3 (i)1.
library;

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:ringx/core/templates.dart';
import 'package:ringx/phone/phone_app.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('saved pre-renumber templates keep their button numbers', () async {
    // A pre-0.5.1 "Racing": HORN rode button 1. It must stay button 1 —
    // renumbering saved templates would break the game mappings users
    // already bound to those buttons.
    final oldRacing = {
      'name': 'Racing',
      'pages': [
        {
          'name': 'Drive',
          'elements': [
            {'kind': 'button', 'x': 0.14, 'y': 0.42, 'label': 'HORN', 'button': 1},
            {'kind': 'prnd', 'x': 0.14, 'y': 0.14, 'button': 9},
          ],
        },
      ],
    };
    SharedPreferences.setMockInitialValues({
      'ringx.templates': jsonEncode([oldRacing]),
    });

    final prefs = TemplatePrefs();
    await prefs.load();

    final horn =
        prefs.templates.first.pages.first.elements.first;
    expect(horn.label, 'HORN');
    expect(horn.button, 1, reason: 'saved layouts must not be renumbered');
    // The fresh preset HAS moved off the face set — that is the fix.
    final freshRacing = Template.presets()
        .firstWhere((t) => t.name == 'Racing');
    final freshHorn = freshRacing.pages.first.elements
        .firstWhere((e) => e.label == 'HORN');
    expect(freshHorn.button, greaterThan(15));
  });

  test('old installs get the factory-numbers offer, fresh ones do not', () async {
    final oldRacing = {
      'name': 'Racing',
      'pages': [
        {
          'name': 'Drive',
          'elements': [
            {'kind': 'button', 'x': 0.14, 'y': 0.42, 'label': 'HORN', 'button': 1},
          ],
        },
      ],
    };
    // An install carried over from before the renumber: saved list, no
    // schema marker yet → the one-time reset offer arms (iii)3).
    SharedPreferences.setMockInitialValues({
      'ringx.templates': jsonEncode([oldRacing]),
    });
    final old = TemplatePrefs();
    await old.load();
    expect(old.factoryNumbersOffer, isTrue,
        reason: 'pre-schema installs are the offer audience');
    // Re-loading must not re-arm: the marker is set now.
    final again = TemplatePrefs();
    await again.load();
    expect(again.factoryNumbersOffer, isFalse);

    // Fresh install: no saved list → presets seed, no offer.
    SharedPreferences.setMockInitialValues({});
    final fresh = TemplatePrefs();
    await fresh.load();
    expect(fresh.factoryNumbersOffer, isFalse);
  });
}
