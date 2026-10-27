/// Honest request token estimates and the size limits of review and provider
/// calls: a configurable characters-per-token ratio (default 2.2, measured
/// 10-23: 2,447,503 chars counted as 1,024,444 tokens), the review budget per
/// touched unit, the review input warning limit and the default input limit of a route.
library;

/// The default characters-per-token ratio of request estimates.
const double kDefaultCharsPerToken = 2.2;

/// The default estimated input budget of one review mapper call (one touched unit).
const int kDefaultReviewBudgetTokens = 700000;

/// The default input estimate of one review mapper call above which doctor and the review step warn.
const int kDefaultReviewWarnTokens = 500000;

/// The fixed allowance for everything a mapper prompt carries besides code (instructions, intent, decisions, plan
/// overview, diff and gate summaries); a documented heuristic, not measured.
const int kReviewPromptAllowanceTokens = 20000;

/// The default input limit of a route in tokens.
const int kDefaultInputLimitTokens = 1000000;

/// The ratio actually used: [charsPerToken] when finite and positive, else the default.
double effectiveCharsPerToken(double charsPerToken) =>
    charsPerToken.isFinite && charsPerToken > 0 ? charsPerToken : kDefaultCharsPerToken;

/// Estimated tokens of [chars] characters: `chars / ratio` rounded up (0 for no chars); an invalid ratio uses the default.
int estimateTokensForChars(int chars, {double charsPerToken = kDefaultCharsPerToken}) {
  if (chars <= 0) return 0;
  final ratio = effectiveCharsPerToken(charsPerToken);
  return (chars / ratio - 1e-9).ceil();
}

/// Estimated tokens of [text] with [charsPerToken].
int estimateTextTokens(String text, {double charsPerToken = kDefaultCharsPerToken}) =>
    estimateTokensForChars(text.length, charsPerToken: charsPerToken);

/// Estimated tokens of all [texts] together: the lengths are summed first, then estimated once.
int estimateTextsTokens(Iterable<String> texts, {double charsPerToken = kDefaultCharsPerToken}) {
  var chars = 0;
  for (final t in texts) {
    chars += t.length;
  }
  return estimateTokensForChars(chars, charsPerToken: charsPerToken);
}

/// The effective review budget: the positive run-file value, else the positive machine value, else the default.
int resolveReviewBudgetTokens({int? runValue, int? machineValue}) {
  if (runValue != null && runValue > 0) return runValue;
  if (machineValue != null && machineValue > 0) return machineValue;
  return kDefaultReviewBudgetTokens;
}

/// The effective review input warning limit: the positive machine value, else the default.
int resolveReviewWarnTokens({int? machineValue}) {
  if (machineValue != null && machineValue > 0) return machineValue;
  return kDefaultReviewWarnTokens;
}

/// Estimated input tokens of one review mapper call: unit files in full plus the surface of the other units at
/// [charsPerToken], plus [allowanceTokens]; negative values count as 0.
int estimateReviewInputTokens({
  required int unitChars,
  required int surfaceChars,
  double charsPerToken = kDefaultCharsPerToken,
  int allowanceTokens = kReviewPromptAllowanceTokens,
}) {
  final u = unitChars < 0 ? 0 : unitChars;
  final s = surfaceChars < 0 ? 0 : surfaceChars;
  final a = allowanceTokens < 0 ? 0 : allowanceTokens;
  return estimateTokensForChars(u + s, charsPerToken: charsPerToken) + a;
}
