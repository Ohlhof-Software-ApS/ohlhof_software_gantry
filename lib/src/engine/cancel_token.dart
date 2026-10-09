import 'dart:async';
import 'dart:io';

import 'package:ohlhof_software_ai_core/workspace.dart' show CancelSignal;

/// Thrown when work is abandoned because the run was cancelled.
class RunCancelled implements Exception {
  /// Creates the exception.
  const RunCancelled(this.reason);

  /// Why the run was cancelled.
  final String reason;

  @override
  String toString() => 'RunCancelled: $reason';
}

/// Cooperative cancellation of a run. Wraps the core [CancelSignal] (which
/// ShellRunner understands) and watches `<runFolder>/cancel.request` and,
/// in foreground runs, SIGINT.
class CancelToken {
  /// Creates a token around [signal] (a fresh one by default).
  CancelToken({CancelSignal? signal}) : signal = signal ?? CancelSignal();

  /// The core signal handed to ShellRunner and friends.
  final CancelSignal signal;

  /// Called once when cancellation happens (the engine emits cancel_requested).
  void Function(String reason)? onCancel;

  String? _reason;
  Timer? _timer;
  StreamSubscription<ProcessSignal>? _sigint;

  /// True once cancelled.
  bool get isCancelled => signal.isCancelled;

  /// Why the run was cancelled (null while not cancelled).
  String? get reason => _reason;

  /// Completes when cancelled.
  Future<void> get whenCancelled => signal.whenCancelled;

  /// Cancels (idempotent) and calls [onCancel] once.
  void cancel(String reason) {
    if (isCancelled) return;
    _reason = reason;
    signal.cancel();
    final callback = onCancel;
    if (callback == null) return;
    try {
      callback(reason);
    } catch (_) {
      // A listener must never break cancellation.
    }
  }

  /// Throws [RunCancelled] when cancelled.
  void throwIfCancelled() {
    if (isCancelled) throw RunCancelled(_reason ?? 'cancelled');
  }

  /// Starts watching [cancelRequestPath] every [pollInterval] and, with
  /// [listenSigint], Ctrl-C.
  void watch({
    String? cancelRequestPath,
    bool listenSigint = false,
    Duration pollInterval = const Duration(seconds: 2),
  }) {
    final path = cancelRequestPath;
    if (path != null) {
      if (File(path).existsSync()) {
        cancel('cancel.request file found');
      }
      _timer ??= Timer.periodic(pollInterval, (_) {
        if (File(path).existsSync()) cancel('cancel.request file found');
      });
    }
    if (listenSigint && _sigint == null) {
      try {
        _sigint = ProcessSignal.sigint.watch().listen((_) => cancel('SIGINT'));
      } catch (_) {
        // Signal watching is unsupported on this platform — the file still works.
      }
    }
  }

  /// Stops watching.
  Future<void> dispose() async {
    _timer?.cancel();
    _timer = null;
    await _sigint?.cancel();
    _sigint = null;
  }
}
