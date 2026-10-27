import 'dart:io';

import 'package:gantry_platform_upper/gantry_platform_upper.dart';
import 'package:test/test.dart';

const _project = 'ohlhof_software_gantry_web';

const _vitePatterns = ['command not found', 'npm ERR! code E', 'EACCES'];

String _fixture(String name) => File('test/fixtures/gates/$name').readAsStringSync();

void main() {
  group('vitest', () {
    test('vitest_failed.txt: one test_failure signature, red not env', () {
      final text = _fixture('vitest_failed.txt');
      final parsed = GateOutputParser.parse(text, exitCode: 1, project: _project);
      expect(parsed.unparsed, isFalse);
      final failures = parsed.signatures
          .where((s) => s.tool == 'test' && s.code == 'test_failure' && s.file.endsWith('src/zz_probe.test.ts'))
          .toList();
      expect(failures, hasLength(1), reason: parsed.signatures.join('\n'));
      final sig = failures.single;
      expect(sig.message, 'probe fails');
      final relFile = sig.file.substring('$_project/'.length);
      expect('$relFile > ${sig.message}', 'src/zz_probe.test.ts > probe fails');
      expect(parsed.signatures.where((s) => s.code == 'unparsed_failures'), isEmpty);
      expect(GateOutputParser.hasTestRunnerMarkers(text), isTrue);
      expect(GateOutputParser.vitestFailedTests(text), 1);
      expect(
        envReasonOf(
          status: RunnerStatus.failed,
          exitCode: 1,
          output: text,
          unparsed: false,
          envPatterns: _vitePatterns,
        ),
        isNull,
      );
      expect(
        envReasonOf(
          status: RunnerStatus.failed,
          exitCode: 1,
          output: '$text\nEACCES',
          unparsed: false,
          envPatterns: _vitePatterns,
        ),
        isNull,
      );
    });

    test('vitest_passed.txt: no signatures, summary recognised', () {
      final text = _fixture('vitest_passed.txt');
      final parsed = GateOutputParser.parse(text, exitCode: 0, project: _project);
      expect(parsed.signatures, isEmpty);
      expect(parsed.unparsed, isFalse);
      expect(GateOutputParser.hasVitestSummary(text), isTrue);
    });

    test('summary count without FAIL lines gives an unparsed_failures signature', () {
      final parsed = GateOutputParser.parse('      Tests  2 failed | 3 passed (5)\n', exitCode: 1, project: _project);
      expect(parsed.unparsed, isFalse);
      expect(parsed.signatures.map((s) => s.code), contains('unparsed_failures'));
    });
  });

  test('tsc_failed.txt: TS2322 signature', () {
    final parsed = GateOutputParser.parse(_fixture('tsc_failed.txt'), exitCode: 2, project: _project);
    expect(parsed.unparsed, isFalse);
    final tsc = parsed.signatures.where(
      (s) => s.tool == 'tsc' && s.code == 'TS2322' && s.file == '$_project/src/zz_probe.ts',
    );
    expect(tsc, isNotEmpty, reason: parsed.signatures.join('\n'));
  });

  test('dart output: markers via the dart rule, no vitest count', () {
    const output = '00:01 +3 -1: Some tests failed.\n';
    expect(GateOutputParser.hasTestRunnerMarkers(output), isTrue);
    expect(GateOutputParser.vitestFailedTests(output), isNull);
  });
}
