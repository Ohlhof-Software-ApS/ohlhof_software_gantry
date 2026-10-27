import 'package:gantry_platform_base/gantry_platform_base.dart';
import 'package:gantry_platform_upper/gantry_platform_upper.dart';
import 'package:ohlhof_software_ai_core/call.dart' show StructuredCallPart;
import 'package:ohlhof_software_ai_core/schema.dart';

import 'implement_parts.dart';

/// Stage name of the bounded diagnosis call after a failed implement call.
const String kRescueDiagnoseStage = 'rescue_diagnose';

/// Cause recorded for an implement call that failed on a provider or transport failure (never diagnosed).
const String kProviderFailureCause = 'provider_failure';

/// The causes a failed implement attempt can carry; the diagnosis picks one of the first four, `provider_failure` is recorded only.
const List<String> kRescueCauses = ['open_decision', 'verification_spiral', 'too_large', 'other', kProviderFailureCause];

/// Chars of the failed call's raw tail the diagnosis sees.
const int kRescueTailChars = 8000;

/// Max chars of the handover block the next attempt of a work package receives (label included).
const int kHandoverMaxChars = 2000;

String _s(Object? v) => v == null || v is Map || v is List ? '' : '$v'.trim();

/// The label of the handover block for the failed [route] (`providerId:model`).
String handoverLabel(String route) => 'Previous attempt ($route) got stuck on:';

/// The handover block: the label, a newline and [body] trimmed so the whole block is at most [kHandoverMaxChars];
/// with [fromTail] the END of the body is kept, otherwise its start.
String buildHandoverBlock(String route, String body, {bool fromTail = false}) {
  final label = handoverLabel(route);
  if (label.length >= kHandoverMaxChars) return label.substring(0, kHandoverMaxChars);
  final room = kHandoverMaxChars - label.length - 1;
  var text = body.trim();
  if (text.length > room) {
    text = fromTail ? text.substring(text.length - room) : text.substring(0, room);
  }
  return '$label\n$text';
}

/// The handover body of a diagnosis: `cause: X` on one line, then the sticking point.
String diagnosisHandoverBody(RescueDiagnosis d) => 'cause: ${d.cause}\n${d.stickingPoint}';

const String _kRescueInstructions = '''
$kGantryPreamble
[context]
This is a DIAGNOSIS of a failed implement call. The implement call of the work package below exhausted its output budget (or degenerated into a loop) without producing an answer. The prompt contains the run intent, the binding decisions, the work package (title, goal, files, details, acceptance) and the TAIL of the failed call's raw response - usually its reasoning.
[/context]
[goal]
Find out what consumed the budget and name the sticking point, so the next attempt of the same work package (possibly on another model) can avoid it.
[/goal]
[tasks]
- cause: open_decision (the model kept weighing an undecided design choice) | verification_spiral (it kept re-verifying library or language semantics) | too_large (the package is simply too much output for one answer) | other.
- stickingPoint: 1-5 sentences naming the loop or the undecided question you see in the tail, written for the next model so it can avoid it (for an open decision: name the simplest choice and tell it to take it and move on).
- Keep the whole answer including your reasoning well under the budget the prompt states. Do not write code and do not re-verify anything yourself.
[/tasks]
[output]
cause => open_decision | verification_spiral | too_large | other;
stickingPoint => 1-5 sentences for the next model;
[/output]
''';

/// The parsed answer of a diagnosis call: cause plus sticking point.
class RescueDiagnosis {
  /// Creates a diagnosis.
  const RescueDiagnosis({this.cause = 'other', this.stickingPoint = ''});

  /// Parses the model JSON; an unknown cause (or `provider_failure`) becomes other.
  factory RescueDiagnosis.parse(Map<String, dynamic> json) {
    final cause = _s(json['cause']).toLowerCase();
    final known = kRescueCauses.contains(cause) && cause != kProviderFailureCause;
    return RescueDiagnosis(cause: known ? cause : 'other', stickingPoint: _s(json['stickingPoint']));
  }

  /// open_decision | verification_spiral | too_large | other.
  final String cause;

  /// The loop or undecided question seen in the tail, written for the next model.
  final String stickingPoint;
}

/// Stage `rescue_diagnose`: the WP plus the failed reasoning tail -> cause and sticking point.
class RescuePart implements StructuredCallPart {
  /// Creates the part.
  const RescuePart();

  @override
  String get systemInstructions => _kRescueInstructions;

  @override
  List<JsonProperty> get properties => [StringProperty('cause'), StringProperty('stickingPoint')];

  @override
  String get outputName => 'gantry_rescue_diagnose';

  @override
  String get outputDescription =>
      'Diagnosis of an implement call that exhausted its output: the cause and the sticking point for the next attempt.';

  /// The diagnosis input: intent, decisions block, the WP block, the last [kRescueTailChars] of [tail] and the budget.
  static String buildInput({
    required String intent,
    required PlanWorkPackage wp,
    required String tail,
    List<RunDecision> decisions = const [],
    PlanConfig? plan,
    String failureCode = '',
    int budgetTokens = 0,
  }) {
    final cut = tail.length > kRescueTailChars ? tail.substring(tail.length - kRescueTailChars) : tail;
    final sb = StringBuffer()
      ..writeln('### RUN INTENT ###')
      ..writeln(intent.trim().isEmpty ? '(none)' : intent.trim())
      ..writeln('### END RUN INTENT ###');
    writeDecisionBlock(sb, decisions);
    sb
      ..writeln()
      ..writeln('### THE WORK PACKAGE WHOSE IMPLEMENT CALL FAILED ###')
      ..write(
        ImplementPart.wpBlock(wp, covered: ImplementPart.coveredDecisions(wp, [...decisions, ...?plan?.decisions])),
      )
      ..writeln('### END WORK PACKAGE ###')
      ..writeln()
      ..writeln('### FAILURE ###')
      ..writeln(
        'The implement call ended ${failureCode.isEmpty ? 'without an answer' : failureCode} - its output budget was '
        'consumed (typically by reasoning) before any file was written.',
      )
      ..writeln('### END ###')
      ..writeln()
      ..writeln('### FAILED REASONING TAIL (last ${cut.length} chars of the raw response) ###')
      ..writeln(cut.trim().isEmpty ? '(the provider returned no raw response)' : cut)
      ..writeln('### END TAIL ###');
    if (budgetTokens > 0) {
      sb
        ..writeln()
        ..writeln('### OUTPUT BUDGET ###')
        ..writeln('Keep the whole answer including your reasoning well under $budgetTokens tokens.')
        ..writeln('### END ###');
    }
    return sb.toString();
  }
}
