import 'dart:io';

import 'package:args/args.dart';
import 'package:ohlhof_software_gantry/src/server/server_start.dart';

String _absolute(String raw) {
  final p = raw.trim();
  return p.startsWith('/') ? p : '${Directory.current.path}/$p';
}

/// Thin entry point of the Gantry server: resolves config root, machine, home and PORT (default 8080) and starts the
/// shared `startGantryServer` on 0.0.0.0 (boot recovery, supervisor, API plus room routes).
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
  final homeRaw = pick('home', 'GANTRY_HOME');
  final port = int.tryParse(pick('port', 'PORT') ?? '') ?? 8080;

  final StartedServer started;
  try {
    started = await startGantryServer(
      ServerConfig(
        configRoot: configRoot,
        machineFile: machinePath,
        homeOverride: homeRaw == null ? null : _absolute(homeRaw),
        bindAddress: InternetAddress.anyIPv4.address,
        port: port,
        token: env['GANTRY_SERVER_TOKEN'] ?? '',
        secureCookie: (env['GANTRY_PUBLIC_URL'] ?? '').trim().startsWith('https://'),
        environment: env,
      ),
      logRequestLines: true,
      log: stdout.writeln,
    );
  } on ArgumentError catch (e) {
    stderr.writeln('refusing to start: ${e.message}');
    exitCode = 78;
    return;
  } on StateError catch (e) {
    stderr.writeln(e.message);
    exitCode = 2;
    return;
  }
  final server = started.server;
  stdout.writeln('Gantry server listening on port ${server.port} (config root $configRoot)');
  stdout.writeln(
    started.roomStoreAvailable
        ? 'room store: available'
        : 'room store: unavailable (${started.roomStoreReason ?? 'unknown reason'})',
  );

  try {
    ProcessSignal.sigterm.watch().listen((_) async {
      await started.close();
      exit(0);
    });
  } catch (_) {
    // SIGTERM watching is unsupported on this platform.
  }
}
