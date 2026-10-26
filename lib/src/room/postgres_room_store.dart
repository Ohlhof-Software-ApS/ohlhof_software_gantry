import 'dart:convert';
import 'dart:typed_data';

import 'package:postgres/postgres.dart';

import 'memory_room_store.dart';
import 'room_call_record.dart';
import 'room_manual_tasks.dart';
import 'room_migrations.dart';
import 'room_models.dart';
import 'room_store.dart';

/// The environment variable holding the PostgreSQL connection URL of the room store.
const String kRoomDbUrlEnv = 'ROOM_DB_URL';

final DateTime _epoch = DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);

int _int(Object? v) => v is num ? v.toInt() : int.tryParse('${v ?? ''}'.trim()) ?? 0;

int? _intOrNull(Object? v) => v == null ? null : (v is num ? v.toInt() : int.tryParse('$v'.trim()));

double? _doubleOrNull(Object? v) => v == null ? null : (v is num ? v.toDouble() : double.tryParse('$v'.trim()));

String? _text(Object? v) {
  if (v == null) return null;
  if (v is List) return v.map((e) => '$e').join('\n');
  if (v is Map) return jsonEncode(v, toEncodable: _encodable);
  return '$v';
}

DateTime? _time(Object? v) {
  if (v == null) return null;
  if (v is DateTime) return v.toUtc();
  final s = '$v'.trim();
  if (s.isEmpty) return null;
  return DateTime.tryParse(s)?.toUtc();
}

bool _unset(DateTime? t) => t == null || t.millisecondsSinceEpoch == 0;

String? _iso(Object? v) => _time(v)?.toIso8601String();

DateTime _now() => DateTime.now().toUtc();

Object? _encodable(Object? v) => v is DateTime ? v.toUtc().toIso8601String() : '$v';

String _encode(Map<String, Object?> json) => jsonEncode(json, toEncodable: _encodable);

Map<String, dynamic> _decode(Object? raw) {
  if (raw is Map) return raw.map((k, v) => MapEntry('$k', v));
  if (raw is String && raw.trim().isNotEmpty) {
    try {
      final d = jsonDecode(raw);
      if (d is Map) return d.map((k, v) => MapEntry('$k', v));
    } catch (_) {
      // A broken data column only loses the extra fields.
    }
  }
  return <String, dynamic>{};
}

List<int> _bytesOf(Object? raw) {
  if (raw is List<int>) return raw;
  if (raw is List) return [for (final e in raw) _int(e)];
  return const <int>[];
}

/// `RoomStore` on PostgreSQL (package postgres); the connection comes only from the URL passed to [connect].
class PostgresRoomStore implements RoomStore {
  PostgresRoomStore._(this._conn);

  final Connection _conn;

  /// The open connection (migration checks in integration tests).
  Connection get connection => _conn;

  /// The trimmed `ROOM_DB_URL` of [env], or null when missing or empty.
  static String? urlFromEnv(Map<String, String> env) {
    final v = env[kRoomDbUrlEnv]?.trim();
    return v == null || v.isEmpty ? null : v;
  }

  /// The `to_tsquery` text of [query]: its `MemoryRoomStore.tokenize` tokens joined by ` | `, or null when there is no token.
  static String? tsQueryOf(String query) {
    final tokens = MemoryRoomStore.tokenize(query);
    return tokens.isEmpty ? null : tokens.join(' | ');
  }

  /// Opens the database named by [url] and applies the pending migrations; a malformed URL throws ArgumentError
  /// without revealing the URL or its password.
  static Future<PostgresRoomStore> connect(String url) async {
    final parsed = _parse(url);
    final conn = await Connection.open(parsed.endpoint, settings: ConnectionSettings(sslMode: parsed.sslMode));
    try {
      await applyRoomMigrations(conn);
    } catch (_) {
      await conn.close();
      rethrow;
    }
    return PostgresRoomStore._(conn);
  }

  static String _decodePart(String raw) {
    try {
      return Uri.decodeComponent(raw);
    } catch (_) {
      throw ArgumentError('$kRoomDbUrlEnv contains invalid percent-encoding');
    }
  }

  static ({Endpoint endpoint, SslMode sslMode}) _parse(String url) {
    Uri uri;
    try {
      uri = Uri.parse(url.trim());
    } catch (_) {
      throw ArgumentError('$kRoomDbUrlEnv is not a valid URL');
    }
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'postgres' && scheme != 'postgresql') {
      throw ArgumentError('$kRoomDbUrlEnv must be a postgres:// or postgresql:// URL');
    }
    if (uri.host.isEmpty) throw ArgumentError('$kRoomDbUrlEnv names no host');
    final path = uri.path.startsWith('/') ? uri.path.substring(1) : uri.path;
    final database = _decodePart(path);
    if (database.isEmpty) throw ArgumentError('$kRoomDbUrlEnv names no database');
    String? user;
    String? password;
    final info = uri.userInfo;
    if (info.isNotEmpty) {
      final idx = info.indexOf(':');
      user = _decodePart(idx < 0 ? info : info.substring(0, idx));
      password = idx < 0 ? null : _decodePart(info.substring(idx + 1));
    }
    final mode = uri.queryParameters['sslmode']?.trim().toLowerCase();
    final host = uri.host.toLowerCase();
    final local = host == 'localhost' || host == '127.0.0.1' || host == '::1';
    final SslMode sslMode;
    if (mode == null || mode.isEmpty) {
      sslMode = local ? SslMode.disable : SslMode.require;
    } else if (mode == 'disable') {
      sslMode = SslMode.disable;
    } else if (mode == 'verify-full') {
      sslMode = SslMode.verifyFull;
    } else {
      sslMode = SslMode.require;
    }
    return (
      endpoint: Endpoint(
        host: uri.host,
        port: uri.hasPort ? uri.port : 5432,
        database: database,
        username: user,
        password: password,
      ),
      sslMode: sslMode,
    );
  }

  Future<List<Map<String, dynamic>>> _query(String sql, [Map<String, Object?> params = const {}]) async {
    final result = await _conn.execute(Sql.named(sql), parameters: params);
    return [for (final r in result) r.toColumnMap()];
  }

  Future<void> _requireRoom(String roomId) async {
    final rows = await _query('select id from rooms where id = @id', {'id': roomId});
    if (rows.isEmpty) throw RoomStoreException('unknown room $roomId');
  }

  static Room _roomFromRow(Map<String, dynamic> m) => Room(
    id: '${m['id']}',
    kind: '${m['kind'] ?? RoomKind.workspace}',
    workspace: '${m['workspace'] ?? ''}',
    created: _time(m['created']) ?? _epoch,
  );

  static Turn _turnFromRow(Map<String, dynamic> m, [List<TurnAttachment> attachments = const []]) {
    final state = '${m['state'] ?? TurnState.ok}'.trim();
    return Turn(
      id: _int(m['id']),
      roomId: '${m['room_id']}',
      role: '${m['role']}',
      voice: '${m['voice'] ?? ''}',
      model: '${m['model'] ?? ''}',
      content: '${m['content'] ?? ''}',
      created: _time(m['created']) ?? _epoch,
      state: TurnState.all.contains(state) ? state : TurnState.ok,
      error: '${m['error'] ?? ''}',
      attachments: List<TurnAttachment>.unmodifiable(attachments),
    );
  }

  static TurnAttachment _attachmentFromRow(Map<String, dynamic> m) => TurnAttachment(
    id: _int(m['id']),
    mimeType: '${m['mime_type'] ?? ''}',
    sizeBytes: _int(m['size_bytes']),
  );

  static const String _attachmentMetaColumns = 'id, turn_id, mime_type, size_bytes';

  Future<List<TurnAttachment>> _attachmentsOfTurn(int turnId) async {
    final rows = await _query(
      'select $_attachmentMetaColumns from turn_attachments where turn_id = @turn order by id asc',
      {'turn': turnId},
    );
    return [for (final r in rows) _attachmentFromRow(r)];
  }

  Future<Map<int, List<TurnAttachment>>> _attachmentsBetween(String roomId, int fromTurn, int toTurn) async {
    final rows = await _query(
      'select a.id, a.turn_id, a.mime_type, a.size_bytes from turn_attachments a join turns t on t.id = a.turn_id '
      'where t.room_id = @room and a.turn_id >= @from and a.turn_id <= @to order by a.id asc',
      {'room': roomId, 'from': fromTurn, 'to': toTurn},
    );
    final out = <int, List<TurnAttachment>>{};
    for (final r in rows) {
      out.putIfAbsent(_int(r['turn_id']), () => <TurnAttachment>[]).add(_attachmentFromRow(r));
    }
    return out;
  }

  static TurnSummary _summaryFromRow(Map<String, dynamic> m) => TurnSummary.fromJson({
    ..._decode(m['data']),
    'id': _int(m['id']),
    'roomId': '${m['room_id']}',
    'turnId': _int(m['turn_id']),
    'created': _iso(m['created']),
  });

  static JournalEntry _journalFromRow(Map<String, dynamic> m) => JournalEntry.fromJson({
    'id': _int(m['id']),
    'roomId': '${m['room_id']}',
    'day': '${m['day']}',
    'content': '${m['content'] ?? ''}',
    'created': _iso(m['created']),
  });

  static ArtefactRef _artefactFromRow(Map<String, dynamic> m) {
    final trace = ArtefactRef.traceFromData(m['data']);
    return ArtefactRef.fromJson({
      ..._decode(m['data']),
      'id': _int(m['id']),
      'arguments': trace.arguments,
      'truncated': trace.truncated,
    });
  }

  static RoomAction _actionFromRow(Map<String, dynamic> m) => RoomAction.fromJson({
    ..._decode(m['data']),
    'id': _int(m['id']),
  });

  static EscalationDecision _decisionFromRow(Map<String, dynamic> m) => EscalationDecision.fromJson({
    ..._decode(m['data']),
    'id': _int(m['id']),
    'escalationId': '${m['escalation_id']}',
    'created': _iso(m['created']),
    'updated': _iso(m['updated']),
  });

  static RoomCallRecord _callFromRow(Map<String, dynamic> m) => RoomCallRecord(
    id: _int(m['id']),
    roomId: '${m['room_id'] ?? ''}',
    turnId: _intOrNull(m['turn_id']),
    voice: '${m['voice'] ?? ''}',
    route: '${m['route'] ?? ''}',
    model: '${m['model'] ?? ''}',
    inputTokens: _int(m['input_tokens']),
    outputTokens: _int(m['output_tokens']),
    costUsd: _doubleOrNull(m['cost_usd']),
    durationMs: _int(m['duration_ms']),
    error: '${m['error'] ?? ''}',
    request: '${m['request'] ?? ''}',
    created: _time(m['created']) ?? _epoch,
  );

  static RoomManualTask _manualTaskFromRow(Map<String, dynamic> m) {
    final state = '${m['state'] ?? ManualTaskState.open}'.trim();
    return RoomManualTask(
      id: _int(m['id']),
      runId: '${m['run_id'] ?? ''}',
      kind: '${m['kind'] ?? kRoomManualTaskKind}',
      target: '${m['target'] ?? ''}',
      text: '${m['text'] ?? ''}',
      state: state.isEmpty ? ManualTaskState.open : state,
      created: _time(m['created']) ?? _epoch,
      updated: _time(m['updated']) ?? _epoch,
    );
  }

  static const String _turnColumns = 'id, room_id, role, voice, model, content, created, state, error';

  static const String _journalColumns = "id, room_id, to_char(day, 'YYYY-MM-DD') as day, content, created";

  static const String _callColumns =
      'id, room_id, turn_id, voice, route, model, input_tokens, output_tokens, cost_usd, duration_ms, error, created';

  static const String _manualTaskColumns = 'id, run_id, kind, target, text, state, created, updated';

  @override
  Future<Room> ensureRoom({String? workspace}) async {
    final id = Room.idFor(workspace);
    final general = id == kGeneralRoomId;
    await _query(
      'insert into rooms (id, kind, workspace, created) values (@id, @kind, @ws, cast(@created as timestamptz)) '
      'on conflict (id) do nothing',
      {
        'id': id,
        'kind': general ? RoomKind.general : RoomKind.workspace,
        'ws': general ? null : workspace!.trim(),
        'created': _now().toIso8601String(),
      },
    );
    final rows = await _query('select id, kind, workspace, created from rooms where id = @id', {'id': id});
    return _roomFromRow(rows.single);
  }

  @override
  Future<Room?> room(String id) async {
    final rows = await _query('select id, kind, workspace, created from rooms where id = @id', {'id': id});
    return rows.isEmpty ? null : _roomFromRow(rows.first);
  }

  @override
  Future<List<Room>> listRooms() async {
    final rows = await _query('select id, kind, workspace, created from rooms order by created, id');
    return [for (final r in rows) _roomFromRow(r)];
  }

  @override
  Future<Turn> appendTurn({
    required String roomId,
    required String role,
    String voice = '',
    String model = '',
    required String content,
    DateTime? created,
    String state = TurnState.ok,
    String error = '',
    List<TurnAttachment> attachments = const [],
  }) async {
    await _requireRoom(roomId);
    final decoded = <Uint8List>[];
    for (final a in attachments) {
      try {
        decoded.add(Uint8List.fromList(base64.decode(a.base64Data ?? '')));
      } on FormatException {
        throw const RoomStoreException('attachment data is not valid base64');
      }
    }
    return _conn.runTx((tx) async {
      final inserted = await tx.execute(
        Sql.named(
          'insert into turns (room_id, role, voice, model, content, created, state, error) '
          'values (@room, @role, @voice, @model, @content, cast(@created as timestamptz), @state, @error) '
          'returning $_turnColumns',
        ),
        parameters: {
          'room': roomId,
          'role': role,
          'voice': voice,
          'model': model,
          'content': content,
          'created': (created ?? _now()).toUtc().toIso8601String(),
          'state': state,
          'error': error,
        },
      );
      final turnRow = inserted.single.toColumnMap();
      final turnId = _int(turnRow['id']);
      final stored = <TurnAttachment>[];
      for (var i = 0; i < attachments.length; i++) {
        final bytes = decoded[i];
        final rows = await tx.execute(
          Sql.named(
            'insert into turn_attachments (turn_id, mime_type, size_bytes, data) '
            'values (@turn, @mime, @size, @data:bytea) returning $_attachmentMetaColumns',
          ),
          parameters: {'turn': turnId, 'mime': attachments[i].mimeType, 'size': bytes.length, 'data': bytes},
        );
        stored.add(_attachmentFromRow(rows.single.toColumnMap()));
      }
      return _turnFromRow(turnRow, stored);
    });
  }

  @override
  Future<Turn?> turn(int id) async {
    final rows = await _query('select $_turnColumns from turns where id = @id', {'id': id});
    if (rows.isEmpty) return null;
    return _turnFromRow(rows.first, await _attachmentsOfTurn(id));
  }

  @override
  Future<List<Turn>> listTurns(String roomId, {int? last, int? afterId, int? beforeId, bool excludeFailed = false}) async {
    final where = StringBuffer('room_id = @room');
    final params = <String, Object?>{'room': roomId};
    if (afterId != null) {
      where.write(' and id > @after');
      params['after'] = afterId;
    }
    if (beforeId != null) {
      where.write(' and id < @before');
      params['before'] = beforeId;
    }
    if (excludeFailed) {
      where.write(' and state <> @failed');
      params['failed'] = TurnState.failed;
    }
    final String sql;
    if (last != null) {
      params['last'] = last < 0 ? 0 : last;
      sql =
          'select * from (select $_turnColumns from turns where $where order by id desc limit @last) t order by id asc';
    } else {
      sql = 'select $_turnColumns from turns where $where order by id asc';
    }
    final rows = await _query(sql, params);
    if (rows.isEmpty) return <Turn>[];
    final byTurn = await _attachmentsBetween(roomId, _int(rows.first['id']), _int(rows.last['id']));
    return [for (final r in rows) _turnFromRow(r, byTurn[_int(r['id'])] ?? const <TurnAttachment>[])];
  }

  @override
  Future<Turn> updateTurnState(int turnId, {required String state, String error = ''}) async {
    if (!TurnState.all.contains(state)) throw ArgumentError.value(state, 'state', 'unknown turn state');
    final rows = await _query(
      'update turns set state = @state, error = @error where id = @id returning $_turnColumns',
      {'state': state, 'error': error, 'id': turnId},
    );
    if (rows.isEmpty) throw RoomStoreException('unknown turn $turnId');
    return _turnFromRow(rows.single, await _attachmentsOfTurn(turnId));
  }

  @override
  Future<int> countTurns(String roomId) async {
    final rows = await _query('select count(*) as n from turns where room_id = @room', {'room': roomId});
    return _int(rows.single['n']);
  }

  @override
  Future<TurnAttachmentData?> attachment(int id) async {
    final rows = await _query('select id, turn_id, mime_type, data from turn_attachments where id = @id', {'id': id});
    if (rows.isEmpty) return null;
    final m = rows.first;
    return TurnAttachmentData(
      id: _int(m['id']),
      turnId: _int(m['turn_id']),
      mimeType: '${m['mime_type'] ?? ''}',
      bytes: _bytesOf(m['data']),
    );
  }

  @override
  Future<TurnSummary> addSummary(TurnSummary summary) async {
    final json = Map<String, Object?>.of(summary.toJson());
    final roomId = '${json['roomId'] ?? ''}';
    await _requireRoom(roomId);
    final createdAt = _time(json['created']);
    final created = _unset(createdAt) ? _now() : createdAt!;
    json['created'] = created.toIso8601String();
    final rows = await _query(
      'insert into turn_summaries (room_id, turn_id, consensus, decisions, status, open_points, tags, created, data) '
      'values (@room, @turn, @consensus, @decisions, @status, @open, @tags, cast(@created as timestamptz), @data) '
      'on conflict (turn_id) do update set room_id = excluded.room_id, consensus = excluded.consensus, '
      'decisions = excluded.decisions, status = excluded.status, open_points = excluded.open_points, '
      'tags = excluded.tags, created = excluded.created, data = excluded.data '
      'returning id, room_id, turn_id, created, data',
      {
        'room': roomId,
        'turn': _int(json['turnId']),
        'consensus': _text(json['consensus']),
        'decisions': _text(json['decisions']),
        'status': _text(json['status']),
        'open': _text(json['openPoints']),
        'tags': _text(json['tags']),
        'created': created.toIso8601String(),
        'data': _encode(json),
      },
    );
    return _summaryFromRow(rows.single);
  }

  @override
  Future<TurnSummary?> summaryForTurn(int turnId) async {
    final rows = await _query(
      'select id, room_id, turn_id, created, data from turn_summaries where turn_id = @turn',
      {'turn': turnId},
    );
    return rows.isEmpty ? null : _summaryFromRow(rows.first);
  }

  @override
  Future<List<TurnSummary>> listSummaries(String roomId, {DateTime? from, DateTime? to}) async {
    final where = StringBuffer('room_id = @room');
    final params = <String, Object?>{'room': roomId};
    if (from != null) {
      where.write(' and created >= cast(@from as timestamptz)');
      params['from'] = from.toUtc().toIso8601String();
    }
    if (to != null) {
      where.write(' and created < cast(@to as timestamptz)');
      params['to'] = to.toUtc().toIso8601String();
    }
    final rows = await _query(
      'select id, room_id, turn_id, created, data from turn_summaries where $where order by turn_id asc',
      params,
    );
    return [for (final r in rows) _summaryFromRow(r)];
  }

  @override
  Future<JournalEntry> upsertJournal({required String roomId, required String day, required String content}) async {
    await _requireRoom(roomId);
    final rows = await _query(
      'insert into journal (room_id, day, content, created) '
      'values (@room, cast(@day as date), @content, cast(@created as timestamptz)) '
      'on conflict (room_id, day) do update set content = excluded.content '
      'returning $_journalColumns',
      {'room': roomId, 'day': day.trim(), 'content': content, 'created': _now().toIso8601String()},
    );
    return _journalFromRow(rows.single);
  }

  @override
  Future<JournalEntry?> journalFor(String roomId, String day) async {
    final rows = await _query(
      'select $_journalColumns from journal where room_id = @room and day = cast(@day as date)',
      {'room': roomId, 'day': day.trim()},
    );
    return rows.isEmpty ? null : _journalFromRow(rows.first);
  }

  @override
  Future<List<JournalEntry>> listJournal(String roomId) async {
    final rows = await _query(
      'select $_journalColumns from journal where room_id = @room order by day asc',
      {'room': roomId},
    );
    return [for (final r in rows) _journalFromRow(r)];
  }

  @override
  Future<ArtefactRef> addArtefactRef(ArtefactRef ref) async {
    final json = Map<String, Object?>.of(ref.toJson());
    final createdAt = _time(json['created']);
    final created = _unset(createdAt) ? _now() : createdAt!;
    json['created'] = created.toIso8601String();
    final turnId = _int(json['turnId']);
    final rows = await _query(
      'insert into artefact_refs (room_id, turn_id, kind, ref, content, created, data) '
      'values (@room, @turn, @kind, @ref, @content, cast(@created as timestamptz), @data) returning id, data',
      {
        'room': _text(json['roomId']),
        'turn': turnId == 0 ? null : turnId,
        'kind': _text(json['tool']),
        'ref': _text(json['ref']),
        'content': _text(json['content']),
        'created': created.toIso8601String(),
        'data': ArtefactRef.dataJsonOf(json, arguments: ref.arguments, truncated: ref.truncated),
      },
    );
    return _artefactFromRow(rows.single);
  }

  @override
  Future<ArtefactRef?> artefactRef(int id) async {
    final rows = await _query('select id, data from artefact_refs where id = @id', {'id': id});
    return rows.isEmpty ? null : _artefactFromRow(rows.first);
  }

  @override
  Future<List<ArtefactRef>> artefactRefsForTurn(int turnId) async {
    final rows = await _query(
      'select id, data from artefact_refs where turn_id = @turn order by id asc',
      {'turn': turnId},
    );
    return [for (final r in rows) _artefactFromRow(r)];
  }

  @override
  Future<RoomAction> saveAction(RoomAction action) async {
    final json = Map<String, Object?>.of(action.toJson());
    final id = _int(json['id']);
    if (_unset(_time(json['proposedAt']))) json['proposedAt'] = _now().toIso8601String();
    final argv = json['argv'];
    final params = json['params'];
    final values = <String, Object?>{
      'room': _text(json['roomId']),
      'kind': _text(json['kind']),
      'argv': argv == null ? null : jsonEncode(argv, toEncodable: _encodable),
      'params': params == null ? null : jsonEncode(params, toEncodable: _encodable),
      'status': _text(json['status']) ?? ActionStatus.proposed,
      'by': _text(json['proposedBy']),
      'created': _iso(json['proposedAt']),
      'approved': _iso(json['approvedAt']),
      'executed': _iso(json['executedAt']),
      'rejected': _iso(json['rejectedAt']),
      'exit': json['exitCode'] is num ? (json['exitCode'] as num).toInt() : null,
      'tail': _text(json['outputTail']),
      'error': _text(json['error']),
      'data': _encode(json),
    };
    final List<Map<String, dynamic>> rows;
    if (id == 0) {
      rows = await _query(
        'insert into actions (room_id, kind, argv, params, status, proposed_by, created, approved_at, executed_at, '
        'rejected_at, exit_code, output_tail, error, data) values (@room, @kind, @argv, @params, @status, @by, '
        'cast(@created as timestamptz), cast(@approved as timestamptz), cast(@executed as timestamptz), '
        'cast(@rejected as timestamptz), @exit, @tail, @error, @data) returning id, data',
        values,
      );
    } else {
      rows = await _query(
        'update actions set room_id = @room, kind = @kind, argv = @argv, params = @params, status = @status, '
        'proposed_by = @by, created = cast(@created as timestamptz), approved_at = cast(@approved as timestamptz), '
        'executed_at = cast(@executed as timestamptz), rejected_at = cast(@rejected as timestamptz), '
        'exit_code = @exit, output_tail = @tail, error = @error, data = @data where id = @id returning id, data',
        {...values, 'id': id},
      );
      if (rows.isEmpty) throw RoomStoreException('unknown action $id');
    }
    return _actionFromRow(rows.single);
  }

  @override
  Future<RoomAction?> action(int id) async {
    final rows = await _query('select id, data from actions where id = @id', {'id': id});
    return rows.isEmpty ? null : _actionFromRow(rows.first);
  }

  @override
  Future<List<RoomAction>> listActions({String? roomId, String? status}) async {
    final where = <String>[];
    final params = <String, Object?>{};
    if (roomId != null) {
      where.add('room_id = @room');
      params['room'] = roomId;
    }
    if (status != null) {
      where.add('status = @status');
      params['status'] = status;
    }
    final clause = where.isEmpty ? '' : 'where ${where.join(' and ')}';
    final rows = await _query('select id, data from actions $clause order by id desc', params);
    return [for (final r in rows) _actionFromRow(r)];
  }

  @override
  Future<EscalationDecision> saveEscalationDecision(EscalationDecision d) async {
    final json = Map<String, Object?>.of(d.toJson());
    final now = _now().toIso8601String();
    final rows = await _query(
      'insert into escalation_decisions (escalation_id, run_id, category, recommendation, drafted_answer, '
      'final_text, final_option, outcome, created, updated, data) values (@esc, @run, @category, @rec, @draft, '
      '@final, @option, @outcome, cast(@now as timestamptz), cast(@now as timestamptz), @data) '
      'on conflict (escalation_id) do update set run_id = excluded.run_id, category = excluded.category, '
      'recommendation = excluded.recommendation, drafted_answer = excluded.drafted_answer, '
      'final_text = excluded.final_text, final_option = excluded.final_option, outcome = excluded.outcome, '
      'updated = excluded.updated, data = excluded.data '
      'returning id, escalation_id, created, updated, data',
      {
        'esc': '${json['escalationId'] ?? ''}',
        'run': _text(json['runId']),
        'category': _text(json['category']),
        'rec': _text(json['recommendation']),
        'draft': _text(json['draftAnswer']),
        'final': _text(json['finalText']),
        'option': _text(json['finalOption']),
        'outcome': _text(json['outcome']),
        'now': now,
        'data': _encode(json),
      },
    );
    return _decisionFromRow(rows.single);
  }

  @override
  Future<EscalationDecision?> escalationDecision(String escalationId) async {
    final rows = await _query(
      'select id, escalation_id, created, updated, data from escalation_decisions where escalation_id = @esc',
      {'esc': escalationId},
    );
    return rows.isEmpty ? null : _decisionFromRow(rows.first);
  }

  @override
  Future<List<EscalationDecision>> listEscalationDecisions() async {
    final rows = await _query(
      'select id, escalation_id, created, updated, data from escalation_decisions order by updated desc, id desc',
    );
    return [for (final r in rows) _decisionFromRow(r)];
  }

  /// Full-text search with OR semantics: the query is tokenized like `MemoryRoomStore.tokenize`, the tokens are
  /// joined by ` | ` for `to_tsquery('simple', ...)` and hits are ranked by `ts_rank`; no token returns no hits.
  @override
  Future<List<SearchHit>> search(
    String query, {
    String? roomId,
    Set<String> kinds = const {SearchKind.turn, SearchKind.summary, SearchKind.journal},
    int limit = 20,
  }) async {
    final tsq = tsQueryOf(query);
    if (tsq == null || limit <= 0) return <SearchHit>[];
    final params = <String, Object?>{'q': tsq, 'limit': limit};
    final roomFilter = roomId == null ? '' : ' and room_id = @room';
    if (roomId != null) params['room'] = roomId;
    const rank = "ts_rank(search, to_tsquery('simple', @q))";
    const match = "search @@ to_tsquery('simple', @q)";
    final hits = <SearchHit>[];

    double rankOf(Object? v) => v is num ? v.toDouble() : 0;

    if (kinds.contains(SearchKind.turn)) {
      final rows = await _query(
        'select id, room_id, content, created, $rank as rank from turns where $match$roomFilter '
        'order by rank desc, id desc limit @limit',
        params,
      );
      for (final m in rows) {
        final id = _int(m['id']);
        hits.add(
          SearchHit(
            kind: SearchKind.turn,
            id: id,
            roomId: '${m['room_id']}',
            text: '${m['content'] ?? ''}',
            score: rankOf(m['rank']),
            turnId: id,
            created: _time(m['created']) ?? _epoch,
          ),
        );
      }
    }
    if (kinds.contains(SearchKind.summary)) {
      final rows = await _query(
        "select id, room_id, turn_id, concat_ws(' ', consensus, decisions, status, open_points, tags) as text, "
        'created, $rank as rank from turn_summaries where $match$roomFilter order by rank desc, id desc limit @limit',
        params,
      );
      for (final m in rows) {
        hits.add(
          SearchHit(
            kind: SearchKind.summary,
            id: _int(m['id']),
            roomId: '${m['room_id']}',
            text: '${m['text'] ?? ''}',
            score: rankOf(m['rank']),
            turnId: _int(m['turn_id']),
            created: _time(m['created']) ?? _epoch,
          ),
        );
      }
    }
    if (kinds.contains(SearchKind.journal)) {
      final rows = await _query(
        "select id, room_id, to_char(day, 'YYYY-MM-DD') as day, content, created, $rank as rank from journal "
        'where $match$roomFilter order by rank desc, id desc limit @limit',
        params,
      );
      for (final m in rows) {
        hits.add(
          SearchHit(
            kind: SearchKind.journal,
            id: _int(m['id']),
            roomId: '${m['room_id']}',
            text: '${m['content'] ?? ''}',
            score: rankOf(m['rank']),
            day: '${m['day']}',
            created: _time(m['created']) ?? _epoch,
          ),
        );
      }
    }
    hits.sort((a, b) {
      final c = b.score.compareTo(a.score);
      return c != 0 ? c : b.id.compareTo(a.id);
    });
    return hits.take(limit).toList();
  }

  @override
  Future<RoomCallRecord> saveCallRecord(RoomCallRecord record) async {
    final created = _unset(record.created) ? _now() : record.created.toUtc();
    final rows = await _query(
      'insert into room_calls (room_id, turn_id, voice, route, model, input_tokens, output_tokens, cost_usd, '
      'duration_ms, error, request, created) values (@room, @turn, @voice, @route, @model, @in, @out, @cost, '
      '@ms, @error, @request, cast(@created as timestamptz)) returning id, created',
      {
        'room': record.roomId,
        'turn': record.turnId,
        'voice': record.voice,
        'route': record.route,
        'model': record.model,
        'in': record.inputTokens,
        'out': record.outputTokens,
        'cost': record.costUsd,
        'ms': record.durationMs,
        'error': record.error,
        'request': record.request,
        'created': created.toIso8601String(),
      },
    );
    final row = rows.single;
    return record.copyWith(id: _int(row['id']), created: _time(row['created']) ?? created);
  }

  @override
  Future<List<RoomCallRecord>> listCallRecords({String? roomId, int? turnId}) async {
    final where = <String>[];
    final params = <String, Object?>{};
    if (roomId != null) {
      where.add('room_id = @room');
      params['room'] = roomId;
    }
    if (turnId != null) {
      where.add('turn_id = @turn');
      params['turn'] = turnId;
    }
    final clause = where.isEmpty ? '' : 'where ${where.join(' and ')}';
    final rows = await _query('select $_callColumns from room_calls $clause order by id desc', params);
    return [for (final r in rows) _callFromRow(r)];
  }

  @override
  Future<RoomCallRecord?> callRecord(int id) async {
    final rows = await _query('select $_callColumns, request from room_calls where id = @id', {'id': id});
    return rows.isEmpty ? null : _callFromRow(rows.first);
  }

  @override
  Future<RoomUsage> callUsage({String? roomId, String? day}) async {
    final where = <String>[];
    final params = <String, Object?>{};
    if (roomId != null) {
      where.add('room_id = @room');
      params['room'] = roomId;
    }
    if (day != null) {
      final parsed = DateTime.tryParse(day.trim());
      if (parsed == null) throw ArgumentError('day must be yyyy-mm-dd, got "$day"');
      final start = DateTime.utc(parsed.year, parsed.month, parsed.day);
      where.add('created >= cast(@from as timestamptz) and created < cast(@to as timestamptz)');
      params['from'] = start.toIso8601String();
      params['to'] = start.add(const Duration(days: 1)).toIso8601String();
    }
    final clause = where.isEmpty ? '' : 'where ${where.join(' and ')}';
    final rows = await _query('select $_callColumns from room_calls $clause order by id asc', params);
    return RoomUsage.fromRecords([for (final r in rows) _callFromRow(r)]);
  }

  @override
  Future<int> pruneCallRecords({required DateTime olderThan}) async {
    final rows = await _query(
      'delete from room_calls where created < cast(@t as timestamptz) returning id',
      {'t': olderThan.toUtc().toIso8601String()},
    );
    return rows.length;
  }

  @override
  Future<RoomManualTask> upsertManualTask(RoomManualTask task) async {
    final created = _unset(task.created) ? _now() : task.created.toUtc();
    final updated = _unset(task.updated) ? created : task.updated.toUtc();
    final key = <String, Object?>{
      'run': task.runId,
      'kind': task.kind,
      'target': task.target,
      'text': task.text.trim(),
    };
    await _query(
      'insert into room_manual_tasks (run_id, kind, target, text, state, created, updated) '
      'values (@run, @kind, @target, @text, @state, cast(@created as timestamptz), cast(@updated as timestamptz)) '
      'on conflict (run_id, kind, target, text) do nothing',
      {
        ...key,
        'state': task.state,
        'created': created.toIso8601String(),
        'updated': updated.toIso8601String(),
      },
    );
    final rows = await _query(
      'select $_manualTaskColumns from room_manual_tasks '
      'where run_id = @run and kind = @kind and target = @target and text = @text',
      key,
    );
    return _manualTaskFromRow(rows.single);
  }

  @override
  Future<List<RoomManualTask>> listManualTasks({String? state}) async {
    final rows = state == null
        ? await _query('select $_manualTaskColumns from room_manual_tasks order by id')
        : await _query(
            'select $_manualTaskColumns from room_manual_tasks where state = @state order by id',
            {'state': state},
          );
    return [for (final r in rows) _manualTaskFromRow(r)];
  }

  @override
  Future<RoomManualTask> setManualTaskState(int id, String state) async {
    if (!ManualTaskState.all.contains(state)) {
      throw ArgumentError.value(state, 'state', 'unknown manual task state');
    }
    final rows = await _query(
      'update room_manual_tasks set state = @s, updated = now() where id = @id returning $_manualTaskColumns',
      {'s': state, 'id': id},
    );
    if (rows.isEmpty) throw RoomStoreException('unknown manual task $id');
    return _manualTaskFromRow(rows.single);
  }

  @override
  Future<void> close() => _conn.close();
}
