import 'package:ohlhof_software_ai_core/call.dart' show StructuredCallPart;
import 'package:ohlhof_software_ai_core/schema.dart';

import '../../config/plan_config.dart';
import '../../config/validation.dart';
import '../../context/decision_block.dart';
import '../../context/output_estimate.dart';
import '../../context/surface_map.dart';
import 'implement_parts.dart';

/// Stage name of the bounded rescue diagnosis call.
const String kRescueDiagnoseStage = 'rescue_diagnose';

/// The causes a rescue diagnosis can name.
const List<String> kRescueCauses = ['open_decision', 'verification_spiral', 'too_large', 'other'];

/// Chars of the failed call's raw tail the diagnosis sees.
const int kRescueTailChars = 8000;

/// Max chars of the decided approach.
const int kRescueApproachMaxChars = 600;

/// The extra instruction both rescue parts get.
const String kRescuePartInstruction = 'Decide and write. Do not re-verify library internals.';

/// Title suffix of the rescue scaffold part.
const String kRescueScaffoldTitleSuffix = ' (rescue scaffold)';

/// Title suffix of the rescue remainder part.
const String kRescueRemainderTitleSuffix = ' (rescue remainder)';

/// The approach recorded when the diagnosis names none.
const String kRescueDefaultApproach =
    'Establish the pattern in the scaffold part with the simplest working design, then do the rest the same way.';

/// The first line of the remainder part details of work package [wp].
String rescueRemainderLead(int wp) =>
    'Follow the approach established in WP ${wp}a; reuse it, do not re-derive or re-verify it; gates and tests verify behaviour.';

String _s(Object? v) => v == null || v is Map || v is List ? '' : '$v'.trim();

List<String> _paths(Object? raw) {
  final out = <String>[];
  if (raw is List) {
    for (final x in raw) {
      final p = normalizeRelPath(_s(x));
      if (p.isNotEmpty && !out.contains(p)) out.add(p);
    }
  }
  return out;
}

List<String> _ownedOf(List<String> files) {
  final out = <String>[];
  for (final f in files) {
    final p = normalizeRelPath(f);
    if (p.isNotEmpty && !out.contains(p)) out.add(p);
  }
  return out;
}

String _join(List<String> parts) => parts.where((p) => p.trim().isNotEmpty).map((p) => p.trim()).join('\n\n');

const String _kRescueInstructions = '''
$kGantryPreamble
[context]
This is a RESCUE diagnosis. The implement call of the work package below exhausted its output budget (or degenerated into a loop) without producing an answer. The prompt contains the run intent, the binding decisions, the work package (title, goal, files, details, acceptance), its owned files and the TAIL of the failed call's raw response - usually its reasoning.
[/context]
[goal]
Find out what consumed the budget, decide HOW the package is to be done, and split its owned files into a small scaffold part that establishes that approach and a remainder part that follows it - so two smaller implement calls can finish the package.
[/goal]
[tasks]
- cause: open_decision (the model kept weighing an undecided design choice) | verification_spiral (it kept re-verifying library or language semantics) | too_large (the package is simply too much output for one answer) | other.
- discovery: 1-3 sentences on what consumed the budget, naming the loop you see in the tail.
- approach: the decided way to do it, imperative, at most 600 chars. Decide the open question, name the pattern, never ask for verification.
- scaffold: files = the smallest set of owned files that establishes the approach (prefer one source file plus its test); details = what exactly to write in them.
- remainder: files = every other owned file; details = how they follow the scaffold.
- scaffold.files and remainder.files together are exactly the owned files, each file in exactly one of them; the scaffold is never empty.
- Keep the whole answer including your reasoning well under the budget the prompt states. Do not write code and do not re-verify anything yourself.
[/tasks]
[output]
cause => open_decision | verification_spiral | too_large | other;
discovery => 1-3 sentences;
approach => imperative, at most 600 chars;
scaffold => files, details;
remainder => files, details;
[/output]
''';

/// One part of a rescue diagnosis: its owned files and its details.
class RescuePartPlan {
  /// Creates a part plan.
  const RescuePartPlan({this.files = const [], this.details = ''});

  /// Parses a `scaffold` or `remainder` object (normalized, deduplicated paths).
  factory RescuePartPlan.fromJson(Object? raw) {
    if (raw is! Map) return const RescuePartPlan();
    return RescuePartPlan(files: _paths(raw['files']), details: _s(raw['details']));
  }

  /// Project-prefixed owned files of this part.
  final List<String> files;

  /// What to write in them.
  final String details;
}

/// The owned files of a work package split into a scaffold and a remainder part.
class RescueSplit {
  /// Creates a split.
  const RescueSplit({required this.scaffold, this.remainder = const []});

  /// Files of the scaffold part (in owned order).
  final List<String> scaffold;

  /// Files of the remainder part (in owned order; empty when nothing remains).
  final List<String> remainder;
}

/// The parsed answer of a rescue diagnosis call.
class RescueDiagnosis {
  /// Creates a diagnosis.
  const RescueDiagnosis({
    this.cause = 'other',
    this.discovery = '',
    this.approach = '',
    this.scaffold = const RescuePartPlan(),
    this.remainder = const RescuePartPlan(),
  });

  /// Parses the model JSON; an unknown cause becomes other, the approach is capped at [kRescueApproachMaxChars].
  factory RescueDiagnosis.parse(Map<String, dynamic> json) {
    final cause = _s(json['cause']).toLowerCase();
    var approach = _s(json['approach']).replaceAll(RegExp(r'\s+'), ' ').trim();
    if (approach.length > kRescueApproachMaxChars) approach = approach.substring(0, kRescueApproachMaxChars).trim();
    return RescueDiagnosis(
      cause: kRescueCauses.contains(cause) ? cause : 'other',
      discovery: _s(json['discovery']),
      approach: approach,
      scaffold: RescuePartPlan.fromJson(json['scaffold']),
      remainder: RescuePartPlan.fromJson(json['remainder']),
    );
  }

  /// open_decision | verification_spiral | too_large | other.
  final String cause;

  /// What consumed the budget.
  final String discovery;

  /// The decided approach (imperative).
  final String approach;

  /// The scaffold part.
  final RescuePartPlan scaffold;

  /// The remainder part.
  final RescuePartPlan remainder;

  /// The split when scaffold and remainder files partition [owned] exactly (scaffold non-empty, disjoint, union equal); null otherwise.
  RescueSplit? partitionOf(List<String> owned) {
    final ownedList = _ownedOf(owned);
    final a = scaffold.files.toSet();
    final b = remainder.files.toSet();
    if (a.isEmpty || a.any(b.contains)) return null;
    final union = {...a, ...b};
    if (union.length != ownedList.length || !union.containsAll(ownedList)) return null;
    return RescueSplit(
      scaffold: [for (final p in ownedList) if (a.contains(p)) p],
      remainder: [for (final p in ownedList) if (b.contains(p)) p],
    );
  }
}

/// The fallback split of [wp] when the diagnosis gives no valid partition: the first part of the output-estimate
/// split proposal against [budget] as scaffold; when the proposal is a single part, the first source file plus its
/// tests (only the source when that would leave nothing for the remainder).
RescueSplit fallbackRescueSplit(PlanWorkPackage wp, List<SourceFile> files, int budget) {
  final owned = _ownedOf(wp.files);
  if (owned.isEmpty) return const RescueSplit(scaffold: []);
  final proposal = proposeWpSplit(wp, files, budget);
  final groups = <List<String>>[
    for (final c in proposal.chunks)
      if (c.files.isNotEmpty) c.files,
    for (final u in proposal.unsplittable) [u.path],
  ];
  if (groups.length >= 2) {
    final first = groups.first.map(normalizeRelPath).toSet();
    return RescueSplit(
      scaffold: [for (final p in owned) if (first.contains(p)) p],
      remainder: [for (final p in owned) if (!first.contains(p)) p],
    );
  }
  final pairs = pairTestsWithSources(owned, files);
  final source = owned.firstWhere((p) => !isTestPath(p), orElse: () => owned.first);
  var scaffold = <String>{
    source,
    for (final e in pairs.entries)
      if (e.value == source) e.key,
  };
  if (scaffold.length >= owned.length && owned.length > 1) scaffold = {source};
  return RescueSplit(
    scaffold: [for (final p in owned) if (scaffold.contains(p)) p],
    remainder: [for (final p in owned) if (!scaffold.contains(p)) p],
  );
}

/// The two work packages of a rescued [wp]: the scaffold part (always) and the remainder part (null when
/// [split] leaves nothing); both carry the binding [approach] and the rescue instruction, the remainder sees
/// the scaffold files as hub files and carries the acceptance checks.
({PlanWorkPackage scaffold, PlanWorkPackage? remainder}) buildRescueParts(
  PlanWorkPackage wp,
  RescueSplit split, {
  required String approach,
  String scaffoldDetails = '',
  String remainderDetails = '',
}) {
  final n = wp.index;
  final scaffold = PlanWorkPackage(
    index: n,
    title: '${wp.title}$kRescueScaffoldTitleSuffix',
    goal: wp.goal,
    deliverable: 'the approach is established in ${split.scaffold.join(', ')} and compiles',
    files: List.unmodifiable(split.scaffold),
    hubFiles: wp.hubFiles,
    details: _join([
      kRescuePartInstruction,
      'Rescue scaffold of WP $n: the first implement call of WP $n exhausted its output. Binding approach (decision r$n): $approach',
      'This part establishes the approach in: ${split.scaffold.join(', ')}.'
          '${split.remainder.isEmpty ? '' : ' WP ${n}b writes the rest later the same way (${split.remainder.join(', ')}); do not write those files now and keep this part compilable on its own.'}',
      if (scaffoldDetails.trim().isNotEmpty) 'Scaffold details:\n${scaffoldDetails.trim()}',
      if (wp.details.trim().isNotEmpty)
        'Original work package details (follow what concerns your files):\n${wp.details.trim()}',
    ]),
    manualTasks: wp.manualTasks,
    sourcePosition: wp.sourcePosition,
    covers: wp.covers,
  );
  if (split.remainder.isEmpty) return (scaffold: scaffold, remainder: null);
  final remainder = PlanWorkPackage(
    index: n,
    title: '${wp.title}$kRescueRemainderTitleSuffix',
    goal: wp.goal,
    deliverable: wp.deliverable,
    files: List.unmodifiable(split.remainder),
    hubFiles: List.unmodifiable([...wp.hubFiles, ...split.scaffold]),
    details: _join([
      rescueRemainderLead(n),
      kRescuePartInstruction,
      'Rescue remainder of WP $n. Binding approach (decision r$n): $approach',
      'WP ${n}a already wrote ${split.scaffold.join(', ')} (attached in full as hub files); this part writes: ${split.remainder.join(', ')}.',
      if (remainderDetails.trim().isNotEmpty) 'Remainder details:\n${remainderDetails.trim()}',
      if (wp.details.trim().isNotEmpty)
        'Original work package details (follow what concerns your files):\n${wp.details.trim()}',
    ]),
    acceptance: wp.acceptance,
    sourcePosition: wp.sourcePosition,
    covers: wp.covers,
  );
  return (scaffold: scaffold, remainder: remainder);
}

/// What a rescue did with one work package (blackboard `wpResults[].rescue`, REPORT flag).
class RescueRecord {
  /// Creates a record.
  const RescueRecord({
    required this.cause,
    this.discovery = '',
    required this.approach,
    required this.decisionId,
    this.fallback = false,
    this.failedCall = '',
    this.failureCode = '',
    this.scaffoldFiles = const [],
    this.remainderFiles = const [],
    this.parts = const [],
  });

  /// The diagnosed cause.
  final String cause;

  /// What consumed the budget.
  final String discovery;

  /// The decided approach.
  final String approach;

  /// The id of the recorded constraint decision (`rN`).
  final String decisionId;

  /// True when the diagnosis partition was invalid and the estimate split was used.
  final bool fallback;

  /// The FAILED call record that triggered the rescue.
  final String failedCall;

  /// The failure code of that call.
  final String failureCode;

  /// Files of the scaffold part.
  final List<String> scaffoldFiles;

  /// Files of the remainder part.
  final List<String> remainderFiles;

  /// One entry per executed part: label, red, attempts, stopReason.
  final List<Map<String, Object?>> parts;

  /// JSON representation.
  Map<String, Object?> toJson() => {
    'cause': cause,
    'discovery': discovery,
    'approach': approach,
    'decision': decisionId,
    'fallback': fallback,
    'failedCall': failedCall,
    'failureCode': failureCode,
    'scaffold': scaffoldFiles,
    'remainder': remainderFiles,
    'parts': parts,
  };
}

/// Stage `rescue_diagnose`: the WP plus the failed reasoning tail -> cause, discovery, approach and a scaffold/remainder split.
class RescuePart implements StructuredCallPart {
  /// Creates the part.
  const RescuePart();

  @override
  String get systemInstructions => _kRescueInstructions;

  @override
  List<JsonProperty> get properties => [
    StringProperty('cause'),
    StringProperty('discovery'),
    StringProperty('approach'),
    ObjectProperty(
      'scaffold',
      properties: {
        'files': ArrayProperty('files', itemsType: JsonPropertyType.string),
        'details': StringProperty('details'),
      },
    ),
    ObjectProperty(
      'remainder',
      properties: {
        'files': ArrayProperty('files', itemsType: JsonPropertyType.string),
        'details': StringProperty('details'),
      },
    ),
  ];

  @override
  String get outputName => 'gantry_rescue_diagnose';

  @override
  String get outputDescription =>
      'Diagnosis of an implement call that exhausted its output: cause, discovery, decided approach and a scaffold/remainder split of the owned files.';

  /// The diagnosis input: intent, decisions block, the WP block, the owned files, the last [kRescueTailChars] of [tail] and the budget.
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
      ..writeln('### OWNED FILES (scaffold.files plus remainder.files must be exactly these) ###');
    final owned = _ownedOf(wp.files);
    if (owned.isEmpty) sb.writeln('- (none)');
    for (final p in owned) {
      sb.writeln('- $p');
    }
    sb
      ..writeln('### END ###')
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
