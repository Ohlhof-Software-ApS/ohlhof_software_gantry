import 'dart:async';
import 'dart:io';

import 'package:ohlhof_software_ai_core/providers.dart' show StructuredProvider;
import 'package:ohlhof_software_ai_core/usage.dart' show PriceTable;
import 'package:postgres/postgres.dart' show Sql;
import 'package:shelf/shelf.dart' as shelf;
import 'package:shelf/shelf_io.dart' as shelf_io;

import '../config/machine_config.dart';
import '../config/validation.dart';
import '../config/yaml_loader.dart';
import '../engine/ai_wiring.dart' show buildProviders;
import '../room/condenser.dart';
import '../room/context_assembler.dart';
import '../room/escalation_inbox.dart';
import '../room/path_roots.dart';
import '../room/postgres_room_store.dart';
import '../room/recall_tools.dart';
import '../room/room_actions.dart';
import '../room/room_debug_log.dart';
import '../room/room_models.dart' show Room, kGeneralRoomId;
import '../room/room_redactor.dart';
import '../room/room_router.dart';
import '../room/room_service.dart';
import '../room/room_store.dart';
import '../room/room_tools.dart';
import '../room/run_readers.dart';
import '../room/run_spend_reader.dart';
import '../room/spend_service.dart';
import '../room/voice_caller.dart';
import '../room/voice_config.dart';
import 'api_router.dart';
import 'auth.dart';
import 'run_queue.dart';
import 'supervisor.dart';

/// The room store reason reported when the room is not enabled.
const String kRoomDisabledReason = 'room disabled';

/// How long the stored request body of a voice call record is kept; older records keep all metadata and lose only the request at server start.
const Duration kCallRecordRetention = Duration(days: 30);

/// The trimmed GANTRY_UI_DIR of [env], or null when unset or blank (no UI serving).
String? uiDirFromEnvironment(Map<String, String> env) {
  final v = (env['GANTRY_UI_DIR'] ?? '').trim();
  return v.isEmpty ? null : v;
}

/// Clears only the stored request body of call records created strictly before [olderThan] and keeps every metadata field (time, room, turn, voice, route, model, tokens, cost, duration, error); returns how many requests were cleared. PostgreSQL updates the rows in place; other stores re-save the old records without request (their ids change).
Future<int> pruneCallRequests(RoomStore store, {required DateTime olderThan}) async {
  final cutoff = olderThan.toUtc();
  if (store is PostgresRoomStore) {
    final result = await store.connection.execute(
      Sql.named(
        "update room_calls set request = '' where created < cast(@t as timestamptz) and request <> '' returning id",
      ),
      parameters: {'t': cutoff.toIso8601String()},
    );
    return result.length;
  }
  final old = [
    for (final r in await store.listCallRecords())
      if (r.created.toUtc().isBefore(cutoff)) r,
  ];
  if (old.isEmpty) return 0;
  var withRequest = 0;
  for (final r in old) {
    final full = await store.callRecord(r.id);
    if (full != null && full.request.isNotEmpty) withRequest++;
  }
  if (withRequest == 0) return 0;
  await store.pruneCallRecords(olderThan: cutoff);
  for (final r in old.reversed) {
    await store.saveCallRecord(r.copyWith(id: 0, request: ''));
  }
  return withRequest;
}

/// The read_spend reader over [spend]: the inclusive local `yyyy-mm-dd` range is mapped exactly like GET /room/spend (from local midnight to the local midnight after `to`) and answered with the same totals JSON.
SpendTotalsReader roomSpendReader(SpendService spend) =>
    ({required String from, required String to, required String group}) {
      DateTime day(String d, int plusDays) => DateTime(
        int.parse(d.substring(0, 4)),
        int.parse(d.substring(5, 7)),
        int.parse(d.substring(8, 10)) + plusDays,
      );
      return spend.totalsJson(from: day(from, 0), to: day(to, 1), group: group);
    };

/// Immutable configuration of one in-process Gantry server (API plus optional commando room).
class ServerConfig {
  /// Creates the configuration; [port] 0 binds a free port (tests).
  const ServerConfig({
    required this.configRoot,
    this.machineFile,
    this.homeOverride,
    this.bindAddress = '127.0.0.1',
    required this.port,
    required this.token,
    this.secureCookie = false,
    this.environment = const {},
  });

  /// The config root run files are relative to.
  final String configRoot;

  /// The explicit machine file (null: env `GANTRY_MACHINE`, else the config root default).
  final String? machineFile;

  /// The explicit Gantry home (null: env `GANTRY_HOME`, else machine.home).
  final String? homeOverride;

  /// The address the server binds to.
  final String bindAddress;

  /// The port (0 = any free port).
  final int port;

  /// The API bearer token.
  final String token;

  /// Adds `Secure` to the UI session cookie.
  final bool secureCookie;

  /// The environment every component reads from.
  final Map<String, String> environment;

  /// The trimmed `ROOM_DB_URL`, or null when missing or empty.
  String? get roomDbUrl {
    final v = (environment[kRoomDbUrlEnv] ?? '').trim();
    return v.isEmpty ? null : v;
  }

  /// The default bind address: `GANTRY_BIND` or `127.0.0.1`.
  static String defaultBind(Map<String, String> env) {
    final v = (env['GANTRY_BIND'] ?? '').trim();
    return v.isEmpty ? '127.0.0.1' : v;
  }
}

/// A running in-process server with its supervisor and room store state.
class StartedServer {
  /// Creates the record; [debugLog] is the shared request and voice-call ring buffer (optional).
  StartedServer({
    required this.server,
    this.supervisor,
    required this.roomStoreAvailable,
    this.roomStoreReason,
    this.store,
    this.debugLog,
  });

  /// The bound HTTP server.
  final HttpServer server;

  /// The run supervisor (started or not).
  final Supervisor? supervisor;

  /// True when the PostgreSQL room store is connected.
  final bool roomStoreAvailable;

  /// Why the room store is unavailable (null when available).
  final String? roomStoreReason;

  /// The room store, if connected.
  final RoomStore? store;

  /// The shared debug ring buffer of request and voice-call lines (null when not set).
  final RoomDebugLog? debugLog;

  /// The base URI of the bound server.
  Uri get baseUri => Uri(scheme: 'http', host: server.address.address, port: server.port);

  /// Stops the supervisor, closes the server and the store; never throws.
  Future<void> close() async {
    try {
      supervisor?.stop();
    } catch (_) {
      // Shutdown is best effort.
    }
    try {
      await server.close(force: true);
    } catch (_) {
      // Shutdown is best effort.
    }
    try {
      await store?.close();
    } catch (_) {
      // Shutdown is best effort.
    }
  }
}

String _absolute(String raw, Map<String, String> env) {
  var p = raw.trim();
  final userHome = env['HOME'] ?? Platform.environment['HOME'] ?? '';
  if (p == '~') p = userHome;
  if (p.startsWith('~/')) p = '$userHome${p.substring(1)}';
  return p.startsWith('/') ? p : '${Directory.current.path}/$p';
}

String? _envValue(Map<String, String> env, String name) {
  final v = (env[name] ?? '').trim();
  return v.isEmpty ? null : v;
}

String _parentOf(String path) {
  var p = path;
  while (p.length > 1 && p.endsWith('/')) {
    p = p.substring(0, p.length - 1);
  }
  final idx = p.lastIndexOf('/');
  if (idx <= 0) return '/';
  return p.substring(0, idx);
}

void _stderrLog(String message) => stderr.writeln(message);

/// Creates the general room and one `ws-` room per non-dot directory below `configRoot/workspaces` when missing and
/// returns only the newly created rooms in creation order; existing rooms are never modified, a missing or unreadable
/// workspaces dir and a failing room are logged through [log] (default stderr) and never thrown.
Future<List<Room>> seedRooms(RoomStore store, String configRoot, {void Function(String message)? log}) async {
  final write = log ?? _stderrLog;
  final existing = <String>{for (final r in await store.listRooms()) r.id};
  final created = <Room>[];

  Future<void> ensure(String? workspace) async {
    final label = workspace ?? kGeneralRoomId;
    try {
      final room = workspace == null ? await store.ensureRoom() : await store.ensureRoom(workspace: workspace);
      if (!existing.contains(room.id) && !created.any((r) => r.id == room.id)) created.add(room);
    } catch (e) {
      write('room seed: creating room $label failed: $e');
    }
  }

  await ensure(null);

  var root = configRoot.trim();
  while (root.length > 1 && root.endsWith('/')) {
    root = root.substring(0, root.length - 1);
  }
  final path = root == '/' ? '/workspaces' : '$root/workspaces';
  final dir = Directory(path);
  if (!dir.existsSync()) {
    write('room seed: no workspaces dir at $path; only the general room');
    return created;
  }
  final names = <String>[];
  try {
    for (final e in dir.listSync()) {
      if (e is! Directory) continue;
      final segments = e.path.split('/').where((s) => s.isNotEmpty).toList();
      if (segments.isEmpty) continue;
      final name = segments.last;
      if (name.startsWith('.')) continue;
      names.add(name);
    }
  } on FileSystemException catch (e) {
    write('room seed: cannot list workspaces dir $path: ${e.osError?.message ?? e.message}; only the general room');
    return created;
  }
  names.sort();
  for (final name in names) {
    await ensure(name);
  }
  return created;
}

/// Logs one line per HTTP request (`http METHOD path status ms`, path without the query string) to [out] and to
/// [debugLog]; a throwing handler is logged with status 500 and the error is rethrown. For streamed (SSE) responses the
/// ms is the time until the response object was returned. Without [out] the line reaches stdout once through the
/// sink of [debugLog].
shelf.Middleware requestLogMiddleware(RoomDebugLog debugLog, {void Function(String line)? out}) {
  void emit(String line) {
    try {
      out?.call(line);
      debugLog.add(line);
    } catch (_) {
      // Logging never breaks a request.
    }
  }

  return (shelf.Handler inner) {
    return (shelf.Request request) async {
      final watch = Stopwatch()..start();
      final path = request.requestedUri.path;
      try {
        final response = await inner(request);
        emit(requestLogLine(request.method, path, response.statusCode, watch.elapsedMilliseconds));
        return response;
      } catch (_) {
        emit(requestLogLine(request.method, path, 500, watch.elapsedMilliseconds));
        rethrow;
      }
    };
  };
}

/// Starts the Gantry API in this process and returns the running server; the /room/* routes (room store, RoomRouter)
/// are built and mounted only when [roomEnabled] is true - the default false opens no `ROOM_DB_URL` connection and gives
/// exactly the pre-room route set. With a connected store the general room and one room per workspace are seeded and
/// call records older than `kCallRecordRetention` lose their stored request body (their metadata is kept). With env
/// `GANTRY_UI_DIR` set the built room UI is served from that directory at / (index.html fallback for unmatched GETs).
/// Never calls exit, never sets exitCode and never watches signals; a short token throws ArgumentError, a bad machine
/// file StateError. One line per HTTP request is always written to stdout and the debug ring buffer; [logRequestLines]
/// is kept for compatibility only. [log] receives startup notes such as boot recovery and missing voice docs (the
/// voice doc check runs on every room-enabled start, also when the room store does not connect).
Future<StartedServer> startGantryServer(
  ServerConfig config, {
  Spawner? spawner,
  bool startSupervisor = true,
  Map<String, StructuredProvider>? providers,
  bool logRequestLines = false,
  void Function(String message)? log,
  bool roomEnabled = false,
}) async {
  final env = config.environment;
  final auth = ServerAuth(config.token, secureCookie: config.secureCookie);
  final debugLog = RoomDebugLog();

  final configRoot = _absolute(config.configRoot, env);
  final machinePath = _absolute(
    config.machineFile ?? _envValue(env, 'GANTRY_MACHINE') ?? '$configRoot/machine/machine.yaml',
    env,
  );
  final issues = <ValidationIssue>[];
  final map = loadConfigMap(machinePath, issues);
  final machine = map == null ? null : MachineConfig.fromMap(map, machinePath, issues);
  if (machine == null || issues.any((i) => i.isError)) {
    final lines = issues.where((i) => i.isError).map((i) => i.toLabeledString()).join('; ');
    throw StateError('cannot load the machine file $machinePath: ${lines.isEmpty ? 'unusable' : lines}');
  }

  final home = _absolute(config.homeOverride ?? _envValue(env, 'GANTRY_HOME') ?? machine.home, env);
  final queue = RunQueue(home: home, environment: env);
  final recovered = await queue.bootRecovery();
  if (recovered.isNotEmpty) {
    log?.call('boot recovery: ${recovered.length} run(s) interrupted: ${recovered.join(', ')}');
  }

  final supervisor = Supervisor(
    queue: queue,
    machine: machine,
    configRoot: configRoot,
    machineFile: machinePath,
    spawner: spawner,
    environment: env,
  );
  if (startSupervisor) supervisor.start();

  RoomStore? store;
  String? reason;
  shelf.Handler? roomHandler;
  if (roomEnabled) {
    final url = config.roomDbUrl;
    if (url == null) {
      reason = '$kRoomDbUrlEnv not set';
    } else {
      try {
        store = await PostgresRoomStore.connect(url);
      } catch (error) {
        store = null;
        reason = '${error.runtimeType}: ${error is ArgumentError ? error.message : error}';
      }
    }

    final connected = store;
    if (connected != null) {
      try {
        final created = await seedRooms(connected, configRoot, log: debugLog.add);
        debugLog.add(
          created.isEmpty
              ? 'room seed: all rooms present'
              : 'room seed: created ${created.length} room(s): ${created.map((r) => r.id).join(', ')}',
        );
      } catch (e) {
        debugLog.add('room seed: failed, the server continues without seeding: $e');
      }
      try {
        final pruned = await pruneCallRequests(
          connected,
          olderThan: DateTime.now().toUtc().subtract(kCallRecordRetention),
        );
        final line = 'room call record requests pruned: $pruned';
        log?.call(line);
        debugLog.add(line);
      } catch (e) {
        final line = 'room call record prune failed: $e';
        if (log != null) {
          log(line);
        } else {
          stderr.writeln(line);
        }
        debugLog.add(line);
      }
    }

    RoomService? service;
    SpendService? spend;
    if (connected != null) {
      final built = _buildRoomService(
        store: connected,
        configRoot: configRoot,
        home: home,
        machine: machine,
        machinePath: machinePath,
        environment: env,
        providers: providers,
        debugLog: debugLog,
        log: log,
        queue: queue,
      );
      service = built.service;
      spend = built.spend;
    } else {
      _checkVoiceDocsWithoutStore(
        configRoot: configRoot,
        home: home,
        environment: env,
        debugLog: debugLog,
        log: log,
      );
    }
    final room = RoomRouter(
      auth: auth,
      queue: queue,
      service: service,
      debugLog: debugLog,
      redactor: service?.redactor ?? RoomRedactor.fromEnvironment(env),
      spend: spend,
    );
    roomHandler = room.handler;
  } else {
    reason = kRoomDisabledReason;
  }
  final uiDir = uiDirFromEnvironment(env);
  if (uiDir != null) {
    void note(String line) {
      if (log != null) {
        log(line);
      } else {
        stderr.writeln(line);
      }
    }

    note('serving room UI from $uiDir');
    if (!Directory(uiDir).existsSync()) {
      note('warning: GANTRY_UI_DIR $uiDir does not exist - the room UI cannot be served');
    } else if (!File('$uiDir/index.html').existsSync()) {
      note('warning: GANTRY_UI_DIR $uiDir has no index.html - the room UI fallback answers 404');
    }
  }
  final api = GantryApi(
    queue: queue,
    auth: auth,
    configRoot: configRoot,
    supervisor: supervisor,
    machineFile: machinePath,
    roomHandler: roomHandler,
    uiDir: uiDir,
  );
  final handler = const shelf.Pipeline().addMiddleware(requestLogMiddleware(debugLog)).addHandler(api.handler);

  final HttpServer server;
  try {
    server = await shelf_io.serve(handler, config.bindAddress, config.port);
  } catch (_) {
    supervisor.stop();
    await store?.close();
    rethrow;
  }
  return StartedServer(
    server: server,
    supervisor: supervisor,
    roomStoreAvailable: store != null,
    roomStoreReason: store == null ? reason : null,
    store: store,
    debugLog: debugLog,
  );
}

String _escapeRegExp(String literal) =>
    literal.replaceAllMapped(RegExp(r'[.*+?^${}()|[\]\\]'), (m) => '\\${m[0]}');

void _reportVoiceDocs(VoiceCaller caller, RoomDebugLog debugLog, void Function(String message)? log) {
  try {
    for (final line in voiceDocCheckLines(caller)) {
      log?.call(line);
      debugLog.add(line);
    }
  } catch (e) {
    debugLog.add('room: checking the voice docs failed: $e');
  }
}

void _checkVoiceDocsWithoutStore({
  required String configRoot,
  required String home,
  required Map<String, String> environment,
  required RoomDebugLog debugLog,
  void Function(String message)? log,
}) {
  try {
    final projectsRoot = _absolute(
      _envValue(environment, 'GANTRY_PROJECTS_ROOT') ?? _parentOf(configRoot),
      environment,
    );
    final caller = VoiceCaller(
      config: VoiceConfig.load(configRoot),
      providers: const <String, StructuredProvider>{},
      roots: PathRoots([projectsRoot, home]),
    );
    _reportVoiceDocs(caller, debugLog, log);
  } catch (e) {
    debugLog.add('room: checking the voice docs failed: $e');
  }
}

({RoomService service, SpendService spend}) _buildRoomService({
  required RoomStore store,
  required String configRoot,
  required String home,
  required MachineConfig machine,
  required String machinePath,
  required Map<String, String> environment,
  Map<String, StructuredProvider>? providers,
  required RoomDebugLog debugLog,
  void Function(String message)? log,
  required RunQueue queue,
}) {
  final voices = VoiceConfig.load(configRoot);
  final settings = voices.settings;
  final projectsRoot = _absolute(_envValue(environment, 'GANTRY_PROJECTS_ROOT') ?? _parentOf(configRoot), environment);
  final roots = PathRoots([projectsRoot, home]);
  final built = providers ?? buildProviders(machine, environment).providers;
  final caller = VoiceCaller(config: voices, providers: built, machine: machine, roots: roots);
  _reportVoiceDocs(caller, debugLog, log);
  final prices = PriceTable.defaults().merge(machine.prices);
  final spendReader = RunSpendReader(home: home, prices: prices);
  final spend = SpendService(store: store, runs: spendReader, prices: prices);
  final redactor = RoomRedactor.fromEnvironment(environment);
  final denyPatterns = identical(settings.denyPatterns, kDefaultDenyPatterns)
      ? null
      : [for (final p in settings.denyPatterns) _escapeRegExp(p)];
  final service = RoomService(
    store: store,
    voices: voices,
    caller: caller,
    assembler: ContextAssembler(store),
    condenser: Condenser(
      store,
      roomVoiceInvoke(caller, debugLog: debugLog, prices: prices, store: store, redactor: redactor),
      invokeForRoom: roomVoiceInvokeFor(caller, debugLog: debugLog, prices: prices, store: store, redactor: redactor),
    ),
    recallTools: RecallTools(store, roots, maxChars: settings.toolResultChars),
    tools: RoomTools(
      roots: roots,
      runs: RunReaders(home: home),
      environment: environment,
      spend: roomSpendReader(spend),
      maxChars: settings.toolResultChars,
    ),
    inbox: EscalationInbox(home: home, store: store),
    actions: RoomActions(
      store: store,
      home: home,
      configRoot: configRoot,
      machineFile: machinePath,
      environment: environment,
      commandTimeout: settings.commandTimeout,
      writeRoots: settings.writeRoots,
      readRoots: roots,
      denyPatterns: denyPatterns,
      redactor: redactor,
      queue: queue,
      actionOutputChars: settings.actionOutputChars,
    ),
    debugLog: debugLog,
    prices: prices,
    redactor: redactor,
    imageCapable: (spec) {
      final route = spec.route;
      if (route == null) return false;
      return settings.imageCapable(route, providerKind: machine.providers[route.providerId]?.kind ?? '');
    },
  );
  return (service: service, spend: spend);
}
