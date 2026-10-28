import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ohlhof_software_gantry/src/build_info.dart';
import 'package:ohlhof_software_gantry/src/cli/cli.dart';
import 'package:test/test.dart';

class _Capture {
  _Capture() {
    _done = _controller.stream.forEach(_bytes.addAll);
  }

  final StreamController<List<int>> _controller = StreamController<List<int>>();
  final List<int> _bytes = <int>[];
  late final Future<void> _done;
  late final IOSink sink = IOSink(_controller.sink);

  Future<String> text() async {
    await sink.close();
    await _done;
    return utf8.decode(_bytes);
  }
}

void main() {
  test('--version exits 0 and prints the dev fallbacks', () async {
    final out = _Capture();
    final err = _Capture();
    final code = await runCli(['--version'], out: out.sink, err: err.sink);
    final text = await out.text();
    await err.text();
    expect(code, 0);
    expect(text, contains('version: dev'));
    expect(text, contains('commit: unknown'));
    expect(text, contains('buildTime: unstamped'));
    final lines = text.split('\n').where((l) => l.trim().isNotEmpty).toList();
    expect(lines, hasLength(3));
  });

  test('current build info json has the three non-empty keys and is unstamped', () {
    final json = BuildInfo.current.toJson();
    expect(json.keys.toSet(), {'version', 'commit', 'buildTime'});
    for (final v in json.values) {
      expect('$v', isNotEmpty);
    }
    expect(BuildInfo.current.isStamped, isFalse);
  });

  test('resolve trims and falls back on blank values', () {
    final info = BuildInfo.resolve(version: '  ', commit: '', buildTime: ' 2026-01-01T00:00:00Z ');
    expect(info.version, kBuildInfoDevVersion);
    expect(info.commit, kBuildInfoDevCommit);
    expect(info.buildTime, '2026-01-01T00:00:00Z');
    expect(info.isStamped, isFalse);
    expect(BuildInfo.resolve(version: '1.2.3', commit: 'abc1234', buildTime: 'x').isStamped, isTrue);
  });

  test('the usage text mentions --version', () async {
    final out = _Capture();
    final err = _Capture();
    final runner = GantryCommandRunner(out: out.sink, err: err.sink);
    expect(runner.usage, contains('--version'));
    await out.text();
    await err.text();
  });
}
