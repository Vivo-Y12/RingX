import 'dart:math' as math;
import 'dart:ui' show ImageByteFormat;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ringx/core/steer_config.dart';
import 'package:ringx/phone/elements.dart';

/// Golden-style visual checks without binary assets: each render is captured
/// at the pixel level (raw RGBA) and folded into a 64-bit FNV-1a hash. The
/// assertions are differential —
///  * rendering the same state twice yields the identical hash (a
///    deterministic render pipeline), and
///  * different control states yield different hashes (the painters really
///    respond to their inputs).
///
/// Raw pixels (not encoded PNG bytes) keep this immune to image-encoder
/// changes, and NOT pinning literal hash values keeps it immune to
/// cross-rasterizer differences: a Windows runner antialiases text edges
/// slightly differently than a Linux one, so an exact-pixel golden that
/// passes locally fails on the other platform even though the design is
/// unchanged. The printed hashes still land in the CI log, so a future
/// failure shows exactly what each platform rendered.
Future<String> _renderHash(Finder finder, String label) async {
  final element = finder.evaluate().single;
  final image = await captureImage(element);
  // Byte extraction must run in real-async mode (exactly like the golden
  // comparator does it) — inside the test's fake-async zone the engine-side
  // encode would never complete and the next pump() deadlocks.
  return (await TestWidgetsFlutterBinding.instance
          .runAsync<String>(() async {
    try {
      final data =
          await image.toByteData(format: ImageByteFormat.rawStraightRgba);
      if (data == null) return 'no-bytes';
      final words = data.buffer.asUint32List();
      // Stride-sample ~6k pixels: any real visual change moves hundreds of
      // sampled pixels, while the fold stays microsecond-cheap.
      final stride = math.max(1, (math.sqrt(words.length / 5600)).round());
      var hash = 0xcbf29ce484222325;
      for (var i = 0; i < words.length; i += stride) {
        hash ^= words[i];
        hash = (hash * 0x100000001b3) & 0xFFFFFFFFFFFFFFFF;
      }
      final value = '0x${hash.toRadixString(16)}';
      // ignore: avoid_print
      print('$label hash=$value');
      return value;
    } finally {
      image.dispose();
    }
  }))!;
}

void main() {
  testWidgets('racing wheel renders deterministically and tracks its angle',
      (tester) async {
    tester.view.physicalSize = const Size(600, 600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final angle = ValueNotifier<double>(0);
    await tester.pumpWidget(MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark(),
      home: Scaffold(
        backgroundColor: const Color(0xFF0B0D11),
        body: Center(
          child: SizedBox(
            width: 480,
            height: 480,
            child: WheelWidget(
              angleDeg: angle,
              config: const SteerConfig(maxAngleDeg: 240),
              onAngle: (v) => angle.value = v,
            ),
          ),
        ),
      ),
    ));

    // The wheel renders at all, and the same state renders to the identical
    // hash — a stable, deterministic pipeline.
    final center1 = await _renderHash(find.byType(WheelWidget), 'center#1');
    final center2 = await _renderHash(find.byType(WheelWidget), 'center#2');
    expect(center1, isNot('no-bytes'), reason: 'the wheel must render');
    expect(center2, center1,
        reason: 'the same state must render identically');

    // Different angles must look different — the painter follows the angle.
    angle.value = 240;
    await tester.pump();
    final lock = await _renderHash(find.byType(WheelWidget), 'full_lock');
    angle.value = -110;
    await tester.pump();
    final left = await _renderHash(find.byType(WheelWidget), 'mid_left');
    expect(lock, isNot(center1),
        reason: 'full lock must look different from center');
    expect(left, isNot(center1),
        reason: 'mid-left must look different from center');
    expect(left, isNot(lock),
        reason: 'mid-left must look different from full lock');
  });

  testWidgets(
      'pedal, button, paddles, d-pad, toggle and fader render and respond',
      (tester) async {
    tester.view.physicalSize = const Size(1000, 420);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final pedal = ValueNotifier<double>(0.55);
    final slider = ValueNotifier<double>(0.4);
    final stick = ValueNotifier<Offset>(const Offset(0.3, -0.2));

    await tester.pumpWidget(MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark(),
      home: Scaffold(
        backgroundColor: const Color(0xFF0B0D11),
        body: Row(children: [
          SizedBox(
              width: 100,
              height: 190,
              child: PedalWidget(
                  value: pedal,
                  onPedal: (v) => pedal.value = v,
                  label: 'GAS',
                  color: const Color(0xFF46A758),
                  config: const PedalConfig())),
          SizedBox(
              width: 100,
              height: 100,
              child: TouchButtonWidget(
                  pressed: true,
                  label: 'HORN',
                  onPressed: (_) {},
                  color: const Color(0xFFF5A524))),
          SizedBox(
              width: 90,
              height: 150,
              child: ShiftWidget(
                  baseButton: 13,
                  onButton: (_) {},
                  heldButtons: const {13})),
          SizedBox(
              width: 110,
              height: 110,
              child: DpadWidget(
                  baseButton: 20,
                  onButton: (_) {},
                  heldButtons: const {22})),
          SizedBox(
              width: 130,
              height: 70,
              child: ToggleWidget(
                  button: 7, on: true, label: 'WIPER', onButton: (_) {})),
          SizedBox(
              width: 170,
              height: 70,
              child: SliderWidget(
                  value: slider,
                  onValue: (v) => slider.value = v,
                  label: 'RET',
                  color: const Color(0xFFE5484D))),
          SizedBox(
              width: 120,
              height: 120,
              child: StickWidget(
                  offset: stick, onStick: (o) => stick.value = o)),
        ]),
      ),
    ));

    // The whole composition renders, deterministically.
    final painted1 = await _renderHash(find.byType(Scaffold), 'components#1');
    final painted2 = await _renderHash(find.byType(Scaffold), 'components#2');
    expect(painted1, isNot('no-bytes'), reason: 'components must render');
    expect(painted2, painted1,
        reason: 'the same state must render identically');

    // The components respond: new pedal/fader values must change the
    // composition.
    pedal.value = 0.95;
    slider.value = 0.85;
    await tester.pump();
    final moved = await _renderHash(find.byType(Scaffold), 'components#2');
    expect(moved, isNot(painted1),
        reason: 'pedal/fader value changes must be visible');
  });

  testWidgets('wheel gesture: direct grab tracks the finger, clamps at lock',
      (tester) async {
    tester.view.physicalSize = const Size(600, 600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final angle = ValueNotifier<double>(0);
    var grabs = 0, releases = 0;
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData.dark(),
      home: Scaffold(
        body: Center(
          child: SizedBox(
            width: 480,
            height: 480,
            child: WheelWidget(
              angleDeg: angle,
              config: const SteerConfig(maxAngleDeg: 240),
              onGrab: () => grabs++,
              onRelease: () => releases++,
              onAngle: (v) => angle.value = v,
            ),
          ),
        ),
      ),
    ));

    final center = tester.getCenter(find.byType(WheelWidget));
    // The painter puts the rim at 80% of the radius.
    final rimR = 240.0 * 0.80;

    Offset rimAt(double deg) => center +
        Offset(rimR * math.cos(deg * math.pi / 180),
            rimR * math.sin(deg * math.pi / 180));

    // Grab the rim at 3 o'clock (0 deg): the wheel must NOT jump.
    final g = await tester.startGesture(rimAt(0));
    await tester.pump();
    expect(angle.value, 0, reason: 'grabbing must not rotate the wheel');
    expect(grabs, 1);

    // Sweep the finger counterclockwise to -90 deg (up over the top).
    var prev = rimAt(0);
    for (final a in [-15.0, -30.0, -45.0, -60.0, -75.0, -90.0]) {
      final target = rimAt(a);
      await g.moveBy(target - prev);
      prev = target;
      await tester.pump();
    }
    expect(angle.value, closeTo(-90, 20), reason: 'wheel follows the finger');

    // Keep dragging far past full lock (-240 deg).
    for (final a in [-120.0, -150.0, -180.0, -210.0, -240.0, -270.0]) {
      final target = rimAt(a);
      await g.moveBy(target - prev);
      prev = target;
      await tester.pump();
    }
    expect(angle.value, -240, reason: 'clamped at full left lock');

    await g.up();
    await tester.pump();
    expect(releases, 1);
    expect(angle.value, -240,
        reason: 'release keeps the angle (the spring lives in the screen)');
  });

  testWidgets('wheel gesture: hub drag fine-trims linearly', (tester) async {
    tester.view.physicalSize = const Size(600, 600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final angle = ValueNotifier<double>(0);
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData.dark(),
      home: Scaffold(
        body: Center(
          child: SizedBox(
            width: 480,
            height: 480,
            child: WheelWidget(
              angleDeg: angle,
              config: const SteerConfig(maxAngleDeg: 240),
              onAngle: (v) => angle.value = v,
            ),
          ),
        ),
      ),
    ));

    final center = tester.getCenter(find.byType(WheelWidget));
    // Start near the hub: linear fine-trim mode kicks in.
    final g = await tester.startGesture(center + const Offset(30, 10));
    await tester.pump();
    expect(angle.value, 0, reason: 'hub grab must not jump either');
    // Horizontal drag rotates the wheel by a proportional amount.
    await g.moveBy(const Offset(40, -30));
    await tester.pump();
    expect(angle.value, greaterThan(0));
    expect(angle.value, lessThan(240));
  });

  testWidgets('pedal gesture: finger height maps to travel and springs back',
      (tester) async {
    tester.view.physicalSize = const Size(400, 400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final v = ValueNotifier<double>(0);
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData.dark(),
      home: Scaffold(
        body: Center(
          child: SizedBox(
            width: 100,
            height: 200,
            child: PedalWidget(
                value: v,
                onPedal: (x) => v.value = x,
                label: 'GAS',
                color: const Color(0xFF46A758),
                config: const PedalConfig()),
          ),
        ),
      ),
    ));

    final topLeft = tester.getTopLeft(find.byType(PedalWidget));
    final g =
        await tester.startGesture(Offset(topLeft.dx + 50, topLeft.dy + 180));
    await tester.pump();
    expect(v.value, closeTo(0.1, 0.06));
    await g.moveBy(const Offset(0, -150));
    await tester.pump();
    expect(v.value, greaterThan(0.75));
    await g.up();
    await tester.pump();
    expect(v.value, 0, reason: 'pedal springs back on release by default');
  });

  testWidgets('pedal hold-on-release keeps the value', (tester) async {
    tester.view.physicalSize = const Size(400, 400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final v = ValueNotifier<double>(0);
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData.dark(),
      home: Scaffold(
        body: Center(
          child: SizedBox(
            width: 100,
            height: 200,
            child: PedalWidget(
                value: v,
                onPedal: (x) => v.value = x,
                label: 'BRAKE',
                color: const Color(0xFFE5484D),
                config: const PedalConfig(holdOnRelease: true)),
          ),
        ),
      ),
    ));

    final topLeft = tester.getTopLeft(find.byType(PedalWidget));
    final g =
        await tester.startGesture(Offset(topLeft.dx + 50, topLeft.dy + 60));
    await tester.pump();
    expect(v.value, greaterThan(0.6));
    await g.up();
    await tester.pump();
    expect(v.value, greaterThan(0.6), reason: 'hold mode keeps the value');
  });
}
