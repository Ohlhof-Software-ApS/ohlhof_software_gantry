// Blackboard keys shared between the engine, knowledge, steps, shell and room.
// They live here so platform code never has to import anything under steps.

/// Blackboard key of the review record written by the review step.
const String kReviewKey = 'review';

/// Blackboard key set to true when a human answered stop on a red review.
const String kReviewNeedsChangesKey = 'reviewNeedsChanges';

/// Blackboard key of the findings rejected for invalid citations; they are
/// listed in the REPORT.md appendix and never acted on.
const String kRejectedCitationsKey = 'rejectedCitations';
