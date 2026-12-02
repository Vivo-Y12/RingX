import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ringx/phone/elements.dart';

void main() {
  group('RockerWidget gestures', () {
    testWidgets('tap top presses the up button, drag down switches, release drops',
        (WidgetTester tester) async {
      final events = <(int, bool)>[];
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          backgroundColor: const Color(0xFF0B0D11),
          body: Center(
            child: SizedBox(
              width: 80,
              height: 120,
              child: RockerWidget(
                baseButton: 15,
                onButton: (b) => events.add(b),
                heldButtons: const {},
                label: 'RANGE',
              ),
            ),
          ),
        ),
      ));
      await tester.pump();

      final center = tester.getCenter(find.byType(RockerWidget));

      // Finger lands on the upper half: up button goes down.
      final g = await tester.startGesture(Offset(center.dx, center.dy - 30));
      await tester.pump();
      expect(events, contains(const (15, true)));
      expect(events, isNot(contains(const (16, true))));

      // Drag across the pivot onto the lower half: up releases, down presses.
      await g.moveBy(const Offset(0, 60));
      await tester.pump();
      expect(events, contains(const (15, false)));
      expect(events, contains(const (16, true)));

      // Lift: everything released.
      await g.up();
      await tester.pump();
      expect(events, contains(const (16, false)));
      expect(events.last, const (16, false));

      // No lingering presses: exactly one press and one release per side.
      final downs = events.where((e) => e.$2).length;
      final ups = events.where((e) => !e.$2).length;
      expect(downs, 2); // 15 once, 16 once
      expect(ups, 2);
    });

    testWidgets('paints without a skin and stays quiet when disabled',
        (WidgetTester tester) async {
      final events = <(int, bool)>[];
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: 80,
              height: 120,
              child: RockerWidget(
                baseButton: 3,
                onButton: (b) => events.add(b),
                heldButtons: const {3},
                label: 'SPLIT',
                enabled: false,
              ),
            ),
          ),
        ),
      ));
      await tester.pump();

      // Disabled rockers ignore touch entirely.
      final center = tester.getCenter(find.byType(RockerWidget));
      await tester.tapAt(Offset(center.dx, center.dy - 30));
      await tester.pump();
      expect(events, isEmpty);

      // Renders both the label and the held highlight without exceptions.
      expect(tester.takeException(), isNull);
    });
  });
}
