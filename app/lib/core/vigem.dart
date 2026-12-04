/// FFI bridge to ViGEmClient.dll (ViGEm Client SDK, MIT — signatures
/// verified against nefarius/ViGEmClient include/ViGEm/Client.h at commit
/// b66d02d57e32cc8595369c53418b843e958649b4).
///
/// Xbox 360 controller emulation: one virtual wired X360 pad fed by the
/// engine alongside vJoy. All calls are optional at runtime — when
/// ViGEmClient.dll or the ViGEmBus driver is missing, [Vigem.tryOpen] and
/// [connectX360] fail softly and the app keeps running (vJoy-only), exactly
/// like the vJoy path.
library;

import 'dart:ffi';

import 'package:ffi/ffi.dart' show calloc;

/// `XUSB_REPORT` from ViGEm Common.h — buttons (bitmask), triggers (bytes),
/// thumbs (signed 16-bit). Layout: 2+1+1+2+2+2+2 = 12 bytes, align 2.
final class XusbReport extends Struct {
  @Uint16()
  external int buttons;

  @Uint8()
  external int leftTrigger;

  @Uint8()
  external int rightTrigger;

  @Int16()
  external int thumbLX;

  @Int16()
  external int thumbLY;

  @Int16()
  external int thumbRX;

  @Int16()
  external int thumbRY;
}

/// `VIGEM_ERROR_NONE` — the only success value of the VIGEM_ERROR enum.
const int vigemErrorNone = 0x20000000;

const String _dllName = 'ViGEmClient.dll';

typedef _AllocC = Pointer<Void> Function();
typedef _TargetAllocC = Pointer<Void> Function();
typedef _FreeC = Void Function(Pointer<Void>);
typedef _ConnectC = Int32 Function(Pointer<Void>);
typedef _DisconnectC = Void Function(Pointer<Void>);
typedef _TargetAddC = Int32 Function(Pointer<Void>, Pointer<Void>);
typedef _TargetRemoveC = Int32 Function(Pointer<Void>, Pointer<Void>);
typedef _X360UpdateC = Int32 Function(
    Pointer<Void>, Pointer<Void>, XusbReport);

/// A live handle to ViGEmClient.dll.
class Vigem {
  Vigem._(this._lib);

  final DynamicLibrary _lib;

  /// Returns null when the DLL is not present (ViGEmBus not installed).
  static Vigem? tryOpen() {
    try {
      return Vigem._(DynamicLibrary.open(_dllName));
    } on ArgumentError {
      return null;
    }
  }

  late final Pointer<Void> Function() _alloc =
      _lib.lookupFunction<_AllocC, Pointer<Void> Function()>('vigem_alloc');
  late final void Function(Pointer<Void>) _free = _lib.lookupFunction<
      _FreeC, void Function(Pointer<Void>)>('vigem_free');
  late final int Function(Pointer<Void>) _connect = _lib
      .lookupFunction<_ConnectC, int Function(Pointer<Void>)>(
          'vigem_connect');
  late final void Function(Pointer<Void>) _disconnect = _lib.lookupFunction<
      _DisconnectC, void Function(Pointer<Void>)>('vigem_disconnect');
  late final Pointer<Void> Function() _x360Alloc = _lib.lookupFunction<
      _TargetAllocC, Pointer<Void> Function()>('vigem_target_x360_alloc');
  late final void Function(Pointer<Void>) _targetFree = _lib.lookupFunction<
      _FreeC, void Function(Pointer<Void>)>('vigem_target_free');
  late final int Function(Pointer<Void>, Pointer<Void>) _targetAdd = _lib
      .lookupFunction<_TargetAddC, int Function(Pointer<Void>, Pointer<Void>)>(
          'vigem_target_add');
  late final int Function(Pointer<Void>, Pointer<Void>) _targetRemove = _lib
      .lookupFunction<
          _TargetRemoveC,
          int Function(Pointer<Void>, Pointer<Void>)>('vigem_target_remove');
  late final int Function(Pointer<Void>, Pointer<Void>, XusbReport)
      _x360Update = _lib.lookupFunction<_X360UpdateC,
              int Function(Pointer<Void>, Pointer<Void>, XusbReport)>(
          'vigem_target_x360_update');
}

/// A connected virtual Xbox 360 controller: allocate -> connect -> add ->
/// feed [update] at input rate -> remove on stop.
class X360Target {
  X360Target._(this._vigem, this._client, this._target, this._report);

  final Vigem _vigem;
  final Pointer<Void> _client;
  final Pointer<Void> _target;

  /// One reusable report buffer, allocated in [connect] and freed in
  /// [dispose] — the tick used to calloc/free it on every update (hundreds
  /// of native allocations per second).
  final Pointer<XusbReport> _report;

  /// Connects to the bus driver and plugs in one X360 pad. Returns null
  /// (with a human-readable reason in [why]) when anything is unavailable.
  static (X360Target?, String? why) connect(Vigem vigem) {
    final client = vigem._alloc();
    if (client == nullptr) return (null, 'ViGEm client alloc failed.');
    if (vigem._connect(client) != vigemErrorNone) {
      vigem._free(client);
      return (null,
          'ViGEmBus driver not found (install ViGEmBus, or use vJoy only).');
    }
    final target = vigem._x360Alloc();
    if (target == nullptr) {
      vigem._disconnect(client);
      vigem._free(client);
      return (null, 'Xbox 360 target alloc failed.');
    }
    if (vigem._targetAdd(client, target) != vigemErrorNone) {
      vigem._targetFree(target);
      vigem._disconnect(client);
      vigem._free(client);
      return (null, 'Could not plug in the virtual Xbox 360 pad.');
    }
    return (X360Target._(vigem, client, target, calloc<XusbReport>()), null);
  }

  /// Writes one full report (buttons + axes + triggers).
  bool update(X360Update fields) {
    final report = _report.ref
      ..buttons = fields.buttons & 0xFFFF
      ..leftTrigger = fields.leftTrigger
      ..rightTrigger = fields.rightTrigger
      ..thumbLX = fields.thumbLX
      ..thumbLY = fields.thumbLY
      ..thumbRX = fields.thumbRX
      ..thumbRY = fields.thumbRY;
    return _vigem._x360Update(_client, _target, report) == vigemErrorNone;
  }

  /// Neutralizes the pad, unplugs it and frees both handles.
  void dispose() {
    update(const X360Update());
    _vigem._targetRemove(_client, _target);
    _vigem._targetFree(_target);
    _vigem._disconnect(_client);
    _vigem._free(_client);
    calloc.free(_report);
  }
}

/// The report field bundle passed across the FFI boundary.
class X360Update {
  const X360Update({
    this.buttons = 0,
    this.leftTrigger = 0,
    this.rightTrigger = 0,
    this.thumbLX = 0,
    this.thumbLY = 0,
    this.thumbRX = 0,
    this.thumbRY = 0,
  });

  final int buttons;
  final int leftTrigger;
  final int rightTrigger;
  final int thumbLX;
  final int thumbLY;
  final int thumbRX;
  final int thumbRY;
}
