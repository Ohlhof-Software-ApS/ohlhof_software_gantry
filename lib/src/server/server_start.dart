import 'dart:async';
import 'dart:io';

import 'package:ohlhof_software_ai_core/providers.dart' show StructuredProvider;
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
import '../room/room_router.dart';
import '../room/room_service.dart';
import '../room/room_store.dart';
import '../room/room_tools.dart';
import '../room/run_readers.dart';
import '../room/voice_caller.dart';
import '../room/voice_config.dart';
import 'api_router.dart';
import 'auth.dart';
import 'run_queue.dart';
import 'supervisor.dart';

/// The room store reason reported when the room is not enabled.
const String kRoomDisabledReason = 'room disabled';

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
  /// Creates the record.
  StartedServer({
    required this.server,
    this.supervisor,
    required this.roomStoreAvailable,
    this.roomStoreReason,
    this.store,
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

/// Starts the Gantry API in this process and returns the running server; the /room/* routes (room store, RoomRouter)
/// are built and mounted only when [roomEnabled] is true - the default false opens no `ROOM_DB_URL` connection and gives
/// exactly the pre-room route set. Never calls exit, never sets exitCode and never watches signals; a short token throws
/// ArgumentError, a bad machine file StateError. [logRequestLines] adds shelf request logging and [log] receives startup
/// notes such as boot recovery (both off by default).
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

    RoomService? service;
    if (store != null) {
      service = _buildRoomService(
        store: store,
        configRoot: configRoot,
        home: home,
        machine: machine,
        machinePath: machinePath,
        environment: env,
        providers: providers,
      );
    }
    final room = RoomRouter(auth: auth, queue: queue, service: service);
    roomHandler = room.handler;
  } else {
    reason = kRoomDisabledReason;
  }
  final api = GantryApi(
    queue: queue,
    auth: auth,
    configRoot: configRoot,
    supervisor: supervisor,
    machineFile: machinePath,
    roomHandler: roomHandler,
  );
  final handler = logRequestLines
      ? shelf.Pipeline().addMiddleware(shelf.logRequests()).addHandler(api.handler)
      : api.handler;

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
  );
}

RoomService _buildRoomService({
  required RoomStore store,
  required String configRoot,
  required String home,
  required MachineConfig machine,
  required String machinePath,
  required Map<String, String> environment,
  Map<String, StructuredProvider>? providers,
}) {
  final voices = VoiceConfig.load(configRoot);
  final built = providers ?? buildProviders(machine, environment).providers;
  final caller = VoiceCaller(config: voices, providers: built, machine: machine);
  final projectsRoot = _absolute(_envValue(environment, 'GANTRY_PROJECTS_ROOT') ?? _parentOf(configRoot), environment);
  final roots = PathRoots([projectsRoot, home]);
  return RoomService(
    store: store,
    voices: voices,
    caller: caller,
    assembler: ContextAssembler(store),
    condenser: Condenser(store, roomVoiceInvoke(caller)),
    recallTools: RecallTools(store, roots),
    tools: RoomTools(roots: roots, runs: RunReaders(home: home), environment: environment),
    inbox: EscalationInbox(home: home, store: store),
    actions: RoomActions(
      store: store,
      home: home,
      configRoot: configRoot,
      machineFile: machinePath,
      environment: environment,
    ),
  );
}
