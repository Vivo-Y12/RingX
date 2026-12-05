/// Editor undo/redo: a bounded snapshot history over immutable editor state.
///
/// The editor works on `EditorState` snapshots (the full template list plus
/// which template/page/element is selected). Every committed mutation pushes
/// one snapshot; drags push once at gesture end. Pure logic — unit tested in
/// test/editor_history_test.dart.
library;

import '../core/templates.dart';

/// Everything the editor screen needs to restore a moment.
class EditorState {
  const EditorState({
    required this.templates,
    required this.tplIndex,
    required this.page,
    this.selectedIndex,
  });

  final List<Template> templates;
  final int tplIndex;
  final int page;
  final int? selectedIndex;
}

/// Snapshot history with undo/redo. Holds at most [limit] entries; the
/// current state is always `_states[_cursor]`.
class EditorHistory {
  EditorHistory({this.limit = 80})
      : _states = <EditorState>[],
        _cursor = -1;

  final int limit;

  final List<EditorState> _states;
  int _cursor;

  bool get canUndo => _cursor > 0;
  bool get canRedo => _cursor >= 0 && _cursor < _states.length - 1;

  /// Current state (null before the first push).
  EditorState? get current => _cursor >= 0 ? _states[_cursor] : null;

  /// Records [state] as the newest point. Anything after the cursor (redo
  /// branch) is discarded, like every standard editor.
  void push(EditorState state) {
    if (_cursor >= 0 && _same(_states[_cursor], state)) return;
    _states.removeRange(_cursor + 1, _states.length);
    _states.add(state);
    if (_states.length > limit) {
      _states.removeRange(0, _states.length - limit);
    }
    _cursor = _states.length - 1;
  }

  /// Steps back one point; returns it, or null at the start.
  EditorState? undo() {
    if (!canUndo) return null;
    return _states[--_cursor];
  }

  /// Steps forward one point; returns it, or null at the end.
  EditorState? redo() {
    if (!canRedo) return null;
    return _states[++_cursor];
  }

  /// True when both snapshots describe the same layout (list equality via
  /// JSON-identical template data).
  bool _same(EditorState a, EditorState b) {
    if (a.tplIndex != b.tplIndex || a.page != b.page) return false;
    if (a.selectedIndex != b.selectedIndex) return false;
    if (a.templates.length != b.templates.length) return false;
    for (var i = 0; i < a.templates.length; i++) {
      if (!_tplEq(a.templates[i], b.templates[i])) return false;
    }
    return true;
  }

  static bool _tplEq(Template a, Template b) {
    if (a.name != b.name) return false;
    if (a.pages.length != b.pages.length) return false;
    for (var i = 0; i < a.pages.length; i++) {
      final pa = a.pages[i], pb = b.pages[i];
      if (pa.name != pb.name || pa.elements.length != pb.elements.length) {
        return false;
      }
      for (var j = 0; j < pa.elements.length; j++) {
        if (!_elEq(pa.elements[j], pb.elements[j])) return false;
      }
    }
    return true;
  }

  static bool _elEq(TplElement a, TplElement b) =>
      a.kind == b.kind &&
      a.x == b.x &&
      a.y == b.y &&
      a.w == b.w &&
      a.h == b.h &&
      a.rot == b.rot &&
      a.opacity == b.opacity &&
      a.locked == b.locked &&
      a.hidden == b.hidden &&
      a.label == b.label &&
      a.button == b.button &&
      a.stickMap == b.stickMap &&
      a.axis == b.axis &&
      a.skin == b.skin;
}
