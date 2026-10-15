import 'package:ohlhof_software_gantry/gantry.dart';
import 'package:test/test.dart';

void main() {
  group('ManualTasks.dedupe', () {
    test('compares trimmed text case-insensitively and merges sources', () {
      final tasks = ManualTasks.dedupe([
        ManualTask(kind: 'other', text: ' Set FOO ', sources: [1]),
        ManualTask(kind: 'other', text: 'set foo', sources: [2]),
      ]);
      expect(tasks, hasLength(1));
      expect(tasks.single.sources, [1, 2]);
      expect(tasks.single.text.trim().toLowerCase(), 'set foo');
    });

    test('drops none, n/a and - placeholders', () {
      final tasks = ManualTasks.dedupe([
        ManualTask(kind: 'other', text: 'none', sources: [1]),
        ManualTask(kind: 'other', text: 'N/A', sources: [1]),
        ManualTask(kind: 'env', target: 'X', text: '-', sources: [1]),
        ManualTask(kind: 'other', text: ' None ', sources: [1]),
        ManualTask(kind: 'other', text: 'Set FOO', sources: [1]),
      ]);
      expect(tasks, hasLength(1));
      expect(tasks.single.text, 'Set FOO');
    });

    test('drops placeholders coming from model output', () {
      final tasks = ManualTasks.dedupe(ManualTasks.parseModelTasks(['none', 'N/A', '-', 'Set FOO'], wp: 3));
      expect(tasks, hasLength(1));
      expect(tasks.single.text, 'Set FOO');
      expect(tasks.single.sources, contains(3));
    });

    test('keeps equal texts on different targets apart', () {
      final tasks = ManualTasks.dedupe([
        ManualTask(kind: 'env', target: 'FOO', text: 'Set it', sources: [1]),
        ManualTask(kind: 'env', target: 'BAR', text: 'Set it', sources: [2]),
      ]);
      expect(tasks, hasLength(2));
    });

    test('isPlaceholderText recognizes the placeholders only', () {
      expect(ManualTask.isPlaceholderText(' n/a '), isTrue);
      expect(ManualTask.isPlaceholderText('NONE'), isTrue);
      expect(ManualTask.isPlaceholderText('-'), isTrue);
      expect(ManualTask.isPlaceholderText('none needed'), isFalse);
    });
  });
}
