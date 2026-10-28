import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

import '../server/auth.dart';
import '../server/run_detail.dart';
import '../server/run_queue.dart';
import 'path_roots.dart';
import 'room_actions.dart';
import 'room_call_record.dart';
import 'room_debug_log.dart';
import 'room_manual_tasks.dart';
import 'room_models.dart';
import 'room_redactor.dart';
import 'room_service.dart';
import 'room_tools.dart';
import 'spend.dart';
import 'spend_service.dart';
import 'voice_caller.dart';
import 'voice_config.dart';

bool _startsWith(List<int> bytes, List<int> prefix, [int offset = 0]) {
  if (bytes.length < offset + prefix.length) return false;
  for (var i = 0; i < prefix.length; i++) {
    if (bytes[offset + i] != prefix[i]) return false;
  }
  return true;
}

/// True when the magic number of [bytes] matches the image [mimeType] (PNG, JPEG or WebP).
bool imageMagicMatches(String mimeType, List<int> bytes) {
  switch (mimeType) {
    case 'image/png':
      return _startsWith(bytes, const [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]);
    case 'image/jpeg':
      return _startsWith(bytes, const [0xFF, 0xD8, 0xFF]);
    case 'image/webp':
      return _startsWith(bytes, ascii.encode('RIFF')) && _startsWith(bytes, ascii.encode('WEBP'), 8);
    default:
      return false;
  }
}

/// Parses the optional `images` array of a turn body (`{mimeType, data}` entries, data base64 with an optional data URL prefix); throws `FormatException` with a readable reason.
List<TurnAttachment> parseTurnImages(Object? raw) {
  if (raw == null) return const <TurnAttachment>[];
  if (raw is! List) throw const FormatException('images must be a list of {mimeType, data} objects');
  if (raw.length > kRoomMaxImagesPerTurn) {
    throw FormatException('at most $kRoomMaxImagesPerTurn images per turn, got ${raw.length}');
  }
  final maxB64 = ((kRoomMaxImageBytes + 2) ~/ 3) * 4;
  final out = <TurnAttachment>[];
  for (var i = 0; i < raw.length; i++) {
    final n = i + 1;
    final e = raw[i];
    if (e is! Map) throw FormatException('image $n must be an object {mimeType, data}');
    final mime = '${e['mimeType'] ?? ''}'.trim().toLowerCase();
    if (!kRoomImageMimeTypes.contains(mime)) {
      throw FormatException('image $n has mime type "$mime" (allowed: ${kRoomImageMimeTypes.join(', ')})');
    }
    var data = '${e['data'] ?? ''}'.trim();
    if (data.startsWith('data:')) {
      final comma = data.indexOf(',');
      if (comma < 0 || !data.substring(0, comma).contains(';base64')) {
        throw FormatException('image $n has a data URL that is not base64');
      }
      data = data.substring(comma + 1);
    }
    data = data.replaceAll(RegExp(r'\s'), '');
    if (data.isEmpty) throw FormatException('image $n has no data');
    if (data.length > maxB64) throw FormatException('image $n is larger than $kRoomMaxImageBytes bytes');
    final List<int> bytes;
    try {
      bytes = base64.decode(data);
    } on FormatException {
      throw FormatException('image $n is not valid base64');
    }
    if (bytes.length > kRoomMaxImageBytes) {
      throw FormatException('image $n is larger than $kRoomMaxImageBytes bytes');
    }
    if (!imageMagicMatches(mime, bytes)) {
      throw FormatException('image $n is not a valid $mime file (its bytes do not match the type)');
    }
    out.add(TurnAttachment(mimeType: mime, sizeBytes: bytes.length, base64Data: base64.encode(bytes)));
  }
  return out;
}

class _UsageTotals {
  int calls = 0;
  int inputTokens = 0;
  int outputTokens = 0;
  double costUsd = 0;
  int unknownCostCalls = 0;

  void add(RoomCallRecord r) {
    calls++;
    inputTokens += r.inputTokens;
    outputTokens += r.outputTokens;
    final c = r.costUsd;
    if (c == null) {
      unknownCostCalls++;
    } else {
      costUsd += c;
    }
  }

  Map<String, Object?> toJson() => {
    'calls': calls,
    'inputTokens': inputTokens,
    'outputTokens': outputTokens,
    'costUsd': costUsd,
    'unknownCostCalls': unknownCostCalls,
  };
}

/// The per-answer call totals of [records]: calls, tokens, the sum of the recorded known costs, unknown-cost calls and total duration.
Map<String, Object?> answerCallTotalsJson(Iterable<RoomCallRecord> records) {
  final t = _UsageTotals();
  var durationMs = 0;
  final seen = <int>{};
  for (final r in records) {
    if (r.id != 0 && !seen.add(r.id)) continue;
    t.add(r);
    durationMs += r.durationMs;
  }
  return {...t.toJson(), 'durationMs': durationMs};
}

/// The usage answer of [records]: per-call rows without request, totals per room and per UTC day (sorted) and the overall total; unknown costs are counted in `unknownCostCalls`, never summed.
Map<String, Object?> callUsageJson(List<RoomCallRecord> records) {
  final rooms = <String, _UsageTotals>{};
  final days = <String, _UsageTotals>{};
  final total = _UsageTotals();
  final calls = <Map<String, Object?>>[];
  for (final r in records) {
    calls.add({
      'id': r.id,
      'roomId': r.roomId,
      'turnId': r.turnId,
      'voice': r.voice,
      'model': r.model,
      'inputTokens': r.inputTokens,
      'outputTokens': r.outputTokens,
      'costUsd': r.costUsd,
      'durationMs': r.durationMs,
      'created': r.created.toUtc().toIso8601String(),
    });
    rooms.putIfAbsent(r.roomId, _UsageTotals.new).add(r);
    days.putIfAbsent(callRecordDayKey(r.created), _UsageTotals.new).add(r);
    total.add(r);
  }
  final roomIds = rooms.keys.toList()..sort();
  final dayKeys = days.keys.toList()..sort();
  return {
    'calls': calls,
    'rooms': [
      for (final id in roomIds) {'roomId': id, ...rooms[id]!.toJson()},
    ],
    'days': [
      for (final d in dayKeys) {'day': d, ...days[d]!.toJson()},
    ],
    'total': total.toJson(),
  };
}

/// The /room/* routes of the commando room, guarded by the existing ServerAuth; a null service answers 503 on store-backed routes.
class RoomRouter {
  /// Creates the router; [service] is null when the room store is unavailable, [debugLog] is the shared ring buffer (defaults to the service's one), [redactor] masks secrets in API responses (defaults to the service's one), [spend] serves the spend routes (defaults to a room-only service over the service's store).
  RoomRouter({required this.auth, required this.queue, this.service, this.debugLog, this.redactor, this.spend}) {
    _router = _build();
  }

  /// Token auth (the same as the existing API).
  final ServerAuth auth;

  /// The run queue (status board).
  final RunQueue queue;

  /// The room service (null = store unavailable).
  final RoomService? service;

  /// The shared debug ring buffer exposed at GET /room/debug/log (null = the service's buffer, if any).
  final RoomDebugLog? debugLog;

  /// Redacts secret values in action and turn responses (null = the service's redactor, else none).
  final RoomRedactor? redactor;

  /// The spend service of GET /room/spend and /room/spend/items (null = room-only spend over the service's store).
  final SpendService? spend;

  SpendService? _fallbackSpend;

  static final RoomRedactor _none = RoomRedactor.none();

  late final Router _router;

  /// The shelf handler of the room routes.
  Handler get handler => _router.call;

  RoomRedactor get _r => redactor ?? service?.redactor ?? _none;

  SpendService get _spend =>
      spend ?? (_fallbackSpend ??= SpendService(store: service!.store, prices: service!.prices));

  Router _build() => Router()
    ..get('/room/health', _health)
    ..get('/room/status', _status)
    ..get('/room/runs/<id>', _runDetail)
    ..get('/room/version', _version)
    ..get('/room/rooms', _listRooms)
    ..post('/room/rooms', _postRoom)
    ..get('/room/rooms/<roomId>/turns', _listTurns)
    ..post('/room/rooms/<roomId>/turns', _postTurn)
    ..get('/room/turns/<turnId>', _getTurn)
    ..post('/room/turns/<turnId>/retry', _retry)
    ..get('/room/attachments/<id>', _attachment)
    ..get('/room/search', _search)
    ..get('/room/voices', _voices)
    ..get('/room/calls', _listCalls)
    ..get('/room/calls/<id>', _getCall)
    ..get('/room/usage', _usage)
    ..get('/room/spend', _spendTotals)
    ..get('/room/spend/items', _spendItems)
    ..get('/room/inbox', _inbox)
    ..post('/room/inbox/<escId>/draft', _draft)
    ..post('/room/inbox/<escId>/answer', _answer)
    ..get('/room/manual-tasks', _manualTasks)
    ..post('/room/manual-tasks/<id>/state', _manualTaskState)
    ..get('/room/actions', _listActions)
    ..post('/room/actions/<id>/approve', _approve)
    ..post('/room/actions/<id>/reject', _reject)
    ..get('/room/debug/log', _debugLog)
    ..get('/room/artefact', _artefact)
    ..get('/room/journal', _journal)
    ..all('/room', _notFound)
    ..all('/room/<rest|.*>', _notFound);

  static Response _json(int status, Object body) => Response(
    status,
    body: jsonEncode(body, toEncodable: (Object? o) => o is DateTime ? o.toUtc().toIso8601String() : '$o'),
    headers: {'content-type': 'application/json; charset=utf-8'},
  );

  Response _safe(int status, Object body) => _json(status, _r.redactJson(body) ?? body);

  static Future<Map<String, Object?>?> _body(Request req) async {
    try {
      final text = await req.readAsString();
      if (text.trim().isEmpty) return <String, Object?>{};
      final decoded = jsonDecode(text);
      return decoded is Map ? decoded.map((k, v) => MapEntry('$k', v)) : null;
    } catch (_) {
      return null;
    }
  }

  static String? _str(Object? v) {
    if (v == null) return null;
    final s = '$v'.trim();
    return s.isEmpty ? null : s;
  }

  static int _int(String? raw, int fallback) => int.tryParse(raw ?? '') ?? fallback;

  static final RegExp _dayPattern = RegExp(r'^\d{4}-\d{2}-\d{2}$');

  static bool _isDay(String d) {
    if (!_dayPattern.hasMatch(d)) return false;
    final p = DateTime.tryParse(d);
    return p != null && p.month == int.parse(d.substring(5, 7)) && p.day == int.parse(d.substring(8, 10));
  }

  static DateTime _localDay(String d, int plusDays) => DateTime(
    int.parse(d.substring(0, 4)),
    int.parse(d.substring(5, 7)),
    int.parse(d.substring(8, 10)) + plusDays,
  );

  static ({DateTime? from, DateTime? to, String? error}) _spendRange(Map<String, String> q) {
    final rawFrom = _str(q['from']);
    final rawTo = _str(q['to']);
    DateTime? from;
    DateTime? to;
    if (rawFrom != null) {
      if (!_isDay(rawFrom)) {
        return (from: null, to: null, error: 'from must be yyyy-mm-dd (local date, e.g. from=2026-01-02)');
      }
      from = _localDay(rawFrom, 0);
    }
    if (rawTo != null) {
      if (!_isDay(rawTo)) {
        return (from: null, to: null, error: 'to must be yyyy-mm-dd (local date, inclusive, e.g. to=2026-01-31)');
      }
      to = _localDay(rawTo, 1);
    }
    return (from: from, to: to, error: null);
  }

  Future<int?> _precedingUserId(Turn answer) async {
    final before = await service!.store.listTurns(answer.roomId, beforeId: answer.id, last: 50);
    for (var j = before.length - 1; j >= 0; j--) {
      if (before[j].role == TurnRole.user) return before[j].id;
    }
    return null;
  }

  Future<Map<String, Object?>> _turnJson(Turn t, {Map<String, Object?>? callTotals}) async {
    final trace = <Map<String, Object?>>[];
    final s = service;
    if (s != null && t.role == TurnRole.assistant && !t.isFailed) {
      for (final r in await s.toolTrace(t.id)) {
        trace.add({
          'tool': r.tool,
          'arguments': r.arguments,
          'result': capOutput(r.content),
          'truncated': r.truncated,
          'ref': r.ref,
        });
      }
    }
    return {
      'id': t.id,
      'roomId': t.roomId,
      'role': t.role,
      'voice': t.voice,
      'model': t.model,
      'content': t.content,
      'created': t.created.toUtc().toIso8601String(),
      'state': t.state,
      'error': t.error,
      'toolTrace': trace,
      'attachments': [for (final a in t.attachments) a.toJson()],
      'callTotals': ?callTotals,
    };
  }

  static List<int> _sse(String name, Object? data) => utf8.encode(
    'event: $name\ndata: ${jsonEncode(data, toEncodable: (Object? o) => '$o')}\n\n',
  );

  Response _sseResponse(Stream<RoomTurnEvent> events) {
    final controller = StreamController<List<int>>();
    events.listen(
      (e) => controller.add(_sse(e.name, _r.redactJson(e.data))),
      onError: (Object e) => controller.add(_sse('error', {'message': _r.redact('$e')})),
      onDone: controller.close,
    );
    return Response.ok(
      controller.stream,
      headers: {'content-type': 'text/event-stream', 'cache-control': 'no-cache'},
      context: {'shelf.io.buffer_output': false},
    );
  }

  Response? _deny(Request req) {
    if (auth.allowsApi(req)) return null;
    return Response(
      401,
      body: jsonEncode({'error': 'unauthorized'}),
      headers: {'content-type': 'application/json; charset=utf-8', 'www-authenticate': 'Bearer'},
    );
  }

  Response? _gate(Request req) {
    final denied = _deny(req);
    if (denied != null) return denied;
    if (service == null) return _json(503, {'error': 'room store unavailable'});
    return null;
  }

  Future<Response> _guard(Future<Response> Function() body) async {
    try {
      return await body();
    } on RoomActionException catch (e) {
      return _json(e.statusCode, {'error': _r.redact(e.message)});
    } on UnknownVoiceException catch (e) {
      return _json(400, {'error': '$e'});
    } on VoiceUnavailableException catch (e) {
      return _json(503, {'error': '$e'});
    } on ArgumentError catch (e) {
      return _json(400, {'error': _r.redact('${e.message}')});
    } catch (e) {
      return _json(500, {'error': _r.redact('$e')});
    }
  }

  Future<void> _refreshOutcomes() async {
    final s = service;
    if (s == null) return;
    try {
      await s.inbox.refreshOutcomes();
    } catch (e) {
      stderr.writeln('room: refreshing escalation outcomes failed: $e');
    }
  }

  Response _health(Request req) => _json(200, {'store': service == null ? 'unavailable' : 'available'});

  Future<Response> _status(Request req) async {
    final denied = _deny(req);
    if (denied != null) return denied;
    await _refreshOutcomes();
    return _json(200, {
      'runs': [
        for (final s in queue.list()) {...s.toJson(), 'waitingEscalationId': s.state.waitingEscalationId},
      ],
    });
  }

  Future<Response> _runDetail(Request req, String id) async {
    final denied = _deny(req);
    if (denied != null) return denied;
    final payload = await runDetailPayload(queue, id);
    if (payload == null) return _json(404, {'error': 'unknown run $id'});
    return _json(200, payload);
  }

  Response _version(Request req) {
    final denied = _deny(req);
    if (denied != null) return denied;
    return _json(200, versionPayload());
  }

  Future<Response> _listRooms(Request req) async {
    final g = _gate(req);
    if (g != null) return g;
    return _guard(() async {
      final rooms = await service!.rooms();
      return _json(200, {
        'rooms': [for (final r in rooms) r.toJson()],
      });
    });
  }

  Future<Response> _postRoom(Request req) async {
    final g = _gate(req);
    if (g != null) return g;
    final body = await _body(req);
    if (body == null) return _json(400, {'error': 'body must be a JSON object'});
    final name = _str(body['name']);
    if (name == null) return _json(400, {'error': 'name (workspace or general) is required'});
    return _guard(() async => _json(200, {'room': (await service!.ensureRoom(name)).toJson()}));
  }

  Future<Response> _listTurns(Request req, String roomId) async {
    final g = _gate(req);
    if (g != null) return g;
    return _guard(() async {
      final s = service!;
      if (await s.room(roomId) == null) return _json(404, {'error': 'unknown room $roomId'});
      final turns = await s.turns(roomId, limit: _int(req.url.queryParameters['limit'], 50));
      final byTurn = <int, List<RoomCallRecord>>{};
      if (turns.any((t) => t.role == TurnRole.assistant)) {
        for (final r in await s.store.listCallRecords(roomId: roomId)) {
          final id = r.turnId;
          if (id != null) byTurn.putIfAbsent(id, () => <RoomCallRecord>[]).add(r);
        }
      }
      final out = <Map<String, Object?>>[];
      for (var i = 0; i < turns.length; i++) {
        final t = turns[i];
        Map<String, Object?>? totals;
        if (t.role == TurnRole.assistant) {
          int? userId;
          for (var j = i - 1; j >= 0; j--) {
            if (turns[j].role == TurnRole.user) {
              userId = turns[j].id;
              break;
            }
          }
          userId ??= await _precedingUserId(t);
          totals = answerCallTotalsJson([
            ...?byTurn[t.id],
            if (userId != null) ...?byTurn[userId],
          ]);
        }
        out.add(await _turnJson(t, callTotals: totals));
      }
      return _safe(200, {'turns': out});
    });
  }

  Future<Response> _postTurn(Request req, String roomId) async {
    final g = _gate(req);
    if (g != null) return g;
    final body = await _body(req);
    if (body == null) return _json(400, {'error': 'body must be a JSON object'});
    final s = service!;
    final voice = _str(body['voice']) ?? 'lead';
    final prompt = _str(body['prompt']) ?? '';
    if (!s.isKnownVoice(voice)) return _json(400, {'error': 'unknown voice "$voice"'});
    if (prompt.isEmpty) return _json(400, {'error': 'prompt must not be empty'});
    final List<TurnAttachment> images;
    try {
      images = parseTurnImages(body['images']);
    } on FormatException catch (e) {
      return _json(400, {'error': e.message});
    }
    if (await s.room(roomId) == null) return _json(404, {'error': 'unknown room $roomId'});
    final Stream<RoomTurnEvent> events;
    try {
      events = s.postTurn(roomId: roomId, prompt: prompt, voice: voice, attachments: images);
    } on ArgumentError catch (e) {
      return _json(400, {'error': '${e.message}'});
    }
    return _sseResponse(events);
  }

  Future<Response> _retry(Request req, String turnId) async {
    final g = _gate(req);
    if (g != null) return g;
    final id = int.tryParse(turnId);
    if (id == null) return _json(400, {'error': 'turn id must be an integer, got "$turnId"'});
    final body = await _body(req);
    if (body == null) return _json(400, {'error': 'body must be a JSON object (or empty)'});
    final s = service!;
    final voice = _str(body['voice']) ?? 'lead';
    if (!s.isKnownVoice(voice)) return _json(400, {'error': 'unknown voice "$voice"'});
    final Stream<RoomTurnEvent> events;
    try {
      final turn = await s.recall(id);
      if (turn == null) {
        return _json(404, {'error': 'unknown turn $id; list the turns via GET /room/rooms/<room>/turns'.replaceAll('<room>', 'ROOM')});
      }
      if (turn.role != TurnRole.user || !turn.isFailed) {
        return _json(409, {'error': 'turn $id is not a failed user turn; only failed turns can be retried'});
      }
      events = await s.retryTurn(id, voice: voice);
    } on ArgumentError catch (e) {
      return _json(404, {'error': '${e.message}'});
    } on StateError catch (e) {
      return _json(409, {'error': '${e.message}; only failed turns can be retried'});
    } catch (e) {
      stderr.writeln('room: retry of turn $id failed: ${_r.redact('$e')}');
      return _json(500, {'error': _r.redact('retry of turn $id failed: $e')});
    }
    return _sseResponse(events);
  }

  Future<Response> _getTurn(Request req, String turnId) async {
    final g = _gate(req);
    if (g != null) return g;
    final id = int.tryParse(turnId);
    if (id == null) return _json(404, {'error': 'unknown turn $turnId'});
    return _guard(() async {
      final s = service!;
      final t = await s.recall(id);
      if (t == null) return _json(404, {'error': 'unknown turn $turnId'});
      Map<String, Object?>? totals;
      if (t.role == TurnRole.assistant) {
        final userId = await _precedingUserId(t);
        totals = answerCallTotalsJson([
          ...await s.store.listCallRecords(turnId: t.id),
          if (userId != null) ...await s.store.listCallRecords(turnId: userId),
        ]);
      }
      return _safe(200, {'turn': await _turnJson(t, callTotals: totals)});
    });
  }

  Future<Response> _attachment(Request req, String id) async {
    final g = _gate(req);
    if (g != null) return g;
    final n = int.tryParse(id);
    if (n == null) return _json(404, {'error': 'unknown attachment $id'});
    return _guard(() async {
      final a = await service!.attachment(n);
      if (a == null) return _json(404, {'error': 'unknown attachment $id'});
      return Response.ok(
        a.bytes,
        headers: {'content-type': a.mimeType, 'cache-control': 'private, max-age=3600'},
      );
    });
  }

  Future<Response> _search(Request req) async {
    final g = _gate(req);
    if (g != null) return g;
    final q = req.url.queryParameters;
    return _guard(() async {
      final hits = await service!.search(
        q['q'] ?? '',
        roomId: _str(q['room']),
        limit: _int(q['limit'], 20),
      );
      return _safe(200, {
        'hits': [for (final h in hits) h.toJson()],
      });
    });
  }

  Future<Response> _voices(Request req) async {
    final g = _gate(req);
    if (g != null) return g;
    final roomId = _str(req.url.queryParameters['room']) ?? kGeneralRoomId;
    return _guard(() async => _json(200, {'room': roomId, 'voices': await service!.voiceState(roomId)}));
  }

  Future<Response> _listCalls(Request req) async {
    final g = _gate(req);
    if (g != null) return g;
    final q = req.url.queryParameters;
    final roomId = _str(q['room']);
    final rawTurn = _str(q['turn']);
    int? turnId;
    if (rawTurn != null) {
      turnId = int.tryParse(rawTurn);
      if (turnId == null) return _json(400, {'error': 'turn must be an integer turn id, got "$rawTurn"'});
    }
    return _guard(() async {
      final list = await service!.store.listCallRecords(roomId: roomId, turnId: turnId);
      return _safe(200, {
        'calls': [for (final r in list) r.toJson(includeRequest: false)],
      });
    });
  }

  Future<Response> _getCall(Request req, String id) async {
    final g = _gate(req);
    if (g != null) return g;
    final n = int.tryParse(id);
    if (n == null) return _json(400, {'error': 'call id must be an integer, got "$id"'});
    return _guard(() async {
      final r = await service!.store.callRecord(n);
      if (r == null) return _json(404, {'error': 'unknown call $id; list the calls via GET /room/calls'});
      return _safe(200, {'call': r.toJson()});
    });
  }

  Future<Response> _usage(Request req) async {
    final g = _gate(req);
    if (g != null) return g;
    final q = req.url.queryParameters;
    final roomId = _str(q['room']);
    final day = _str(q['day']);
    if (day != null && !_isDay(day)) {
      return _json(400, {'error': 'day must be yyyy-mm-dd (e.g. day=2026-01-02)'});
    }
    return _guard(() async {
      final all = await service!.store.listCallRecords(roomId: roomId);
      final records = [
        for (final r in all)
          if (day == null || callRecordDayKey(r.created) == day) r,
      ];
      return _safe(200, callUsageJson(records));
    });
  }

  Future<Response> _spendTotals(Request req) async {
    final g = _gate(req);
    if (g != null) return g;
    final q = req.url.queryParameters;
    final range = _spendRange(q);
    if (range.error != null) return _json(400, {'error': range.error});
    final group = (_str(q['group']) ?? 'day').toLowerCase();
    if (SpendGroup.tryParse(group) == null) {
      return _json(400, {'error': 'group must be day, week or month, got "$group"'});
    }
    return _guard(
      () async => _safe(200, await _spend.totalsJson(from: range.from, to: range.to, group: group)),
    );
  }

  Future<Response> _spendItems(Request req) async {
    final g = _gate(req);
    if (g != null) return g;
    final q = req.url.queryParameters;
    final range = _spendRange(q);
    if (range.error != null) return _json(400, {'error': range.error});
    var offset = 0;
    final rawOffset = _str(q['offset']);
    if (rawOffset != null) {
      final p = int.tryParse(rawOffset);
      if (p == null) return _json(400, {'error': 'offset must be an integer, got "$rawOffset"'});
      offset = p < 0 ? 0 : p;
    }
    var limit = 50;
    final rawLimit = _str(q['limit']);
    if (rawLimit != null) {
      final p = int.tryParse(rawLimit);
      if (p == null) return _json(400, {'error': 'limit must be an integer, got "$rawLimit"'});
      limit = p < 1 ? 1 : (p > 500 ? 500 : p);
    }
    return _guard(
      () async => _safe(
        200,
        await _spend.itemsJson(from: range.from, to: range.to, offset: offset, limit: limit),
      ),
    );
  }

  Future<Response> _inbox(Request req) async {
    final g = _gate(req);
    if (g != null) return g;
    return _guard(() async {
      await _refreshOutcomes();
      final items = await service!.inboxItems();
      return _safe(200, {
        'escalations': [for (final i in items) i.toJson()],
      });
    });
  }

  Future<Response> _draft(Request req, String escId) async {
    final g = _gate(req);
    if (g != null) return g;
    final body = await _body(req);
    if (body == null) return _json(400, {'error': 'body must be a JSON object'});
    return _guard(() async {
      final d = await service!.draftEscalationParts(escId, roomId: _str(body['room']) ?? kGeneralRoomId);
      if (d == null) return _json(404, {'error': 'unknown escalation $escId'});
      return _safe(200, {
        'escalationId': escId,
        'draft': d.answerText,
        'answerText': d.answerText,
        'option': d.option,
        'reasoning': d.reasoning,
      });
    });
  }

  Future<Response> _answer(Request req, String escId) async {
    final g = _gate(req);
    if (g != null) return g;
    final body = await _body(req);
    if (body == null) return _json(400, {'error': 'body must be a JSON object'});
    final text = '${body['text'] ?? ''}';
    final option = _str(body['option']);
    if (option == null && text.trim().isEmpty) return _json(400, {'error': 'give an option or a text'});
    return _guard(() async {
      final action = await service!.answerEscalation(
        escId,
        text: text,
        option: option,
        roomId: _str(body['room']) ?? kGeneralRoomId,
      );
      if (action == null) return _json(404, {'error': 'unknown escalation $escId'});
      return _safe(200, {'action': action.toJson()});
    });
  }

  static String _statesText() => ManualTaskState.all.join(', ');

  Future<Response> _manualTasks(Request req) async {
    final g = _gate(req);
    if (g != null) return g;
    final state = _str(req.url.queryParameters['state']);
    if (state != null && !ManualTaskState.all.contains(state)) {
      return _json(400, {'error': 'state must be one of ${_statesText()}, got "$state"'});
    }
    return _guard(() async {
      final all = await service!.syncManualTasks();
      return _safe(200, {
        'tasks': [
          for (final t in all)
            if (state == null || t.state == state) t.toJson(),
        ],
      });
    });
  }

  Future<Response> _manualTaskState(Request req, String id) async {
    final g = _gate(req);
    if (g != null) return g;
    final n = int.tryParse(id);
    if (n == null) return _json(400, {'error': 'manual task id must be an integer, got "$id"'});
    final body = await _body(req);
    if (body == null) return _json(400, {'error': 'body must be a JSON object, e.g. {"state": "done"}'});
    final state = _str(body['state']);
    if (state == null || !ManualTaskState.all.contains(state)) {
      return _json(400, {'error': 'state must be one of ${_statesText()}, got "${state ?? ''}"'});
    }
    return _guard(() async {
      final task = await service!.setManualTaskState(n, state);
      if (task == null) return _json(404, {'error': 'unknown manual task $id; list them via GET /room/manual-tasks'});
      return _safe(200, {'task': task.toJson()});
    });
  }

  Future<Response> _listActions(Request req) async {
    final g = _gate(req);
    if (g != null) return g;
    final q = req.url.queryParameters;
    return _guard(() async {
      final list = await service!.listActions(roomId: _str(q['room']), status: _str(q['status']));
      return _safe(200, {
        'actions': [for (final a in list) a.toJson()],
      });
    });
  }

  static bool _truthy(Object? v) =>
      v == true || (v is String && v.trim().toLowerCase() == 'true') || (v is num && v == 1);

  Future<Response> _approve(Request req, String id) async {
    final g = _gate(req);
    if (g != null) return g;
    final String text;
    try {
      text = await req.readAsString();
    } catch (_) {
      return _json(400, {'error': 'body must be a JSON object (or empty)'});
    }
    var confirm = false;
    if (text.trim().isNotEmpty) {
      Object? decoded;
      try {
        decoded = jsonDecode(text);
      } catch (_) {
        return _json(400, {'error': 'body must be a JSON object (or empty), e.g. {"confirm": true}'});
      }
      if (decoded is! Map) {
        return _json(400, {'error': 'body must be a JSON object (or empty), e.g. {"confirm": true}'});
      }
      confirm = _truthy(decoded['confirm']);
    }
    return _guard(() async => _safe(200, {'action': (await service!.approveAction(id, confirm: confirm)).toJson()}));
  }

  Future<Response> _reject(Request req, String id) async {
    final g = _gate(req);
    if (g != null) return g;
    return _guard(() async => _safe(200, {'action': (await service!.rejectAction(id)).toJson()}));
  }

  Response _debugLog(Request req) {
    final denied = _deny(req);
    if (denied != null) return denied;
    final log = debugLog ?? service?.debugLog;
    final raw = _str(req.url.queryParameters['limit']);
    int? limit;
    if (raw != null) {
      final parsed = int.tryParse(raw);
      if (parsed == null) return _json(400, {'error': 'limit must be a number of lines, got "$raw"'});
      limit = parsed;
    }
    if (log == null) return _json(200, {'lines': <String>[]});
    final n = limit == null ? null : (limit < 1 ? 1 : (limit > log.capacity ? log.capacity : limit));
    return _json(200, {'lines': log.lines(limit: n)});
  }

  Future<Response> _artefact(Request req) async {
    final g = _gate(req);
    if (g != null) return g;
    final ref = _str(req.url.queryParameters['ref']);
    if (ref == null) {
      return _json(400, {'error': 'ref is required (path, path:line or path:from-to inside the configured roots)'});
    }
    return _guard(() async {
      try {
        final r = await service!.artefact(ref);
        if (r.ok) return _safe(200, {'ref': ref, 'label': r.label, 'content': capOutput(r.text)});
        final err = r.error;
        final lower = err.toLowerCase();
        if (lower.contains('denied') || lower.contains('outside')) {
          return _json(403, {
            'error': 'artefact $ref is not readable: $err; only paths inside the configured roots can be opened',
          });
        }
        return _json(404, {'error': 'artefact $ref not found or unreadable: $err; check the path and line range'});
      } on RoomToolDenied catch (e) {
        return _json(403, {
          'error': 'artefact $ref is not readable: ${e.reason}; only paths inside the configured roots can be opened',
        });
      }
    });
  }

  Future<Response> _journal(Request req) async {
    final g = _gate(req);
    if (g != null) return g;
    final q = req.url.queryParameters;
    final roomId = _str(q['room']);
    final day = _str(q['day']);
    if (roomId == null) return _json(400, {'error': 'room is required (e.g. room=general)'});
    if (day == null || !_isDay(day)) {
      return _json(400, {'error': 'day must be yyyy-mm-dd (e.g. day=2026-01-02)'});
    }
    return _guard(() async {
      final s = service!;
      if (await s.room(roomId) == null) {
        return _json(404, {'error': 'unknown room $roomId; list the rooms via GET /room/rooms'});
      }
      final entry = await s.journal(roomId, day);
      if (entry == null) return _json(404, {'error': 'no journal for $roomId on $day'});
      return _safe(200, {'roomId': roomId, 'day': day, 'content': capOutput(entry.content)});
    });
  }

  Response _notFound(Request req, [String rest = '']) {
    final denied = _deny(req);
    if (denied != null) return denied;
    return _json(404, {'error': 'unknown room route /${req.url.path}'});
  }
}
