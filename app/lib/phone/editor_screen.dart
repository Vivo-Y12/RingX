/// Visual layout editor: a real editing canvas.
///
/// Canvas: tap to select, drag to move (with grid snap + center guides),
/// corner handles to resize, top handle to rotate. Toolbar: undo/redo,
/// grid/snap toggles, page management, template menu, add-element palette.
/// Property inspector: position, size, rotation, opacity, label, binding
/// and per-kind behavior. All mutations flow through [EditorHistory] so
/// undo/redo cover every change.
library;

import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/phone_proto.dart';
import '../core/templates.dart';
import 'design.dart';
import 'editor_history.dart';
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

  // ---- persistence ---------------------------------------------------------

  Future<void> _commit({List<Template>? list}) async {
    final next = list ?? _list;
    _list = next;
    await templatePrefs.saveAll(next);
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

  void _mutatePage(TplPage page, {bool record = true}) {
    final pages = [..._tpl.pages];
    pages[_page] = page;
    final next = [
      for (var i = 0; i < _list.length; i++)
        i == _tplIdx ? _tpl.copyWith(pages: pages) : _list[i],
    ];
    record ? _commitRecorded(list: next) : _commit(list: next);
  }

  void _updateElement(int i, TplElement e, {bool record = true}) {
    final els = [..._pageObj.elements];
    els[i] = e;
    _mutatePage(_pageObj.copyWith(elements: els), record: record);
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
      builder: (sheet) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Padding(padding: EdgeInsets.all(8)),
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
    );
    if (!mounted) return;
    switch (action) {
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

  void _beginElementDrag(int index, Offset startLocal) {
    _dragIndex = index;
    _dragBase = _pageObj.elements[index];
    _dragStartLocal = startLocal;
  }

  void _endElementDrag() {
    if (_dragIndex != null) {
      // The element was already mutated live; record one history point.
      _pushHistory();
    }
    _dragIndex = null;
    _dragBase = null;
  }

  /// Move drag: translate the element center by the gesture vector, snapping
  /// when enabled, with h/v center magnet guides.
  void _dragMove(DragUpdateDetails d) {
    final base = _dragBase;
    final i = _dragIndex;
    if (base == null || i == null || base.locked) return;
    final canvas = _canvasSize;
    if (canvas.width <= 0 || canvas.height <= 0) return;
    final total = d.localPosition - _dragStartLocal;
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
    _updateElement(i, base.copyWith(x: x, y: y), record: false);
  }

  /// Corner-handle drag: resize in the element's local frame so rotation
  /// behaves like a real editor (the opposite corner stays anchored).
  void _dragResize(DragUpdateDetails d) {
    final base = _dragBase;
    final i = _dragIndex;
    if (base == null || i == null || base.locked) return;
    final canvas = _canvasSize;
    final short = canvas.width < canvas.height ? canvas.width : canvas.height;
    if (short <= 0) return;
    final total = d.localPosition - _dragStartLocal;
    final rotRad = base.rot * math.pi / 180;
    final cos = math.cos(-rotRad), sin = math.sin(-rotRad);
    // Project the gesture vector into element-local axes.
    final localDx = total.dx * cos - total.dy * sin;
    final localDy = total.dx * sin + total.dy * cos;
    // +x grows width, +y grows height (bottom-right corner semantics).
    var w = base.w + localDx / short;
    var h = base.h + localDy / short;
    if (_snapOn) {
      w = (w / _gridStep).roundToDouble() * _gridStep;
      h = (h / _gridStep).roundToDouble() * _gridStep;
    }
    _updateElement(i,
        base.copyWith(w: w.clamp(0.04, 1.4), h: h.clamp(0.04, 1.4)),
        record: false);
  }

  /// Top-handle drag: rotate around the center, snapping to 15° steps.
  void _dragRotate(DragUpdateDetails d) {
    final base = _dragBase;
    final i = _dragIndex;
    if (base == null || i == null || base.locked) return;
    // Rotate by the gesture's dominant travel so any swipe direction feels
    // natural; snapping keeps the common angles exact.
    final total = d.localPosition - _dragStartLocal;
    var deg = base.rot + (total.dx + total.dy) * 0.5;
    if (_snapOn) deg = (deg / 15).roundToDouble() * 15;
    while (deg > 180) {
      deg -= 360;
    }
    while (deg < -180) {
      deg += 360;
    }
    _updateElement(i, base.copyWith(rot: deg), record: false);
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
              onChange: (e) =>
                  _updateElement(_selIndex!, e, record: false),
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
              _beginElementDrag(i, d.localPosition);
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
    Widget handle(Alignment align, _HandleKind kind, IconData icon) {
      return Align(
        alignment: align,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onPanStart: (d) =>
              _beginElementDrag(_selIndex!, d.localPosition),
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
      handle(Alignment.topRight, _HandleKind.resize, Icons.open_in_full),
      handle(Alignment.bottomLeft, _HandleKind.resize, Icons.open_in_full),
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

class _PropsSheet extends StatelessWidget {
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
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final e = element;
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
                onPressed: onDuplicate,
                tooltip: 'Duplicate',
              ),
              IconButton(
                icon: const Icon(Icons.delete_outline, size: 16),
                visualDensity: VisualDensity.compact,
                onPressed: onDelete,
                tooltip: 'Delete',
              ),
            ],
          ),
          Row(
            children: [
              _num('X', e.x, 0.02, 0.98,
                  (v) => onChange(e.copyWith(x: v)),
                  (v) => onChangeEnd(e.copyWith(x: v))),
              const SizedBox(width: 8),
              _num('Y', e.y, 0.02, 0.98,
                  (v) => onChange(e.copyWith(y: v)),
                  (v) => onChangeEnd(e.copyWith(y: v))),
              const SizedBox(width: 8),
              _num('Rot', e.rot, -180, 180,
                  (v) => onChange(e.copyWith(rot: v)),
                  (v) => onChangeEnd(e.copyWith(rot: v))),
            ],
          ),
          const SizedBox(height: 2),
          Row(
            children: [
              _num('W', e.w, 0.04, 1.4,
                  (v) => onChange(e.copyWith(w: v)),
                  (v) => onChangeEnd(e.copyWith(w: v))),
              const SizedBox(width: 8),
              _num('H', e.h, 0.04, 1.4,
                  (v) => onChange(e.copyWith(h: v)),
                  (v) => onChangeEnd(e.copyWith(h: v))),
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
                          onChanged: (v) => onChange(e.copyWith(opacity: v)),
                          onChangeEnd: (v) =>
                              onChangeEnd(e.copyWith(opacity: v)),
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
                  controller: TextEditingController(text: e.label)
                    ..selection =
                        TextSelection.collapsed(offset: e.label.length),
                  decoration: const InputDecoration(
                      isDense: true,
                      counterText: '',
                      hintText: 'HORN, A, SIG L…'),
                  maxLength: 12,
                  style: const TextStyle(fontSize: 12),
                  onChanged: (v) => onChange(e.copyWith(label: v)),
                  onSubmitted: (v) => onChangeEnd(e.copyWith(label: v)),
                ),
              ),
              const SizedBox(width: 10),
              const SizedBox(
                  width: 52,
                  child: Text('Button', style: TextStyle(fontSize: 11))),
              SizedBox(
                width: 56,
                child: TextField(
                  controller:
                      TextEditingController(text: e.button.toString()),
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(isDense: true),
                  style: const TextStyle(fontSize: 12),
                  onChanged: (v) {
                    final b = int.tryParse(v);
                    if (b != null) {
                      onChange(e.copyWith(button: b.clamp(1, 125)));
                    }
                  },
                  onSubmitted: (v) {
                    final b = int.tryParse(v) ?? e.button;
                    onChangeEnd(e.copyWith(button: b.clamp(1, 125)));
                  },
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
                  onSelected: (_) => onChangeEnd(e.copyWith(stickMap: 'left')),
                ),
                const SizedBox(width: 6),
                ChoiceChip(
                  label: const Text('Right', style: TextStyle(fontSize: 11)),
                  selected: e.stickMap == 'right',
                  visualDensity: VisualDensity.compact,
                  onSelected: (_) =>
                      onChangeEnd(e.copyWith(stickMap: 'right')),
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
                        onChangeEnd(e.copyWith(axis: value)),
                  ),
              ],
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
