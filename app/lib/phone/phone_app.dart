/// RingX phone app (Android): the touch controller that pairs with the
/// Windows receiver over WiFi. Owns the WebSocket session, template
/// preferences and the app shell.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/phone_proto.dart';
import '../core/qr_payload.dart';
import '../core/steer_config.dart';
import '../core/templates.dart';
import 'connect_screen.dart';

/// One live connection per app run; screens share this.
final PhoneSession phoneSession = PhoneSession();

/// The phone's saved templates + active layout.
final TemplatePrefs templatePrefs = TemplatePrefs();

/// Steering / pedal / tilt calibration, shared by the driving screen and the
/// calibration editor.
final CalibrationStore calibrationStore = CalibrationStore();

Future<void> runPhoneApp() async {
  WidgetsFlutterBinding.ensureInitialized();
  await templatePrefs.load();
  await calibrationStore.load();
  runApp(const RingXPhoneApp());
}

class RingXPhoneApp extends StatelessWidget {
  const RingXPhoneApp({super.key});

  @override
  Widget build(BuildContext context) {
    final scheme = ColorScheme.fromSeed(
      seedColor: const Color(0xFFF5A524),
      brightness: Brightness.dark,
    );
    return MaterialApp(
      title: 'RingX Controller',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: scheme,
        scaffoldBackgroundColor: const Color(0xFF0B0D11),
        appBarTheme: const AppBarTheme(
          backgroundColor: Color(0xFF14171D),
          foregroundColor: Colors.white,
          elevation: 0,
        ),
      ),
      home: const ConnectScreen(),
    );
  }
}

/// The controller's live link to the PC. Control traffic (hello, toggle,
/// templates, mapping state) rides the WebSocket; once the receiver
/// advertises it, the hot input loop rides a UDP fast channel for the
/// lowest possible latency.
class PhoneSession extends ChangeNotifier {
  WebSocket? _ws;
  bool connecting = false;
  String? pcUrl;
  String? error;
  bool mappingEnabled = false;
  StreamSubscription? _sub;
  String phoneName = 'Android phone';

  /// True while the PC's Xbox 360 pad carries the output — controls on
  /// vJoy-only numbers (16+) have no X360 equivalent and dim on the
  /// controller (issue #3 round 3 (iii)4).
  bool x360Active = false;

  // UDP fast-input channel: opened when the receiver's NetMsg advertises
  // it; the hot input loop rides it while the WebSocket stays a keepalive.
  RawDatagramSocket? _udp;
  InternetAddress? _udpAddr;
  int _udpPort = 0;
  String _udpToken = '';

  /// True once the receiver answered the hello (or a legacy receiver let
  /// the grace window pass) — `connected` reports this, not the raw socket,
  /// so a rejected pairing never flashes the controller open (issue #3
  /// (ii)2).
  bool _paired = false;

  /// Resolves with the receiver's answer to our hello: 'ok' (stat frame),
  /// 'wrongcode' (4001 close), 'closed' (anything else).
  Completer<String>? _helloAck;

  /// True only after the receiver answered the hello (a legacy receiver
  /// stays silent past the grace window).
  bool get connected => _ws != null && _paired;

  /// Name of the template the PC last pushed ('' → none). Read once: the
  /// controller consumes it to greet a received layout with a SnackBar
  /// instead of it landing silently (issue #3 round 3 (iv)4).
  String? _templateFromPc;
  String? consumeTemplateFromPc() {
    final n = _templateFromPc;
    _templateFromPc = null;
    return n;
  }

  /// True while inputs can ride the UDP fast channel.
  bool get udpActive => _udp != null && _udpAddr != null && _ws != null;

  /// Host and port of the live session (null when not connected) — the
  /// pairing screen resumes straight into the controller when
  /// "Reconnect" targets the same PC (issue #3 round 3 (iv)2).
  (String, int)? get pcHostPort {
    if (_ws == null) return null;
    return QrPayload.hostPort(pcUrl ?? '');
  }

  /// Connects to a `ws://host:port` URL (validated first; the controller
  /// endpoint path is appended). The pairing token rides the QR URL as
  /// ?tk=… and is presented in the hello frame. The controller swap waits
  /// for the receiver's answer — a wrong code surfaces as an error banner
  /// instead of a silent connect-flash-and-drop. Returns (ok, error).
  Future<(bool, String?)> connect(String rawUrl) async {
    final parsed = QrPayload.tryParse(rawUrl);
    if (parsed == null) {
      return (false, 'That code is not a RingX receiver URL.');
    }
    final hp = QrPayload.hostPort(parsed);
    final token = QrPayload.tokenOf(rawUrl);
    final url = 'ws://${hp!.$1}:${hp.$2}/ws';
    if (connected && url == pcUrl) return (true, null);
    if (connected) disconnect();
    connecting = true;
    error = null;
    notifyListeners();
    try {
      final ws = await WebSocket.connect(url)
          .timeout(const Duration(seconds: 6));
      _ws = ws;
      pcUrl = url;
      connecting = false;
      _helloAck = Completer<String>();
      _sub = ws.listen(
        (data) {
          if (data is! String) return;
          final msg = PhoneMsg.tryDecode(data);
          if (msg == null) return;
          switch (msg) {
            case StatMsg(:final enabled, :final x360):
              mappingEnabled = enabled;
              x360Active = x360;
              // The receiver's first stat doubles as the pairing ack.
              _completeHello('ok');
              notifyListeners();
            case TemplateMsg(:final template):
              final t = Template.tryParse(template);
              if (t != null) {
                _templateFromPc = t.name;
                templatePrefs.addFromPc(t);
              }
            case NetMsg(:final udpPort, :final token):
              _openUdp(udpPort, token);
            case HelloMsg():
              break; // receiver-bound
            case PhoneStateMsg():
              break; // receiver-bound
            case ToggleMsg():
              break; // receiver-bound
          }
        },
        onDone: _closed,
        onError: (Object e) => _closed(),
        cancelOnError: true,
      );
      // Pair like the receiver demands: hello carries the QR's pairing
      // token (empty on manual host:port entry — legacy receivers accept
      // it, token-enforcing ones close with a clear reason).
      send(HelloMsg(name: phoneName, token: token));
      // Token-enforcing receivers answer hello at once: a stat frame
      // confirms the pairing, a 4001 close rejects it. Legacy receivers
      // stay silent — the grace window lets them through like before.
      final ack = await _helloAck!.future
          .timeout(const Duration(seconds: 2), onTimeout: () => 'legacy');
      if (ack == 'wrongcode' || ack == 'closed') {
        // _closed() already tore the session down; the message it set is
        // what the pairing screen shows.
        if (error == null) {
          error = 'The PC closed the connection right away.';
        }
        notifyListeners();
        return (false, error);
      }
      _paired = true;
      await _remember(url, token);
      notifyListeners();
      return (true, null);
    } catch (_) {
      connecting = false;
      error = 'Could not reach the receiver. Is the PC app running with '
          'the phone link on?';
      _ws = null;
      notifyListeners();
      return (false, error);
    }
  }

  void _completeHello(String outcome) {
    final ack = _helloAck;
    _helloAck = null;
    if (ack != null && !ack.isCompleted) ack.complete(outcome);
  }

  void _closed() {
    // closeCode stays readable until the socket reference drops; 4001 =
    // the receiver rejected the pairing code (issue #3 (i)2).
    final code = _ws?.closeCode;
    if (code == 4001) {
      _completeHello('wrongcode');
      error = 'Pairing code wrong or missing — enter the code from the '
          'PC panel.';
    } else {
      _completeHello('closed');
    }
    _sub?.cancel();
    _sub = null;
    _ws = null;
    _paired = false;
    mappingEnabled = false;
    x360Active = false;
    _closeUdp();
    notifyListeners();
  }

  // ---- UDP fast-input channel -------------------------------------------

  /// Opens the UDP channel to the receiver described by [NetMsg]. The
  /// receiver's host is taken from the live WebSocket URL. The socket may
  /// still be pre-pairing (NetMsg can land before the first stat) — only
  /// traffic is gated, not the channel setup.
  Future<void> _openUdp(int port, String token) async {
    if (_ws == null || port < 1 || port > 65535) return;
    final host = _hostFromUrl(pcUrl);
    if (host == null) return;
    try {
      final addr = InternetAddress.tryParse(host);
      if (addr == null) return;
      final udp = await RawDatagramSocket.bind(
          InternetAddress.anyIPv4, 0);
      _udp?.close();
      _udp = udp;
      _udpAddr = addr;
      _udpPort = port;
      _udpToken = token;
      notifyListeners();
    } on SocketException {
      // No UDP available (rare): inputs stay on the WebSocket.
    }
  }

  void _closeUdp() {
    _udp?.close();
    _udp = null;
    _udpAddr = null;
    _udpPort = 0;
    _udpToken = '';
  }

  static String? _hostFromUrl(String? url) {
    if (url == null) return null;
    final m = RegExp(r'ws://([^:/]+)').firstMatch(url);
    return m == null ? null : m.group(1);
  }

  void send(PhoneMsg msg) {
    final ws = _ws;
    if (ws == null) return;
    try {
      ws.add(msg.encode());
    } on StateError catch (_) {
      // just closed; onDone fires next
    }
  }

  /// Controller state push. Rides the UDP fast channel when it is up
  /// (fire-and-forget, no TCP handshake or head-of-line blocking) and falls
  /// back to the WebSocket otherwise. Button edges and the drive loop both
  /// go through here so every input takes the fastest path available.
  /// [aux] carries the custom-axis faders (ax1..ax4, each 0..1).
  void sendState(double steer, double throttle, double brake,
      Set<int> buttons, [List<double> aux = const []]) {
    final udp = _udp;
    final addr = _udpAddr;
    if (udp != null && addr != null && connected) {
      final msg = PhoneStateMsg(
          steer: steer,
          throttle: throttle,
          brake: brake,
          buttons: buttons,
          token: _udpToken,
          aux: aux);
      try {
        udp.send(utf8.encode(msg.encode()), addr, _udpPort);
        return;
      } on SocketException {
        // UDP write failed once: fall through to the WebSocket path.
      }
    }
    send(PhoneStateMsg(
        steer: steer, throttle: throttle, brake: brake, buttons: buttons,
        aux: aux));
  }

  /// State push that always takes the WebSocket (slow keepalive while the
  /// UDP channel carries the hot loop — and the only path for receivers
  /// without UDP). [aux] carries the custom-axis faders (ax1..ax4).
  void sendStateWs(double steer, double throttle, double brake,
      Set<int> buttons, [List<double> aux = const []]) {
    send(PhoneStateMsg(
        steer: steer, throttle: throttle, brake: brake, buttons: buttons,
        aux: aux));
  }

  void toggleMapping() => send(const ToggleMsg());

  void disconnect() {
    final ws = _ws;
    _closed();
    try {
      ws?.close(1000);
    } on StateError catch (_) {}
    notifyListeners();
  }

  Future<void> _remember(String url, String token) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('ringx.lastUrl', url);
    // The token pairs the NEXT "Reconnect" too — the stored URL never
    // carries it, so without this a reconnect always failed with 4001
    // (issue #3 (ii)2).
    await prefs.setString('ringx.lastToken', token);
    await prefs.setString('ringx.phoneName', phoneName);
  }

  static Future<String?> lastUrl() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString('ringx.lastUrl');
  }

  /// The pairing token of the last successful connection ('' when it
  /// needed none) — "Reconnect" re-pairs without re-entering the code.
  static Future<String> lastToken() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString('ringx.lastToken') ?? '';
  }
}

/// Saved templates (presets seeded on first run, edits, and any layout the
/// PC pushes back).
class TemplatePrefs extends ChangeNotifier {
  List<Template> _templates = [];
  String _activeName = '';
  bool _editTipShown = false;

  /// Set once when this install's saved list predates the schema-v2
  /// renumber — the controller offers a factory reset for it (issue #3
  /// round 3 (iii)3).
  bool _factoryNumbersOffer = false;
  bool _nudgeShown = false;

  List<Template> get templates => List.unmodifiable(_templates);

  Template? get active {
    for (final t in _templates) {
      if (t.name == _activeName) return t;
    }
    return _templates.isEmpty ? null : _templates.first;
  }

  /// True once the controller screen has shown its one-time "you can edit
  /// the layout" nudge.
  bool get editTipShown => _editTipShown;

  /// True when a saved list that predates the schema-v2 renumber was
  /// found (the one-time factory-reset offer rides on this).
  bool get factoryNumbersOffer => _factoryNumbersOffer;

  /// True once the factory-numbers dialog has been shown (offer or not).
  bool get factoryNudgeShown => _nudgeShown;

  Future<void> markFactoryNudgeShown() async {
    _nudgeShown = true;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('ringx.factoryNudgeShown', true);
  }

  Future<void> markEditTipShown() async {
    _editTipShown = true;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('ringx.editTipShown', true);
  }

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    // Schema v2 (0.5.1): the factory layouts' vJoy-only buttons moved
    // above 15 (the X360 face set carries 1..15 only). Saved templates are
    // deliberately NOT renumbered — the game mappings users already bound
    // to those buttons keep working; the new numbers apply to fresh preset
    // seeds and factory pushes only (issue #3 (i)1). The marker records
    // that this prefs file has been considered by schema v2 — and a list
    // that predates it earns the one-time "Reset to factory?" nudge in
    // the controller (issue #3 round 3 (iii)3).
    const schemaKey = 'ringx.templates.schema';
    final raw = prefs.getString('ringx.templates');
    if (prefs.getInt(schemaKey) == null) {
      await prefs.setInt(schemaKey, 2);
      _factoryNumbersOffer = raw != null;
    }
    _nudgeShown = prefs.getBool('ringx.factoryNudgeShown') ?? false;
    _editTipShown = prefs.getBool('ringx.editTipShown') ?? false;
    if (raw == null) {
      _templates = Template.presets();
      _activeName = _templates.first.name;
      await _persist();
      return;
    }
    try {
      _templates = [for (final m in _decodeList(raw)) Template.fromJson(m)];
    } on FormatException {
      _templates = Template.presets();
    } on TypeError {
      // A field with an unexpected type (hand-edited JSON, hostile sync)
      // falls back to the presets instead of crashing the app.
      _templates = Template.presets();
    } catch (_) {
      _templates = Template.presets();
    }
    if (_templates.isEmpty) _templates = Template.presets();
    _activeName = prefs.getString('ringx.templates.active') ??
        _templates.first.name;
    notifyListeners();
  }

  static List<Map<String, dynamic>> _decodeList(String raw) {
    final v = jsonDecode(raw);
    if (v is! List) throw const FormatException('not a template list');
    return [
      for (final m in v)
        if (m is Map) Map<String, dynamic>.from(m),
    ];
  }

  Future<void> _persist() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('ringx.templates', jsonEncode([
      for (final t in _templates) t.toJson(),
    ]));
    await prefs.setString('ringx.templates.active', _activeName);
  }

  Future<void> setActive(String name) async {
    if (_templates.any((t) => t.name == name)) {
      _activeName = name;
      await _persist();
      notifyListeners();
    }
  }

  Future<void> saveAll(List<Template> templates) async {
    _templates = templates;
    if (!_templates.any((t) => t.name == _activeName) &&
        _templates.isNotEmpty) {
      _activeName = _templates.first.name;
    }
    await _persist();
    notifyListeners();
  }

  /// A layout pushed by the PC (replaces same-name, becomes active).
  Future<void> addFromPc(Template t) async {
    final name = t.name.startsWith('From PC') ? t.name : 'From PC · ${t.name}';
    final renamed = t.name == name ? t : t.copyWith(name: name);
    _templates = [
      renamed,
      ..._templates.where((x) => x.name != name),
    ];
    _activeName = name;
    await _persist();
    notifyListeners();
  }
}
