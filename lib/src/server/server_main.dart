import 'dart:io';

import 'server_start.dart';
import 'supervisor.dart' show Spawner;

String _absolute(String raw) {
  final p = raw.trim();
  return p.startsWith('/') ? p : '${Directory.current.path}/$p';
}

/// The start logic of `bin/server.dart`: resolves config root, machine, home, PORT (default 8080) and token from the
/// option values and [environment], starts `startGantryServer` on 0.0.0.0 with `roomEnabled` false (no /room routes) and
/// logs the startup lines. Never calls exit, never sets exitCode and never watches signals; a short token throws
/// ArgumentError, a bad machine file StateError. [startSupervisor] and [spawner] are test seams.
Future<StartedServer> startServerMain({
  String? configRoot,
  String? machine,
  String? home,
  String? port,
  Map<String, String>? environment,
  bool startSupervisor = true,
  Spawner? spawner,
  void Function(String message)? log,
}) async {
  final env = environment ?? Platform.environment;
  final void Function(String message) out = log ?? (String m) => stdout.writeln(m);
  String? pick(String? option, String envName) {
    if (option != null && option.trim().isNotEmpty) return option.trim();
    final e = env[envName];
    return e != null && e.trim().isNotEmpty ? e.trim() : null;
  }

  final root = _absolute(pick(configRoot, 'GANTRY_CONFIG_ROOT') ?? Directory.current.path);
  final machinePath = _absolute(pick(machine, 'GANTRY_MACHINE') ?? '$root/machine/machine.yaml');
  final homeRaw = pick(home, 'GANTRY_HOME');
  final portValue = int.tryParse(pick(port, 'PORT') ?? '') ?? 8080;

  final started = await startGantryServer(
    ServerConfig(
      configRoot: root,
      machineFile: machinePath,
      homeOverride: homeRaw == null ? null : _absolute(homeRaw),
      bindAddress: InternetAddress.anyIPv4.address,
      port: portValue,
      token: env['GANTRY_SERVER_TOKEN'] ?? '',
      secureCookie: (env['GANTRY_PUBLIC_URL'] ?? '').trim().startsWith('https://'),
      environment: env,
    ),
    spawner: spawner,
    startSupervisor: startSupervisor,
    logRequestLines: true,
    log: out,
    roomEnabled: false,
  );
  out('Gantry server listening on port ${started.server.port} (config root $root)');
  out('room: disabled');
  return started;
}
