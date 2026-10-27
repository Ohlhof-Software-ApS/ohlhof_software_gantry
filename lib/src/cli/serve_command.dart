import 'dart:async';
import 'dart:io';

import '../room/room_server_entry.dart';
import '../server/auth.dart';
import '../server/server_start.dart';
import 'cli.dart';

/// `gantry serve`: hosts the Gantry API and the commando room in one process until SIGINT or SIGTERM.
class ServeCommand extends GantryCommand {
  /// Creates the command.
  ServeCommand(super.cli) {
    argParser
      ..addOption(
        'bind',
        defaultsTo: ServerConfig.defaultBind(Platform.environment),
        help: 'Bind address (env GANTRY_BIND, default 127.0.0.1).',
      )
      ..addOption('port', help: 'Port (env PORT, default 8080).');
  }

  /// Test seam: replaces the process environment the command reads (null = `Platform.environment`).
  static Map<String, String>? environmentOverride;

  /// Test seam: when set, the command awaits it with the started server instead of waiting for SIGINT or SIGTERM.
  static Future<void> Function(StartedServer server)? stopWhen;

  @override
  String get name => 'serve';

  @override
  String get description => 'Hosts the Gantry API and the commando room in one process.';

  @override
  Future<int> run() async {
    final env = environmentOverride ?? Platform.environment;
    final bind = (argResults!['bind'] as String?)?.trim();
    final bindAddress = bind == null || bind.isEmpty ? ServerConfig.defaultBind(env) : bind;
    final rawPort = (argResults!['port'] as String?)?.trim();
    final envPort = (env['PORT'] ?? '').trim();
    final portText = rawPort != null && rawPort.isNotEmpty ? rawPort : (envPort.isNotEmpty ? envPort : '8080');
    final port = int.tryParse(portText);
    if (port == null || port < 0 || port > 65535) usageException('invalid port "$portText"');

    final token = (env['GANTRY_SERVER_TOKEN'] ?? '').trim();
    if (token.length < ServerAuth.minTokenLength) {
      err.writeln(
        'refusing to start: GANTRY_SERVER_TOKEN must be set and at least ${ServerAuth.minTokenLength} characters',
      );
      return 78;
    }
    final secure = (env['GANTRY_PUBLIC_URL'] ?? '').trim().startsWith('https');

    final StartedServer started;
    try {
      started = await startGantryServer(
        ServerConfig(
          configRoot: configRoot,
          machineFile: machineFile,
          homeOverride: homeOverride,
          bindAddress: bindAddress,
          port: port,
          token: token,
          secureCookie: secure,
          environment: Map<String, String>.of(env),
        ),
        providers: cli.providers,
        roomBuilder: buildRoomHandler,
      );
    } on ArgumentError catch (e) {
      err.writeln('refusing to start: ${e.message}');
      return 78;
    } on StateError catch (e) {
      err.writeln(e.message);
      return 1;
    } catch (e) {
      err.writeln('gantry serve failed to start: $e');
      return 1;
    }

    out.writeln('gantry serve listening on http://$bindAddress:${started.server.port}');
    out.writeln(
      started.roomStoreAvailable ? 'room store: available' : 'room store: unavailable (${started.roomStoreReason})',
    );

    final stopHook = stopWhen;
    if (stopHook != null) {
      try {
        await stopHook(started);
      } finally {
        await started.close();
      }
      out.writeln('gantry serve stopped');
      return 0;
    }

    final stop = Completer<void>();
    final subscriptions = <StreamSubscription<ProcessSignal>>[];
    void done(ProcessSignal _) {
      if (!stop.isCompleted) stop.complete();
    }

    for (final signal in [ProcessSignal.sigint, ProcessSignal.sigterm]) {
      try {
        subscriptions.add(signal.watch().listen(done));
      } catch (_) {
        // Watching this signal is unsupported on this platform.
      }
    }
    await stop.future;
    for (final s in subscriptions) {
      await s.cancel();
    }
    await started.close();
    out.writeln('gantry serve stopped');
    return 0;
  }
}
