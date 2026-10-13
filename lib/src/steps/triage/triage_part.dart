import 'package:ohlhof_software_ai_core/call.dart' show StructuredCallPart;
import 'package:ohlhof_software_ai_core/schema.dart';

import '../../config/validation.dart' show RunDecision;
import '../../context/decision_block.dart';
import '../../engine/escalation.dart' show EscalationOption;
import '../implement/implement_parts.dart' show kGantryPreamble;

/// The classifications a triage finding can have.
const List<String> kTriageClassifications = ['mechanical', 'semantic', 'env', 'flaky'];

/// The escalation classes a triage finding may name ('' = none).
const List<String> kTriageEscalationClasses = [
  'contract_change',
  'shared_vs_split',
  'security_rule',
  'manifest_change',
  'ci_config_change',
];

String _s(Object? v) => v == null || v is Map || v is List ? '' : '$v'.trim();

List<String> _strings(Object? raw) => [
  if (raw is List)
    for (final x in raw)
      if (_s(x).isNotEmpty) _s(x),
];

const String _kTriageInstructions = '''
$kGantryPreamble
[context]
This is the TRIAGE step. A gate went red after the implementation: signatures that are NEW against the baseline of the unchanged base commit. The prompt contains the run intent, the red gates with their new signatures and output tails (environment failures are never shown to you), the git diff of every touched project against its base commit, the investigation dossier if there was one, the escalation classes I always decide myself and a CONTEXT YOU HAVE block. Attached in full are the files the red signatures name plus the import closure of the failing tests; everything else is in the SURFACE MAP.
[/context]
[goal]
For every distinct root cause: what broke, why, and whether Gantry may fix it on its own - with evidence I can check line by line.
[/goal]
[tasks]
- One finding per ROOT CAUSE, not per signature: ten errors from one renamed method are one finding.
- classification:
  - mechanical: the fix is obvious from the code and changes no contract, no shared decision, no rule (a typo, a missing import, a wrong argument, a test asserting the old string after a planned change). Gantry fixes these on its own.
  - semantic: fixing it needs a decision - which behaviour is right, whether a contract may change, whether the test or the code is wrong. I decide.
  - env: the failure comes from the environment (toolchain, SDK, network, device), not from the code.
  - flaky: timing, ordering or randomness; the same code can pass.
- escalationClass: '' or exactly one of contract_change, shared_vs_split, security_rule, manifest_change, ci_config_change when the fix touches that kind of decision. Manifests (pubspec.yaml, package.json) are never fixed by you - a missing package is manifest_change.
- evidence: 1-5 citations 'path:line' or 'path:line-line', path exactly as attached in full, line a physical line of that attached file. Gantry drops every citation into a file that is not attached in full or outside its lines, and a finding without a valid citation is never acted on. Cite the line that causes the failure, not only the line that reports it.
- proposal: for mechanical findings the concrete fix (file, what to change, why) - it becomes the details of a fix work package executed by a fresh executor that sees only the fixFiles and their imports. For the rest: what would happen under the recommended option.
- fixFiles: the exact '<project>/...' paths the fix writes (inside the write scopes, never manifests). Empty when there is nothing to write.
- options: for semantic findings and escalation classes 2-4 options (id short and machine-like, e.g. fix_code, fix_test, keep; label; consequence). An option that means "Gantry fixes it" has an id starting with fix. Empty for mechanical findings.
- recommendation: the option id you recommend and why, in one clause.
- summary: short markdown - what is red, why, what you propose.
<important>No taste review and no unrelated improvements - only what makes the red signatures go away. Never guess external behaviour you cannot see; if the root cause lies outside what is attached, say so and classify it semantic. Every finding needs a valid path:line citation.</important>
[/tasks]
[output]
findings => rootCause, classification, escalationClass, evidence, proposal, fixFiles, options, recommendation;
summary => short markdown;
[/output]
''';

/// One root cause found by triage.
class TriageFinding {
  /// Creates a finding.
  const TriageFinding({
    required this.rootCause,
    this.classification = 'semantic',
    this.escalationClass = '',
    this.evidence = const [],
    this.proposal = '',
    this.fixFiles = const [],
    this.options = const [],
    this.recommendation = '',
  });

  /// Parses one `findings` entry; unknown classifications become semantic.
  factory TriageFinding.fromJson(Map<String, dynamic> json) {
    final cls = _s(json['classification']).toLowerCase();
    final rawOptions = json['options'];
    final options = <EscalationOption>[
      if (rawOptions is List)
        for (final o in rawOptions)
          if (o is Map && _s(o['id']).isNotEmpty)
            EscalationOption(
              id: _s(o['id']),
              label: _s(o['label']).isEmpty ? _s(o['id']) : _s(o['label']),
              consequence: _s(o['consequence']),
            ),
    ];
    return TriageFinding(
      rootCause: _s(json['rootCause']),
      classification: kTriageClassifications.contains(cls) ? cls : 'semantic',
      escalationClass: _s(json['escalationClass']).toLowerCase(),
      evidence: _strings(json['evidence']),
      proposal: (json['proposal'] ?? '').toString().trim(),
      fixFiles: _strings(json['fixFiles']),
      options: options,
      recommendation: _s(json['recommendation']),
    );
  }

  /// What broke and why.
  final String rootCause;

  /// mechanical | semantic | env | flaky.
  final String classification;

  /// '' or one of [kTriageEscalationClasses].
  final String escalationClass;

  /// `path:line` citations.
  final List<String> evidence;

  /// The proposed fix or consequence.
  final String proposal;

  /// Project-prefixed files the fix writes.
  final List<String> fixFiles;

  /// Answer options for a human.
  final List<EscalationOption> options;

  /// The recommended option.
  final String recommendation;

  /// A copy with [kept] as evidence (after citation validation).
  TriageFinding withEvidence(List<String> kept) => TriageFinding(
    rootCause: rootCause,
    classification: classification,
    escalationClass: escalationClass,
    evidence: kept,
    proposal: proposal,
    fixFiles: fixFiles,
    options: options,
    recommendation: recommendation,
  );

  /// JSON representation.
  Map<String, Object?> toJson() => {
    'rootCause': rootCause,
    'classification': classification,
    'escalationClass': escalationClass,
    'evidence': evidence,
    'proposal': proposal,
    'fixFiles': fixFiles,
    'options': [for (final o in options) o.toJson()],
    'recommendation': recommendation,
  };
}

/// The parsed output of one triage call.
class TriageOutput {
  /// Creates an output.
  const TriageOutput({this.findings = const [], this.summary = ''});

  /// The findings (before citation validation).
  final List<TriageFinding> findings;

  /// Markdown summary.
  final String summary;

  /// Parses the model JSON.
  static TriageOutput parse(Map<String, dynamic> json) {
    final raw = json['findings'];
    return TriageOutput(
      findings: [
        if (raw is List)
          for (final f in raw)
            if (f is Map) TriageFinding.fromJson(Map<String, dynamic>.from(f)),
      ],
      summary: (json['summary'] ?? '').toString().trim(),
    );
  }
}

/// Stage `triage`: red gate signatures + diff + failing code -> root causes
/// classified into fix / escalate.
class TriagePart implements StructuredCallPart {
  /// Creates the part.
  const TriagePart();

  @override
  String get systemInstructions => _kTriageInstructions;

  @override
  List<JsonProperty> get properties => [
    ArrayProperty(
      'findings',
      itemsType: JsonPropertyType.object,
      objectProperties: {
        'rootCause': StringProperty('rootCause'),
        'classification': StringProperty('classification'),
        'escalationClass': StringProperty('escalationClass'),
        'evidence': ArrayProperty('evidence', itemsType: JsonPropertyType.string),
        'proposal': StringProperty('proposal'),
        'fixFiles': ArrayProperty('fixFiles', itemsType: JsonPropertyType.string),
        'options': ArrayProperty(
          'options',
          itemsType: JsonPropertyType.object,
          objectProperties: {
            'id': StringProperty('id'),
            'label': StringProperty('label'),
            'consequence': StringProperty('consequence'),
          },
        ),
        'recommendation': StringProperty('recommendation'),
      },
    ),
    StringProperty('summary'),
  ];

  @override
  String get outputName => 'gantry_triage';

  @override
  String get outputDescription =>
      'Root causes of the red gates, each classified (mechanical, semantic, env, flaky) with path:line evidence, a proposal and options.';

  /// The triage input of one cycle; files and surface travel separately and
  /// [decisions] become the binding-decisions block right after the intent.
  static String buildInput({
    required String intent,
    required int cycle,
    required int maxCycles,
    required String redGates,
    required Map<String, String> diffs,
    required String contextExplanation,
    String dossierSummary = '',
    List<String> escalate = const [],
    List<RunDecision> decisions = const [],
  }) {
    final sb = StringBuffer()
      ..writeln('### RUN INTENT (what this run should achieve) ###')
      ..writeln(intent.trim().isEmpty ? '(none)' : intent.trim())
      ..writeln('### END RUN INTENT ###');
    writeDecisionBlock(sb, decisions);
    sb
      ..writeln()
      ..writeln('### TRIAGE CYCLE $cycle of $maxCycles ###')
      ..writeln()
      ..writeln('### RED GATES (new signatures against the baseline; environment failures are excluded) ###')
      ..writeln(redGates.trim().isEmpty ? '(none)' : redGates.trim())
      ..writeln('### END RED GATES ###')
      ..writeln()
      ..writeln('### GIT DIFF PER TOUCHED PROJECT (against the base commit, capped) ###');
    if (diffs.isEmpty) {
      sb.writeln('(no diff available)');
    }
    for (final e in diffs.entries) {
      sb
        ..writeln('#### ${e.key}')
        ..writeln('```diff')
        ..writeln(e.value.trim().isEmpty ? '(no changes)' : e.value.trim())
        ..writeln('```');
    }
    sb
      ..writeln('### END GIT DIFF ###')
      ..writeln()
      ..writeln('### ESCALATION CLASSES I ALWAYS DECIDE MYSELF ###')
      ..writeln(
        escalate.isEmpty
            ? '(none listed - semantic findings are still escalated to me)'
            : escalate.map((e) => '- $e').join('\n'),
      )
      ..writeln('### END ESCALATION CLASSES ###');
    if (dossierSummary.trim().isNotEmpty) {
      sb
        ..writeln()
        ..writeln('### INVESTIGATION DOSSIER (summary) ###')
        ..writeln(dossierSummary.trim())
        ..writeln('### END DOSSIER ###');
    }
    sb
      ..writeln()
      ..writeln('### CONTEXT YOU HAVE ###')
      ..writeln(contextExplanation.trim())
      ..writeln('Only files attached in full can be cited. Everything else is in the SURFACE MAP.')
      ..writeln('### END CONTEXT YOU HAVE ###');
    return sb.toString();
  }
}
