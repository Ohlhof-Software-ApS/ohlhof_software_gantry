@TestOn('mac-os || linux')
library;

import 'dart:io';

import 'package:ohlhof_software_gantry/gantry.dart';
import 'package:ohlhof_software_gantry/src/cli/serve_command.dart';
import 'package:test/test.dart';

const String _token = 'serve-command-test-token-0123456789abcdef';

void main() {
  late Directory root;
  late String cfg;
  late String home;
  late String machine;

  setUp(() {
    root = Directory.systemTemp.createTempSync('gantry-serve-cmd-');
    cfg = '${root.path}/cfg';
    home = '${root.path}/home';
    Directory('$cfg/machine').createSync(recursive: true);
    Directory('$home/runs').createSync(recursive: true);
    machine = '$cfg/machine/machine.yaml';
    File(machine).writeAsStringSync('''
gantry: 0
name: serve-test
home: $home
providers:
  claude:
    kind: anthropic
    keyEnv: ANTHROPIC_API_KEY
toolchains:
  dart: dart
''');
  });

  tearDown(() {
    ServeCommand.environmentOverride = null;
    ServeCommand.stopWhen = null;
    if (root.existsSync()) root.deleteSync(recursive: true);
  });

  Future<(int, String, String)> run(List<String> args) async {
    final outFile = File('${root.path}/out.txt');
    final errFile = File('${root.path}/err.txt');
    final out = outFile.openWrite();
    final err = errFile.openWrite();
    final code = await runCli(args, out: out, err: err);
    await out.flush();
    await err.flush();
    await out.close();
    await err.close();
    return (code, outFile.readAsStringSync(), errFile.readAsStringSync());
  }

  test('a too-short token exits with 78', () async {
    ServeCommand.environmentOverride = {'GANTRY_SERVER_TOKEN': 'short'};
    var hookCalled = false;
    ServeCommand.stopWhen = (_) async => hookCalled = true;
    final (code, _, err) = await run([
      '--config-root',
      cfg,
      '--machine',
      machine,
      '--home',
      home,
      'serve',
      '--port',
      '0',
      '--bind',
      '127.0.0.1',
    ]);
    expect(code, 78);
    expect(err, contains('GANTRY_SERVER_TOKEN'));
    expect(hookCalled, isFalse);
  });

  test('starts on port 0, serves 200 from an existing route and the room, and stops cleanly', () async {
    ServeCommand.environmentOverride = {
      'GANTRY_SERVER_TOKEN': _token,
      'HOME': Platform.environment['HOME'] ?? root.path,
      'PATH': Platform.environment['PATH'] ?? '/usr/bin:/bin',
    };
    int? status;
    int? roomStatus;
    Object? requestError;
    ServeCommand.stopWhen = (started) async {
      final client = HttpClient()..findProxy = (_) => 'DIRECT';
      try {
        Future<int> get(String path) async {
          final uri = Uri(scheme: 'http', host: '127.0.0.1', port: started.server.port, path: path);
          final req = await client.getUrl(uri).timeout(const Duration(seconds: 10));
          req.headers.set('authorization', 'Bearer $_token');
          final res = await req.close().timeout(const Duration(seconds: 10));
          await res.drain<void>();
          return res.statusCode;
        }

        status = await get('/runs');
        roomStatus = await get('/room/health');
      } catch (e) {
        requestError = e;
      } finally {
        client.close(force: true);
      }
    };
    final (code, out, err) = await run([
      '--config-root',
      cfg,
      '--machine',
      machine,
      '--home',
      home,
      'serve',
      '--port',
      '0',
      '--bind',
      '127.0.0.1',
    ]);
    expect(code, 0, reason: err);
    expect(requestError, isNull, reason: err);
    expect(status, 200);
    expect(roomStatus, 200);
    expect(out, contains('gantry serve listening on http://127.0.0.1:'));
    expect(out, contains('room store: unavailable'));
    expect(out, contains('gantry serve stopped'));
  });
}
