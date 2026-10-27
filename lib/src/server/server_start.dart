import 'dart:io';

import 'package:ohlhof_software_ai_core/providers.dart' show StructuredProvider;
import 'package:shelf/shelf.dart' as shelf;
import 'package:shelf/shelf_io.dart' as shelf_io;

import '../config/machine_config.dart';
import '../config/validation.dart';
import '../config/yaml_loader.dart';
import '../engine/ai_wiring.dart' show buildProviders;
import 'api_router.dart';
import 'auth.dart';
import 'debug_log.dart';
import 'run_queue.dart';
import 'supervisor.dart';

/// The room store reason reported when the room is not enabled.
const String kRoomDisabledReason = 'room disabled';

const String _kRoomDbUrlEnv = 'ROOM_DB_URL';

/// The trimmed GANTRY_UI_DIR of [env], or null when unset or blank (no UI serving).
String? uiDirFromEnvironment(Map<String, String> env) {
  final v = (env['GANTRY_UI_DIR'] ?? '').trim();
  return v.isEmpty ? null : v;
}

/// What the room wiring needs from the server: queue, auth, config root, home, machine, machine path, environment, providers, log and the shared debug log.
class RoomServerContext {
  /// Creates the context.
  const RoomServerContext({
    required this.queue,
    required this.auth,
    required this.configRoot,
    required this.home,
    required this.machine,
    required this.machinePath,
    required this.environment,
    required this.providers,
    required this.log,
    required this.debugLog,
  });

  /// The file-based run queue of the server.
  final RunQueue queue;

  /// The token auth of the server.
  final ServerAuth auth;

  /// The absolute config root.
  final String configRoot;

  /// The resolved Gantry home.
  final String home;

  /// The loaded machine config.
  final MachineConfig machine;

  /// The resolved machine file path.
  final String? machinePath;

  /// The environment every component reads from.
  final Map<String, String> environment;

  /// The injected providers, or the providers built from the machine and the environment.
  final Map<String, StructuredProvider> providers;

  /// Startup note receiver (null: notes go only to the debug log, failures to stderr).
  final void Function(String message)? log;

  /// The shared ring buffer of request and voice-call lines.
  final RoomDebugLog debugLog;
}

/// The hooks the server hands to a room builder: store status reporting and close callbacks.
class RoomServerHooks {
  /// Creates hooks with available false, no reason, no store and no callbacks.
  RoomServerHooks();

  bool _available = false;
  String? _reason;
  Object? _store;
  final List<Future<void> Function()> _closeCallbacks = <Future<void> Function()>[];

  /// True when the room store reported itself available.
  bool get available => _available;

  /// Why the room store is unavailable (null when not reported).
  String? get reason => _reason;

  /// The opaque store object exposed as `StartedServer.store`.
  Object? get store => _store;

  /// The registered close callbacks in registration order (a copy).
  List<Future<void> Function()> get closeCallbacks => List.unmodifiable(_closeCallbacks);

  /// Records the room store availability, its reason and the optional opaque [store].
  void setStatus(bool available, String? reason, {Object? store}) {
    _available = available;
    _reason = reason;
    _store = store;
  }

  /// Registers a callback that `StartedServer.close` awaits.
  void onClose(Future<void> Function() callback) => _closeCallbacks.add(callback);
}

/// Builds the shelf handler of the /room/* routes from the server [context]; reports through [hooks].
typedef RoomHandlerBuilder = Future<shelf.Handler> Function(RoomServerContext context, RoomServerHooks hooks);

Future<void> _runCallbacks(List<Future<void> Function()> callbacks) async {
  for (final c in callbacks) {
    try {
      await c();
    } catch (_) {
      // Shutdown is best effort.
    }
  }
}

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
    final v = (environment[_kRoomDbUrlEnv] ?? '').trim();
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
  /// Creates the record; [debugLog] is the shared request and voice-call ring buffer (optional), [closeCallbacks] run after the server closed.
  StartedServer({
    required this.server,
    this.supervisor,
    required this.roomStoreAvailable,
    this.roomStoreReason,
    this.store,
    this.debugLog,
    List<Future<void> Function()> closeCallbacks = const [],
  }) : _closeCallbacks = List.unmodifiable(closeCallbacks);

  /// The bound HTTP server.
  final HttpServer server;

  /// The run supervisor (started or not).
  final Supervisor? supervisor;

  /// True when the room store is connected.
  final bool roomStoreAvailable;

  /// Why the room store is unavailable (null when available).
  final String? roomStoreReason;

  /// The opaque room store object reported by the room builder, if connected.
  final Object? store;

  /// The shared debug ring buffer of request and voice-call lines (null when not set).
  final RoomDebugLog? debugLog;

  final List<Future<void> Function()> _closeCallbacks;

  /// The base URI of the bound server.
  Uri get baseUri => Uri(scheme: 'http', host: server.address.address, port: server.port);

  /// Stops the supervisor, closes the server, then awaits every close callback in order; never throws.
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
    await _runCallbacks(_closeCallbacks);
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

/// Starts the Gantry API in this process and returns the running server; the /room/* routes are built by
/// [roomBuilder] and mounted only when it is given - without it no `ROOM_DB_URL` connection is opened and the route set
/// is exactly the pre-room one (reason `kRoomDisabledReason`). With env `GANTRY_UI_DIR` set the built room UI is served
/// from that directory at / (index.html fallback for unmatched GETs). Never calls exit, never sets exitCode and never
/// watches signals; a short token throws ArgumentError, a bad machine file StateError. One line per HTTP request is
/// always written to stdout and the debug ring buffer; [logRequestLines] is kept for compatibility only. [log]
/// receives startup notes such as boot recovery; the room builder receives it through its context.
Future<StartedServer> startGantryServer(
  ServerConfig config, {
  Spawner? spawner,
  bool startSupervisor = true,
  Map<String, StructuredProvider>? providers,
  bool logRequestLines = false,
  void Function(String message)? log,
  RoomHandlerBuilder? roomBuilder,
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

  final hooks = RoomServerHooks();
  shelf.Handler? roomHandler;
  String? reason;
  if (roomBuilder != null) {
    final context = RoomServerContext(
      queue: queue,
      auth: auth,
      configRoot: configRoot,
      home: home,
      machine: machine,
      machinePath: machinePath,
      environment: env,
      providers: providers ?? buildProviders(machine, env).providers,
      log: log,
      debugLog: debugLog,
    );
    try {
      roomHandler = await roomBuilder(context, hooks);
    } catch (_) {
      supervisor.stop();
      await _runCallbacks(hooks.closeCallbacks);
      rethrow;
    }
    reason = hooks.reason;
  } else {
    reason = kRoomDisabledReason;
  }
  final available = roomBuilder != null && hooks.available;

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
    await _runCallbacks(hooks.closeCallbacks);
    rethrow;
  }
  return StartedServer(
    server: server,
    supervisor: supervisor,
    roomStoreAvailable: available,
    roomStoreReason: available ? null : reason,
    store: hooks.store,
    debugLog: debugLog,
    closeCallbacks: hooks.closeCallbacks,
  );
}
