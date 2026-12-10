/// Visual layout editor: a real editing canvas.
///
/// Canvas: tap to select, drag to move (with grid snap + center guides),
/// corner handles to resize, top handle to rotate. Toolbar: undo/redo,
/// grid/snap toggles, page management, template menu, add-element palette.
/// Property inspector: position, size, rotation, opacity, label, binding
/// and per-kind behavior. All mutations flow through [EditorHistory] so
/// undo/redo cover every change.
library;

import 'dart:async' show unawaited;
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/phone_proto.dart';
import '../core/templates.dart';
import 'design.dart';
import 'editor_history.dart';
import 'element_skins.dart';
import 'elements.dart';
import 'phone_app.dart';

class EditorScreen extends StatefulWidget {
  const EditorScreen({super.key});

  @override
  State<EditorScreen> createState() => _EditorScreenState();
}

class _EditorScreenState extends State<EditorScreen> {
  final _history = EditorHistory();

  List<Template> _list = [];
  int _tplIdx = 0;
  int _page = 0;
  int? _selIndex;

  bool _gridOn = true;
  bool _snapOn = true;

  // Live drag bookkeeping (commit pushes history once per gesture).
  TplElement? _dragBase;
  int? _dragIndex;
  Offset _dragStartLocal = Offset.zero; // gesture start in canvas space
  Size _canvasSize = Size.zero;

  /// The canvas Stack's key: drag coordinates are read in this FIXED frame
  /// (via globalPosition), never inside the moving/rotating child whose
  /// local frame shifts under the finger mid-gesture (issue #3 (ii)1).
  final GlobalKey _canvasKey = GlobalKey();

  // Resize/rotate state: which corner handle drives the drag and, for
  // rotation, the pointer's angle around the element center last event.
  (int, int)? _dragCorner; // width/height signs: (-1,-1)..(1,1)
  double _lastRotateDeg = 0; // pointer angle around the pivot, degrees
  // Accumulated pointer rotation since the drag began — base.rot is the
  // snapshot from drag start, so per-event deltas must add up here, not to
  // the base (issue #3 round 3 (i)1: rotation snapped back every update).
  double _rotAccum = 0;
  Offset? _rotatePivot; // element center in canvas pixels

  static const _gridStep = 1 / 24;

  Template get _tpl => _list[_tplIdx];
  TplPage get _pageObj => _tpl.pages[_page.clamp(0, _tpl.pages.length - 1)];

  @override
  void initState() {
    super.initState();
    _list = templatePrefs.templates;
    if (_list.isEmpty) _list = [Template.lite()];
    final active = templatePrefs.active;
    _tplIdx = _list.indexOf(active ?? _list.first);
    if (_tplIdx < 0) _tplIdx = 0;
    _page = 0;
    _pushHistory();
  }

  @override
  void dispose() {
    // Safety net for live (unpersisted) edits: label typing that never hit
    // submit still lands on disk. Recorded changes were already saved.
    unawaited(templatePrefs.saveAll(_list));
    super.dispose();
  }

  // ---- persistence ---------------------------------------------------------

  /// Applies [list] to the editor. `persist: false` is the live-drag path:
  /// repaint only, the gesture end (or dispose) writes to disk once.
  Future<void> _commit({List<Template>? list, bool persist = true}) async {
    final next = list ?? _list;
    _list = next;
    if (persist) await templatePrefs.saveAll(next);
    if (mounted) setState(() {});
  }

  /// Commits and records an undo point.
  Future<void> _commitRecorded({List<Template>? list}) async {
    await _commit(list: list);
    _pushHistory();
  }

  void _pushHistory() =>
      _history.push(EditorState(
          templates: [for (final t in _list) t],
          tplIndex: _tplIdx,
          page: _page,
          selectedIndex: _selIndex));

  void _undo() {
    final s = _history.undo();
    if (s == null) return;
    _restore(s);
  }

  void _redo() {
    final s = _history.redo();
    if (s == null) return;
    _restore(s);
  }

  Future<void> _restore(EditorState s) async {
    _list = s.templates;
    _tplIdx = s.tplIndex.clamp(0, _list.length - 1);
    _page = s.page.clamp(0, _tpl.pages.length - 1);
    _selIndex = s.selectedIndex;
    if (s.selectedIndex != null &&
        s.selectedIndex! >= _pageObj.elements.length) {
      _selIndex = null;
    }
    await templatePrefs.saveAll(_list);
    if (mounted) setState(() {});
  }

  // ---- element mutation helpers --------------------------------------------

  void _mutatePage(TplPage page,
      {bool record = true, bool persist = true}) {
    final pages = [..._tpl.pages];
    pages[_page] = page;
    final next = [
      for (var i = 0; i < _list.length; i++)
        i == _tplIdx ? _tpl.copyWith(pages: pages) : _list[i],
    ];
    if (record) {
      _commitRecorded(list: next);
    } else {
      _commit(list: next, persist: persist);
    }
  }

  void _updateElement(int i, TplElement e,
      {bool record = true, bool persist = true}) {
    final els = [..._pageObj.elements];
    els[i] = e;
    _mutatePage(_pageObj.copyWith(elements: els),
        record: record, persist: persist);
  }

  void _addElement(ElKind kind) {
    if (_pageObj.elements.length >= TplPage.maxElements) {
      _toast('Too many elements on this page.');
      return;
    }
    final size = defaultSizeFor(kind);
    final (aw, ah) = ElKind.v1Aspect[kind] ?? (1.0, 1.0);
    final e = TplElement(
      kind: kind,
      x: _snap(0.5),
      y: _snap(0.5),
      w: size * aw,
      h: size * ah,
      label: switch (kind) {
        ElKind.button => 'BTN',
        ElKind.toggle => 'SWITCH',
        ElKind.rocker => 'RANGE',
        ElKind.slider => 'THR',
        _ => '',
      },
      button: _nextFreeButton(),
      stickMap: kind == ElKind.stick
          ? (_pageObj.elements.any((e) => e.kind == ElKind.stick)
              ? 'right'
              : 'left')
          : 'left',
    );
    _mutatePage(_pageObj.copyWith(elements: [..._pageObj.elements, e]));
    setState(() => _selIndex = _pageObj.elements.length - 1);
  }

  int _nextFreeButton() {
    // Reserves exactly what each widget really emits: PRND and d-pad four
    // buttons each, paddles and rockers two, buttons/toggles one.
    final used = <int>{
      for (final p in _tpl.pages)
        for (final e in p.elements)
          if (e.kind == ElKind.prnd || e.kind == ElKind.dpad)
            ...List.generate(4, (i) => e.button + i)
          else if (e.kind == ElKind.shift || e.kind == ElKind.rocker)
            ...List.generate(2, (i) => e.button + i)
          else if (e.kind == ElKind.button || e.kind == ElKind.toggle)
            e.button,
    };
    for (var b = 1; b <= 128; b++) {
      if (!used.contains(b)) return b;
    }
    return 1;
  }

  void _deleteElement(int i) {
    final els = [..._pageObj.elements]..removeAt(i);
    _mutatePage(_pageObj.copyWith(elements: els));
    setState(() => _selIndex = null);
  }

  void _duplicateElement(int i) {
    if (_pageObj.elements.length >= TplPage.maxElements) {
      _toast('Page is full.');
      return;
    }
    final src = _pageObj.elements[i];
    final copy = src.copyWith(
      x: (src.x + 0.06).clamp(0.02, 0.98),
      y: (src.y + 0.06).clamp(0.02, 0.98),
      button: _nextFreeButton(),
    );
    final els = [..._pageObj.elements]..insert(i + 1, copy);
    _mutatePage(_pageObj.copyWith(elements: els));
    setState(() => _selIndex = i + 1);
  }

  void _reorderElement(int i, int delta) {
    final els = [..._pageObj.elements];
    final j = (i + delta).clamp(0, els.length - 1);
    if (j == i) return;
    final e = els.removeAt(i);
    els.insert(j, e);
    _mutatePage(_pageObj.copyWith(elements: els));
    setState(() => _selIndex = j);
  }

  void _alignSelected(String mode) {
    final i = _selIndex;
    if (i == null) return;
    final e = _pageObj.elements[i];
    final canvas = _canvasSize;
    if (canvas == Size.zero) return;
    final short = canvas.width < canvas.height ? canvas.width : canvas.height;
    // Element pixel size (w/h are short-edge fractions).
    final bw = e.w * short;
    final bh = e.h * short;
    double x = e.x, y = e.y;
    switch (mode) {
      case 'left':
        x = (bw / 2) / canvas.width;
      case 'centerH':
        x = 0.5;
      case 'right':
        x = 1 - (bw / 2) / canvas.width;
      case 'top':
        y = (bh / 2) / canvas.height;
      case 'centerV':
        y = 0.5;
      case 'bottom':
        y = 1 - (bh / 2) / canvas.height;
    }
    _updateElement(i,
        e.copyWith(x: x.clamp(0.02, 0.98), y: y.clamp(0.02, 0.98)));
  }

  /// Reset position / size / rotation / opacity to the kind defaults.
  void _resetElement(int i) {
    final e = _pageObj.elements[i];
    final size = defaultSizeFor(e.kind);
    final (aw, ah) = ElKind.v1Aspect[e.kind] ?? (1.0, 1.0);
    _updateElement(i, e.copyWith(
      x: 0.5,
      y: 0.5,
      w: size * aw,
      h: size * ah,
      rot: 0,
      opacity: 1.0,
    ));
  }

  // ---- template / page ops -------------------------------------------------

  Future<void> _templateMenu() async {
    final action = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: kSurface,
      // Scrollable like the controller menu: eleven tiles outrun a
      // landscape phone and the tail (import/send) was unreachable
      // (issue #3 round 4 (iv)1, (iv)2).
      isScrollControlled: true,
      builder: (sheet) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Padding(padding: EdgeInsets.all(8)),
              _sheetTile(sheet, 'new', Icons.add_box_outlined, 'New template'),
              _sheetTile(sheet, 'rename', Icons.drive_file_rename_outline,
                  'Rename template'),
              _sheetTile(sheet, 'dup', Icons.copy_all, 'Duplicate template'),
              _sheetTile(sheet, 'del', Icons.delete_outline, 'Delete template'),
              _sheetTile(
                  sheet, 'reset', Icons.restart_alt, 'Reset to factory layout'),
              _sheetTile(sheet, 'newPage', Icons.add_chart, 'Add page'),
              _sheetTile(sheet, 'renamePage', Icons.edit_note, 'Rename page'),
              _sheetTile(sheet, 'delPage', Icons.layers_clear, 'Delete page'),
              _sheetTile(sheet, 'export', Icons.ios_share, 'Export layout'),
              _sheetTile(sheet, 'import', Icons.download, 'Import layout'),
              _sheetTile(sheet, 'send', Icons.send_outlined, 'Send to PC'),
              const Padding(padding: EdgeInsets.all(8)),
            ],
          ),
        ),
      ),
    );
    if (!mounted) return;
    switch (action) {
      case 'new':
        final name = await _askText('Template name', 'My layout');
        if (name != null && name.trim().isNotEmpty) {
          final blank = Template(
              name: _uniqueName(name.trim()),
              pages: const [TplPage(name: 'Page 1', elements: [])]);
          final next = [..._list, blank];
          _tplIdx = next.length - 1;
          _page = 0;
          _selIndex = null;
          await _commitRecorded(list: next);
        }
      case 'rename':
        final name = await _askText('Template name', _tpl.name);
        if (name != null && name.trim().isNotEmpty) {
          await templatePrefs.setActive(_tpl.name);
          await _commitRecorded(list: [
            for (var i = 0; i < _list.length; i++)
              i == _tplIdx ? _tpl.copyWith(name: name.trim()) : _list[i],
          ]);
        }
      case 'dup':
        final copy = _tpl.copyWith(name: _uniqueName('${_tpl.name} copy'));
        final next = [..._list];
        next.insert(_tplIdx + 1, copy);
        _tplIdx++;
        await _commitRecorded(list: next);
      case 'del':
        if (_list.length <= 1) {
          _toast('Keep at least one template.');
          return;
        }
        final next = [..._list]..removeAt(_tplIdx);
        _tplIdx = _tplIdx >= next.length ? next.length - 1 : _tplIdx;
        _selIndex = null;
        await _commitRecorded(list: next);
      case 'reset':
        final factory = Template.presets()
            .firstWhere((t) => t.name == _tpl.name, orElse: Template.racing);
        await _commitRecorded(list: [
          for (var i = 0; i < _list.length; i++)
            i == _tplIdx ? factory : _list[i],
        ]);
      case 'newPage':
        if (_tpl.pages.length >= Template.maxPages) {
          _toast('Page limit reached.');
          return;
        }
        _page = _tpl.pages.length;
        _selIndex = null;
        await _commitRecorded(list: [
          for (var i = 0; i < _list.length; i++)
            i == _tplIdx
                ? _tpl.copyWith(pages: [
                    ..._tpl.pages,
                    TplPage(
                        name: 'Page ${_tpl.pages.length + 1}',
                        elements: const []),
                  ])
                : _list[i],
        ]);
      case 'renamePage':
        final name = await _askText('Page name', _pageObj.name);
        if (name != null && name.trim().isNotEmpty) {
          final pages = [..._tpl.pages];
          pages[_page] = _pageObj.copyWith(name: name.trim());
          await _commitRecorded(list: [
            for (var i = 0; i < _list.length; i++)
              i == _tplIdx ? _tpl.copyWith(pages: pages) : _list[i],
          ]);
        }
      case 'delPage':
        if (_tpl.pages.length <= 1) {
          _toast('Keep at least one page.');
          return;
        }
        final pages = [..._tpl.pages]..removeAt(_page);
        _page = _page.clamp(0, pages.length - 1);
        _selIndex = null;
        await _commitRecorded(list: [
          for (var i = 0; i < _list.length; i++)
            i == _tplIdx ? _tpl.copyWith(pages: pages) : _list[i],
        ]);
      case 'export':
        _exportLayout();
      case 'import':
        _importLayout();
      case 'send':
        phoneSession.send(TemplateMsg(_tpl.toJson()));
        _toast('Sent to the PC (Templates screen).');
    }
  }

  String _uniqueName(String base) {
    var name = base;
    var n = 2;
    while (_list.any((t) => t.name == name)) {
      name = '$base ${n++}';
    }
    return name;
  }

  Future<void> _exportLayout() async {
    final json = _tpl.toJson();
    // Compact single line: easy to paste anywhere.
    final encoder = const JsonEncoder();
    await Clipboard.setData(ClipboardData(text: encoder.convert(json)));
    _toast('Layout JSON copied to the clipboard. '
        'Paste it anywhere to share (Notes, chat...).');
  }

  Future<void> _importLayout() async {
    final ctl = TextEditingController();
    final raw = await showDialog<String>(
      context: context,
      builder: (d) => AlertDialog(
        backgroundColor: kSurface,
        title: const Text('Import layout', style: TextStyle(fontSize: 16)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text(
                'Paste a RingX layout JSON. It is validated before anything '
                'is saved.',
                style: TextStyle(fontSize: 12, color: kMuted)),
            const SizedBox(height: 8),
            TextField(
              controller: ctl,
              maxLines: 5,
              decoration: const InputDecoration(hintText: '{"name": ...}'),
            ),
          ],
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(d), child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.pop(d, ctl.text),
              child: const Text('Import')),
        ],
      ),
    );
    if (raw == null || raw.trim().isEmpty) return;
    final ok = await _importJson(raw.trim());
    if (!mounted) return;
    _toast(ok == null
        ? 'Not a valid RingX layout.'
        : 'Imported "${ok.name}" (${ok.pages.length} pages).');
  }

  /// Validates and installs a pasted layout. Returns the template, or null.
  Future<Template?> _importJson(String raw) async {
    try {
      final v = const JsonDecoder().convert(raw);
      if (v is! Map) return null;
      final t = Template.tryParse(Map<String, dynamic>.from(v));
      if (t == null) return null;
      final name = _uniqueName(t.name);
      final renamed = t.copyWith(name: name);
      final next = [..._list, renamed];
      _tplIdx = next.length - 1;
      _page = 0;
      _selIndex = null;
      await _commitRecorded(list: next);
      return renamed;
    } on FormatException {
      return null;
    }
  }

  Widget _sheetTile(
      BuildContext sheet, String value, IconData icon, String label) {
    return ListTile(
      leading: Icon(icon, color: kAmber, size: 20),
      title: Text(label, style: const TextStyle(fontSize: 14)),
      dense: true,
      onTap: () => Navigator.pop(sheet, value),
    );
  }

  Future<String?> _askText(String title, String initial) {
    final ctl = TextEditingController(text: initial);
    return showDialog<String>(
      context: context,
      builder: (d) => AlertDialog(
        backgroundColor: kSurface,
        title: Text(title, style: const TextStyle(fontSize: 16)),
        content: TextField(controller: ctl, autofocus: true),
        actions: [
          TextButton(onPressed: () => Navigator.pop(d), child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.pop(d, ctl.text),
              child: const Text('OK')),
        ],
      ),
    );
  }

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(msg),
      behavior: SnackBarBehavior.floating,
      duration: const Duration(seconds: 2),
    ));
  }

  // ---- canvas gestures -----------------------------------------------------

  double _snap(double v) =>
      _snapOn ? (v / _gridStep).roundToDouble() * _gridStep : v;

  void _onCanvasTap() => setState(() => _selIndex = null);

  void _beginElementDrag(int index, Offset startGlobal, {(int, int)? corner}) {
    _dragIndex = index;
    _dragBase = _pageObj.elements[index];
    _dragStartLocal = _canvasPoint(startGlobal);
    _dragCorner = corner;
    final base = _dragBase!;
    final canvas = _canvasSize;
    // Rotation pivot: the element center in the fixed canvas frame. Child
    // widgets move and rotate DURING the gesture, so their local frames
    // cannot serve as a stable coordinate space — the canvas can.
    _rotatePivot = Offset(base.x * canvas.width, base.y * canvas.height);
    _lastRotateDeg = _angleFromPivot(_dragStartLocal);
    _rotAccum = 0;
  }

  /// A global pointer position translated into the canvas Stack's frame —
  /// the one coordinate space that never moves during a drag.
  Offset _canvasPoint(Offset global) {
    final ctx = _canvasKey.currentContext;
    if (ctx == null) return Offset.zero;
    final box = ctx.findRenderObject();
    if (box is! RenderBox) return Offset.zero;
    return box.globalToLocal(global);
  }

  /// Pointer angle around the rotation pivot (canvas frame), in degrees
  /// (atan2, 0 = right).
  double _angleFromPivot(Offset canvasPoint) {
    final pivot = _rotatePivot;
    if (pivot == null) return 0;
    final dx = canvasPoint.dx - pivot.dx;
    final dy = canvasPoint.dy - pivot.dy;
    return math.atan2(dy, dx) * 180 / math.pi;
  }

  void _endElementDrag() {
    if (_dragIndex != null) {
      // The element was already mutated live; persist once and record one
      // history point per gesture (not per pointer update).
      unawaited(templatePrefs.saveAll(_list));
      _pushHistory();
    }
    _dragIndex = null;
    _dragBase = null;
    _dragCorner = null;
    _rotatePivot = null;
  }

  /// Move drag: translate the element center by the gesture vector, snapping
  /// when enabled, with h/v center magnet guides.
  void _dragMove(DragUpdateDetails d) {
    final base = _dragBase;
    final i = _dragIndex;
    if (base == null || i == null || base.locked) return;
    final canvas = _canvasSize;
    if (canvas.width <= 0 || canvas.height <= 0) return;
    final total = _canvasPoint(d.globalPosition) - _dragStartLocal;
    var x = base.x + total.dx / canvas.width;
    var y = base.y + total.dy / canvas.height;
    x = x.clamp(0.02, 0.98);
    y = y.clamp(0.02, 0.98);
    if (_snapOn) {
      final sx = _snap(x), sy = _snap(y);
      // Magnet to the canvas center lines.
      if ((sx - 0.5).abs() < 0.015) x = 0.5;
      if ((sy - 0.5).abs() < 0.015) y = 0.5;
      x = x == 0.5 ? x : sx;
      y = y == 0.5 ? y : sy;
    }
    _updateElement(i, base.copyWith(x: x, y: y),
        record: false, persist: false);
  }

  /// Corner-handle drag: resize in the element's local frame so rotation
  /// behaves like a real editor. Each corner knows its own signs, so the
  /// opposite corner stays anchored (top-right drag grows to the right and
  /// UP, bottom-left to the left and DOWN, ...).
  void _dragResize(DragUpdateDetails d) {
    final base = _dragBase;
    final i = _dragIndex;
    if (base == null || i == null || base.locked) return;
    final canvas = _canvasSize;
    final short = canvas.width < canvas.height ? canvas.width : canvas.height;
    if (short <= 0) return;
    final corner = _dragCorner ?? const (1, 1);
    final total = _canvasPoint(d.globalPosition) - _dragStartLocal;
    final rotRad = base.rot * math.pi / 180;
    final cos = math.cos(-rotRad), sin = math.sin(-rotRad);
    // Project the gesture vector into element-local axes.
    final localDx = total.dx * cos - total.dy * sin;
    final localDy = total.dx * sin + total.dy * cos;
    var w = base.w + corner.$1 * localDx / short;
    var h = base.h + corner.$2 * localDy / short;
    if (_snapOn) {
      w = (w / _gridStep).roundToDouble() * _gridStep;
      h = (h / _gridStep).roundToDouble() * _gridStep;
    }
    w = w.clamp(0.04, 1.4);
    h = h.clamp(0.04, 1.4);
    // Keep the opposite corner fixed: the center moves by half the size
    // change along this corner's local axes, rotated back into the canvas.
    final dw = (w - base.w) * short;
    final dh = (h - base.h) * short;
    final shiftLocal = Offset(corner.$1 * dw / 2, corner.$2 * dh / 2);
    final shiftCanvasDx =
        shiftLocal.dx * math.cos(rotRad) - shiftLocal.dy * math.sin(rotRad);
    final shiftCanvasDy =
        shiftLocal.dx * math.sin(rotRad) + shiftLocal.dy * math.cos(rotRad);
    var x = base.x + shiftCanvasDx / canvas.width;
    var y = base.y + shiftCanvasDy / canvas.height;
    x = x.clamp(0.02, 0.98);
    y = y.clamp(0.02, 0.98);
    _updateElement(i, base.copyWith(x: x, y: y, w: w, h: h),
        record: false, persist: false);
  }

  /// Top-handle drag: rotate by the pointer's actual angle around the
  /// element center (angular difference between pointer events), snapping
  /// to 15° steps — a diagonal swipe can no longer cancel itself out.
  void _dragRotate(DragUpdateDetails d) {
    final base = _dragBase;
    final i = _dragIndex;
    if (base == null || i == null || base.locked) return;
    final now = _angleFromPivot(_canvasPoint(d.globalPosition));
    var delta = now - _lastRotateDeg;
    // Shortest angular step (sweeping over ±180° stays continuous).
    if (delta > 180) delta -= 360;
    if (delta < -180) delta += 360;
    _lastRotateDeg = now;
    // Accumulate: base.rot is the drag-start snapshot and never moves
    // during the gesture, so the live angle is start + total pointer turn.
    _rotAccum += delta;
    var deg = base.rot + _rotAccum;
    if (_snapOn) deg = (deg / 15).roundToDouble() * 15;
    while (deg > 180) {
      deg -= 360;
    }
    while (deg < -180) {
      deg += 360;
    }
    _updateElement(i, base.copyWith(rot: deg),
        record: false, persist: false);
  }

  // ---- build ---------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final sel = _selIndex != null && _selIndex! < _pageObj.elements.length
        ? _pageObj.elements[_selIndex!]
        : null;

    return Scaffold(
      backgroundColor: kBg,
      appBar: AppBar(
        backgroundColor: kSurface,
        title: DropdownButton<int>(
          value: _tplIdx,
          underline: const SizedBox.shrink(),
          style: const TextStyle(fontSize: 15, color: Colors.white),
          dropdownColor: kSurface,
          items: [
            for (var i = 0; i < _list.length; i++)
              DropdownMenuItem(value: i, child: Text(_list[i].name)),
          ],
                          onChanged: (i) => setState(() {
            _tplIdx = i!;
            _page = 0;
            _selIndex = null;
            templatePrefs.setActive(_tpl.name);
          }),
        ),
        actions: [
          IconButton(
            icon: Icon(Icons.undo,
                size: 20,
                color: _history.canUndo ? kAmber : kMuted),
            onPressed: _history.canUndo ? _undo : null,
          ),
          IconButton(
            icon: Icon(Icons.redo,
                size: 20,
                color: _history.canRedo ? kAmber : kMuted),
            onPressed: _history.canRedo ? _redo : null,
          ),
          PopupMenuButton<String>(
            icon: const Icon(Icons.more_vert, size: 22),
            onSelected: (v) {
              if (v == 'grid') setState(() => _gridOn = !_gridOn);
              if (v == 'snap') setState(() => _snapOn = !_snapOn);
            },
            itemBuilder: (_) => [
              CheckedPopupMenuItem(
                  value: 'grid',
                  checked: _gridOn,
                  child: const Text('Grid', style: TextStyle(fontSize: 14))),
              CheckedPopupMenuItem(
                  value: 'snap',
                  checked: _snapOn,
                  child:
                      const Text('Snap', style: TextStyle(fontSize: 14))),
            ],
          ),
          IconButton(
              icon: const Icon(Icons.checklist, size: 22),
              onPressed: _templateMenu),
        ],
      ),
      body: Column(
        children: [
          // ---- editing canvas ----
          Expanded(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(10, 8, 10, 0),
              child: LayoutBuilder(
                builder: (context, cons) {
                  final w = cons.maxWidth;
                  final h = cons.maxHeight;
                  _canvasSize = Size(w, h);
                  final short = w < h ? w : h;
                  final els = _pageObj.elements;
                  return GestureDetector(
                    behavior: HitTestBehavior.translucent,
                    onTap: _onCanvasTap,
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(12),
                      child: Container(
                        decoration: BoxDecoration(
                          color: kBg,
                          border: Border.all(color: kLine),
                        ),
                        child: Stack(
                          key: _canvasKey,
                          clipBehavior: Clip.none,
                          children: [
                            if (_gridOn)
                              CustomPaint(
                                painter: _GridPainter(step: _gridStep),
                                size: Size.infinite,
                              ),
                            for (var i = 0; i < els.length; i++)
                              _elementOnCanvas(i, els[i], w, h, short),
                          ],
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
          // ---- page chips ----
          SizedBox(
            height: 40,
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              children: [
                for (var i = 0; i < _tpl.pages.length; i++)
                  Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: ChoiceChip(
                      label: Text(_tpl.pages[i].name,
                          style: const TextStyle(fontSize: 11)),
                      selected: i == _page,
                      onSelected: (_) => setState(() {
                        _page = i;
                        _selIndex = null;
                      }),
                      selectedColor: cs.primary.withValues(alpha: 0.25),
                      visualDensity: VisualDensity.compact,
                    ),
                  ),
              ],
            ),
          ),
          // ---- selection actions ----
          if (sel != null) _SelectionToolbar(element: sel, self: this),
          // ---- property inspector ----
          if (sel != null)
            _PropsSheet(
              element: sel,
              onChange: (e) => _updateElement(_selIndex!, e,
                  record: false, persist: false),
              onChangeEnd: (e) => _updateElement(_selIndex!, e),
              onDelete: () => _deleteElement(_selIndex!),
              onDuplicate: () => _duplicateElement(_selIndex!),
            ),
          // ---- palette ----
          SizedBox(
            height: 44,
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              children: [
                for (final k in ElKind.values)
                  Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: ActionChip(
                      avatar: Icon(
                        switch (k) {
                          ElKind.wheel => Icons.radio_button_checked,
                          ElKind.pedalGas =>
                            Icons.keyboard_double_arrow_up,
                          ElKind.pedalBrake =>
                            Icons.keyboard_double_arrow_down,
                          ElKind.button => Icons.circle_outlined,
                          ElKind.stick => Icons.gamepad_outlined,
                          ElKind.prnd => Icons.view_module_outlined,
                          ElKind.shift => Icons.unfold_more,
                          ElKind.dpad => Icons.gamepad,
                          ElKind.toggle => Icons.toggle_on_outlined,
                          ElKind.rocker => Icons.swap_vert,
                          ElKind.slider => Icons.linear_scale,
                        },
                        size: 15,
                        color: kAmber,
                      ),
                      label: Text(
                        switch (k) {
                          ElKind.pedalGas => 'Gas',
                          ElKind.pedalBrake => 'Brake',
                          ElKind.shift => 'Paddles',
                          ElKind.rocker => 'Rocker',
                          ElKind.slider => 'Fader',
                          _ => k.label.split(' ').first,
                        },
                        style: const TextStyle(fontSize: 11),
                      ),
                      visualDensity: VisualDensity.compact,
                      onPressed: () => _addElement(k),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _elementOnCanvas(int i, TplElement e, double w, double h,
      double short) {
    final bw = e.w * short;
    final bh = e.h * short;
    final selected = _selIndex == i;
    final body = Stack(
      clipBehavior: Clip.none,
      children: [
        Positioned.fill(
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => setState(() => _selIndex = i),
            onPanStart: (d) {
              setState(() => _selIndex = i);
              _beginElementDrag(i, d.globalPosition);
            },
            onPanUpdate: _dragMove,
            onPanEnd: (_) => _endElementDrag(),
            onPanCancel: _endElementDrag,
            child: Opacity(
              opacity: e.hidden ? 0.25 : e.opacity,
              child: Transform.rotate(
                angle: e.rot * math.pi / 180,
                child: ElementPreview(element: e, selected: selected),
              ),
            ),
          ),
        ),
        if (selected) ..._handles(e),
      ],
    );
    return Positioned(
      left: e.x * w - bw / 2,
      top: e.y * h - bh / 2,
      width: bw,
      height: bh,
      child: body,
    );
  }

  List<Widget> _handles(TplElement e) {
    final locked = e.locked;
    const hs = 16.0; // handle size
    Widget handle(Alignment align, _HandleKind kind, IconData icon,
        {(int, int)? corner}) {
      return Align(
        alignment: align,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onPanStart: (d) =>
              _beginElementDrag(_selIndex!, d.globalPosition, corner: corner),
          onPanUpdate: (d) {
            switch (kind) {
              case _HandleKind.resize:
                _dragResize(d);
              case _HandleKind.rotate:
                _dragRotate(d);
              case _HandleKind.move:
                _dragMove(d);
            }
          },
          onPanEnd: (_) => _endElementDrag(),
          onPanCancel: _endElementDrag,
          child: Container(
            width: hs,
            height: hs,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: kSurfaceHi,
              border: Border.all(
                  color: locked ? kMuted : kAmber,
                  width: 2),
            ),
            child: Icon(icon, size: 10, color: locked ? kMuted : kAmber),
          ),
        ),
      );
    }

    return [
      // Selection frame.
      Positioned.fill(
        child: IgnorePointer(
          child: Container(
            decoration: BoxDecoration(
              border: Border.all(
                  color: locked ? kMuted : kAmber, width: 1.5),
            ),
          ),
        ),
      ),
      // Four corner-aware resize handles: each grows toward its own
      // corner, the opposite corner stays anchored.
      handle(Alignment.topLeft, _HandleKind.resize, Icons.open_in_full,
          corner: const (-1, -1)),
      handle(Alignment.topRight, _HandleKind.resize, Icons.open_in_full,
          corner: const (1, -1)),
      handle(Alignment.bottomLeft, _HandleKind.resize, Icons.open_in_full,
          corner: const (-1, 1)),
      handle(Alignment.bottomRight, _HandleKind.resize, Icons.open_in_full,
          corner: const (1, 1)),
      handle(
          Alignment.topCenter, _HandleKind.rotate, Icons.rotate_90_degrees_ccw),
      if (e.locked)
        Positioned(
          top: 2,
          left: 2,
          child: Icon(Icons.lock, size: 12, color: kMuted),
        ),
    ];
  }
}

enum _HandleKind { move, resize, rotate }

class _GridPainter extends CustomPainter {
  _GridPainter({required this.step});

  final double step;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = const Color(0x1623262E)
      ..strokeWidth = 0.5;
    for (var x = size.width * step; x < size.width; x += size.width * step) {
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), paint);
    }
    for (var y = size.height * step; y < size.height; y += size.height * step) {
      canvas.drawLine(Offset(0, y), Offset(size.width, y), paint);
    }
    // Center guides.
    final center = Paint()
      ..color = const Color(0x2EF5A524)
      ..strokeWidth = 0.8;
    canvas.drawLine(Offset(size.width / 2, 0),
        Offset(size.width / 2, size.height), center);
    canvas.drawLine(Offset(0, size.height / 2),
        Offset(size.width, size.height / 2), center);
  }

  @override
  bool shouldRepaint(_GridPainter old) => old.step != step;
}

class _SelectionToolbar extends StatelessWidget {
  const _SelectionToolbar({required this.element, required this.self});

  Widget _btn(IconData icon, String tip, VoidCallback onTap,
      {bool? active}) {
    return Tooltip(
      message: tip,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(8),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
          decoration: BoxDecoration(
            color: active == true
                ? kAmber.withValues(alpha: 0.2)
                : Colors.transparent,
            borderRadius: BorderRadius.circular(8),
          ),
          child:
              Icon(icon, size: 16, color: active == false ? kMuted : kAmber),
        ),
      ),
    );
  }

  final TplElement element;
  final _EditorScreenState self;

  @override
  Widget build(BuildContext context) {
    final i = self._selIndex!;
    final e = element;
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 10),
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
      decoration: BoxDecoration(
        color: kSurface,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: kLine),
      ),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: [
            _btn(Icons.copy, 'Duplicate', () => self._duplicateElement(i)),
            _btn(Icons.delete_outline, 'Delete', () => self._deleteElement(i)),
            _btn(
                e.locked ? Icons.lock : Icons.lock_open,
                e.locked ? 'Unlock' : 'Lock',
                () => self._updateElement(i, e.copyWith(locked: !e.locked)),
                active: e.locked),
            _btn(
                e.hidden ? Icons.visibility_off : Icons.visibility,
                e.hidden ? 'Show' : 'Hide',
                () => self._updateElement(i, e.copyWith(hidden: !e.hidden)),
                active: e.hidden),
            _btn(Icons.flip_to_front, 'Bring forward',
                () => self._reorderElement(i, 1)),
            _btn(Icons.flip_to_back, 'Send backward',
                () => self._reorderElement(i, -1)),
            const SizedBox(width: 1, height: 22, child: ColoredBox(color: kLine)),
            _btn(Icons.align_horizontal_left, 'Align left',
                () => self._alignSelected('left')),
            _btn(Icons.align_horizontal_center, 'Align center H',
                () => self._alignSelected('centerH')),
            _btn(Icons.align_horizontal_right, 'Align right',
                () => self._alignSelected('right')),
            _btn(Icons.align_vertical_top, 'Align top',
                () => self._alignSelected('top')),
            _btn(Icons.align_vertical_center, 'Align middle',
                () => self._alignSelected('centerV')),
            _btn(Icons.align_vertical_bottom, 'Align bottom',
                () => self._alignSelected('bottom')),
            _btn(Icons.restart_alt, 'Reset element',
                () => self._resetElement(i)),
          ],
        ),
      ),
    );
  }
}

class _PropsSheet extends StatefulWidget {
  const _PropsSheet({
    required this.element,
    required this.onChange,
    required this.onChangeEnd,
    required this.onDelete,
    required this.onDuplicate,
  });

  final TplElement element;
  final ValueChanged<TplElement> onChange;
  final ValueChanged<TplElement> onChangeEnd;
  final VoidCallback onDelete;
  final VoidCallback onDuplicate;

  @override
  State<_PropsSheet> createState() => _PropsSheetState();
}

class _PropsSheetState extends State<_PropsSheet> {
  /// Persistent text controllers: recreating them on every build reset the
  /// cursor to the end mid-word, making mid-text edits nearly impossible.
  late final TextEditingController _labelCtl;
  late final TextEditingController _buttonCtl;

  /// Focus nodes so didUpdateWidget can tell "the user is typing here" from
  /// "the selection moved to another element" (a controller alone has no
  /// focus state to ask).
  final _labelFocus = FocusNode();
  final _buttonFocus = FocusNode();

  @override
  void initState() {
    super.initState();
    _labelCtl = TextEditingController(text: widget.element.label);
    _buttonCtl =
        TextEditingController(text: widget.element.button.toString());
  }

  @override
  void didUpdateWidget(_PropsSheet old) {
    super.didUpdateWidget(old);
    // Another element got selected (or this one changed elsewhere): sync
    // the fields — but never while the user is typing in them.
    if (!_labelFocus.hasFocus && widget.element.label != _labelCtl.text) {
      _labelCtl.text = widget.element.label;
    }
    if (!_buttonFocus.hasFocus &&
        widget.element.button.toString() != _buttonCtl.text) {
      _buttonCtl.text = widget.element.button.toString();
    }
  }

  @override
  void dispose() {
    _labelCtl.dispose();
    _buttonCtl.dispose();
    _labelFocus.dispose();
    _buttonFocus.dispose();
    super.dispose();
  }

  void _labelChanged(String v) {
    widget.onChange(widget.element.copyWith(label: v));
  }

  void _labelDone(String v) {
    widget.onChangeEnd(widget.element.copyWith(label: v));
  }

  void _buttonChanged(String v) {
    final b = int.tryParse(v);
    if (b != null) {
      widget.onChange(widget.element.copyWith(button: b.clamp(1, 128)));
    }
  }

  void _buttonDone(String v) {
    final b = int.tryParse(v) ?? widget.element.button;
    _buttonCtl.text = b.clamp(1, 128).toString();
    widget
        .onChangeEnd(widget.element.copyWith(button: b.clamp(1, 128)));
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final e = widget.element;
    return Container(
      margin: const EdgeInsets.fromLTRB(10, 4, 10, 4),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: BoxDecoration(
        color: kSurface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: cs.primary.withValues(alpha: 0.4)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Icon(Icons.tune, size: 14, color: cs.primary),
              const SizedBox(width: 6),
              Expanded(
                child: Text('${e.kind.label} · button ${e.button}',
                    style: const TextStyle(
                        fontSize: 11.5, fontWeight: FontWeight.w700)),
              ),
              IconButton(
                icon: const Icon(Icons.copy, size: 15),
                visualDensity: VisualDensity.compact,
                onPressed: widget.onDuplicate,
                tooltip: 'Duplicate',
              ),
              IconButton(
                icon: const Icon(Icons.delete_outline, size: 16),
                visualDensity: VisualDensity.compact,
                onPressed: widget.onDelete,
                tooltip: 'Delete',
              ),
            ],
          ),
          Row(
            children: [
              _num('X', e.x, 0.02, 0.98,
                  (v) => widget.onChange(e.copyWith(x: v)),
                  (v) => widget.onChangeEnd(e.copyWith(x: v))),
              const SizedBox(width: 8),
              _num('Y', e.y, 0.02, 0.98,
                  (v) => widget.onChange(e.copyWith(y: v)),
                  (v) => widget.onChangeEnd(e.copyWith(y: v))),
              const SizedBox(width: 8),
              _num('Rot', e.rot, -180, 180,
                  (v) => widget.onChange(e.copyWith(rot: v)),
                  (v) => widget.onChangeEnd(e.copyWith(rot: v))),
            ],
          ),
          const SizedBox(height: 2),
          Row(
            children: [
              _num('W', e.w, 0.04, 1.4,
                  (v) => widget.onChange(e.copyWith(w: v)),
                  (v) => widget.onChangeEnd(e.copyWith(w: v))),
              const SizedBox(width: 8),
              _num('H', e.h, 0.04, 1.4,
                  (v) => widget.onChange(e.copyWith(h: v)),
                  (v) => widget.onChangeEnd(e.copyWith(h: v))),
              const SizedBox(width: 8),
              Expanded(
                child: Row(
                  children: [
                    const SizedBox(
                        width: 30,
                        child: Text('Opacity',
                            style: TextStyle(fontSize: 9, color: kMuted))),
                    Expanded(
                      child: SliderTheme(
                        data: SliderThemeData(
                            trackHeight: 3,
                            thumbShape:
                                const RoundSliderThumbShape(enabledThumbRadius: 7)),
                        child: Slider(
                          min: 0.15,
                          max: 1.0,
                          value: e.opacity,
                          activeColor: cs.primary,
                          onChanged: (v) =>
                              widget.onChange(e.copyWith(opacity: v)),
                          onChangeEnd: (v) =>
                              widget.onChangeEnd(e.copyWith(opacity: v)),
                        ),
                      ),
                    ),
                    SizedBox(
                      width: 30,
                      child: Text('${(e.opacity * 100).round()}%',
                          textAlign: TextAlign.end,
                          style: const TextStyle(fontSize: 9)),
                    ),
                  ],
                ),
              ),
            ],
          ),
          Row(
            children: [
              const SizedBox(
                  width: 44,
                  child: Text('Label', style: TextStyle(fontSize: 11))),
              Expanded(
                child: TextField(
                  controller: _labelCtl,
                  focusNode: _labelFocus,
                  decoration: const InputDecoration(
                      isDense: true,
                      counterText: '',
                      hintText: 'HORN, A, SIG L…'),
                  maxLength: 12,
                  style: const TextStyle(fontSize: 12),
                  onChanged: _labelChanged,
                  onSubmitted: _labelDone,
                ),
              ),
              const SizedBox(width: 10),
              const SizedBox(
                  width: 52,
                  child: Text('Button', style: TextStyle(fontSize: 11))),
              SizedBox(
                width: 56,
                child: TextField(
                  controller: _buttonCtl,
                  focusNode: _buttonFocus,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(isDense: true),
                  style: const TextStyle(fontSize: 12),
                  onChanged: _buttonChanged,
                  onSubmitted: _buttonDone,
                ),
              ),
            ],
          ),
          if (e.kind == ElKind.stick)
            Row(
              children: [
                const Text('Stick side', style: TextStyle(fontSize: 11)),
                const SizedBox(width: 10),
                ChoiceChip(
                  label: const Text('Left', style: TextStyle(fontSize: 11)),
                  selected: e.stickMap == 'left',
                  visualDensity: VisualDensity.compact,
                  onSelected: (_) =>
                      widget.onChangeEnd(e.copyWith(stickMap: 'left')),
                ),
                const SizedBox(width: 6),
                ChoiceChip(
                  label: const Text('Right', style: TextStyle(fontSize: 11)),
                  selected: e.stickMap == 'right',
                  visualDensity: VisualDensity.compact,
                  onSelected: (_) =>
                      widget.onChangeEnd(e.copyWith(stickMap: 'right')),
                ),
              ],
            ),
          if (e.kind == ElKind.slider)
            Wrap(
              spacing: 6,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                const Text('Fader drives',
                    style: TextStyle(fontSize: 11)),
                for (final (value, label) in const [
                  ('throttle', 'Throttle'),
                  ('brake', 'Brake'),
                  ('ax1', 'Ax 1'),
                  ('ax2', 'Ax 2'),
                  ('ax3', 'Ax 3'),
                  ('ax4', 'Ax 4'),
                ])
                  ChoiceChip(
                    label: Text(label, style: const TextStyle(fontSize: 11)),
                    selected: e.axis == value,
                    visualDensity: VisualDensity.compact,
                    onSelected: (_) =>
                        widget.onChangeEnd(e.copyWith(axis: value)),
                  ),
              ],
            ),
          _SkinPicker(
            element: e,
            onPick: (skin) =>
                widget.onChangeEnd(e.copyWith(skin: skin)),
          ),
        ],
      ),
    );
  }

  /// Compact number stepper: - / value / +.
  Widget _num(String label, double value, double min, double max,
      ValueChanged<double> onChanged, ValueChanged<double> onChangeEnd) {
    final step = (max - min) / 50;
    return Expanded(
      child: Row(
        children: [
          SizedBox(
              width: 26,
              child: Text(label, style: const TextStyle(fontSize: 10))),
          InkWell(
            onTap: () {
              final v = (value - step).clamp(min, max);
              onChanged(v);
              onChangeEnd(v);
            },
            child: const Icon(Icons.remove, size: 15, color: kMuted),
          ),
          Expanded(
            child: Text(
              _fmt(value),
              textAlign: TextAlign.center,
              style: const TextStyle(
                  fontSize: 10.5, fontWeight: FontWeight.w600),
            ),
          ),
          InkWell(
            onTap: () {
              final v = (value + step).clamp(min, max);
              onChanged(v);
              onChangeEnd(v);
            },
            child: const Icon(Icons.add, size: 15, color: kMuted),
          ),
        ],
      ),
    );
  }

  static String _fmt(double v) {
    if (v.abs() >= 100) return v.round().toString();
    return v.toStringAsFixed(2);
  }
}

/// Per-element skin picker: Auto (the label+button hash) or any of the
/// kind's registered skins. The choice is stored on the element and
/// survives saves and template sync.
class _SkinPicker extends StatelessWidget {
  const _SkinPicker({required this.element, required this.onPick});

  final TplElement element;
  final ValueChanged<String> onPick;

  @override
  Widget build(BuildContext context) {
    final skins = ElementSkins.skinsFor(element.kind);
    if (skins.isEmpty) return const SizedBox.shrink();
    return Wrap(
      spacing: 6,
      runSpacing: 4,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        const Text('Skin', style: TextStyle(fontSize: 11)),
        ChoiceChip(
          label: const Text('Auto', style: TextStyle(fontSize: 11)),
          selected: element.skin.isEmpty,
          visualDensity: VisualDensity.compact,
          onSelected: (_) => onPick(''),
        ),
        for (var i = 0; i < skins.length; i++)
          ChoiceChip(
            label: Text('${i + 1}', style: const TextStyle(fontSize: 11)),
            selected: element.skin == skins[i],
            visualDensity: VisualDensity.compact,
            onSelected: (_) => onPick(skins[i]),
          ),
      ],
    );
  }
}
