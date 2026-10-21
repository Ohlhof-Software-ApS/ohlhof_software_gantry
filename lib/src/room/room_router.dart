import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

import '../server/auth.dart';
import '../server/run_queue.dart';
import 'path_roots.dart';
import 'room_actions.dart';
import 'room_debug_log.dart';
import 'room_models.dart';
import 'room_service.dart';
import 'room_tools.dart';
import 'voice_caller.dart';
import 'voice_config.dart';

/// The /room/* routes of the commando room, guarded by the existing ServerAuth; a null service answers 503 on store-backed routes.
class RoomRouter {
  /// Creates the router; [service] is null when the room store is unavailable, [debugLog] is the shared ring buffer (defaults to the service's one).
  RoomRouter({required this.auth, required this.queue, this.service, this.debugLog}) {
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

  late final Router _router;

  /// The shelf handler of the room routes.
  Handler get handler => _router.call;

  Router _build() => Router()
    ..get('/room/health', _health)
    ..get('/room/status', _status)
    ..get('/room/rooms', _listRooms)
    ..post('/room/rooms', _postRoom)
    ..get('/room/rooms/<roomId>/turns', _listTurns)
    ..post('/room/rooms/<roomId>/turns', _postTurn)
    ..get('/room/turns/<turnId>', _getTurn)
    ..post('/room/turns/<turnId>/retry', _retry)
    ..get('/room/search', _search)
    ..get('/room/voices', _voices)
    ..get('/room/inbox', _inbox)
    ..post('/room/inbox/<escId>/draft', _draft)
    ..post('/room/inbox/<escId>/answer', _answer)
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

  Future<Map<String, Object?>> _turnJson(Turn t) async {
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
    };
  }

  static List<int> _sse(String name, Map<String, Object?> data) => utf8.encode(
    'event: $name\ndata: ${jsonEncode(data, toEncodable: (Object? o) => '$o')}\n\n',
  );

  static Response _sseResponse(Stream<RoomTurnEvent> events) {
    final controller = StreamController<List<int>>();
    events.listen(
      (e) => controller.add(_sse(e.name, e.data)),
      onError: (Object e) => controller.add(_sse('error', {'message': '$e'})),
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
      return _json(e.statusCode, {'error': e.message});
    } on UnknownVoiceException catch (e) {
      return _json(400, {'error': '$e'});
    } on VoiceUnavailableException catch (e) {
      return _json(503, {'error': '$e'});
    } on ArgumentError catch (e) {
      return _json(400, {'error': '${e.message}'});
    } catch (e) {
      return _json(500, {'error': '$e'});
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
      final out = <Map<String, Object?>>[];
      for (final t in turns) {
        out.add(await _turnJson(t));
      }
      return _json(200, {'turns': out});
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
    if (await s.room(roomId) == null) return _json(404, {'error': 'unknown room $roomId'});
    final Stream<RoomTurnEvent> events;
    try {
      events = s.postTurn(roomId: roomId, prompt: prompt, voice: voice);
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
      stderr.writeln('room: retry of turn $id failed: $e');
      return _json(500, {'error': 'retry of turn $id failed: $e'});
    }
    return _sseResponse(events);
  }

  Future<Response> _getTurn(Request req, String turnId) async {
    final g = _gate(req);
    if (g != null) return g;
    final id = int.tryParse(turnId);
    if (id == null) return _json(404, {'error': 'unknown turn $turnId'});
    return _guard(() async {
      final t = await service!.recall(id);
      if (t == null) return _json(404, {'error': 'unknown turn $turnId'});
      return _json(200, {'turn': await _turnJson(t)});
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
      return _json(200, {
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

  Future<Response> _inbox(Request req) async {
    final g = _gate(req);
    if (g != null) return g;
    return _guard(() async {
      await _refreshOutcomes();
      final items = await service!.inboxItems();
      return _json(200, {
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
      final draft = await service!.draftEscalation(escId, roomId: _str(body['room']) ?? kGeneralRoomId);
      if (draft == null) return _json(404, {'error': 'unknown escalation $escId'});
      return _json(200, {'escalationId': escId, 'draft': draft});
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
      return _json(200, {'action': action.toJson()});
    });
  }

  Future<Response> _listActions(Request req) async {
    final g = _gate(req);
    if (g != null) return g;
    final q = req.url.queryParameters;
    return _guard(() async {
      final list = await service!.listActions(roomId: _str(q['room']), status: _str(q['status']));
      return _json(200, {
        'actions': [for (final a in list) a.toJson()],
      });
    });
  }

  Future<Response> _approve(Request req, String id) async {
    final g = _gate(req);
    if (g != null) return g;
    return _guard(() async => _json(200, {'action': (await service!.approveAction(id)).toJson()}));
  }

  Future<Response> _reject(Request req, String id) async {
    final g = _gate(req);
    if (g != null) return g;
    return _guard(() async => _json(200, {'action': (await service!.rejectAction(id)).toJson()}));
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
        if (r.ok) return _json(200, {'ref': ref, 'label': r.label, 'content': capOutput(r.text)});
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
      return _json(200, {'roomId': roomId, 'day': day, 'content': capOutput(entry.content)});
    });
  }

  Response _notFound(Request req, [String rest = '']) {
    final denied = _deny(req);
    if (denied != null) return denied;
    return _json(404, {'error': 'unknown room route /${req.url.path}'});
  }
}
