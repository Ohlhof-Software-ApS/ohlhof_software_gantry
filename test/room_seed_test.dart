import 'dart:io';

import 'package:ohlhof_software_gantry/src/room/memory_room_store.dart';
import 'package:ohlhof_software_gantry/src/room/room_debug_log.dart';
import 'package:ohlhof_software_gantry/src/room/room_models.dart';
import 'package:ohlhof_software_gantry/src/room/room_server_entry.dart';
import 'package:ohlhof_software_gantry/src/server/server_start.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

void main() {
  late Directory tmp;
  late String root;
  late List<String> lines;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('gantry_room_seed_');
    root = tmp.resolveSymbolicLinksSync();
    lines = <String>[];
  });

  tearDown(() {
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  void workspaces() {
    Directory('$root/workspaces/alpha').createSync(recursive: true);
    Directory('$root/workspaces/beta').createSync(recursive: true);
    Directory('$root/workspaces/.hidden').createSync(recursive: true);
    File('$root/workspaces/notes.txt').writeAsStringSync('not a workspace');
  }

  test('seeds general plus one room per workspace directory', () async {
    workspaces();
    final store = MemoryRoomStore();
    final created = await seedRooms(store, root, log: lines.add);
    expect([for (final r in created) r.id], [kGeneralRoomId, 'ws-alpha', 'ws-beta']);
    expect({for (final r in await store.listRooms()) r.id}, {kGeneralRoomId, 'ws-alpha', 'ws-beta'});
  });

  test('a second call creates nothing and keeps the rooms', () async {
    workspaces();
    final store = MemoryRoomStore();
    await seedRooms(store, root, log: lines.add);
    final before = {for (final r in await store.listRooms()) r.id: r.created};
    final again = await seedRooms(store, root, log: lines.add);
    expect(again, isEmpty);
    final after = {for (final r in await store.listRooms()) r.id: r.created};
    expect(after, before);
  });

  test('a pre-existing room is not returned and keeps its created value', () async {
    workspaces();
    final store = MemoryRoomStore();
    final alpha = await store.ensureRoom(workspace: 'alpha');
    final created = await seedRooms(store, root, log: lines.add);
    expect([for (final r in created) r.id], [kGeneralRoomId, 'ws-beta']);
    expect((await store.room('ws-alpha'))!.created, alpha.created);
  });

  test('a missing workspaces dir only logs and seeds the general room', () async {
    final store = MemoryRoomStore();
    final created = await seedRooms(store, root, log: lines.add);
    expect([for (final r in created) r.id], [kGeneralRoomId]);
    expect(lines.any((l) => l.contains('workspaces')), isTrue, reason: '$lines');
  });

  test('request log middleware writes one line without the query and rethrows errors', () async {
    final debugLog = RoomDebugLog(sink: (_) {});
    final outLines = <String>[];
    final handler = requestLogMiddleware(debugLog, out: outLines.add)((Request _) => Response(201));
    final res = await handler(Request('GET', Uri.parse('http://localhost/room/x?token=secret')));
    expect(res.statusCode, 201);
    expect(outLines, hasLength(1));
    final line = outLines.single;
    expect(line, contains('GET'));
    expect(line, contains('/room/x'));
    expect(line, contains('201'));
    expect(line, contains('ms'));
    expect(line, isNot(contains('secret')));
    expect(debugLog.lines().single, contains(line));

    final failing = requestLogMiddleware(debugLog, out: outLines.add)((Request _) => throw StateError('boom'));
    await expectLater(
      Future.sync(() => failing(Request('POST', Uri.parse('http://localhost/room/y')))),
      throwsA(isA<StateError>()),
    );
    expect(outLines, hasLength(2));
    expect(outLines.last, contains('500'));
    expect(outLines.last, contains('/room/y'));
  });
}
