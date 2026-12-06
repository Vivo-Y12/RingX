/// Templates screen (receiver): factory layouts plus the templates the
/// phone pushed over the link, with a live page preview. Editing happens on
/// the phone; this screen is the PC-side view of what will be played.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../core/engine.dart';
import '../core/templates.dart';
import '../phone/element_skins.dart';

class TemplatesScreen extends StatefulWidget {
  const TemplatesScreen({super.key, this.engine});

  /// May be null (phone-only builds still show the factory layouts).
  final MapperEngine? engine;

  @override
  State<TemplatesScreen> createState() => _TemplatesScreenState();
}

class _TemplatesScreenState extends State<TemplatesScreen> {
  StreamSubscription<Map<String, dynamic>>? _sub;

  @override
  void initState() {
    super.initState();
    final engine = widget.engine;
    if (engine != null) {
      // Templates the phone pushes now live in the engine's cache too, so
      // they survive tab switches; the stream listener just repaints.
      _sub = engine.templatesFromPhone.listen((_) {
        if (mounted) setState(() {});
      });
    }
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final engine = widget.engine;
    final received = engine?.phoneTemplates ?? const [];
    return ListView(
      padding: const EdgeInsets.all(24),
      children: [
        Text('Control Templates',
            style: Theme.of(context).textTheme.titleLarge),
        const SizedBox(height: 4),
        const Text(
          'Layouts live on the phone. Build and edit them there (Templates '
          'tab), then "Send to PC" — they show up here instantly.',
          style: TextStyle(color: Color(0xFF7A8089), fontSize: 12),
        ),
        const SizedBox(height: 16),
        if (received.isNotEmpty) ...[
          Row(
            children: [
              Icon(Icons.phonelink_ring, color: cs.primary, size: 18),
              const SizedBox(width: 6),
              Text('From your phone',
                  style: Theme.of(context).textTheme.titleMedium),
            ],
          ),
          const SizedBox(height: 8),
          for (final raw in received)
            () {
              final t = Template.tryParse(raw);
              if (t == null) return const SizedBox.shrink();
              return _TemplateCard(
                template: t,
                accent: cs.primary,
                onRemove: () =>
                    setState(() => engine?.forgetPhoneTemplate(raw)),
                onSendToPhone: () => _sendToPhone(raw, t.name),
              );
            }(),
          const SizedBox(height: 16),
        ],
        Row(
          children: [
            Icon(Icons.factory_outlined, color: cs.primary, size: 18),
            const SizedBox(width: 6),
            Text('Factory layouts',
                style: Theme.of(context).textTheme.titleMedium),
          ],
        ),
        const SizedBox(height: 8),
        ..._factoryCards(cs.primary),
      ],
    );
  }

  /// Shared push-to-phone action for received and factory cards alike.
  void _sendToPhone(Map<String, dynamic> raw, String name) {
    final ok = widget.engine?.sendTemplateToPhone(raw) ?? false;
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(ok
          ? 'Sent "$name" to the phone (saved as "From PC · $name").'
          : 'No phone connected — pair one first (Dashboard '
              '→ Phone Controller).'),
      behavior: SnackBarBehavior.floating,
    ));
  }

  /// Factory cards, each page preview mapped onto its built-in layout art
  /// slot (racing Drive, racing Extras, gamepad Pad, truck Cabin, lite
  /// Drive, in that order).
  List<Widget> _factoryCards(Color accent) {
    final cards = <Widget>[];
    var slot = 0;
    for (final t in Template.presets()) {
      cards.add(_TemplateCard(
        template: t,
        accent: accent,
        layoutBase: slot,
        // Factory layouts can be pushed to the phone too — the button is
        // no longer received-template-only (issue #3 (ii)10).
        onSendToPhone: () => _sendToPhone(t.toJson(), t.name),
      ));
      slot += t.pages.length;
    }
    return cards;
  }
}

class _TemplateCard extends StatelessWidget {
  const _TemplateCard({
    required this.template,
    required this.accent,
    this.layoutBase,
    this.onRemove,
    this.onSendToPhone,
  });

  final Template template;
  final Color accent;

  /// First built-in layout-backdrop slot for this template's pages (null
  /// for custom templates: their previews keep the plain dark canvas).
  final int? layoutBase;
  final VoidCallback? onRemove;

  /// "Send to phone" (received templates only).
  final VoidCallback? onSendToPhone;

  @override
  Widget build(BuildContext context) {
    final pages = template.pages;
    return Card(
      color: const Color(0xFF16181D),
      margin: const EdgeInsets.only(bottom: 12),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Landscape mini-previews, one per page. Factory templates get
            // their layout art as a dimmed backdrop behind the element tags.
            Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (var i = 0; i < pages.length; i++)
                  Padding(
                    padding:
                        EdgeInsets.only(bottom: i == pages.length - 1 ? 0 : 8),
                    child: _PagePreview(
                      page: pages[i],
                      accent: accent,
                      backdrop: ElementSkins.layoutBytes(
                          layoutBase == null ? null : layoutBase! + i),
                    ),
                  ),
              ],
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(template.name,
                      style: Theme.of(context).textTheme.titleMedium),
                  const SizedBox(height: 4),
                  Text(
                    '${pages.length} page${pages.length == 1 ? '' : 's'} · '
                    '${pages.fold<int>(0, (n, p) => n + p.elements.length)} '
                    'elements',
                    style: const TextStyle(
                        color: Color(0xFF7A8089), fontSize: 12),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    children: [
                      for (var i = 0; i < pages.length; i++)
                        Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 8, vertical: 3),
                          decoration: BoxDecoration(
                            color: const Color(0xFF1A1D23),
                            borderRadius: BorderRadius.circular(6),
                            border: Border.all(color: const Color(0xFF2A2E36)),
                          ),
                          child: Text(
                            '${i + 1}. ${pages[i].name}',
                            style: const TextStyle(fontSize: 11),
                          ),
                        ),
                    ],
                  ),
                  if (onSendToPhone != null || onRemove != null) ...[
                    const SizedBox(height: 8),
                    Align(
                      alignment: Alignment.centerRight,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (onSendToPhone != null)
                            IconButton(
                              icon: const Icon(Icons.send_outlined, size: 18),
                              tooltip: 'Send back to the phone',
                              onPressed: onSendToPhone,
                            ),
                          if (onRemove != null)
                            IconButton(
                              icon: const Icon(Icons.delete_outline, size: 18),
                              tooltip: 'Forget this template',
                              onPressed: onRemove,
                            ),
                        ],
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// One page preview tile: the layout art as a dimmed backdrop (when the
/// page has one) with the element tags painted on top.
class _PagePreview extends StatelessWidget {
  const _PagePreview({
    required this.page,
    required this.accent,
    this.backdrop,
  });

  final TplPage page;
  final Color accent;
  final Uint8List? backdrop;

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(8),
      child: SizedBox(
        width: 220,
        height: 110,
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (backdrop != null)
              Image.memory(
                backdrop!,
                fit: BoxFit.cover,
                gaplessPlayback: true,
                excludeFromSemantics: true,
              ),
            if (backdrop != null)
              const ColoredBox(color: Color.fromRGBO(8, 10, 14, 0.38)),
            CustomPaint(
              painter: _PagePreviewPainter(
                page: page,
                accent: accent,
                withBackdrop: backdrop != null,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Draws one page as colored element tags — amber for axes,
/// blue for sticks, dark pills for buttons.
class _PagePreviewPainter extends CustomPainter {
  _PagePreviewPainter({
    required this.page,
    required this.accent,
    this.withBackdrop = false,
  });

  final TplPage page;
  final Color accent;

  /// A layout photo shows through: skip the opaque canvas fill.
  final bool withBackdrop;

  @override
  void paint(Canvas canvas, Size size) {
    if (!withBackdrop) {
      canvas.drawRect(
          Offset.zero & size, Paint()..color = const Color(0xFF0E1116));
    }
    // faint grid
    final grid = Paint()
      ..color = const Color(0x1423262E)
      ..strokeWidth = 1;
    for (var x = size.width / 6; x < size.width; x += size.width / 6) {
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), grid);
    }
    for (var y = size.height / 4; y < size.height; y += size.height / 4) {
      canvas.drawLine(Offset(0, y), Offset(size.width, y), grid);
    }
    final short = size.height; // preview is landscape: height is the short edge
    for (final e in page.elements) {
      final w = e.w * short;
      final h = e.h * short;
      final rect = Rect.fromCenter(
          center: Offset(e.x * size.width, e.y * size.height),
          width: w.clamp(10, size.width),
          height: h.clamp(8, size.height));
      final fill = Paint()
        ..color = switch (e.kind) {
          ElKind.wheel ||
          ElKind.pedalGas ||
          ElKind.pedalBrake =>
            accent.withValues(alpha: 0.22),
          ElKind.stick => const Color(0x3358A6FF),
          ElKind.prnd || ElKind.shift => const Color(0x3346A758),
          ElKind.dpad || ElKind.toggle || ElKind.rocker =>
            const Color(0x3346A758),
          ElKind.slider => const Color(0x333DDC6A),
          ElKind.button => const Color(0x331A1D23),
        };
      final stroke = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1
        ..color = switch (e.kind) {
          ElKind.wheel ||
          ElKind.pedalGas ||
          ElKind.pedalBrake => accent,
          ElKind.stick => const Color(0xFF58A6FF),
          ElKind.prnd || ElKind.shift => const Color(0xFF46A758),
          ElKind.dpad || ElKind.toggle || ElKind.rocker =>
            const Color(0xFF46A758),
          ElKind.slider => const Color(0xFF3DDC6A),
          ElKind.button => const Color(0xFF3A404D),
        };
      final rrect = RRect.fromRectAndRadius(rect, const Radius.circular(4));
      canvas.drawRRect(rrect, fill);
      canvas.drawRRect(rrect, stroke);
      if (e.label.isNotEmpty && rect.width > 22) {
        _tinyText(canvas, e.label, rect);
      }
    }
  }

  void _tinyText(Canvas canvas, String label, Rect rect) {
    final tp = TextPainter(
      text: TextSpan(
          text: label,
          style: const TextStyle(
              color: Color(0xFFD7DAE0), fontSize: 7.5)),
      textDirection: TextDirection.ltr,
    )..layout(maxWidth: rect.width);
    tp.paint(canvas, rect.center - Offset(tp.width / 2, tp.height / 2));
  }

  @override
  bool shouldRepaint(_PagePreviewPainter old) =>
      old.page != page || old.accent != accent || old.withBackdrop != withBackdrop;
}
