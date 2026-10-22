@TestOn('mac-os || linux')
library;

import 'dart:io';

import 'package:ohlhof_software_gantry/src/room/path_roots.dart';
import 'package:ohlhof_software_gantry/src/room/room_command_runner.dart';
import 'package:ohlhof_software_gantry/src/room/room_redactor.dart';
import 'package:test/test.dart';

Matcher _ambiguous() => throwsA(
  isA<RoomToolDenied>().having((e) => e.reason, 'reason', contains('location is ambiguous')),
);

void main() {
  late Directory tmp;
  late Directory outside;
  late String root;
  late PathRoots roots;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('gantry_room_cmd_');
    outside = Directory.systemTemp.createTempSync('gantry_room_cmd_out_');
    root = tmp.resolveSymbolicLinksSync();
    roots = PathRoots([root]);
  });

  tearDown(() {
    tmp.deleteSync(recursive: true);
    outside.deleteSync(recursive: true);
  });

  test('the default deny patterns mark dangerous commands', () {
    final runner = RoomCommandRunner(readRoots: roots);
    for (final c in [
      'rm -rf build',
      'git push origin main',
      'git reset --hard HEAD~1',
      'git checkout -- lib/a.dart',
      'git clean -fd',
      'docker compose down -v',
      'dart pub upgrade --force',
      'sudo systemctl restart x',
      'cat .env',
      'security find-generic-password -s foo',
    ]) {
      expect(runner.isDangerous(c), isTrue, reason: c);
    }
    expect(runner.isDangerous('ls -la'), isFalse);
    expect(runner.isDangerous('git status'), isFalse);
    expect(runner.dangerousMatches('ls -la'), isEmpty);
  });

  test('custom deny patterns replace the defaults', () {
    final runner = RoomCommandRunner(readRoots: roots, denyPatterns: const ['make deploy']);
    expect(runner.isDangerous('make deploy'), isTrue);
    expect(runner.isDangerous('sudo ls'), isFalse);
  });

  test('the default timeout is 300 s', () {
    expect(RoomCommandRunner(readRoots: roots).timeout, const Duration(seconds: 300));
  });

  test('resolveWorkingDirectory refuses outside and empty, accepts inside', () {
    final runner = RoomCommandRunner(readRoots: roots);
    expect(() => runner.resolveWorkingDirectory(outside.resolveSymbolicLinksSync()), throwsA(isA<RoomToolDenied>()));
    expect(() => runner.resolveWorkingDirectory('  '), throwsA(isA<RoomToolDenied>()));
    Directory('$root/sub').createSync();
    expect(runner.resolveWorkingDirectory('$root/sub'), '$root/sub');
    expect(() => runner.normalizeCommandLine('  '), throwsA(isA<RoomToolDenied>()));
  });

  test('resolveWorkingDirectory refuses empty and relative directories as ambiguous', () {
    final runner = RoomCommandRunner(readRoots: roots);
    Directory('$root/sub').createSync();
    expect(() => runner.resolveWorkingDirectory(''), _ambiguous());
    expect(() => runner.resolveWorkingDirectory('sub'), _ambiguous());
    expect(() => runner.resolveWorkingDirectory('./sub'), _ambiguous());
    expect(runner.resolveWorkingDirectory(root), root);
  });

  test('a command echoing a token value returns [redacted]; short values stay', () async {
    final env = {
      'PATH': Platform.environment['PATH'] ?? '/usr/bin:/bin',
      'MY_TOKEN': 'abcdefgh12345678',
      'SHORT_KEY': 'abc',
    };
    final runner = RoomCommandRunner(
      readRoots: roots,
      environment: env,
      redact: RoomRedactor.fromEnvironment(env).redact,
      shellPath: '/bin/sh',
    );
    final r = await runner.run(r'echo $MY_TOKEN $SHORT_KEY', workingDirectory: root);
    expect(r.exitCode, 0);
    expect(r.isSuccess, isTrue);
    expect(r.outputTail, contains('[redacted]'));
    expect(r.outputTail, contains('abc'));
    expect(r.outputTail, isNot(contains('abcdefgh12345678')));
  });

  test('a long output is bounded to the tail plus the marker', () async {
    final runner = RoomCommandRunner(
      readRoots: roots,
      environment: {'PATH': Platform.environment['PATH'] ?? '/usr/bin:/bin'},
      tailChars: 50,
      shellPath: '/bin/sh',
    );
    final r = await runner.run(
      'for i in 1 2 3 4 5 6 7 8 9 10 11 12; do echo 0123456789; done',
      workingDirectory: root,
    );
    expect(r.outputTail, contains(kRoomCommandTruncatedMarker));
    expect(r.outputTail.length, lessThanOrEqualTo(50 + kRoomCommandTruncatedMarker.length + 1));
  });

  test('a command over the timeout is reported as timed out with exit -1', () async {
    final runner = RoomCommandRunner(
      readRoots: roots,
      environment: {'PATH': Platform.environment['PATH'] ?? '/usr/bin:/bin'},
      timeout: const Duration(milliseconds: 300),
      shellPath: '/bin/sh',
    );
    final r = await runner.run('sleep 5', workingDirectory: root);
    expect(r.timedOut, isTrue);
    expect(r.exitCode, -1);
    expect(r.outputTail, contains('[timed out after'));
  });

  group('server token', () {
    late Map<String, String> env;
    late RoomCommandRunner runner;

    setUp(() {
      env = {
        'PATH': '/usr/bin:/bin',
        'GANTRY_SERVER_TOKEN': 'secret-token-value-123456',
        'OTHER_VAR': 'keep-me',
      };
      runner = RoomCommandRunner(readRoots: roots, environment: env, shellPath: '/bin/sh');
    });

    test('a command printing GANTRY_SERVER_TOKEN gets an empty value', () async {
      final r = await runner.run(r'echo "[$GANTRY_SERVER_TOKEN]"', workingDirectory: root);
      expect(r.exitCode, 0);
      expect(r.outputTail.trim(), '[]');
    });

    test('other variables still pass through', () async {
      final r = await runner.run(r'echo "[$OTHER_VAR]"', workingDirectory: root);
      expect(r.exitCode, 0);
      expect(r.outputTail.trim(), '[keep-me]');
    });

    test('the environment field is clean and the input map is not mutated', () {
      expect(runner.environment.containsKey(kServerTokenEnvName), isFalse);
      expect(runner.environment['OTHER_VAR'], 'keep-me');
      expect(env.containsKey('GANTRY_SERVER_TOKEN'), isTrue);
    });

    test('redaction still applies to secret-named variables', () async {
      final secretEnv = {...env, 'MY_API_KEY': 'api-key-value-987654321'};
      final redacting = RoomCommandRunner(
        readRoots: roots,
        environment: secretEnv,
        redact: RoomRedactor.fromEnvironment(secretEnv).redact,
        shellPath: '/bin/sh',
      );
      final r = await redacting.run(r'echo $MY_API_KEY', workingDirectory: root);
      expect(r.exitCode, 0);
      expect(r.outputTail, contains(kRoomRedactedMask));
      expect(r.outputTail, isNot(contains('api-key-value-987654321')));
    });
  });
}
