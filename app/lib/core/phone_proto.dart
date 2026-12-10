/// Wire protocol between the RingX phone controller and the PC receiver.
///
/// One JSON text frame per message. Both sides ignore unknown `t` types and
/// junk frames, so old and new builds interoperate — and the portable
/// Python edition speaks the same core subset (state / toggle / stat).
library;

import 'dart:convert';

/// Message kinds on the wire.
enum PhoneMsgKind { state, toggle, stat, hello, tpl, net }

/// One decoded controller frame.
sealed class PhoneMsg {
  const PhoneMsg();

  PhoneMsgKind get kind;

  Map<String, dynamic> toJson();

  String encode() => jsonEncode(toJson());

  /// Decodes one frame. Returns null for junk (mirrors the Python server:
  /// invalid JSON, non-objects, unknown types and payloads with wrong-typed
  /// fields are all dropped silently — parsing never throws upward).
  static PhoneMsg? tryDecode(String raw) {
    Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      return null;
    }
    if (decoded is! Map) return null;
    try {
      final json = Map<String, dynamic>.from(decoded);
      return switch (json['t']) {
        'state' => PhoneStateMsg.fromJson(json),
        'toggle' => const ToggleMsg(),
        'stat' => StatMsg.fromJson(json),
        'hello' => HelloMsg.fromJson(json),
        'tpl' => TemplateMsg.fromJson(json),
        'net' => NetMsg.fromJson(json),
        _ => null,
      };
    } on TypeError {
      return null; // wrong-typed field: junk, not a crash
    } on RangeError {
      return null;
    }
  }
}

double _clamp(num? v, double min, double max) {
  final d = (v ?? 0).toDouble();
  if (d.isNaN) return 0;
  return d < min ? min : (d > max ? max : d);
}

/// A wrong-typed JSON value reads as its fallback (never throws).
num? _num(Object? v) => v is num ? v : null;

/// Phone -> PC, sent continuously (~20 Hz): live controller state.
final class PhoneStateMsg extends PhoneMsg {
  const PhoneStateMsg({
    required this.steer,
    required this.throttle,
    required this.brake,
    required this.buttons,
    this.token = '',
    this.aux = const [],
  });

  /// Steering: -1 full left .. +1 full right.
  final double steer;

  /// Throttle: 0 released .. 1 full.
  final double throttle;

  /// Brake: 0 released .. 1 full.
  final double brake;

  /// vJoy button numbers currently pressed (1..128).
  final Set<int> buttons;

  /// Session token when this state travels over the UDP fast channel
  /// (empty on the WebSocket path, where the connection itself is the
  /// credential).
  final String token;

  /// Custom-axis fader values (ax1..ax4), each 0..1. At most four entries;
  /// shorter lists read as "the rest are zero". Only put on the wire when
  /// at least one value is live, so receivers without custom-axis support
  /// keep seeing the exact frames they always did.
  final List<double> aux;

  @override
  PhoneMsgKind get kind => PhoneMsgKind.state;

  @override
  Map<String, dynamic> toJson() => {
        't': 'state',
        's': steer,
        'th': throttle,
        'br': brake,
        'bt': buttons.toList()..sort(),
        if (token.isNotEmpty) 'tk': token,
        if (aux.isNotEmpty) 'ax': aux,
      };

  static PhoneStateMsg fromJson(Map<String, dynamic> json) {
    final raw = json['bt'];
    // isFinite: jsonDecode reads 1e999 as double infinity, whose toInt()
    // throws UnsupportedError — a value the TypeError/RangeError catches in
    // tryDecode never cover (issue #3 round 4 (i)1).
    final buttons = <int>{
      if (raw is List)
        for (final b in raw)
          if (b is num &&
              b.isFinite &&
              b.toInt() >= 1 &&
              b.toInt() <= 128)
            b.toInt(),
    };
    final tk = json['tk'];
    final rawAx = json['ax'];
    // Index-preserving: a junk entry in the middle reads as 0.0, NOT as
    // "skip" — skipping shifts later faders onto the wrong axis (ax2's
    // value landing on ax1, issue #3 round 3 (ii)5).
    final aux = <double>[
      if (rawAx is List)
        for (var i = 0; i < rawAx.length && i < 4; i++)
          rawAx[i] is num ? _clamp(rawAx[i], 0.0, 1.0) : 0.0,
    ];
    return PhoneStateMsg(
      steer: _clamp(_num(json['s']), -1.0, 1.0),
      throttle: _clamp(_num(json['th']), 0.0, 1.0),
      brake: _clamp(_num(json['br']), 0.0, 1.0),
      buttons: buttons,
      token: tk is String ? tk : '',
      aux: aux,
    );
  }
}

/// Phone -> PC: toggle mapping on/off.
final class ToggleMsg extends PhoneMsg {
  const ToggleMsg();

  @override
  PhoneMsgKind get kind => PhoneMsgKind.toggle;

  @override
  Map<String, dynamic> toJson() => const {'t': 'toggle'};
}

/// PC -> Phone: mapping state push (sent whenever it flips). The optional
/// [x360] flag tells the phone the Xbox 360 pad is live — controls bound
/// to buttons above 15 have no X360 equivalent, so the phone dims them
/// instead of letting taps die silently (issue #3 round 3 (iii)4). Absent
/// on older receivers: reads as false.
final class StatMsg extends PhoneMsg {
  const StatMsg({required this.enabled, this.x360 = false});

  final bool enabled;

  /// True while the ViGEm X360 target carries the output alongside vJoy.
  final bool x360;

  @override
  PhoneMsgKind get kind => PhoneMsgKind.stat;

  @override
  Map<String, dynamic> toJson() =>
      {'t': 'stat', 'enabled': enabled, 'x360': x360};

  static StatMsg? fromJson(Map<String, dynamic> json) =>
      json['enabled'] is bool
          ? StatMsg(
              enabled: json['enabled'] as bool,
              x360: json['x360'] is bool ? json['x360'] as bool : false)
          : null;
}

/// Phone -> PC right after connecting: who is calling. [token] carries the
/// pairing token from the QR URL — the PC drops any session whose first
/// frame is not a hello with the current token (LAN pairing, issue #3).
final class HelloMsg extends PhoneMsg {
  const HelloMsg({required this.name, this.version = 1, this.token = ''});

  /// Human label for the dashboard ('Redmi Note 12', 'Poco X5', ...).
  final String name;

  final int version;

  /// Pairing token from the receiver's QR (empty on old builds — the
  /// receiver rejects those with a "pairing code required" close).
  final String token;

  @override
  PhoneMsgKind get kind => PhoneMsgKind.hello;

  @override
  Map<String, dynamic> toJson() => {
        't': 'hello',
        'name': name,
        'ver': version,
        if (token.isNotEmpty) 'tk': token,
      };

  static HelloMsg? fromJson(Map<String, dynamic> json) {
    final name = json['name'];
    if (name is! String) return null;
    final tk = json['tk'];
    return HelloMsg(
        name: name.length > 40 ? name.substring(0, 40) : name,
        token: tk is String && tk.length <= 64 ? tk : '');
  }
}

/// Template sync, both directions: the raw template JSON travels inside.
/// The receiver validates it with [Template.tryParse] before using it.
final class TemplateMsg extends PhoneMsg {
  const TemplateMsg(this.template);

  final Map<String, dynamic> template;

  @override
  PhoneMsgKind get kind => PhoneMsgKind.tpl;

  @override
  Map<String, dynamic> toJson() => {'t': 'tpl', 'tpl': template};

  static TemplateMsg? fromJson(Map<String, dynamic> json) {
    final tpl = json['tpl'];
    if (tpl is! Map) return null;
    return TemplateMsg(Map<String, dynamic>.from(tpl));
  }
}

/// PC -> phone right after pairing: the UDP fast-input channel endpoint.
/// State frames sent to this UDP port must carry [token]; the receiver
/// ignores every datagram whose token does not match. Phones that ignore
/// this message simply keep sending state over the WebSocket.
final class NetMsg extends PhoneMsg {
  const NetMsg({required this.udpPort, required this.token});

  /// UDP port on the receiver (same number as the WebSocket/HTTP port).
  final int udpPort;

  /// Per-session token that authenticates UDP state frames.
  final String token;

  @override
  PhoneMsgKind get kind => PhoneMsgKind.net;

  @override
  Map<String, dynamic> toJson() => {'t': 'net', 'udp': udpPort, 'tk': token};

  static NetMsg? fromJson(Map<String, dynamic> json) {
    final port = json['udp'];
    final tk = json['tk'];
    // isFinite first: an infinite udp value would throw out of toInt()
    // before the range check could reject it (issue #3 round 4 (i)1).
    if (port is! num || !port.isFinite) return null;
    final p = port.toInt();
    if (p < 1 || p > 65535) return null;
    if (tk is! String || tk.isEmpty || tk.length > 64) return null;
    return NetMsg(udpPort: p, token: tk);
  }
}
