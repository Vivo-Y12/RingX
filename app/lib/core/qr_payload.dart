/// QR pairing payload: the PC shows a QR with its WebSocket URL, the phone
/// scans it and connects. Pure string build/parse — unit tested.
///
/// Since the LAN pairing fix, the QR also carries a pairing token
/// (`ws://host:port/?tk=…`): the phone presents it in its hello frame and
/// the PC drops every session whose token does not match — the same rule
/// the UDP fast channel already used.
library;

class QrPayload {
  const QrPayload._();

  /// Builds the QR payload shown by the receiver. With a [token] the URL
  /// carries it as the `tk` query parameter.
  static String build(String host, int port, [String token = '']) =>
      token.isEmpty ? 'ws://$host:$port' : 'ws://$host:$port/?tk=$token';

  /// Parses a scanned string into a normalized `ws://host:port` URL.
  ///
  /// Accepts `ws://` and `http(s)://` (a phone that scanned the receiver's
  /// *web* URL gets the matching WebSocket URL), an optional trailing `/ws`
  /// path, a `?tk=…` pairing query, and whitespace around the code. Returns
  /// null when unusable.
  static String? tryParse(String raw) {
    final parsed = _parse(raw);
    return parsed?.$1;
  }

  /// `(host, port)` of a URL produced by [tryParse], or null.
  static (String, int)? hostPort(String url) {
    final parsed = _parse(url);
    if (parsed == null) return null;
    return (parsed.$2, parsed.$3);
  }

  /// The pairing token carried in a scanned URL ('' when there is none).
  static String tokenOf(String url) {
    var s = url.trim();
    final q = s.indexOf('?');
    if (q < 0) return '';
    var query = s.substring(q + 1);
    final hash = query.indexOf('#');
    if (hash >= 0) query = query.substring(0, hash);
    for (final part in query.split('&')) {
      final eq = part.indexOf('=');
      if (eq <= 0) continue;
      if (part.substring(0, eq) == 'tk') {
        final v = part.substring(eq + 1);
        return v.length > 64 ? '' : v;
      }
    }
    return '';
  }

  /// Full parse: (normalized url, host, port, token) or null.
  static (String, String, int, String)? _parse(String raw) {
    var s = raw.trim();
    if (s.isEmpty || s.length > 300) return null;
    // Split the query off first so paths never swallow it.
    var query = '';
    final q = s.indexOf('?');
    if (q >= 0) {
      query = s.substring(q + 1);
      s = s.substring(0, q);
    }
    if (s.startsWith('http://')) {
      s = 'ws://${s.substring(7)}';
    } else if (s.startsWith('https://')) {
      s = 'ws://${s.substring(8)}';
    }
    if (!s.startsWith('ws://')) return null;
    final rest = s.substring(5);
    // Strip an optional /ws (or /) path; QR codes sometimes encode the page.
    final slash = rest.indexOf('/');
    final hostPort = slash < 0 ? rest : rest.substring(0, slash);
    if (hostPort.isEmpty) return null;
    final colon = hostPort.lastIndexOf(':');
    String host;
    int port;
    if (colon >= 0) {
      host = hostPort.substring(0, colon);
      port = int.tryParse(hostPort.substring(colon + 1)) ?? 80;
    } else {
      host = hostPort;
      port = 80;
    }
    if (host.isEmpty) return null;
    if (port < 1 || port > 65535) return null;
    // Pairing token from the query, if any.
    var token = '';
    for (final part in query.split('&')) {
      final eq = part.indexOf('=');
      if (eq <= 0) continue;
      if (part.substring(0, eq) == 'tk') {
        final v = part.substring(eq + 1);
        if (v.isNotEmpty && v.length <= 64) token = v;
      }
    }
    return ('ws://$host:$port', host, port, token);
  }
}
