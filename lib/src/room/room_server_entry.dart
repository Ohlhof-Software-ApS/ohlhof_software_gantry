import 'dart:io';

import 'package:ohlhof_software_ai_core/providers.dart' show StructuredProvider;
import 'package:ohlhof_software_ai_core/usage.dart' show PriceTable;
import 'package:postgres/postgres.dart' show Sql;
import 'package:shelf/shelf.dart' show Handler;

import '../server/server_start.dart' show RoomServerContext, RoomServerHooks;
import 'condenser.dart';
import 'context_assembler.dart';
import 'escalation_inbox.dart';
import 'path_roots.dart';
import 'postgres_room_store.dart';
import 'recall_tools.dart';
import 'room_actions.dart';
import 'room_debug_log.dart';
import 'room_models.dart' show Room, kGeneralRoomId;
import 'room_redactor.dart';
import 'room_router.dart';
import 'room_service.dart';
import 'room_store.dart';
import 'room_tools.dart';
import 'run_readers.dart';
import 'run_spend_reader.dart';
import 'spend_service.dart';
import 'voice_caller.dart';
import 'voice_config.dart';

/// How long the stored request body of a voice call record is kept; older records keep all metadata and lose only the request at server start.
const Duration kCallRecordRetention = Duration(days: 30);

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

void _stderrLog(String message) => stderr.writeln(message);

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

/// The room-side entry of `gantry serve` (matches `RoomHandlerBuilder`): connects the room store from `ROOM_DB_URL`
/// (migrations included), seeds the rooms, prunes old call request bodies, builds the room service and returns the
/// RoomRouter handler; the voice docs are checked on every start, also without a store. Store availability and its
/// reason are reported through [hooks], and an opened store is closed through `hooks.onClose`.
Future<Handler> buildRoomHandler(RoomServerContext context, RoomServerHooks hooks) async {
  final env = context.environment;
  final debugLog = context.debugLog;
  final log = context.log;

  RoomStore? store;
  String? reason;
  final url = PostgresRoomStore.urlFromEnv(env);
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
    hooks.onClose(() => connected.close());
    try {
      final created = await seedRooms(connected, context.configRoot, log: debugLog.add);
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
    final built = _buildRoomService(context, connected);
    service = built.service;
    spend = built.spend;
  } else {
    _checkVoiceDocsWithoutStore(context);
  }
  final room = RoomRouter(
    auth: context.auth,
    queue: context.queue,
    service: service,
    debugLog: debugLog,
    redactor: service?.redactor ?? RoomRedactor.fromEnvironment(env),
    spend: spend,
  );
  hooks.setStatus(connected != null, connected == null ? reason : null, store: connected);
  return room.handler;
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

void _checkVoiceDocsWithoutStore(RoomServerContext context) {
  final environment = context.environment;
  try {
    final projectsRoot = _absolute(
      _envValue(environment, 'GANTRY_PROJECTS_ROOT') ?? _parentOf(context.configRoot),
      environment,
    );
    final caller = VoiceCaller(
      config: VoiceConfig.load(context.configRoot),
      providers: const <String, StructuredProvider>{},
      roots: PathRoots([projectsRoot, context.home]),
    );
    _reportVoiceDocs(caller, context.debugLog, context.log);
  } catch (e) {
    context.debugLog.add('room: checking the voice docs failed: $e');
  }
}

({RoomService service, SpendService spend}) _buildRoomService(RoomServerContext context, RoomStore store) {
  final configRoot = context.configRoot;
  final home = context.home;
  final machine = context.machine;
  final environment = context.environment;
  final debugLog = context.debugLog;
  final voices = VoiceConfig.load(configRoot);
  final settings = voices.settings;
  final projectsRoot = _absolute(_envValue(environment, 'GANTRY_PROJECTS_ROOT') ?? _parentOf(configRoot), environment);
  final roots = PathRoots([projectsRoot, home]);
  final caller = VoiceCaller(config: voices, providers: context.providers, machine: machine, roots: roots);
  _reportVoiceDocs(caller, debugLog, context.log);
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
      machineFile: context.machinePath,
      environment: environment,
      commandTimeout: settings.commandTimeout,
      writeRoots: settings.writeRoots,
      readRoots: roots,
      denyPatterns: denyPatterns,
      redactor: redactor,
      queue: context.queue,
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
