import 'dart:io';

import 'package:args/args.dart';
import 'package:ohlhof_software_gantry/src/server/server_main.dart';
import 'package:ohlhof_software_gantry/src/server/server_start.dart';

String? _opt(ArgResults opts, String name) {
  final v = opts[name];
  return v is String ? v : null;
}

/// Thin entry point of the Gantry server: parses the options and starts the API and supervisor on 0.0.0.0 via
/// `startServerMain` (config root, machine, home, PORT default 8080) without /room routes.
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

  final StartedServer started;
  try {
    started = await startServerMain(
      configRoot: _opt(opts, 'config-root'),
      machine: _opt(opts, 'machine'),
      home: _opt(opts, 'home'),
      port: _opt(opts, 'port'),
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

  try {
    ProcessSignal.sigterm.watch().listen((_) async {
      await started.close();
      exit(0);
    });
  } catch (_) {
    // SIGTERM watching is unsupported on this platform.
  }
}
