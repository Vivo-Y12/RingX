/// Phone link server (PC side): WebSocket receiver via `dart:io`.
///
/// One phone at a time, same wire protocol as the portable edition's
/// `wsserver.py` (which this replaces for the Flutter build). Also serves
/// the touch-controller web page on `http://<ip>:<port>/` as a fallback
/// for phones without the APK.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'phone_proto.dart';

typedef PageLoader = Future<List<int>?> Function();

class PhoneLink {
  PhoneLink({PageLoader? pageLoader}) : _pageLoader = pageLoader;

  final PageLoader? _pageLoader;

  HttpServer? _http;
  WebSocket? _client;
  StreamSubscription? _httpSub;
  StreamSubscription? _clientSub;

  /// A freshly upgraded socket that has not proved the pairing token yet.
  /// It owns no session slot: an unauthed connection must not block the
  /// real phone for the whole auth window, and its death is not a
  /// disconnect event (issue #3 round 4 (ii)3).
  WebSocket? _pending;
  StreamSubscription? _pendingSub;

  /// UDP fast-input channel: same port number as the HTTP/WS server.
  RawDatagramSocket? _udp;
  StreamSubscription? _udpSub;

  /// Token the paired phone must carry in its UDP state frames. Rotates
  /// whenever a new WebSocket session attaches, so stale datagrams from an
  /// earlier session are ignored.
  String _udpToken = '';

  /// Pairing token for this server run: it rides the QR URL (`?tk=…`), the
  /// discovery replies and the served controller page, and the phone must
  /// present it in its hello frame. A WebSocket session that never proves
  /// it within [authTimeout] is closed — the same rule the UDP channel
  /// already used (LAN pairing, issue #3).
  String _wsToken = '';

  /// How long a fresh WebSocket has to say hello with the right token.
  static const Duration authTimeout = Duration(seconds: 5);

  int? port;
  String phoneName = 'Phone';

  /// The QR/discovery pairing token for the current server run ('' while
  /// the server is stopped).
  String get pairingToken => _wsToken;

  final _events = StreamController<PhoneMsg>.broadcast();
  final _clientChanges = StreamController<bool>.broadcast();

  /// Decoded phone messages (state, toggle, hello, template sync).
  Stream<PhoneMsg> get events => _events.stream;

  /// True → a phone just connected; false → it disconnected.
  Stream<bool> get clientChanges => _clientChanges.stream;

  bool get running => _http != null;
  bool get connected => _client != null;

  /// Binds [port] (falling back to +1..+20 like the Python server) and a
  /// UDP fast-input socket on the same port number.
  /// Returns (ok, error).
  Future<(bool, String?)> start(int port) async {
    if (running) return (true, null);
    HttpServer? server;
    for (var candidate = port; candidate < port + 21; candidate++) {
      try {
        server = await HttpServer.bind(
            InternetAddress.anyIPv4, candidate, shared: false);
        break;
      } on SocketException {
        continue;
      }
    }
    if (server == null) {
      return (false, 'No free port in $port-${port + 20}.');
    }
    _http = server;
    this.port = server.port;
    _wsToken = _newToken();
    _httpSub = server.listen(_onRequest, onError: (_) {});
    // The UDP input channel is best-effort: without it the phone keeps
    // sending state over the WebSocket (old receivers did exactly that).
    try {
      _udp = await RawDatagramSocket.bind(
          InternetAddress.anyIPv4, server.port,
          reuseAddress: false);
      _udpSub = _udp!.listen(_onDatagram, onError: (_) {});
    } on SocketException {
      _udp = null; // port busy on UDP (rare): WS-only operation
    }
    return (true, null);
  }

  /// The UDP fast-input port, when the channel is up (same number as the
  /// HTTP/WS port).
  int? get udpPort => _udp == null ? null : port;

  void _onDatagram(RawSocketEvent event) {
    final udp = _udp;
    if (udp == null || event != RawSocketEvent.read) return;
    final datagram = udp.receive();
    if (datagram == null) return;
    if (datagram.data.length > 4096) return; // junk guard (python parity)
    final msg = PhoneMsg.tryDecode(
        utf8.decode(datagram.data, allowMalformed: true));
    if (msg is PhoneStateMsg && msg.token == _udpToken) {
      // Only a matching, current-session token routes into the pipeline.
      _events.add(msg);
    }
    // Everything else (other types, wrong/absent token) is dropped — UDP
    // carries state frames only; control stays on the WebSocket.
  }

  /// Random per-session token for the UDP channel.
  static String _newToken() {
    const chars = '0123456789abcdef';
    final rng = math.Random.secure();
    return String.fromCharCodes(
        List.generate(16, (_) => chars.codeUnitAt(rng.nextInt(16))));
  }

  Future<void> stop() async {
    // An unauthed pending socket goes down with the server — quietly,
    // like everywhere else (issue #3 round 4 (ii)3).
    await _pendingSub?.cancel();
    _pendingSub = null;
    final pending = _pending;
    _pending = null;
    try {
      pending?.close(1001);
    } on StateError catch (_) {
      // already closed
    } on SocketException catch (_) {
      // peer vanished
    }
    await _clientSub?.cancel();
    _clientSub = null;
    final client = _client;
    _client = null;
    try {
      await client?.close(1001);
    } on StateError catch (_) {
      // already closed
    } on SocketException catch (_) {
      // peer vanished
    }
    await _httpSub?.cancel();
    _httpSub = null;
    await _udpSub?.cancel();
    _udpSub = null;
    final udp = _udp;
    _udp = null;
    _udpToken = '';
    _wsToken = '';
    try {
      udp?.close();
    } on SocketException {
      // port already gone
    }
    final http = _http;
    _http = null;
    port = null;
    phoneName = 'Phone';
    try {
      await http?.close(force: true);
    } on SocketException catch (_) {
      // port already gone
    }
  }

  /// Sends one message to the phone; silently ignores failures.
  void send(PhoneMsg msg) {
    final client = _client;
    if (client == null) return;
    try {
      client.add(msg.encode());
    } on StateError catch (_) {
      // sink closed between our check and the write
    }
  }

  Future<void> _onRequest(HttpRequest req) async {
    // Any request carrying a WebSocket Upgrade is a controller session,
    // whatever path it used (the QR encodes ws://ip:port, phone.html uses
    // ws://ip:port/ws — both must work).
    if (req.headers.value('Upgrade')?.toLowerCase() == 'websocket') {
      final WebSocket ws;
      try {
        ws = await WebSocketTransformer.upgrade(req);
      } on WebSocketException catch (_) {
        return; // transformer already rejected it
      }
      _attach(ws);
      return;
    }
    final path = req.uri.path.isEmpty ? '/' : req.uri.path;
    try {
      if (path == '/' || path == '/index.html') {
        final loader = _pageLoader;
        if (loader == null) {
          _httpText(req, 200, 'phone page not bundled');
        } else {
          final bytes = await loader();
          if (bytes != null) {
            req.response.statusCode = 200;
            req.response.headers.contentType =
                ContentType('text', 'html', charset: 'utf-8');
            req.response.headers.set('Cache-Control', 'no-store');
            // The live pairing token rides the page ONLY to callers that
            // already present it (?tk=…, the QR/discovery audience). Anyone
            // else gets the tokenless page — the form with a pairing-code
            // field — so a plain GET from any LAN device no longer leaks
            // the code the WebSocket gate enforces (issue #3 round 3
            // (ii)1).
            final tk = req.uri.queryParameters['tk'] ?? '';
            final pageToken = _wsToken.isNotEmpty && tk == _wsToken
                ? _wsToken
                : '';
            req.response.add(_pageWithPairingToken(bytes, pageToken));
            await req.response.close();
          } else {
            _httpText(req, 200, 'phone page not bundled');
          }
        }
      } else if (path == '/favicon.ico') {
        req.response.statusCode = 204;
        await req.response.close();
      } else {
        _httpText(req, 404, 'not found');
      }
    } on SocketException catch (_) {
      // client dropped mid-response
    } on HttpException catch (_) {
      // malformed request; the socket is not ours to reason about
    }
  }

  void _httpText(HttpRequest req, int code, String body) {
    req.response.statusCode = code;
    req.response.headers.contentType =
        ContentType('text', 'plain', charset: 'utf-8');
    req.response.write(body);
    req.response.close();
  }

  /// The controller page ships a `__RINGX_TOKEN__` placeholder; serving
  /// swaps in [token] — the live pairing code for QR-bearing callers, ''
  /// for everyone else (the page then opens its pairing-code form).
  /// Pages without the placeholder (older assets) are served unchanged.
  List<int> _pageWithPairingToken(List<int> bytes, String token) {
    try {
      final page = utf8.decode(bytes);
      if (!page.contains('__RINGX_TOKEN__')) return bytes;
      return utf8.encode(page.replaceAll('__RINGX_TOKEN__', token));
    } on FormatException {
      return bytes; // not valid UTF-8: serve it untouched
    }
  }

  /// Closes and forgets the unauthed pending socket. It never was a phone,
  /// so this is NOT a disconnect event — that is the whole point of the
  /// pending slot (issue #3 round 4 (ii)3).
  void _dropPending([int code = 4001, String reason = 'replaced']) {
    final pending = _pending;
    _pending = null;
    _pendingSub?.cancel();
    _pendingSub = null;
    if (pending != null) {
      try {
        pending.close(code, reason);
      } on StateError catch (_) {}
    }
  }

  void _attach(WebSocket ws) {
    if (_client != null) {
      // One phone at a time — mirrors the Python server (close 1008).
      try {
        ws.close(1008, 'another phone is connected');
      } on StateError catch (_) {}
      return;
    }
    // An unauthed pending socket never proved a pairing code — replace it
    // so a stray connection cannot squat the pairing window and lock the
    // real phone out for the whole authTimeout (issue #3 round 4 (ii)3).
    if (_pending != null) _dropPending();
    _pending = ws;
    // Detect dead phones quickly: server-side pings every 5 s.
    ws.pingInterval = const Duration(seconds: 5);
    Timer? authDeadline;
    void reject(String reason) {
      authDeadline?.cancel();
      // Still the pending socket: drop it (which closes 4001). Replaced
      // sockets were already closed by their replacement.
      if (_pending == ws) _dropPending(4001, reason);
    }
    authDeadline = Timer(authTimeout, () {
      if (_pending == ws) reject('pairing timeout');
    });
    late final StreamSubscription sub;
    sub = ws.listen(
      (data) {
        if (data is! String || data.length > 4096) {
          // Binary frames and oversized payloads are ignored (junk guard,
          // python parity), keeping the session alive.
          return;
        }
        final msg = PhoneMsg.tryDecode(data);
        if (msg == null) return;
        if (_pending == ws) {
          // The first frame must be a hello carrying the current pairing
          // token — anything else (old builds, wrong code, state-first
          // clients) is refused exactly like a tokenless UDP datagram.
          if (msg is HelloMsg && msg.token == _wsToken) {
            authDeadline?.cancel();
            // Promote: only a proven pairing owns the client slot.
            _pending = null;
            _pendingSub = null;
            _client = ws;
            _clientSub = sub;
            phoneName = msg.name;
            // Rotate the UDP session token and tell the phone the fast
            // channel. Phones without UDP support ignore this and stay on
            // the WebSocket.
            _udpToken = _newToken();
            final udpPort = this.udpPort;
            if (udpPort != null) {
              send(NetMsg(udpPort: udpPort, token: _udpToken));
            }
            _events.add(msg);
            _clientChanges.add(true);
          } else {
            reject('wrong pairing code');
          }
          return;
        }
        if (_client == ws) _events.add(msg);
      },
      onDone: () {
        authDeadline?.cancel();
        if (_pending == ws) {
          // The socket died before proving a pairing: quiet cleanup, no
          // disconnect event.
          _dropPending(1000, 'closed before hello');
          return;
        }
        if (_client == ws) _detach();
      },
      onError: (_) {
        authDeadline?.cancel();
        if (_pending == ws) {
          _dropPending(1000, 'closed before hello');
          return;
        }
        if (_client == ws) _detach();
      },
      cancelOnError: true,
    );
    _pendingSub = sub;
  }

  void _detach() {
    if (_client == null) return;
    _clientSub?.cancel();
    _clientSub = null;
    _client = null;
    _udpToken = ''; // stale UDP frames from the old session stop counting
    phoneName = 'Phone';
    _clientChanges.add(false);
  }

  /// LAN IPv4 candidates for the QR code / dashboard URLs.
  static Future<List<String>> lanIps() async {
    final ips = <String>{};
    try {
      final interfaces = await NetworkInterface.list(
          type: InternetAddressType.IPv4, includeLoopback: false);
      for (final i in interfaces) {
        for (final a in i.addresses) {
          if (!a.isLoopback) ips.add(a.address);
        }
      }
    } on SocketException catch (_) {
      // no network at all right now
    }
    return ips.toList()..sort();
  }
}
