import 'dart:math' as math;

import '../config/run_config.dart' show StopRules;

/// What a loop should do after a fix round.
enum StopDecision {
  /// Keep going.
  proceed,

  /// The error count did not decrease for `noProgressRounds` rounds.
  stopNoProgress,

  /// The same set of errors appeared twice in a row.
  stopSameErrorTwice;

  /// True for both stop decisions.
  bool get isStop => this != proceed;
}

/// Pure loop bookkeeping for fix rounds and environment failures; the
/// caller decides stop vs. escalate from [StopRules.sameErrorTwice] and
/// [StopRules.envFailure].
class StopRuleTracker {
  /// Creates a tracker for [config].
  StopRuleTracker(this.config);

  /// The run's stop rules.
  final StopRules config;

  Set<String>? _previous;
  int _noProgress = 0;
  int _rounds = 0;
  final Set<String> _envSeen = <String>{};

  /// Fix rounds recorded so far.
  int get rounds => _rounds;

  /// Consecutive rounds without progress.
  int get noProgressRounds => _noProgress;

  /// Records the error signatures left after a fix round.
  StopDecision recordFixRound(Set<String> newSignatures) {
    _rounds++;
    final current = Set<String>.of(newSignatures);
    final previous = _previous;
    _previous = current;
    if (current.isEmpty) {
      _noProgress = 0;
      return StopDecision.proceed;
    }
    if (previous == null) return StopDecision.proceed;
    if (previous.length == current.length && previous.containsAll(current)) {
      return StopDecision.stopSameErrorTwice;
    }
    if (current.length >= previous.length) {
      _noProgress++;
      if (_noProgress >= config.noProgressRounds) return StopDecision.stopNoProgress;
    } else {
      _noProgress = 0;
    }
    return StopDecision.proceed;
  }

  /// True only the first time [signature] is seen.
  bool shouldEscalateEnv(String signature) => _envSeen.add(signature);

  /// Forgets the fix-round history (e.g. for the next work package).
  void resetFixRounds() {
    _previous = null;
    _noProgress = 0;
    _rounds = 0;
  }
}

/// The run's money against its estimate and the cost fuse. With an unknown
/// estimate (0) the fuse never trips.
class CostTracker {
  /// Creates a tracker.
  CostTracker({required this.estimateUsd, this.spentUsd = 0, required this.multiplier});

  /// The estimate.
  double estimateUsd;

  /// Money spent.
  double spentUsd;

  /// Current fuse multiple of the estimate.
  double multiplier;

  /// The spend above which the fuse trips.
  double get fuseLimitUsd => estimateUsd * multiplier;

  /// True when the spend exceeds the fuse limit.
  bool get isFuseTripped => estimateUsd > 0 && spentUsd > fuseLimitUsd;

  /// Adds a positive, finite [usd].
  void add(double usd) {
    if (usd.isFinite && usd > 0) spentUsd += usd;
  }

  /// Raises the fuse to the next whole multiple above the current spend
  /// (at least one more than now) and returns the new multiple.
  double raiseFuse() {
    final needed = estimateUsd > 0 ? (spentUsd / estimateUsd).floorToDouble() + 1 : multiplier + 1;
    multiplier = math.max(multiplier + 1, needed);
    return multiplier;
  }
}
