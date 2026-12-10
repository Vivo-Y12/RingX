/// Pairing screen: scan the receiver's QR, find it on WiFi, or type the
/// address. Once connected, swaps to the controller.
library;

import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import '../core/discovery.dart';
import '../core/qr_payload.dart';
import 'controller_screen.dart';
import 'design.dart';
import 'phone_app.dart';

class ConnectScreen extends StatefulWidget {
  const ConnectScreen({super.key});

  @override
  State<ConnectScreen> createState() => _ConnectScreenState();
}

class _ConnectScreenState extends State<ConnectScreen> {
  bool _scannerOn = false;
  bool _connecting = false;
  bool _searching = false;
  String? _foundPc;
  String? _lastUrl;
  final _hostCtl = TextEditingController();
  final _portCtl = TextEditingController(text: '9870');
  final _codeCtl = TextEditingController();
  final _nameCtl = TextEditingController(text: 'Android phone');

  @override
  void initState() {
    super.initState();
    _nameCtl.text = phoneSession.phoneName;
    PhoneSession.lastUrl().then((u) {
      if (mounted && u != null) setState(() => _lastUrl = u);
    });
    phoneSession.addListener(_onSession);
  }

  @override
  void dispose() {
    phoneSession.removeListener(_onSession);
    _hostCtl.dispose();
    _portCtl.dispose();
    _codeCtl.dispose();
    _nameCtl.dispose();
    super.dispose();
  }

  void _onSession() {
    if (!mounted) return;
    if (!phoneSession.connected) {
      // Session dropped (server off, Wi-Fi blip): repaint so the
      // last-connection card drops its "Resume" label.
      setState(() {});
      return;
    }
    // Flip-flopping links (Wi-Fi blips) fire this listener on every
    // reconnect — push only while the pairing screen is actually on top,
    // never a second controller route on top of the first (issue #3 (i)7).
    final route = ModalRoute.of(context);
    if (route != null && !route.isCurrent) return;
    // Plain push (not pushReplacement): when the controller pops on
    // disconnect there is still a route underneath, so the pairing screen
    // comes back instead of a black screen.
    Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => const ControllerScreen(),
    ));
  }

  Future<void> _connect(String url) async {
    if (_connecting) return;
    if (phoneSession.connected) {
      // The system back button pops the controller but leaves the session
      // alive — the pairing screen sits on top of a live link. "Reconnect"
      // on the SAME PC must hop back into the drive instead of
      // dead-returning (that dead-end forced users to kill the app —
      // issue #3 round 3 (iv)2). A different PC falls through and
      // re-pairs normally.
      final live = phoneSession.pcHostPort;
      final target = QrPayload.hostPort(url);
      if (live != null && target != null && live == target) {
        Navigator.of(context).push(MaterialPageRoute(
          builder: (_) => const ControllerScreen(),
        ));
        return;
      }
    }
    setState(() => _connecting = true);
    // No token in the URL (Reconnect, a discovery reply, manual entry
    // without a code): re-use the last successful pairing token so a
    // paired phone re-pairs without retyping the code (issue #3 (ii)2).
    // A stale token against a different PC just reads as a wrong code —
    // the banner says what to do next.
    if (QrPayload.tokenOf(url).isEmpty) {
      final saved = await PhoneSession.lastToken();
      if (saved.isNotEmpty) {
        url = '$url${url.contains('?') ? '&' : '?'}tk=$saved';
      }
    }
    final (ok, err) = await phoneSession.connect(url);
    if (!mounted) return;
    setState(() => _connecting = false);
    if (!ok) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(err ?? 'Connection failed.'),
        behavior: SnackBarBehavior.floating,
      ));
    }
  }

  Future<void> _findPc() async {
    if (_searching) return;
    setState(() {
      _searching = true;
      _foundPc = null;
    });
    final found = await DiscoveryFinder.find();
    if (!mounted) return;
    setState(() {
      _searching = false;
      _foundPc = found;
    });
    if (found != null) {
      final hp = QrPayload.hostPort(found);
      _hostCtl.text = hp?.$1 ?? '';
      _portCtl.text = (hp?.$2 ?? 9870).toString();
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: const Text('RingX Controller')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          _Header(cs: cs),
          const SizedBox(height: 16),
          _Card(
            icon: Icons.qr_code_scanner,
            title: 'Scan the PC QR code',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                    'On the PC: Dashboard → Phone Controller → big QR. '
                    'Point the camera at it.',
                    style: TextStyle(color: kMuted, fontSize: 12)),
                const SizedBox(height: 10),
                if (_scannerOn)
                  ClipRRect(
                    borderRadius: BorderRadius.circular(12),
                    child: SizedBox(
                      height: 260,
                      child: MobileScanner(
                        onDetect: (capture) {
                          for (final b in capture.barcodes) {
                            final raw = b.rawValue;
                            if (raw == null) continue;
                            if (QrPayload.tryParse(raw) != null) {
                              _connect(raw);
                              break;
                            }
                          }
                        },
                      ),
                    ),
                  )
                else
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton.icon(
                      onPressed: () => setState(() => _scannerOn = true),
                      icon: const Icon(Icons.photo_camera_outlined, size: 18),
                      label: const Text('Start camera'),
                    ),
                  ),
                if (_scannerOn)
                  TextButton.icon(
                    onPressed: () => setState(() => _scannerOn = false),
                    icon: const Icon(Icons.close, size: 16),
                    label: const Text('Stop camera'),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          _Card(
            icon: Icons.wifi_find,
            title: 'Find a PC on this WiFi',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (_foundPc == null)
                  SizedBox(
                    width: double.infinity,
                    child: OutlinedButton.icon(
                      onPressed: _searching ? null : _findPc,
                      icon: _searching
                          ? const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2))
                          : const Icon(Icons.radar, size: 18),
                      label: Text(_searching ? 'Searching…' : 'Find PC'),
                    ),
                  )
                else
                  Row(
                    children: [
                      const Icon(Icons.computer, size: 18, color: kLedGreen),
                      const SizedBox(width: 8),
                      Expanded(
                          child: Text(_foundPc!,
                              style: const TextStyle(fontSize: 13))),
                      FilledButton.tonal(
                        onPressed: () => _connect(_foundPc!),
                        child: const Text('Connect'),
                      ),
                    ],
                  ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          _Card(
            icon: Icons.dns_outlined,
            title: 'Type it in',
            child: Column(
              children: [
                Row(
                  children: [
                    Expanded(
                      flex: 3,
                      child: TextField(
                        controller: _hostCtl,
                        keyboardType: TextInputType.url,
                        decoration: const InputDecoration(
                            labelText: 'PC address', hintText: '192.168.1.5'),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      flex: 2,
                      child: TextField(
                        controller: _portCtl,
                        keyboardType: TextInputType.number,
                        decoration: const InputDecoration(labelText: 'Port'),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: _codeCtl,
                  decoration: const InputDecoration(
                      labelText: 'Pairing code (from the PC panel)',
                      hintText: 'Shown under the QR on the PC'),
                  keyboardType: TextInputType.visiblePassword,
                  style: const TextStyle(fontSize: 13),
                ),
                const SizedBox(height: 10),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton(
                    onPressed: _connecting
                        ? null
                        : () {
                            final code = _codeCtl.text.trim();
                            final base =
                                'ws://${_hostCtl.text.trim()}:${_portCtl.text.trim()}';
                            _connect(code.isEmpty ? base : '$base/?tk=$code');
                          },
                    child: _connecting
                        ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2))
                        : const Text('Connect'),
                  ),
                ),
              ],
            ),
          ),
          if (_lastUrl != null) ...[
            const SizedBox(height: 12),
            _Card(
              icon: Icons.history,
              title: 'Last connection',
              child: Row(
                children: [
                  Expanded(
                      child: Text(_lastUrl!,
                          style: const TextStyle(fontFamily: 'monospace', fontSize: 13))),
                  // "Resume" while the popped controller's session is
                  // still live (system back button), "Reconnect" once the
                  // link dropped.
                  FilledButton.tonal(
                    onPressed: () => _connect(_lastUrl!),
                    child:
                        Text(phoneSession.connected ? 'Resume' : 'Reconnect'),
                  ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 12),
          _Card(
            icon: Icons.badge_outlined,
            title: 'Phone name (shows on the PC)',
            child: TextField(
              controller: _nameCtl,
              decoration: const InputDecoration(hintText: 'My phone'),
              onChanged: (v) => phoneSession.phoneName =
                  v.trim().isEmpty ? 'Android phone' : v.trim(),
            ),
          ),
          const SizedBox(height: 20),
          Center(
            child: Text(
              phoneSession.connecting
                  ? 'Connecting…'
                  : 'RingX Controller 0.5.3 — free, offline, no account',
              style: const TextStyle(color: Color(0xFF7A8089), fontSize: 11),
            ),
          ),
        ],
      ),
    );
  }
}

class _Header extends StatelessWidget {
  const _Header({required this.cs});

  final ColorScheme cs;

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        const SizedBox(height: 8),
        Container(
          width: 72,
          height: 72,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: kSurface,
            border: Border.all(color: cs.primary, width: 4),
          ),
          child: const Icon(Icons.sports_motorsports,
              color: kAmber, size: 34),
        ),
        const SizedBox(height: 10),
        Text('Pair with your PC',
            style: Theme.of(context)
                .textTheme
                .titleLarge
                ?.copyWith(fontWeight: FontWeight.w700)),
        const SizedBox(height: 4),
        const Text('Scan, search, or type — then drive.',
            style: TextStyle(color: Color(0xFF7A8089))),
      ],
    );
  }
}

class _Card extends StatelessWidget {
  const _Card({
    required this.icon,
    required this.title,
    required this.child,
  });

  final IconData icon;
  final String title;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Card(
      color: kSurface,
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(kRadius),
        side: const BorderSide(color: kLine),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(children: [
              Icon(icon, color: cs.primary, size: 18),
              const SizedBox(width: 8),
              Text(title, style: Theme.of(context).textTheme.titleSmall),
            ]),
            const SizedBox(height: 10),
            child,
          ],
        ),
      ),
    );
  }
}
