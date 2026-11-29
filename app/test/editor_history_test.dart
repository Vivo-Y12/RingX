import 'package:flutter_test/flutter_test.dart';
import 'package:ringx/core/templates.dart';
import 'package:ringx/phone/editor_history.dart';

void main() {
  Template tpl(List<TplElement> elements,
          {String name = 'T', List<String>? pageNames}) =>
      Template(name: name, pages: [
        for (var i = 0; i < (pageNames?.length ?? 1); i++)
          TplPage(
              name: pageNames == null ? 'Page 1' : pageNames[i],
              elements: i == 0 ? elements : const []),
      ]);

  EditorState state(List<TplElement> els, {int? sel}) => EditorState(
      templates: [tpl(els)], tplIndex: 0, page: 0, selectedIndex: sel);

  group('EditorHistory basics', () {
    test('push / undo / redo', () {
      final h = EditorHistory();
      expect(h.canUndo, isFalse);
      h.push(state(const [TplElement(kind: ElKind.button, x: 0.5, y: 0.5)]));
      expect(h.canUndo, isFalse); // first state, nothing to undo to
      h.push(state(const [
        TplElement(kind: ElKind.button, x: 0.6, y: 0.5),
      ]));
      expect(h.canUndo, isTrue);
      final undone = h.undo()!;
      expect(undone.templates.first.pages.first.elements.first.x, 0.5);
      expect(h.canRedo, isTrue);
      final redone = h.redo()!;
      expect(redone.templates.first.pages.first.elements.first.x, 0.6);
      expect(h.canRedo, isFalse);
    });

    test('push after undo discards the redo branch', () {
      final h = EditorHistory();
      h.push(state(const [TplElement(kind: ElKind.button, x: 0.5, y: 0.5)]));
      h.push(state(const [TplElement(kind: ElKind.button, x: 0.6, y: 0.5)]));
      h.undo();
      h.push(state(const [TplElement(kind: ElKind.button, x: 0.7, y: 0.5)]));
      expect(h.canRedo, isFalse);
      expect(h.current!.templates.first.pages.first.elements.first.x, 0.7);
    });

    test('identical consecutive states are not recorded twice', () {
      final h = EditorHistory();
      final s = state(const [TplElement(kind: ElKind.button, x: 0.5, y: 0.5)]);
      h.push(s);
      h.push(state(const [TplElement(kind: ElKind.button, x: 0.5, y: 0.5)]));
      // Only one entry: undo from the same state is impossible.
      expect(h.canUndo, isFalse);
    });

    test('history is capped', () {
      final h = EditorHistory(limit: 5);
      for (var i = 0; i < 20; i++) {
        h.push(state(
            [TplElement(kind: ElKind.button, x: 0.01 * i, y: 0.5)]));
      }
      var undos = 0;
      while (h.undo() != null) {
        undos++;
      }
      expect(undos, 4); // 5 entries -> 4 undo steps
    });

    test('selection is part of the state', () {
      final h = EditorHistory();
      h.push(state(const [TplElement(kind: ElKind.button, x: 0.5, y: 0.5)],
          sel: 0));
      h.push(state(const [TplElement(kind: ElKind.button, x: 0.5, y: 0.5)],
          sel: null));
      expect(h.undo()!.selectedIndex, 0);
      expect(h.redo()!.selectedIndex, isNull);
    });

    test('all element fields participate in equality', () {
      final base = TplElement(kind: ElKind.wheel, x: 0.3, y: 0.5);
      final variants = [
        base.copyWith(w: 0.4),
        base.copyWith(h: 0.4),
        base.copyWith(rot: 15),
        base.copyWith(opacity: 0.8),
        base.copyWith(locked: true),
        base.copyWith(hidden: true),
        base.copyWith(label: 'W'),
        base.copyWith(button: 7),
        base.copyWith(stickMap: 'right'),
        base.copyWith(axis: 'brake'),
      ];
      for (final v in variants) {
        final h = EditorHistory();
        h.push(state([base]));
        h.push(state([v]));
        expect(h.canUndo, isTrue,
            reason: 'variant ${v.toJson()} must differ from base');
      }
    });
  });
}
