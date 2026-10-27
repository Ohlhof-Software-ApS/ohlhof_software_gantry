import 'package:gantry_platform_base/gantry_platform_base.dart' show RunDecision, kDecisionKindConstraint;

/// The heading of the shared binding-decisions block in every prompt.
const String kDecisionBlockHeading =
    '## Binding decisions (decided by Frank; do not re-decide, do not contradict)';

/// The marker appended to the line of a constraint decision.
const String kConstraintMarker = '(constraint)';

final RegExp _answerIdPattern = RegExp(r'^a(\d+)$');

/// The number N of an answer decision id `aN`, or null for other ids.
int? answerDecisionNumber(String id) {
  final m = _answerIdPattern.firstMatch(id.trim());
  return m == null ? null : int.tryParse(m.group(1)!);
}

/// The decisions in prompt order: run file (and plan) decisions in their given
/// order first, then answer decisions by their number; duplicate ids dropped
/// (the first occurrence wins) and entries without an id skipped.
List<RunDecision> orderDecisions(Iterable<RunDecision> decisions) {
  final config = <RunDecision>[];
  final answers = <(int, int, RunDecision)>[];
  var position = 0;
  for (final d in decisions) {
    if (d.id.trim().isEmpty) continue;
    if (d.fromAnswer) {
      answers.add((answerDecisionNumber(d.id) ?? 1 << 30, position++, d));
    } else {
      config.add(d);
    }
  }
  answers.sort((a, b) {
    final c = a.$1.compareTo(b.$1);
    return c != 0 ? c : a.$2.compareTo(b.$2);
  });
  final seen = <String>{};
  return [
    for (final d in [...config, for (final a in answers) a.$3])
      if (seen.add(d.id.trim())) d,
  ];
}

/// The binding-decisions prompt block (heading plus one `- [id] text` line per
/// decision, decisions declared with kind constraint end with `(constraint)`,
/// newline-terminated); an empty string when there is no decision.
String renderDecisionBlock(List<RunDecision> decisions) {
  final ordered = orderDecisions(decisions);
  if (ordered.isEmpty) return '';
  final sb = StringBuffer()..writeln(kDecisionBlockHeading);
  for (final d in ordered) {
    final marker = d.kind == kDecisionKindConstraint ? ' $kConstraintMarker' : '';
    sb.writeln('- [${d.id.trim()}] ${d.text.replaceAll(RegExp(r'\s+'), ' ').trim()}$marker');
  }
  return sb.toString();
}

/// Writes a blank line plus the decision block into [sb] when [decisions] is non-empty.
void writeDecisionBlock(StringBuffer sb, List<RunDecision> decisions) {
  final block = renderDecisionBlock(decisions);
  if (block.isEmpty) return;
  sb
    ..writeln()
    ..write(block);
}
