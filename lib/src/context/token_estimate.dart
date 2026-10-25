/// Honest request token estimates and the size limits of review and provider
/// calls: a configurable characters-per-token ratio (default 2.2, measured
/// 10-23: 2,447,503 chars counted as 1,024,444 tokens), the review budget per
/// touched unit and the default input limit of a route.
library;

/// The default characters-per-token ratio of request estimates.
const double kDefaultCharsPerToken = 2.2;

/// The default estimated input budget of one review mapper call (one touched unit).
const int kDefaultReviewBudgetTokens = 700000;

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
