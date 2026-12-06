/// Ringx dashboard: the mapping header, status strip, live drive cluster and
/// the pairing panel. Reworked around one hierarchy — the mapping switch is
/// the main control, so it leads; gauges follow; status reads at a glance
/// and never overflows (issue #3 (iv)2).
library;

import 'package:flutter/material.dart';

import '../core/engine.dart';
import '../core/profile.dart';
import '../core/vk_names.dart';
import 'phone_panel.dart';
import 'widgets.dart';

class HomeScreen extends StatelessWidget {
  const HomeScreen({super.key, required this.engine});

  final MapperEngine engine;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return ListenableBuilder(
      listenable: engine,
      builder: (context, _) {
        final axes = engine.axisUsages;
        final x360 = engine.profile.x360Enabled;
        final aux = engine.auxOut;
        // Live as soon as ANY of the four axes has a fader on the phone's
        // current page — a layout whose ax2/ax3/ax4 fader sits at 0% still
        // reads as active (issue #3 (ii)5).
        final auxLive =
            aux.any((v) => v > 0.002) || [0, 1, 2, 3].any(engine.auxActive);
        return ListView(
          padding: const EdgeInsets.all(24),
          children: [
            _MappingHeader(engine: engine, cs: cs),
            const SizedBox(height: 12),
            // Status strip: wraps on narrow windows instead of overflowing.
            Wrap(
              spacing: 10,
              runSpacing: 8,
              children: [
                StatusChip(
                    engine.hookRunning ? 'Keyboard hook active' : 'No keyboard hook',
                    ok: engine.hookRunning,
                    error: !engine.hookRunning),
                StatusChip(engine.vjoyNote, ok: engine.acquired),
                StatusChip(
                    'Steer ${axes.containsKey(AxisId.steer) ? _axisName(axes[AxisId.steer]!) : '—'}'
                    ' · Throttle ${axes.containsKey(AxisId.throttle) ? _axisName(axes[AxisId.throttle]!) : '—'}'
                    ' · Brake ${axes.containsKey(AxisId.brake) ? _axisName(axes[AxisId.brake]!) : '—'}',
                    ok: axes.length == 3),
                if (x360)
                  StatusChip(
                      engine.x360Note.isEmpty
                          ? 'Xbox 360 pad active'
                          : engine.x360Note,
                      ok: engine.x360Note.contains('active')),
                StatusChip(
                    auxLive
                        ? 'Custom axes ${_auxBars(aux)}'
                        : 'Custom axes —',
                    ok: auxLive),
              ],
            ),
            const SizedBox(height: 20),
            _DriveCluster(engine: engine, cs: cs),
            const SizedBox(height: 24),
            PhonePanel(engine: engine),
            const SizedBox(height: 24),
            Text('Recent keys', style: Theme.of(context).textTheme.titleSmall),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                if (engine.recentKeys.isEmpty)
                  const Text('Hold your mapped keys — they show up here.',
                      style: TextStyle(color: Color(0xFF7A8089)))
                else
                  for (final vk in engine.recentKeys)
                    KeyBadge(vk, held: engine.heldKeys.contains(vk)),
              ],
            ),
          ],
        );
      },
    );
  }

  static String _axisName(int usage) => switch (usage) {
        0x30 => 'X',
        0x31 => 'Y',
        0x32 => 'Z',
        0x33 => 'RX',
        0x34 => 'RY',
        0x35 => 'RZ',
        0x36 => 'SL0',
        0x37 => 'SL1',
        _ => '0x${usage.toRadixString(16)}',
      };

  /// Compact live readout for the custom-axis chip, e.g. '68 12 – –'.
  static String _auxBars(List<double> aux) => [
        for (final v in aux)
          v > 0.005 ? '${(v * 100).round()}' : '–',
      ].join(' ');
}

/// The one control that matters leads the dashboard: mapping on/off, its
/// live state and the profile it drives — not a switch buried beside the
/// gauges.
class _MappingHeader extends StatelessWidget {
  const _MappingHeader({required this.engine, required this.cs});

  final MapperEngine engine;
  final ColorScheme cs;

  @override
  Widget build(BuildContext context) {
    final on = engine.enabled;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      decoration: BoxDecoration(
        color: const Color(0xFF12151B),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
            color: on ? const Color(0xFF2E5B3B) : const Color(0xFF2A2E36),
            width: 1.5),
      ),
      child: Row(
        children: [
          Container(
            width: 12,
            height: 12,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: on ? const Color(0xFF46A758) : const Color(0xFF7A8089),
              boxShadow: on
                  ? [
                      BoxShadow(
                          color: const Color(0xFF46A758).withValues(alpha: 0.6),
                          blurRadius: 8)
                    ]
                  : null,
            ),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(on ? 'Mapping live' : 'Mapping off',
                    style: const TextStyle(
                        fontSize: 17, fontWeight: FontWeight.w700)),
                const SizedBox(height: 2),
                Text(
                  '${engine.profile.name} · hotkey ${vkName(engine.profile.toggleVk)}',
                  style: const TextStyle(
                      color: Color(0xFF7A8089), fontSize: 12),
                ),
              ],
            ),
          ),
          Switch(
            value: on,
            onChanged: engine.setEnabled,
            activeColor: cs.primary,
          ),
        ],
      ),
    );
  }
}

/// The gauges on one card: wheel, pedals, and the two profile actions beside
/// them — a cockpit block instead of loose widgets on the page background.
class _DriveCluster extends StatelessWidget {
  const _DriveCluster({required this.engine, required this.cs});

  final MapperEngine engine;
  final ColorScheme cs;

  @override
  Widget build(BuildContext context) {
    return Card(
      color: const Color(0xFF12151B),
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: const BorderSide(color: Color(0xFF2A2E36)),
      ),
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            WheelGauge(steer: engine.steerOut),
            const SizedBox(width: 40),
            Row(
              children: [
                PedalBar(
                    value: engine.throttleOut,
                    label: 'THROTTLE',
                    color: const Color(0xFF46A758)),
                const SizedBox(width: 20),
                PedalBar(
                    value: engine.brakeOut,
                    label: 'BRAKE',
                    color: const Color(0xFFE5484D)),
              ],
            ),
            const Spacer(),
            Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                OutlinedButton.icon(
                  onPressed: engine.centerAndReset,
                  icon: const Icon(Icons.center_focus_strong, size: 18),
                  label: const Text('Center & reset'),
                ),
                const SizedBox(height: 10),
                FilledButton.icon(
                  onPressed: () {
                    final (ok, err) = engine.applyProfile(engine.profile);
                    if (context.mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                        content: Text(ok
                            ? 'Profile saved to ${engine.store.dirPath}'
                            : (err ?? 'Could not save profile.')),
                        behavior: SnackBarBehavior.floating,
                      ));
                    }
                  },
                  icon: const Icon(Icons.save_outlined, size: 18),
                  label: const Text('Save profile'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
