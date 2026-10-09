import 'dart:io';

import 'package:ohlhof_software_gantry/src/cli/cli.dart';

/// Thin entry point of the `gantry` CLI.
Future<void> main(List<String> args) async {
  exitCode = await runCli(args);
}
