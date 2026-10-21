@TestOn('mac-os || linux')
library;

import 'dart:convert';
import 'dart:io';

import 'package:ohlhof_software_gantry/src/server/server_start.dart';
import 'package:test/test.dart';

const _token = 'smoke-token-0123456789-abcdefghijklmnopq';

Future<({int status, String body})> _get(Uri base, String path, {String? token = _token}) async {
  final client = HttpClient();
  try {
    final req = await client.getUrl(base.replace(path: path));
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
  late StartedServer started;
  late ServerConfig config;

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('gantry_serve_');
    root = tmp.resolveSymbolicLinksSync();
    final machine = File('$root/config/machine/machine.yaml');
    machine.parent.createSync(recursive: true);
    machine.writeAsStringSync('gantry: 0\nname: smoke\nhome: "$root/home"\n');
    Directory('$root/home').createSync(recursive: true);
    config = ServerConfig(
      configRoot: '$root/config',
      bindAddress: '127.0.0.1',
      port: 0,
      token: _token,
      environment: {'HOME': root, 'PATH': Platform.environment['PATH'] ?? '/usr/bin:/bin'},
    );
    started = await startGantryServer(config, startSupervisor: false);
  });

  tearDown(() async {
    await started.close();
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  test('GET /runs answers 200 with a valid token', () async {
    final r = await _get(started.baseUri, '/runs');
    expect(r.status, 200, reason: r.body);
    expect(jsonDecode(r.body), containsPair('runs', isEmpty));
  });

  test('with the default roomEnabled false GET /room/health answers 404 and no store is opened', () async {
    expect(started.roomStoreAvailable, isFalse);
    expect(started.store, isNull);
    expect(started.roomStoreReason, kRoomDisabledReason);
    final r = await _get(started.baseUri, '/room/health');
    expect(r.status, 404, reason: r.body);
  });

  test('with roomEnabled true GET /room/health answers 200', () async {
    final room = await startGantryServer(config, startSupervisor: false, roomEnabled: true);
    addTearDown(room.close);
    final r = await _get(room.baseUri, '/room/health');
    expect(r.status, 200, reason: r.body);
  });

  test('a room route answers 200 and the store is reported unavailable without ROOM_DB_URL', () async {
    final room = await startGantryServer(config, startSupervisor: false, roomEnabled: true);
    addTearDown(room.close);
    expect(room.roomStoreAvailable, isFalse);
    expect(room.roomStoreReason, contains('ROOM_DB_URL'));
    const candidates = ['/room/status', '/room/board', '/room/health', '/room/voices', '/room'];
    final statuses = <String, int>{};
    for (final path in candidates) {
      final r = await _get(room.baseUri, path);
      statuses[path] = r.status;
      if (r.status == 200) break;
    }
    expect(statuses.values, contains(200), reason: 'room route statuses: $statuses');
    final rooms = await _get(room.baseUri, '/room/rooms');
    expect(rooms.status, isNot(200), reason: 'store-backed routes must not serve without a store');
  });

  test('GET /runs without a token stays 401', () async {
    final r = await _get(started.baseUri, '/runs', token: null);
    expect(r.status, 401);
  });

  test('a short token refuses to start', () async {
    await expectLater(
      startGantryServer(
        ServerConfig(
          configRoot: config.configRoot,
          port: 0,
          token: 'short',
          environment: config.environment,
        ),
        startSupervisor: false,
      ),
      throwsArgumentError,
    );
  });
}
