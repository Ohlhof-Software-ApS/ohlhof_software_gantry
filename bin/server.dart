import 'dart:async';
import 'dart:io';

import 'package:args/args.dart';
import 'package:ohlhof_software_gantry/gantry.dart';
import 'package:ohlhof_software_gantry/src/server/api_router.dart';
import 'package:ohlhof_software_gantry/src/server/auth.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart';

String _absolute(String raw) {
  final p = raw.trim();
  return p.startsWith('/') ? p : '${Directory.current.path}/$p';
}

/// Thin entry point of the Gantry server: machine, home, config root, boot
/// recovery, supervisor, shelf on PORT (default 8080).
Future<void> main(List<String> args) async {
  final parser = ArgParser()
    ..addOption('config-root', help: 'Config root (env GANTRY_CONFIG_ROOT).')
    ..addOption('machine', help: 'Machine file (env GANTRY_MACHINE).')
    ..addOption('home', help: 'Gantry home (env GANTRY_HOME, default machine.home).')
    ..addOption('port', help: 'Port (env PORT, default 8080).');
  ArgResults opts;
  try {
    opts = parser.parse(args);
  } on FormatException catch (e) {
    stderr.writeln('${e.message}\n${parser.usage}');
    exitCode = 64;
    return;
  }
  final env = Platform.environment;
  String? pick(String option, String envName) {
    final o = opts[option];
    if (o is String && o.trim().isNotEmpty) return o.trim();
    final e = env[envName];
    return e != null && e.trim().isNotEmpty ? e.trim() : null;
  }

  final configRoot = _absolute(pick('config-root', 'GANTRY_CONFIG_ROOT') ?? Directory.current.path);
  final machinePath = _absolute(pick('machine', 'GANTRY_MACHINE') ?? '$configRoot/machine/machine.yaml');
  final issues = <ValidationIssue>[];
  final map = loadConfigMap(machinePath, issues);
  final machine = map == null ? null : MachineConfig.fromMap(map, machinePath, issues);
  if (machine == null || issues.any((i) => i.isError)) {
    for (final i in issues) {
      stderr.writeln(i.toLabeledString());
    }
    exitCode = 2;
    return;
  }

  final ServerAuth auth;
  try {
    auth = ServerAuth(
      env['GANTRY_SERVER_TOKEN'] ?? '',
      secureCookie: (env['GANTRY_PUBLIC_URL'] ?? '').trim().startsWith('https://'),
    );
  } on ArgumentError catch (e) {
    stderr.writeln('refusing to start: ${e.message}');
    exitCode = 78;
    return;
  }

  final home = _absolute(pick('home', 'GANTRY_HOME') ?? machine.home);
  final queue = RunQueue(home: home);
  final recovered = await queue.bootRecovery();
  if (recovered.isNotEmpty) stdout.writeln('boot recovery: ${recovered.length} run(s) interrupted: ${recovered.join(', ')}');

  final supervisor = Supervisor(queue: queue, machine: machine, configRoot: configRoot, machineFile: machinePath)
    ..start();
  final api = GantryApi(
    queue: queue,
    auth: auth,
    configRoot: configRoot,
    supervisor: supervisor,
    machineFile: machinePath,
  );
  final handler = Pipeline().addMiddleware(logRequests()).addHandler(api.handler);
  final port = int.tryParse(pick('port', 'PORT') ?? '') ?? 8080;
  final server = await serve(handler, InternetAddress.anyIPv4, port);
  stdout.writeln('Gantry server listening on port ${server.port} (home $home, config root $configRoot)');

  try {
    ProcessSignal.sigterm.watch().listen((_) async {
      supervisor.stop();
      await server.close();
      exit(0);
    });
  } catch (_) {
    // SIGTERM watching is unsupported on this platform.
  }
}
