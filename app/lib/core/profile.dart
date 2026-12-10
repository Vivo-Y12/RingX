/// Profile model (bindings + axis tuning + engine settings) and its JSON
/// store under %APPDATA%\Ringx. Everything loaded from disk is validated and
/// clamped before use — the file may be hand-edited or corrupt.
library;

import 'dart:convert';
import 'dart:io';

import 'shaper.dart';

/// What a key does.
enum Act {
  steerLeft('Steer Left'),
  steerRight('Steer Right'),
  throttle('Throttle'),
  brake('Brake'),
  button('Gamepad Button');

  const Act(this.label);
  final String label;
}

/// The three analog axes Ringx feeds to vJoy.
enum AxisId { steer, throttle, brake }

class Binding {
  const Binding({required this.vk, required this.act, this.button = 1});

  /// Windows virtual-key code.
  final int vk;
  final Act act;

  /// vJoy button number 1..128 when [act] is [Act.button].
  final int button;

  Map<String, dynamic> toJson() =>
      {'vk': vk, 'act': act.name, 'button': button};

  static Binding fromJson(Map<String, dynamic> json) {
    final vk = _clampInt(json['vk'], 0x01, 0xFE, 0);
    final act = Act.values.firstWhere(
      (a) => a.name == json['act'],
      orElse: () => Act.button,
    );
    return Binding(
        vk: vk, act: act, button: _clampInt(json['button'], 1, 128, 1));
  }
}

class Profile {
  const Profile({
    this.name = 'Default Racing',
    this.deviceId = 1,
    this.tickMs = 10,
    this.toggleVk = 0x77, // F8
    this.phoneEnabled = true,
    this.phonePort = 9870,
    this.x360Enabled = false,
    this.axes = const {
      AxisId.steer: AxisConfig(attackMs: 350, decayMs: 180),
      AxisId.throttle: AxisConfig(attackMs: 250, decayMs: 120),
      AxisId.brake: AxisConfig(attackMs: 150, decayMs: 90),
    },
    this.bindings = const [],
  });

  final String name;
  final int deviceId;
  final int tickMs;
  final int toggleVk;

  /// Serve the phone controller (WebSocket + QR) when true.
  final bool phoneEnabled;

  /// Requested phone-link port (binds port..port+20 on busy).
  final int phonePort;

  /// Also emulate an Xbox 360 controller through ViGEm (needs the ViGEmBus
  /// driver). Runs alongside the vJoy output; games that only see XInput
  /// pads can then be driven directly.
  final bool x360Enabled;

  final Map<AxisId, AxisConfig> axes;
  final List<Binding> bindings;

  Profile copyWith({
    String? name,
    int? deviceId,
    int? tickMs,
    int? toggleVk,
    bool? phoneEnabled,
    int? phonePort,
    bool? x360Enabled,
    Map<AxisId, AxisConfig>? axes,
    List<Binding>? bindings,
  }) =>
      Profile(
        name: name ?? this.name,
        deviceId: deviceId ?? this.deviceId,
        tickMs: tickMs ?? this.tickMs,
        toggleVk: toggleVk ?? this.toggleVk,
        phoneEnabled: phoneEnabled ?? this.phoneEnabled,
        phonePort: phonePort ?? this.phonePort,
        x360Enabled: x360Enabled ?? this.x360Enabled,
        axes: axes ?? this.axes,
        bindings: bindings ?? this.bindings,
      );

  Map<String, dynamic> toJson() => {
        'name': name,
        'deviceId': deviceId,
        'tickMs': tickMs,
        'toggleVk': toggleVk,
        'phoneEnabled': phoneEnabled,
        'phonePort': phonePort,
        'x360Enabled': x360Enabled,
        'axes': {
          'steer': axes[AxisId.steer]?.toJson(),
          'throttle': axes[AxisId.throttle]?.toJson(),
          'brake': axes[AxisId.brake]?.toJson(),
        },
        'bindings': bindings.map((b) => b.toJson()).toList(),
      };

  static Profile fromJson(Map<String, dynamic> json) {
    final rawBindings = json['bindings'];
    final rawAxes = json['axes'];
    // Type-checked, never cast: a hand-edited profile (name as a number,
    // axes as strings) must load with defaults, not crash the startup
    // path (issue #3 (iii)2).
    final rawName = json['name'] is String ? json['name'] as String : '';
    final name = rawName.isEmpty ? 'Default Racing' : rawName;
    return Profile(
      name: name.length > 40 ? name.substring(0, 40) : name,
      deviceId: _clampInt(json['deviceId'], 1, 16, 1),
      tickMs: _clampInt(json['tickMs'], 5, 50, 10),
      toggleVk: _clampInt(json['toggleVk'], 0x01, 0xFE, 0x77),
      phoneEnabled: json['phoneEnabled'] is bool
          ? json['phoneEnabled'] as bool
          : true,
      phonePort: _clampInt(json['phonePort'], 1024, 65535, 9870),
      x360Enabled: json['x360Enabled'] is bool
          ? json['x360Enabled'] as bool
          : false,
      axes: {
        AxisId.steer: _axisCfg(rawAxes, 'steer', 350, 180),
        AxisId.throttle: _axisCfg(rawAxes, 'throttle', 250, 120),
        AxisId.brake: _axisCfg(rawAxes, 'brake', 150, 90),
      },
      bindings: rawBindings is List
          ? [
              for (final b in rawBindings)
                if (b is Map) Binding.fromJson(Map<String, dynamic>.from(b)),
            ]
          : const [],
    );
  }

  /// One axis from the saved profile's `axes` object: defaults when the
  /// object itself is missing/malformed or the entry is not an object —
  /// a hand-edited profile loads with defaults instead of throwing
  /// (issue #3 (iii)2).
  static AxisConfig _axisCfg(dynamic rawAxes, String key, int atk, int dec) {
    if (rawAxes is! Map || rawAxes[key] is! Map) {
      return AxisConfig(attackMs: atk, decayMs: dec);
    }
    return AxisConfig.fromJson(Map<String, dynamic>.from(rawAxes[key]));
  }

  /// Sensible racing defaults: WASD steering/pedals, Space as button 1.
  static Profile defaults() => const Profile(bindings: [
        Binding(vk: 0x41, act: Act.steerLeft),  // A
        Binding(vk: 0x44, act: Act.steerRight), // D
        Binding(vk: 0x57, act: Act.throttle),   // W
        Binding(vk: 0x53, act: Act.brake),      // S
        Binding(vk: 0x20, act: Act.button, button: 1), // Space
      ]);
}

class ProfileStore {
  ProfileStore();

  late final Directory _dir = _resolveDir();
  File? _file;

  String get dirPath => _dir.path;

  Directory _resolveDir() {
    final appData = Platform.environment['APPDATA'] ??
        Platform.environment['HOME'] ??
        Directory.systemTemp.path;
    // Platform separators so the path is correct wherever the app runs
    // (the old hard-coded '\' broke on non-Windows test runs).
    final dir = Directory(
        '$appData${Platform.pathSeparator}Ringx');
    try {
      dir.createSync(recursive: true);
    } on FileSystemException {
      // Read-only home: fall back to temp so saving still works.
    }
    return dir;
  }

  late final String _profilePath =
      '${_dir.path}${Platform.pathSeparator}default-profile.json';

  /// Loads the saved profile, or defaults when missing/corrupt.
  /// Returns the profile plus a human-readable error when load failed.
  (Profile, String?) load() {
    final file = File(_profilePath);
    if (!file.existsSync()) return (Profile.defaults(), null);
    try {
      final json = jsonDecode(file.readAsStringSync());
      if (json is! Map<String, dynamic>) {
        return (Profile.defaults(), 'Profile file was not an object.');
      }
      return (Profile.fromJson(json), null);
    } on FormatException catch (e) {
      return (Profile.defaults(), 'Profile file is corrupt: ${e.message}');
    } on FileSystemException catch (e) {
      return (Profile.defaults(), 'Profile file unreadable: ${e.message}');
    } on TypeError catch (e) {
      // A field with an unexpected type (hand-edited JSON, hostile sync):
      // defaults beat not starting at all (issue #3 (iii)2).
      return (Profile.defaults(), 'Profile file had bad values: $e');
    }
  }

  /// Writes the profile atomically (temp file + rename).
  (bool, String?) save(Profile profile) {
    final file = _file ??= File(_profilePath);
    final tmp = File('${file.path}.tmp');
    try {
      tmp.writeAsStringSync(
        const JsonEncoder.withIndent('  ').convert(profile.toJson()),
        flush: true,
      );
      tmp.renameSync(file.path);
      return (true, null);
    } on FileSystemException catch (e) {
      try {
        tmp.deleteSync();
      } on FileSystemException {
        // temp file already gone
      }
      return (false, 'Could not save profile: ${e.message}');
    }
  }
}

int _clampInt(dynamic v, int min, int max, int fallback) {
  // isFinite: 1e999 parses to double infinity, whose toInt() throws
  // UnsupportedError — outside the TypeError catch in load(), it would
  // stop the app cold (issue #3 round 4 (i)2).
  if (v is! num || !v.isFinite) return fallback;
  final i = v.toInt();
  return i < min ? min : (i > max ? max : i);
}
