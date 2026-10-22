import 'dart:convert';

import 'package:ohlhof_software_gantry/src/room/memory_room_store.dart';
import 'package:ohlhof_software_gantry/src/room/room_migrations.dart';
import 'package:ohlhof_software_gantry/src/room/room_models.dart';
import 'package:test/test.dart';

void main() {
  final png = <int>[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3, 4];
  final jpeg = <int>[0xFF, 0xD8, 0xFF, 0xE0, 9, 8, 7];

  test('migration v3 creates turn_attachments and adds no column to turns', () {
    final v3 = kRoomMigrations.firstWhere((m) => m.version == 3);
    final sql = v3.statements.join('\n').toLowerCase();
    expect(sql, contains('create table if not exists turn_attachments'));
    expect(sql, contains('bytea'));
    expect(sql, contains('references turns(id)'));
    expect(sql, isNot(contains('alter table turns')));
  });

  test('memory store assigns unique ids and never returns attachment bytes in turns', () async {
    final store = MemoryRoomStore();
    await store.ensureRoom();
    final turn = await store.appendTurn(
      roomId: kGeneralRoomId,
      role: TurnRole.user,
      content: 'look at this',
      attachments: [
        TurnAttachment(mimeType: 'image/png', sizeBytes: png.length, base64Data: base64.encode(png)),
        TurnAttachment(mimeType: 'image/jpeg', sizeBytes: jpeg.length, base64Data: base64.encode(jpeg)),
      ],
    );
    final ids = [for (final a in turn.attachments) a.id];
    expect(ids, hasLength(2));
    expect(ids.every((id) => id != 0), isTrue);
    expect(ids.toSet(), hasLength(2));

    final listed = await store.listTurns(kGeneralRoomId);
    expect(listed, hasLength(1));
    expect([for (final a in listed.single.attachments) a.id], ids);
    for (final a in listed.single.attachments) {
      expect(a.base64Data, isNull);
    }
    final json = jsonEncode(listed.single.toJson());
    expect(json, isNot(contains(base64.encode(png))));
    expect(json, isNot(contains(base64.encode(jpeg))));
    expect(listed.single.toJson()['attachments'], [
      {'id': ids[0], 'mimeType': 'image/png'},
      {'id': ids[1], 'mimeType': 'image/jpeg'},
    ]);

    final stored = await store.attachment(ids[0]);
    expect(stored, isNotNull);
    expect(stored!.mimeType, 'image/png');
    expect(stored.bytes, png);
    expect(await store.attachment(999999), isNull);
  });
}
