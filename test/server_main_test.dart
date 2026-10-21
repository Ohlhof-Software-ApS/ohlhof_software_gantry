@TestOn('mac-os || linux')
library;

import 'dart:convert';
import 'dart:io';

import 'package:ohlhof_software_gantry/src/server/server_main.dart';
import 'package:ohlhof_software_gantry/src/server/server_start.dart';
import 'package:test/test.dart';

const _token = 'server-main-token-0123456789-abcdefghijk';

Future<({int status, String body})> _get(int port, String path, {String? token = _token}) async {
  final client = HttpClient()..findProxy = (_) => 'DIRECT';
  try {
    final req = await client.getUrl(Uri(scheme: 'http', host: '127.0.0.1', port: port, path: path));
    if (token != null) req.headers.set('authorization', 'Bearer $token');
    final res = await req.close();
    final body = await res.transform(utf8.decoder).join();
    return (status: res.statusCode, body: body);
  } finally {
    client.close(force: true);
  }
}

void main() {
  late Directory tmp;
  late String root;
  StartedServer? started;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('gantry_server_main_');
    root = tmp.resolveSymbolicLinksSync();
    final machine = File('$root/config/machine/machine.yaml');
    machine.parent.createSync(recursive: true);
    machine.writeAsStringSync('gantry: 0\nname: main\nhome: "$root/home"\n');
    Directory('$root/home').createSync(recursive: true);
  });

  tearDown(() async {
    await started?.close();
    started = null;
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  test('the bin/server.dart start path binds without /room routes and keeps the pre-room API', () async {
    final lines = <String>[];
    final s = await startServerMain(
      configRoot: '$root/config',
      environment: {
        'HOME': root,
        'PATH': Platform.environment['PATH'] ?? '/usr/bin:/bin',
        'PORT': '0',
        'GANTRY_SERVER_TOKEN': _token,
      },
      startSupervisor: false,
      log: lines.add,
    );
    started = s;
    final port = s.server.port;
    expect(port, greaterThan(0));
    expect(lines, contains('room: disabled'));
    expect(s.roomStoreAvailable, isFalse);
    expect(s.store, isNull);

    final room = await _get(port, '/room/health');
    expect(room.status, 404, reason: room.body);

    final runs = await _get(port, '/runs');
    expect(runs.status, 200, reason: runs.body);
    expect(jsonDecode(runs.body), containsPair('runs', isEmpty));
  });

  test('a short token refuses to start', () async {
    await expectLater(
      startServerMain(
        configRoot: '$root/config',
        environment: {'HOME': root, 'PORT': '0', 'GANTRY_SERVER_TOKEN': 'short'},
        startSupervisor: false,
        log: (_) {},
      ),
      throwsArgumentError,
    );
  });
}
