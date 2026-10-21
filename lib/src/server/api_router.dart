import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

import '../config/validation.dart';
import '../engine/escalation.dart';
import 'auth.dart';
import 'html_view.dart';
import 'run_queue.dart';
import 'supervisor.dart';

/// Max chars of run.log shown in the UI.
const int kUiLogChars = 300000;

/// The Gantry HTTP API and UI (shelf_router). Every endpoint except the
/// Codemagic callback requires the bearer token (or the UI cookie).
class GantryApi {
  /// Creates the API; without [supervisor] cancel only writes cancel.request
  /// and resume answers 503.
  GantryApi({
    required this.queue,
    required this.auth,
    required this.configRoot,
    this.supervisor,
    this.machineFile,
    this.roomHandler,
  }) {
    _router = _build();
  }

  /// The run queue.
  final RunQueue queue;

  /// Token auth.
  final ServerAuth auth;

  /// The config root run files are relative to.
  final String configRoot;

  /// The process supervisor (optional).
  final Supervisor? supervisor;

  /// Machine file used for validation (optional).
  final String? machineFile;

  /// Handler of the /room/* routes; null = no room routes.
  final Handler? roomHandler;

  late final Router _router;

  /// The shelf handler.
  Handler get handler {
    final room = roomHandler;
    if (room == null) return _router.call;
    return (Request request) {
      final path = request.url.path;
      if (path == 'room' || path.startsWith('room/')) return room(request);
      return _router.call(request);
    };
  }

  Router _build() {
    final r = Router()
      ..post('/runs', _postRun)
      ..get('/runs', _listRuns)
      ..get('/runs/<id>', _getRun)
      ..get('/runs/<id>/log', _getLog)
      ..post('/runs/<id>/cancel', _cancel)
      ..post('/runs/<id>/resume', _resume)
      ..post('/escalations/<id>/answer', _answer)
      ..post('/callbacks/codemagic/<jobId>', _callback)
      ..get('/ui', _uiList)
      ..get('/ui/runs/<id>', _uiRun);
    return r;
  }

  static Response _json(int status, Object body) => Response(
    status,
    body: jsonEncode(body),
    headers: {'content-type': 'application/json; charset=utf-8'},
  );

  static Response _html(int status, String body, {Map<String, String> headers = const {}}) =>
      Response(status, body: body, headers: {'content-type': 'text/html; charset=utf-8', ...headers});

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

  Response? _deny(Request req) {
    if (auth.allowsApi(req)) return null;
    return Response(
      401,
      body: jsonEncode({'error': 'unauthorized'}),
      headers: {'content-type': 'application/json; charset=utf-8', 'www-authenticate': 'Bearer'},
    );
  }

  Future<Response> _postRun(Request req) async {
    final denied = _deny(req);
    if (denied != null) return denied;
    final body = await _body(req);
    if (body == null) return _json(400, {'error': 'body must be a JSON object'});
    final runFile = body['runFile'];
    if (runFile is! String || runFile.trim().isEmpty) {
      return _json(400, {'error': 'runFile (path relative to the config root) is required'});
    }
    try {
      final id = await queue.enqueue(
        configRoot: configRoot,
        runFileRel: runFile,
        acceptCommands: body['acceptCommands'] == true,
        machineFile: machineFile,
      );
      return _json(202, {'runId': id, 'status': 'queued'});
    } on QueueException catch (e) {
      return _json(e.statusCode, {'error': e.message});
    } on ConfigException catch (e) {
      return _json(422, {
        'error': 'the run file is not valid',
        'issues': [for (final i in e.issues) i.toLabeledString()],
      });
    }
  }

  Response _listRuns(Request req) {
    final denied = _deny(req);
    if (denied != null) return denied;
    return _json(200, {
      'runs': [for (final s in queue.list()) s.toJson()],
    });
  }

  Future<Response> _getRun(Request req, String id) async {
    final denied = _deny(req);
    if (denied != null) return denied;
    final summary = queue.summary(id);
    if (summary == null) return _json(404, {'error': 'unknown run $id'});
    final store = EscalationStore(await queue.open(id));
    final sup = supervisor;
    return _json(200, {
      'runId': id,
      'summary': summary.toJson(),
      'state': summary.state.toJson(),
      'escalations': [
        for (final e in store.list()) {...e.toJson(), 'answer': store.readAnswer(e.id)?.toJson()},
      ],
      'supervisor': {'executing': sup?.isExecuting(id) ?? false, 'pid': sup?.pidOf(id)},
    });
  }

  Response _getLog(Request req, String id) {
    final denied = _deny(req);
    if (denied != null) return denied;
    if (!queue.exists(id)) return _json(404, {'error': 'unknown run $id'});
    final file = File('${queue.pathOf(id)}/run.log');
    final text = file.existsSync() ? file.readAsStringSync() : '';
    return Response.ok(text, headers: {'content-type': 'text/plain; charset=utf-8'});
  }

  Future<Response> _cancel(Request req, String id) async {
    final denied = _deny(req);
    if (denied != null) return denied;
    if (!queue.exists(id)) return _json(404, {'error': 'unknown run $id'});
    final sup = supervisor;
    if (sup == null) {
      (await queue.open(id)).requestCancel('cancel requested via the Gantry server');
    } else {
      unawaited(
        sup.cancel(id).catchError((Object error) {
          stderr.writeln('[gantry-server] cancel of $id failed: $error');
          return 'error';
        }),
      );
    }
    return _json(202, {'cancelRequested': id});
  }

  Future<Response> _resume(Request req, String id) async {
    final denied = _deny(req);
    if (denied != null) return denied;
    if (!queue.exists(id)) return _json(404, {'error': 'unknown run $id'});
    final sup = supervisor;
    if (sup == null) return _json(503, {'error': 'no supervisor running'});
    try {
      await sup.resume(id);
      return _json(202, {'resumed': id});
    } on StateError catch (e) {
      return _json(409, {'error': e.message});
    }
  }

  Future<Response> _answer(Request req, String id) async {
    final denied = _deny(req);
    if (denied != null) return denied;
    final runId = EscalationStore.runIdOf(id);
    if (runId == null || !queue.exists(runId)) return _json(404, {'error': 'unknown escalation $id'});
    final body = await _body(req);
    if (body == null) return _json(400, {'error': 'body must be a JSON object'});
    final store = EscalationStore(await queue.open(runId));
    final escalation = store.read(id);
    if (escalation == null) return _json(404, {'error': 'unknown escalation $id'});
    if (store.readAnswer(id) != null) return _json(409, {'error': 'escalation $id is already answered'});
    final rawOption = body['option'] ?? body['optionId'];
    final option = rawOption == null || '$rawOption'.trim().isEmpty ? null : '$rawOption'.trim();
    final text = '${body['text'] ?? ''}';
    if (option != null && escalation.options.isNotEmpty && !escalation.options.any((o) => o.id == option)) {
      return _json(400, {
        'error': 'unknown option "$option"',
        'options': [for (final o in escalation.options) o.id],
      });
    }
    if (option == null && text.trim().isEmpty) return _json(400, {'error': 'give an option or a text'});
    store.writeAnswer(EscalationAnswer(escalationId: id, optionId: option, text: text, at: DateTime.now().toUtc()));
    return _json(200, {'answered': id, 'optionId': option});
  }

  Future<Response> _callback(Request req, String jobId) async {
    if (!RunQueue.isValidRunId(jobId)) return _json(400, {'error': 'invalid job id'});
    final body = await _body(req);
    if (body == null) return _json(400, {'error': 'body must be a JSON object'});
    final runId = body['runId'];
    if (runId is! String || !queue.exists(runId)) return _json(404, {'error': 'unknown runId'});
    final expected = queue.callbackToken(runId);
    final given = req.headers['x-gantry-callback-token'] ?? '';
    if (expected == null || !secureEquals(given, expected)) return _json(401, {'error': 'invalid callback token'});
    final folder = await queue.open(runId);
    final file = 'callbacks/$jobId.json';
    folder.writeJson(file, {'jobId': jobId, 'receivedAt': DateTime.now().toUtc().toIso8601String(), 'body': body});
    return _json(200, {'received': true, 'file': file});
  }

  Response? _uiGate(Request req) {
    final query = req.requestedUri.queryParameters['token'];
    if (query != null) {
      if (!auth.matches(query)) return _html(401, HtmlView.unauthorized());
      return Response.found(req.requestedUri.path, headers: {'set-cookie': auth.sessionCookie()});
    }
    if (!auth.allowsUi(req)) return _html(401, HtmlView.unauthorized());
    return null;
  }

  Response _uiList(Request req) {
    final gate = _uiGate(req);
    if (gate != null) return gate;
    return _html(200, HtmlView.runList(queue.list()));
  }

  Future<Response> _uiRun(Request req, String id) async {
    final gate = _uiGate(req);
    if (gate != null) return gate;
    final summary = queue.summary(id);
    if (summary == null) return _html(404, HtmlView.notFound('unknown run $id'));
    final folder = await queue.open(id);
    final store = EscalationStore(folder);
    final escalations = store.list();
    final answers = <String, EscalationAnswer>{
      for (final e in escalations)
        if (store.readAnswer(e.id) != null) e.id: store.readAnswer(e.id)!,
    };
    final reportFile = File(folder.reportPath);
    final logFile = File(folder.logPath);
    var log = logFile.existsSync() ? logFile.readAsStringSync() : '';
    if (log.length > kUiLogChars) log = log.substring(log.length - kUiLogChars);
    return _html(
      200,
      HtmlView.runDetail(
        run: summary,
        escalations: escalations,
        answers: answers,
        report: reportFile.existsSync() ? reportFile.readAsStringSync() : '',
        log: log,
      ),
    );
  }
}
