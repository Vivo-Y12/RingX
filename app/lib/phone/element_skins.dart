/// Photo skins for the controller elements: a base64 art registry plus the
/// [SkinBackdrop] layer that paints a skin behind an element's live
/// painter.
///
/// The 44 element renders and 5 full-page backdrops live in the generated
/// element_skins_data_*.dart files. A skin is ONLY a background layer: some
/// art carries baked static text ("AXIS 0%"), so the live painter always
/// draws its own readout on top and stays the single source of live values.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../core/templates.dart';
import 'element_skins_data_a.dart';
import 'element_skins_data_b.dart';
import 'element_skins_data_c.dart';

/// All element-skin payloads, merged from the generated batches.
const Map<String, String> _skinWebp = <String, String>{
  ...kSkinWebpA,
  ...kSkinWebpB,
};

/// One skin group per element kind; the label+button hash picks a variant so
/// sibling controls spread across the art while each control keeps a
/// stable skin.
const Map<ElKind, List<String>> _skinGroups = <ElKind, List<String>>{
  ElKind.wheel: ['wheel-1'],
  ElKind.pedalGas: ['pedal-1', 'pedal-2', 'pedal-3', 'pedal-4'],
  ElKind.pedalBrake: ['pedal-4', 'pedal-3', 'pedal-2', 'pedal-1'],
  ElKind.button: [
    'button-1', 'button-2', 'button-3', 'button-4', 'button-5',
    'button-6', 'button-7', 'button-8', 'button-9', 'button-10',
    'button-11', 'button-12', 'button-13', 'button-14', 'button-15',
    'button-16', 'button-17', 'button-18', 'button-19', 'button-20',
    'button-21', 'button-22', 'button-23', 'button-24', 'button-25',
    'button-26',
  ],
  ElKind.stick: ['stick-1'],
  ElKind.prnd: ['gear-1', 'gear-2'],
  ElKind.shift: ['paddle-1', 'paddle-2'],
  ElKind.dpad: ['dpad-1'],
  ElKind.toggle: ['toggle-1', 'toggle-2'],
  ElKind.slider: [
    'slider-1', 'slider-2', 'slider-3', 'slider-4', 'slider-5',
  ],
};

/// Page-backdrop order, one entry per built-in template page in
/// [Template.presets] order: racing Drive, racing Extras, gamepad Pad,
/// gamepad Shoulders, truck Cabin, truck Switches, lite Drive. Pages without
/// dedicated art render the plain dark canvas (null).
const List<String?> _pageLayouts = <String?>[
  'layout-racing-drive',
  'layout-racing-extras',
  'layout-gamepad',
  null, // gamepad Shoulders
  'layout-truck',
  null, // truck Switches
  'layout-lite',
];

/// Registry and lookup for element skins.
class ElementSkins {
  ElementSkins._();

  static final Map<String, Uint8List> _decoded = <String, Uint8List>{};

  /// Decoded image bytes for [key] (null when unknown). Decodes once; every
  /// later call is a map hit.
  static Uint8List? bytes(String? key) {
    if (key == null) return null;
    final cached = _decoded[key];
    if (cached != null) return cached;
    final payload = _skinWebp[key] ?? kLayoutWebp[key];
    if (payload == null) return null;
    return _decoded[key] = base64Decode(payload);
  }

  /// The skin pool a kind picks from (the editor's skin selector offers
  /// exactly these keys).
  static List<String> skinsFor(ElKind kind) =>
      List.unmodifiable(_skinGroups[kind] ?? const <String>[]);

  /// Skin key for one element: a manual choice (TplElement.skin) always
  /// wins when it names a real skin; otherwise the kind's group picks a
  /// variant by a stable hash of label + button, so the same control always
  /// shows the same skin while sibling controls spread across the variants.
  static String? skinFor(TplElement e) {
    if (e.skin.isNotEmpty) {
      if (_skinWebp.containsKey(e.skin) || kLayoutWebp.containsKey(e.skin)) {
        return e.skin;
      }
      return null; // unknown key: no skin, not a wrong photo
    }
    final group = _skinGroups[e.kind];
    if (group == null || group.isEmpty) return null;
    var h = e.button;
    for (final unit in e.label.codeUnits) {
      h = (h * 31 + unit) & 0x3fffffff;
    }
    return group[h % group.length];
  }

  /// Backdrop bytes for built-in page [slot] (index into the presets'
  /// pages, in order); null for custom pages.
  static Uint8List? layoutBytes(int? slot) {
    if (slot == null || slot < 0 || slot >= _pageLayouts.length) return null;
    return bytes(_pageLayouts[slot]);
  }
}

/// Paints an element's skin photo behind its live painter: a circular or
/// rounded clip, the photo ([BoxFit.cover]) and a dark scrim so the live
/// overlay stays readable. The [child] paints on top and stays the only
/// interactive layer; a null [skin] renders the child unchanged.
class SkinBackdrop extends StatelessWidget {
  const SkinBackdrop({
    super.key,
    required this.skin,
    required this.child,
    this.circle = false,
    this.radius = 12,
    this.dim = 0.32,
  });

  /// Skin key from [ElementSkins.skinFor] (or any registry key).
  final String? skin;

  /// The live element widget that paints on top.
  final Widget child;

  /// Clip the photo to a circle (wheel, button, stick, d-pad).
  final bool circle;

  /// Corner radius for the rounded-rect clip.
  final double radius;

  /// Scrim opacity over the photo (0..1).
  final double dim;

  @override
  Widget build(BuildContext context) {
    final data = ElementSkins.bytes(skin);
    if (data == null) return child;
    Widget photo = Image.memory(
      data,
      fit: BoxFit.cover,
      gaplessPlayback: true,
      excludeFromSemantics: true,
    );
    photo = circle
        ? ClipOval(child: photo)
        : ClipRRect(
            borderRadius: BorderRadius.circular(radius),
            child: photo,
          );
    return Stack(
      fit: StackFit.passthrough,
      children: [
        Positioned.fill(child: photo),
        Positioned.fill(
          child: ColoredBox(color: Color.fromRGBO(8, 10, 14, dim)),
        ),
        child,
      ],
    );
  }
}
