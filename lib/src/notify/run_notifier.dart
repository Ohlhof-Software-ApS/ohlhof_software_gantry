import '../engine/run_state.dart';

/// The notification kinds a run file can list under `notify`.
abstract final class NotifyKind {
  /// The run succeeded.
  static const String done = 'done';

  /// The run failed.
  static const String failed = 'failed';

  /// A human must answer an escalation.
  static const String needsYou = 'needs_you';

  /// Every kind.
  static const List<String> all = [done, failed, needsYou];
}

/// Tells a human about a run (mail in WP12). The engine only calls it for
/// kinds listed in the run file's `notify`.
abstract class RunNotifier {
  /// Sends a [kind] notification about [state].
  Future<void> notify(String kind, RunState state, String summary);
}

/// A notifier that sends nothing.
class NoOpRunNotifier implements RunNotifier {
  /// Creates a no-op notifier.
  const NoOpRunNotifier();

  @override
  Future<void> notify(String kind, RunState state, String summary) async {}
}
