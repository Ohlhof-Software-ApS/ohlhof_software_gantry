import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

import '../server/auth.dart';
import '../server/run_queue.dart';
import 'room_actions.dart';
import 'room_models.dart';
import 'room_service.dart';
import 'voice_caller.dart';
import 'voice_config.dart';

/// The /room/* routes of the commando room, guarded by the existing ServerAuth; a null service answers 503 on store-backed routes.
class RoomRouter {
  /// Creates the router; [service] is null when the room store is unavailable.
  RoomRouter({required this.auth, required this.queue, this.service}) {
    _router = _build();
  }

  /// Token auth (the same as the existing API).
  final ServerAuth auth;

  /// The run queue (status board).
  final RunQueue queue;

  /// The room service (null = store unavailable).
  final RoomService? service;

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
    ..get('/room/search', _search)
    ..get('/room/voices', _voices)
    ..get('/room/inbox', _inbox)
    ..post('/room/inbox/<escId>/draft', _draft)
    ..post('/room/inbox/<escId>/answer', _answer)
    ..get('/room/actions', _listActions)
    ..post('/room/actions/<id>/approve', _approve)
    ..post('/room/actions/<id>/reject', _reject)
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

  static Map<String, Object?> _turnJson(Turn t) => {
    'id': t.id,
    'roomId': t.roomId,
    'role': t.role,
    'voice': t.voice,
    'model': t.model,
    'content': t.content,
    'created': t.created.toUtc().toIso8601String(),
  };

  static List<int> _sse(String name, Map<String, Object?> data) => utf8.encode(
    'event: $name\ndata: ${jsonEncode(data, toEncodable: (Object? o) => '$o')}\n\n',
  );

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
      return _json(200, {
        'turns': [for (final t in turns) _turnJson(t)],
      });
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

  Future<Response> _getTurn(Request req, String turnId) async {
    final g = _gate(req);
    if (g != null) return g;
    final id = int.tryParse(turnId);
    if (id == null) return _json(404, {'error': 'unknown turn $turnId'});
    return _guard(() async {
      final t = await service!.recall(id);
      if (t == null) return _json(404, {'error': 'unknown turn $turnId'});
      return _json(200, {'turn': _turnJson(t)});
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

  Response _notFound(Request req, [String rest = '']) {
    final denied = _deny(req);
    if (denied != null) return denied;
    return _json(404, {'error': 'unknown room route /${req.url.path}'});
  }
}
