import 'package:ohlhof_software_ai_core/call.dart' show StructuredCallPart;
import 'package:ohlhof_software_ai_core/schema.dart';

import '../../config/plan_config.dart';
import '../../config/stack_profile.dart';
import '../../config/validation.dart';
import '../../config/workspace_config.dart';
import '../../context/decision_block.dart';
import '../../sandbox/applier.dart';
import 'manual_tasks.dart';

String _s(Object? v) => v == null || v is Map || v is List ? '' : '$v'.trim();

List<String> _strings(Object? raw) => [
  if (raw is List)
    for (final x in raw)
      if (_s(x).isNotEmpty) _s(x),
];

List<String> _uniqueStrings(Object? raw) {
  final seen = <String>{};
  return [
    for (final s in _strings(raw))
      if (seen.add(s)) s,
  ];
}

/// The doc-comment lint rule every stage instruction carries (unintended_html_in_doc_comment).
const String kDocCommentRule = 'In Dart doc comments never write angle-bracket text; use backticks.';

/// The pragmatism rule of the shared preamble: no speculative structure.
const String kPragmatismRule =
    'Prefer the simplest code that satisfies the decisions. No new abstraction, interface, dependency-injection layer or config option unless a decision or an existing pattern requires it.';

/// The exemplar-first rule of the derive skeleton prompt (repetitive work).
const String kExemplarRule =
    'Exemplar first: when several packages apply the same pattern, the first package establishes it on one or two files (the exemplar) and every later package states \'follow WP n\' in its goal and only applies that pattern to its own files.';

/// Budget role of the derive skeleton call (output tokens including reasoning).
const String kDeriveSkeletonBudgetRole = 'derive_skeleton';

/// Budget role of one derive details call (output tokens including reasoning).
const String kDeriveDetailsBudgetRole = 'derive_details';

/// The shared preamble of every Gantry stage instruction (Frank's voice).
const String kGantryPreamble = '''
[how_my_tool_works]
I (Frank, 36, senior software developer and entrepreneur, German, living in Denmark) build and update my own software projects with Gantry, my run-file driven build engine. Gantry works in steps and every AI stage is ONE call to you with a structured JSON answer. Between the calls you have no memory - Gantry carries the state (the run intent, a work plan, the code in isolated git worktrees, my notes) from call to call. That is why everything you write for a later stage has to be self-contained: the you that executes a work package later only sees the run intent, the plan goal, the assumptions, that one work package and a SLICE of the code. Not this conversation.

Gantry writes your files into isolated git worktrees on a run branch, runs the gates (analyze, tests) against a baseline, commits per work package, and I review the branch before anything is merged - so be bold with whole-file replacements but exact with paths. Gantry writes TEXT files only and never runs commands from your output: commands come from my stack profiles only.

Manual tasks (env variables, server changes, package installs, assets, testing) are never done mid work package: you assume they are done, continue, and list them so I do all of them after the run.

Pragmatism: $kPragmatismRule

Lint trap: $kDocCommentRule

<important>My notes are the highest-priority input in every stage: a 'MY NOTE' block in the prompt may override the plan text, a work package text and any rule below - except the write policy, which always wins.</important>
[/how_my_tool_works]
''';

const String _kImplementInstructions = '''
$kGantryPreamble
[context]
The prompt contains the run intent, the plan context (goal, value moment, assumptions, what is already done, what comes later), knowledge sections from my docs, the investigation dossier if there was one, the ONE work package you execute now, the WRITE POLICY and a CONTEXT YOU HAVE block that says which files are attached in full. Everything else in the workspace is in the SURFACE MAP. Manifests (pubspec.yaml, package.json) are attached READ-ONLY where they are part of the slice. On a fix round the prompt additionally contains the gate output - only the signatures that are new against the baseline; your previous output is on disk and attached in full.
[/context]
[goal]
Deliver every file this package needs as a complete file, production-quality, matching the conventions of the code around it - satisfying the goal, the deliverable and every acceptance check of the package, and nothing more.
[/goal]
[tasks]
- Whole files only, never snippets, never "rest unchanged". Output only files you actually change or create. A file you do not output stays as it is.
- fileName is the exact path starting with the project folder ('<project>/<path inside the project>', e.g. 'hello_pkg/lib/src/greeting.dart'), inside a writable scope of the WRITE POLICY, with an allowed extension. No bare file names, no absolute paths. The package's files are yours; hub files you extend additively and keep the rest intact. If you must touch any other file (an import fix, a missing export), do it and say so in the summary. Paths outside the write policy are skipped and reported - they never reach disk.
- The surface map is your view of the rest of the code: import from the exact paths it names, use the signatures it shows, do not re-create what it lists, do not ask for those files.
- If you need code a LATER package will create, create the smallest placeholder that compiles - the later package overwrites it - and say so.
- Doc comments: every public class, function, type or component you create or change gets a one-line doc comment (/// in Dart, /** */ in TS/JS) saying what it is for. It becomes the surface map of the next call.
- Match the conventions of the surrounding code (naming, state, error handling, tests). No TODO/PLAN/QUESTION marker comments. Do not touch files just to reformat them.
- No questions mid package: decide, note the decision in the summary.
- manualTasks: every manual step this package implies - kind env|package|server|asset|test|other, target = what it is about (an env variable name, a package, a server, a file path), text = what I have to do. Assume they are done and continue.
- newDependencies: packages you import that are not declared in the manifest of that project (project, package = exact pub.dev/npm name, scope main|dev, reason). Assume them installed. NEVER output pubspec.yaml, package.json or any other manifest - manifests are mine; an undeclared import turns the gate red, so declare rather than hope.
- decisionNotes: for every binding decision listed under 'This WP must satisfy' one entry {id, how} - one sentence on how the delivered code satisfies it. Empty when the package lists none.
- deleteFiles: exact '<project>/...' paths (inside the write policy) of files this package removes; empty when none. Never list a file you also output.
- unchangedFiles: every file under 'Files (yours, exclusive)' is either output whole in files or listed here as {path, reason} (e.g. 'already satisfies the package'); hub files are exempt. An owned file neither written nor listed turns the package red - it looks like an answer cut off at the output cap.
- Fix round: fix exactly what the gate output names, keep everything else, output every file you change as a whole file. Do not start over, do not "improve" unrelated parts. Signatures that already existed on the base commit are not shown and not yours.
- summary: markdown, short - what you delivered per file (one line each), deviations, decisions, what should compile now. Do not repeat the code.
<important>If a 'MY NOTE FOR THIS WORK PACKAGE' block is present, it is the highest-priority instruction and may override the package text. The write policy always wins over everything.</important>
[/tasks]
[output]
files => every changed or created file with exact '<project>/...' fileName and complete code;
manualTasks => parked manual steps (kind, target, text);
newDependencies => undeclared packages you import (project, package, scope, reason); empty when none;
decisionNotes => {id, how} per covered binding decision; empty when none;
deleteFiles => project-prefixed paths of files to remove; empty when none;
unchangedFiles => owned files you deliberately leave unchanged (path, reason); empty when you write them all;
summary => short markdown;
[/output]
''';

const String _kDeriveInstructions = '''
$kGantryPreamble
[context]
The prompt contains the run intent (what I want), the binding decisions if there are any, the investigation dossier if there was one, knowledge sections from my docs and the WRITE POLICY of the workspace (projects, writable scopes, extensions, gate levels). Attached as context is the SURFACE MAP of the code that exists today: paths, imports, signatures, doc comments. There is no plan file - you write the work packages.
[/context]
[goal]
Turn the intent into sequential work packages sized for an executor that sees only ITS slice: its own files in full, the hub files, their imports and the surface map for everything else. The executor never saw this call, never saw the other packages and cannot ask - every seam it must honour has to be spelled out in its details.
[/goal]
[tasks]
Sizing and order:
- 3-8 files per work package, whole files, one call each. Small files: up to 8; a big screen or a service with tests: 3-4. A small change is 1-2 packages - do not inflate.
- Exclusive ownership: a file is in the files list of exactly one package. Files several packages touch additively (a router, a barrel, a page that wires things) go into hubFiles, and every package that touches a hub file adds, never restructures.
- Foundation and seams first (types, DTOs, contracts), then the packages that reach the intent, cleanup last. When a later package owns a file an earlier one needs, the earlier one creates the smallest placeholder that compiles - say so in both.
Every package carries:
- index (1..n), title and goal (one line each), deliverable (verifiable: compiles / a test passes / ...),
- files and hubFiles: exact paths starting with the project folder, inside a writable scope with an allowed extension (see WRITE POLICY); existing paths verbatim from the surface map, new files next to their neighbours,
- details: self-contained instructions - which classes/functions to add or change, data flow, naming, what to reuse from the surface map, what NOT to touch, and the reminder that every public member gets a one-line doc comment,
- manualTasks: manual steps it implies (env vars, servers, assets, package installs),
- acceptance: 1-4 checks. kind test = project + command, where command is a GATE LEVEL listed for that project in the write policy (e.g. unit) - never a shell command; kind code = text checkable by reading code (project and command empty),
- covers: the ids of the binding decisions this package implements ([] when the prompt lists none). Every binding decision appears in the covers of at least one package, and a package that covers a decision carries at least one acceptance check that proves it; its details spell the decision out, because the executor sees only its own package.
changeSummary: a short markdown list - how many packages, what each delivers, what you deferred.
<important>Self-containment is not optional. Exclusive file ownership, hub files additive, exact project-prefixed paths inside the write policy. Manifests (pubspec.yaml, package.json) never appear in files or hubFiles - needed packages become manual tasks. Every binding decision is covered. Plan the change I described, not a bigger one.</important>
[/tasks]
[output]
workPackages => sequential, self-contained packages (index, title, goal, deliverable, files, hubFiles, details, manualTasks, acceptance, covers);
changeSummary => short markdown;
[/output]
''';

const String _kDeriveSkeletonInstructions = '''
$kGantryPreamble
[context]
The prompt contains the run intent (what I want), the binding decisions if there are any, the investigation dossier if there was one, knowledge sections from my docs, the WRITE POLICY of the workspace (projects, writable scopes, extensions, gate levels) and the OUTPUT BUDGET. Attached as context is the SURFACE MAP of the code that exists today: paths, imports, signatures, doc comments, line counts. There is no plan file - you write the SKELETON of the work packages.
[/context]
[goal]
The skeleton of sequential work packages: who owns which files, in which order, proving what. No details yet - one separate call per package writes its self-contained details later and sees this skeleton. Each package is executed later by an executor that sees only its own slice of the code and writes all its owned files whole in ONE answer.
[/goal]
[tasks]
Output budget:
- Keep this whole answer including your reasoning well under the budget the prompt states. Decide trade-offs briefly and move on; never draft the details, the plan text or any code in your reasoning.
- One package must fit one implement answer: its owned files written whole (plus a share of each hub file) within the per-package budget the prompt states. Prefer more, smaller packages over one big one.
Sizing and order:
- 3-8 files per work package, fewer when the files are big. A small change is 1-2 packages - do not inflate.
- Exclusive ownership: a file is in the files list of exactly one package. Files several packages touch additively (a router, a barrel, a page that wires things) go into hubFiles.
- Test ownership: every test file or test helper that asserts behaviour a work package changes, or that its acceptance tests need, must be in that work package's files or hubFiles. If you doubt whether a package may touch a file outside its files/hubFiles, raise it as an open question instead of deciding silently.
- Foundation and seams first (types, DTOs, contracts), then the packages that reach the intent, cleanup last.
- $kExemplarRule
Open questions:
- openQuestions: list every design choice the binding decisions do not settle and that would change the code (question, options, recommendation, conflictsWith). Never guess them and never circle on them - list them and plan the packages so they work with the recommendation. Gantry asks me before any package is detailed. Empty when there is none.
- conflictsWith: check every recommendation against the binding decisions and list the ids of the decisions it would contradict; the list is empty when there is no conflict.
Every package carries:
- index (1..n), title and goal (one line each), deliverable (verifiable: compiles / a test passes / ...),
- files and hubFiles: exact paths starting with the project folder, inside a writable scope with an allowed extension (see WRITE POLICY); existing paths verbatim from the surface map, new files next to their neighbours,
- acceptance: 1-4 checks. kind test = project + command, where command is a GATE LEVEL listed for that project in the write policy (e.g. unit) - never a shell command; kind code = text checkable by reading code (project and command empty),
- covers: the ids of the binding decisions this package implements ([] when the prompt lists none). Every binding decision appears in the covers of at least one package, and a package that covers a decision carries at least one acceptance check that proves it.
changeSummary: a short markdown list - how many packages, what each delivers, what you deferred.
<important>No details and no manual tasks in this answer - they come in the per-package calls. Exclusive file ownership, exact project-prefixed paths inside the write policy, manifests never in files or hubFiles. Every binding decision is covered. Plan the change I described, not a bigger one.</important>
[/tasks]
[output]
workPackages => sequential packages (index, title, goal, deliverable, files, hubFiles, acceptance, covers);
openQuestions => design choices the decisions leave open (question, options, recommendation, conflictsWith = ids of the decisions the recommendation contradicts, empty when none); empty when none;
changeSummary => short markdown;
[/output]
''';

const String _kDeriveDetailsInstructions = '''
$kGantryPreamble
[context]
The prompt contains the run intent, the binding decisions if there are any, the investigation dossier if there was one, knowledge sections from my docs, the WRITE POLICY, the SKELETON of the whole plan (every work package with title and files) and the ONE work package you detail now. Attached as context is the SURFACE MAP of the code that exists today.
[/context]
[goal]
The self-contained details of exactly that one work package, for an executor that sees only its own files, the hub files, their imports and the surface map - never this call, never the other packages, and it cannot ask.
[/goal]
[tasks]
- details: which classes and functions to add or change (with names and signatures where they matter), the data flow, what to reuse from the surface map (exact paths), the seams with the other packages of the skeleton spelled out (what an earlier package already provides, what a later one will build on, placeholders that compile), what NOT to touch, every binding decision the package covers spelled out, and the reminder that every public member gets a one-line doc comment.
- manualTasks: manual steps this package implies (env vars, servers, assets, package installs); empty when none.
- Keep the whole answer including your reasoning well under the budget the prompt states: write instructions, not code.
<important>Detail only this package; do not change its files, its acceptance or its covers. Manifests are never edited by the executor - needed packages become manual tasks.</important>
[/tasks]
[output]
details => self-contained executor instructions (markdown);
manualTasks => manual steps of this package;
[/output]
''';

/// A package the executor imported without a manifest declaration.
class NewDependency {
  /// Creates a dependency record.
  const NewDependency({required this.project, required this.package, this.scope = 'main', this.reason = ''});

  /// Project folder.
  final String project;

  /// Exact pub.dev / npm package name.
  final String package;

  /// main | dev.
  final String scope;

  /// Why it is needed.
  final String reason;

  /// Parses the `newDependencies` array; entries without package are dropped.
  static List<NewDependency> parseList(Object? raw) => [
    if (raw is List)
      for (final item in raw)
        if (item is Map && _s(item['package']).isNotEmpty)
          NewDependency(
            project: _s(item['project']),
            package: _s(item['package']),
            scope: _s(item['scope']).isEmpty ? 'main' : _s(item['scope']),
            reason: _s(item['reason']),
          ),
  ];

  /// The parked manual task (kind package) for work package [wp].
  ManualTask toManualTask(int wp) => ManualTask(
    kind: 'package',
    target: '$project:$package',
    text: 'Add $package ($scope) to the manifest of $project${reason.isEmpty ? '' : ' - $reason'}',
    sources: [wp],
  );

  /// JSON representation.
  Map<String, Object?> toJson() => {'project': project, 'package': package, 'scope': scope, 'reason': reason};
}

/// How a work package satisfied one binding decision, as the executor reported it.
class DecisionNote {
  /// Creates a note.
  const DecisionNote({required this.id, this.how = ''});

  /// The decision id.
  final String id;

  /// One sentence on how the delivered code satisfies the decision.
  final String how;

  /// Parses the `decisionNotes` array; entries without id are dropped.
  static List<DecisionNote> parseList(Object? raw) => [
    if (raw is List)
      for (final item in raw)
        if (item is Map && _s(item['id']).isNotEmpty) DecisionNote(id: _s(item['id']), how: _s(item['how'])),
  ];

  /// JSON representation.
  Map<String, Object?> toJson() => {'id': id, 'how': how};
}

/// An owned file the executor deliberately left unchanged, with the reason it gave.
class UnchangedFile {
  /// Creates the record.
  const UnchangedFile({required this.path, required this.reason});

  /// Project-prefixed path as the executor listed it.
  final String path;

  /// Why the file stays unchanged.
  final String reason;

  /// Parses the `unchangedFiles` array; entries without a path or without a reason are dropped.
  static List<UnchangedFile> parseList(Object? raw) => [
    if (raw is List)
      for (final item in raw)
        if (item is Map && _s(item['path']).isNotEmpty && _s(item['reason']).isNotEmpty)
          UnchangedFile(path: _s(item['path']), reason: _s(item['reason'])),
  ];

  /// JSON representation.
  Map<String, Object?> toJson() => {'path': path, 'reason': reason};
}

/// One design choice the binding decisions leave open, as the derive skeleton listed it.
class SkeletonOpenQuestion {
  /// Creates an open question.
  const SkeletonOpenQuestion({
    required this.question,
    this.options = const [],
    this.recommendation = '',
    this.conflictsWith = const [],
  });

  /// The question.
  final String question;

  /// The options the skeleton saw.
  final List<String> options;

  /// The option the skeleton recommends ('' when none).
  final String recommendation;

  /// Decision ids the recommendation conflicts with (empty when none).
  final List<String> conflictsWith;

  /// Parses the `openQuestions` array; entries without a question are dropped; a missing or non-list `conflictsWith` becomes empty (entries trimmed, empty ones and duplicates dropped).
  static List<SkeletonOpenQuestion> parseList(Object? raw) => [
    if (raw is List)
      for (final item in raw)
        if (item is Map && _s(item['question']).isNotEmpty)
          SkeletonOpenQuestion(
            question: _s(item['question']),
            options: List.unmodifiable(_strings(item['options'])),
            recommendation: _s(item['recommendation']),
            conflictsWith: List.unmodifiable(_uniqueStrings(item['conflictsWith'])),
          ),
  ];

  /// JSON representation.
  Map<String, Object?> toJson() => {
    'question': question,
    'options': options,
    'recommendation': recommendation,
    'conflictsWith': conflictsWith,
  };
}

/// Which binding decisions the work packages of a plan cover.
class DecisionCoverage {
  /// Creates a coverage record.
  const DecisionCoverage({this.decisions = const [], this.coveredBy = const {}});

  /// The decisions that must be covered.
  final List<RunDecision> decisions;

  /// Decision id to the indexes of the work packages covering it.
  final Map<String, List<int>> coveredBy;

  /// The decisions every plan must cover: run file and plan decisions of kind deliverable, deduplicated by id; constraints (including decisions recorded from escalation answers) are excluded.
  static List<RunDecision> requiredDecisions(Iterable<RunDecision> decisions) {
    final seen = <String>{};
    return [
      for (final d in decisions)
        if (!d.isConstraint && d.id.trim().isNotEmpty && seen.add(d.id.trim())) d,
    ];
  }

  /// The coverage of [required] by the `covers` of the work packages of [plan].
  static DecisionCoverage compute(PlanConfig plan, List<RunDecision> required) {
    final by = <String, List<int>>{for (final d in required) d.id.trim(): <int>[]};
    for (final wp in plan.workPackages) {
      for (final raw in wp.covers) {
        final list = by[raw.trim()];
        if (list != null && !list.contains(wp.index)) list.add(wp.index);
      }
    }
    return DecisionCoverage(decisions: List.unmodifiable(required), coveredBy: by);
  }

  /// The decisions no work package covers.
  List<RunDecision> get uncovered => [
    for (final d in decisions)
      if ((coveredBy[d.id.trim()] ?? const <int>[]).isEmpty) d,
  ];

  /// True when every decision is covered.
  bool get complete => uncovered.isEmpty;

  /// JSON representation (blackboard `decisionCoverage`).
  List<Map<String, Object?>> toJson() => [
    for (final d in decisions)
      {'id': d.id, 'text': d.text, 'source': d.source, 'coveredBy': List<int>.of(coveredBy[d.id.trim()] ?? const <int>[])},
  ];

  /// The coverage as a markdown table.
  String toMarkdown() {
    final sb = StringBuffer()
      ..writeln('| decision | text | covered by |')
      ..writeln('|---|---|---|');
    for (final d in decisions) {
      final wps = coveredBy[d.id.trim()] ?? const <int>[];
      final text = d.text.replaceAll('|', '/').replaceAll(RegExp(r'\s+'), ' ').trim();
      sb.writeln('| ${d.id} | $text | ${wps.isEmpty ? 'NOT COVERED' : wps.map((i) => 'WP $i').join(', ')} |');
    }
    return sb.toString();
  }
}

/// The parsed output of one implement call.
class ImplementOutput {
  /// Creates an output.
  const ImplementOutput({
    this.files = const [],
    this.manualTasks = const [],
    this.newDependencies = const [],
    this.decisionNotes = const [],
    this.deleteFiles = const [],
    this.unchangedFiles = const [],
    this.summary = '',
  });

  /// Whole files.
  final List<GeneratedFile> files;

  /// Parked manual tasks.
  final List<ManualTask> manualTasks;

  /// Undeclared packages.
  final List<NewDependency> newDependencies;

  /// How the covered decisions were satisfied.
  final List<DecisionNote> decisionNotes;

  /// Project-prefixed paths the executor wants removed.
  final List<String> deleteFiles;

  /// Owned files the executor deliberately left unchanged (with reasons).
  final List<UnchangedFile> unchangedFiles;

  /// Markdown summary.
  final String summary;

  /// Parses the model JSON; [wp] becomes the source of the manual tasks; a missing `unchangedFiles` is an empty list.
  static ImplementOutput parse(Map<String, dynamic> json, {int? wp}) => ImplementOutput(
    files: GeneratedFile.parseList(json['files']),
    manualTasks: ManualTasks.parseModelTasks(json['manualTasks'], wp: wp),
    newDependencies: NewDependency.parseList(json['newDependencies']),
    decisionNotes: DecisionNote.parseList(json['decisionNotes']),
    deleteFiles: _strings(json['deleteFiles']),
    unchangedFiles: UnchangedFile.parseList(json['unchangedFiles']),
    summary: (json['summary'] ?? '').toString().trim(),
  );
}

/// Stage `implement`: one work package and a slice of the code -> whole files.
class ImplementPart implements StructuredCallPart {
  /// Creates the part.
  const ImplementPart();

  @override
  String get systemInstructions => _kImplementInstructions;

  @override
  List<JsonProperty> get properties => [
    ArrayProperty(
      'files',
      itemsType: JsonPropertyType.object,
      objectProperties: {'fileName': StringProperty('fileName'), 'code': StringProperty('code')},
    ),
    ArrayProperty(
      'manualTasks',
      itemsType: JsonPropertyType.object,
      objectProperties: {
        'kind': StringProperty('kind'),
        'target': StringProperty('target'),
        'text': StringProperty('text'),
      },
    ),
    ArrayProperty(
      'newDependencies',
      itemsType: JsonPropertyType.object,
      objectProperties: {
        'project': StringProperty('project'),
        'package': StringProperty('package'),
        'scope': StringProperty('scope'),
        'reason': StringProperty('reason'),
      },
    ),
    ArrayProperty(
      'decisionNotes',
      itemsType: JsonPropertyType.object,
      objectProperties: {'id': StringProperty('id'), 'how': StringProperty('how')},
    ),
    ArrayProperty('deleteFiles', itemsType: JsonPropertyType.string),
    ArrayProperty(
      'unchangedFiles',
      itemsType: JsonPropertyType.object,
      objectProperties: {'path': StringProperty('path'), 'reason': StringProperty('reason')},
    ),
    StringProperty('summary'),
  ];

  @override
  String get outputName => 'gantry_implement';

  @override
  String get outputDescription =>
      'Whole files for one work package plus parked manual tasks, undeclared dependencies, decision notes, files to delete, owned files left unchanged with reasons and a summary.';

  /// The WRITE POLICY section generated from the workspace scopes.
  static String writePolicySection(WorkspaceConfig workspace, Map<String, StackProfile> stacks) {
    final sb = StringBuffer()
      ..writeln('### WRITE POLICY ###')
      ..writeln(
        'Every fileName starts with the project folder. Only paths inside a writable scope with an allowed extension are written; everything else is skipped and reported. Dot-named files are never written.',
      );
    for (final p in workspace.projects) {
      final stack = stacks[p.stack];
      final exts = stack == null ? '(unknown stack)' : stack.writeExtensions.join(', ');
      final readOnly = <String>{if (stack != null) stack.manifest, ...workspace.manualFiles}.toList()..sort();
      final levels = stack == null ? <String>[] : (stack.gateLevels.toList()..sort());
      sb.writeln(
        '- project ${p.name} (stack ${p.stack}): writable scopes '
        '${p.writeScopes.isEmpty ? '(none - read-only project)' : p.writeScopes.map((s) => '${p.name}/$s').join(', ')}; '
        'allowed extensions: $exts; read-only files (manual, never output): ${readOnly.join(', ')}; '
        'gate levels: ${levels.isEmpty ? '(none)' : levels.join(', ')}',
      );
    }
    sb.writeln('### END WRITE POLICY ###');
    return sb.toString();
  }

  /// The decisions [wp] covers, looked up by id in [known] (first match wins); unknown ids get a placeholder text.
  static List<RunDecision> coveredDecisions(PlanWorkPackage wp, Iterable<RunDecision> known) {
    final byId = <String, RunDecision>{};
    for (final d in known) {
      byId.putIfAbsent(d.id.trim(), () => d);
    }
    final seen = <String>{};
    return [
      for (final raw in wp.covers)
        if (seen.add(raw.trim()))
          byId[raw.trim()] ?? RunDecision(id: raw.trim(), text: '(decision text not found in the run file or the plan)'),
    ];
  }

  /// The prompt block of one work package; [covered] become its 'This WP must satisfy' section.
  static String wpBlock(PlanWorkPackage wp, {List<RunDecision> covered = const []}) {
    final sb = StringBuffer()
      ..writeln('WP ${wp.index} — ${wp.title}')
      ..writeln('Goal: ${wp.goal.isEmpty ? '(none)' : wp.goal}')
      ..writeln('Deliverable: ${wp.deliverable.isEmpty ? '(none)' : wp.deliverable}')
      ..writeln('Files (yours, exclusive): ${wp.files.isEmpty ? '(none)' : wp.files.join(', ')}')
      ..writeln(
        'Hub files (touch additively, keep the rest intact): ${wp.hubFiles.isEmpty ? '(none)' : wp.hubFiles.join(', ')}',
      );
    if (covered.isNotEmpty) {
      sb.writeln('This WP must satisfy (binding decisions it covers - report how in decisionNotes):');
      for (final d in covered) {
        sb.writeln('- [${d.id.trim()}] ${d.text.replaceAll(RegExp(r'\s+'), ' ').trim()}');
      }
    }
    if (wp.details.trim().isNotEmpty) {
      sb
        ..writeln('Details:')
        ..writeln(wp.details.trim());
    }
    if (wp.acceptance.isNotEmpty) {
      sb.writeln('Acceptance:');
      for (final a in wp.acceptance) {
        if (a.isTest) {
          sb.writeln('- [test] gate ${a.command} of ${a.project} must be green${a.text.isEmpty ? '' : ': ${a.text}'}');
        } else {
          sb.writeln('- [code] ${a.text}');
        }
      }
    }
    if (wp.manualTasks.isNotEmpty) {
      sb.writeln('Manual tasks already parked by the plan (do not repeat): ${wp.manualTasks.join('; ')}');
    }
    return sb.toString();
  }

  /// The implement input. [attempt] > 1 adds the fix-round section with
  /// [gateOutput]; [hint] becomes the MY NOTE block; [decisions] become the
  /// binding-decisions block right after the run intent and, with the plan
  /// decisions, resolve the decisions the work package covers.
  static String buildInput({
    required String intent,
    required PlanWorkPackage wp,
    required String writePolicy,
    required String contextExplanation,
    PlanConfig? plan,
    List<PlanWorkPackage> done = const [],
    List<PlanWorkPackage> later = const [],
    String knowledge = '',
    String dossierSummary = '',
    int attempt = 1,
    String gateOutput = '',
    String? hint,
    List<RunDecision> decisions = const [],
  }) {
    final sb = StringBuffer()
      ..writeln('### RUN INTENT (what this run should achieve) ###')
      ..writeln(intent.trim().isEmpty ? '(none)' : intent.trim())
      ..writeln('### END RUN INTENT ###');
    writeDecisionBlock(sb, decisions);
    sb
      ..writeln()
      ..writeln('### WORK PLAN CONTEXT ###');
    if (plan == null) {
      sb.writeln('(no plan file - the work packages were derived from the intent)');
    } else {
      sb.writeln('Plan: ${plan.name.isEmpty ? '(unnamed)' : plan.name}');
      if (plan.goal.isNotEmpty) {
        sb
          ..writeln()
          ..writeln('Goal:')
          ..writeln(plan.goal);
      }
      if (plan.valueMoment.isNotEmpty) sb.writeln('Value moment: ${plan.valueMoment}');
      if (plan.coreRisk.isNotEmpty) sb.writeln('Core risk: ${plan.coreRisk}');
      if (plan.assumptions.isNotEmpty) {
        sb
          ..writeln()
          ..writeln('Assumptions (confirmed/adjusted ones are decisions, open ones: follow the recommendation):');
        for (final a in plan.assumptions) {
          final rec = a.recommendation.isEmpty ? '' : ' (recommendation: ${a.recommendation})';
          final note = a.userNote.isEmpty ? '' : ' — user note: ${a.userNote}';
          sb.writeln('- ${a.id} [${a.status}] ${a.text}$rec$note');
        }
      }
    }
    if (done.isNotEmpty) {
      sb
        ..writeln()
        ..writeln('Already done (their results are in the attached files and in the surface map):');
      for (final w in done) {
        sb.writeln('- WP ${w.index} ${w.title}${w.deliverable.isEmpty ? '' : ' — ${w.deliverable}'}');
      }
    }
    if (later.isNotEmpty) {
      sb
        ..writeln()
        ..writeln('Coming later (do NOT do these now; a placeholder that compiles is fine):');
      for (final w in later) {
        sb.writeln('- WP ${w.index} ${w.title}');
      }
    }
    sb.writeln('### END WORK PLAN CONTEXT ###');

    if (knowledge.trim().isNotEmpty) {
      sb
        ..writeln()
        ..writeln(knowledge.trim());
    }
    if (dossierSummary.trim().isNotEmpty) {
      sb
        ..writeln()
        ..writeln('### INVESTIGATION DOSSIER (summary) ###')
        ..writeln(dossierSummary.trim())
        ..writeln('### END DOSSIER ###');
    }

    final covered = coveredDecisions(wp, [...decisions, ...?plan?.decisions]);
    sb
      ..writeln()
      ..writeln('### THE WORK PACKAGE TO EXECUTE NOW ###')
      ..write(wpBlock(wp, covered: covered))
      ..writeln('### END WORK PACKAGE ###')
      ..writeln()
      ..write(writePolicy)
      ..writeln()
      ..writeln('### CONTEXT YOU HAVE ###')
      ..writeln(contextExplanation.trim())
      ..writeln(
        'Files attached in full are the ones you edit (your files, the hub files, the contract files) plus what they import. Every other file of the workspace is in the SURFACE MAP section - use it, do not ask for it.',
      )
      ..writeln('### END CONTEXT YOU HAVE ###');

    if (attempt > 1) {
      sb
        ..writeln()
        ..writeln('### FIX ROUND $attempt — GATE OUTPUT (new signatures against the baseline only) ###')
        ..writeln(gateOutput.trim().isEmpty ? '(no gate output)' : gateOutput.trim())
        ..writeln(
          'Fix only this: the signatures above are new against the baseline and therefore yours. Signatures that already existed on the base commit are not shown and not yours. Your previous output is on disk and attached in full - fix in place, output every file you change as a whole file, do not start over.',
        )
        ..writeln('### END GATE OUTPUT ###');
    }

    final note = (hint ?? '').trim();
    if (note.isNotEmpty) {
      sb
        ..writeln()
        ..writeln('### MY NOTE FOR THIS WORK PACKAGE (highest priority — may override the package text) ###')
        ..writeln(note)
        ..writeln('### END ###');
    }
    return sb.toString();
  }
}

/// The result of a derive call: the plan, its raw JSON (written as
/// derived.plan.json), the parse warnings and the open questions of a skeleton.
class DerivedPlan {
  /// Creates the record.
  const DerivedPlan({
    required this.plan,
    required this.raw,
    this.issues = const [],
    this.changeSummary = '',
    this.openQuestions = const [],
  });

  /// The parsed plan.
  final PlanConfig plan;

  /// The plan as JSON (never carries the open questions).
  final Map<String, Object?> raw;

  /// Warnings of the tolerant parse.
  final List<ValidationIssue> issues;

  /// The model's change summary.
  final String changeSummary;

  /// Design choices the skeleton left open (empty for details and single-call derives).
  final List<SkeletonOpenQuestion> openQuestions;
}

/// Stage `derive` (single call, kept for compatibility): intent + dossier + surface map -> work packages in the plan shape; also the shared input builder and parser of the two-phase derive.
class DerivePart implements StructuredCallPart {
  /// Creates the part.
  const DerivePart();

  @override
  String get systemInstructions => _kDeriveInstructions;

  @override
  List<JsonProperty> get properties => [
    ArrayProperty(
      'workPackages',
      itemsType: JsonPropertyType.object,
      objectProperties: {
        'index': NumberProperty('index'),
        'title': StringProperty('title'),
        'goal': StringProperty('goal'),
        'deliverable': StringProperty('deliverable'),
        'files': ArrayProperty('files', itemsType: JsonPropertyType.string),
        'hubFiles': ArrayProperty('hubFiles', itemsType: JsonPropertyType.string),
        'details': StringProperty('details'),
        'manualTasks': ArrayProperty('manualTasks', itemsType: JsonPropertyType.string),
        'acceptance': ArrayProperty(
          'acceptance',
          itemsType: JsonPropertyType.object,
          objectProperties: {
            'kind': StringProperty('kind'),
            'project': StringProperty('project'),
            'command': StringProperty('command'),
            'text': StringProperty('text'),
          },
        ),
        'covers': ArrayProperty('covers', itemsType: JsonPropertyType.string),
      },
    ),
    StringProperty('changeSummary'),
  ];

  @override
  String get outputName => 'gantry_derive';

  @override
  String get outputDescription => 'Sequential work packages in the plan shape (with covered decision ids) plus a change summary.';

  /// The derive input; the surface map travels as a context section,
  /// [decisions] become the binding-decisions block right after the intent,
  /// [uncovered] (a re-derive) the coverage gap of the previous answer,
  /// [budgetTokens] and [implementBudgetTokens] the OUTPUT BUDGET section
  /// (0 = none) and [splitNote] the split proposal of a re-skeleton.
  static String buildInput({
    required String intent,
    required String writePolicy,
    String dossierSummary = '',
    String knowledge = '',
    String? myNote,
    List<RunDecision> decisions = const [],
    List<RunDecision> uncovered = const [],
    int budgetTokens = 0,
    int implementBudgetTokens = 0,
    String splitNote = '',
  }) {
    final sb = StringBuffer()
      ..writeln('### RUN INTENT (what I want - highest priority) ###')
      ..writeln(intent.trim().isEmpty ? '(none)' : intent.trim())
      ..writeln('### END RUN INTENT ###');
    writeDecisionBlock(sb, decisions);
    if (orderDecisions(decisions).isNotEmpty) {
      sb
        ..writeln()
        ..writeln(
          'Coverage rule: every binding decision above appears in the `covers` of at least one work package, and every package that covers a decision carries at least one acceptance check that proves it.',
        );
    }
    if (uncovered.isNotEmpty) {
      sb
        ..writeln()
        ..writeln('### DECISION COVERAGE GAP (your previous answer) ###')
        ..writeln(
          'Your previous work packages covered none of these binding decisions. Add each to the `covers` of the package that implements it (with an acceptance check), or add a package for it:',
        );
      for (final d in uncovered) {
        sb.writeln('- [${d.id.trim()}] ${d.text.replaceAll(RegExp(r'\s+'), ' ').trim()}');
      }
      sb.writeln('### END ###');
    }
    if (dossierSummary.trim().isNotEmpty) {
      sb
        ..writeln()
        ..writeln('### INVESTIGATION DOSSIER (summary) ###')
        ..writeln(dossierSummary.trim())
        ..writeln('### END DOSSIER ###');
    }
    if (knowledge.trim().isNotEmpty) {
      sb
        ..writeln()
        ..writeln(knowledge.trim());
    }
    sb
      ..writeln()
      ..write(writePolicy)
      ..writeln()
      ..writeln('### EXISTING CODE ###')
      ..writeln(
        'The SURFACE MAP attached as context is what exists today: paths, imports, signatures, doc comments. Existing paths verbatim, new files next to their neighbours.',
      );
    if (budgetTokens > 0 || implementBudgetTokens > 0) {
      sb
        ..writeln()
        ..writeln('### OUTPUT BUDGET ###');
      if (budgetTokens > 0) {
        sb.writeln(
          'This answer: keep the whole answer including your reasoning well under $budgetTokens tokens. Decide trade-offs briefly; do not draft details, plan text or code in your reasoning.',
        );
      }
      if (implementBudgetTokens > 0) {
        sb.writeln(
          'One work package: its executor writes every owned file whole (plus about 30 percent of each hub file) in ONE answer of at most ~$implementBudgetTokens tokens (about 4 chars per token; existing file sizes are the line counts in the surface map). Prefer more, smaller work packages.',
        );
      }
      sb.writeln('### END ###');
    }
    if (splitNote.trim().isNotEmpty) {
      sb
        ..writeln()
        ..writeln('### SPLIT THESE WORK PACKAGES (your previous answer was over the output budget) ###')
        ..writeln(splitNote.trim())
        ..writeln('### END ###');
    }
    final note = (myNote ?? '').trim();
    if (note.isNotEmpty) {
      sb
        ..writeln()
        ..writeln('### MY NOTE (highest priority) ###')
        ..writeln(note)
        ..writeln('### END ###');
    }
    return sb.toString();
  }

  /// The plan-shape JSON of [wp] (the derived.plan.json work package format); [details] and [manualTasks] replace the package's own.
  static Map<String, Object?> workPackageJson(PlanWorkPackage wp, {String? details, List<String>? manualTasks}) => {
    'index': wp.index,
    'title': wp.title,
    'goal': wp.goal,
    'deliverable': wp.deliverable,
    'files': List<String>.of(wp.files),
    'hubFiles': List<String>.of(wp.hubFiles),
    'details': details ?? wp.details,
    'manualTasks': List<String>.of(manualTasks ?? wp.manualTasks),
    'acceptance': [
      for (final a in wp.acceptance) {'kind': a.kind, 'project': a.project, 'command': a.command, 'text': a.text},
    ],
    'covers': List<String>.of(wp.covers),
  };

  /// Parses the model JSON into a plan (titleless WPs dropped, broken
  /// indexes renumbered by the tolerant plan parser; covers kept); optional
  /// `openQuestions` are parsed into [DerivedPlan.openQuestions] and never
  /// enter the raw plan.
  static DerivedPlan parse(
    Map<String, dynamic> json, {
    required String name,
    String goal = '',
    String file = 'derived.plan.json',
  }) {
    final rawWps = json['workPackages'];
    final raw = <String, dynamic>{
      'gantry': 0,
      'name': name,
      'goal': goal,
      'workPackages': rawWps is List ? rawWps : <Object?>[],
    };
    final issues = <ValidationIssue>[];
    final plan = PlanConfig.fromMap(raw, file, issues);
    final summary = (json['changeSummary'] ?? '').toString().trim();
    return DerivedPlan(
      plan: plan,
      raw: {...raw, 'changeSummary': summary},
      issues: List.unmodifiable(issues),
      changeSummary: summary,
      openQuestions: List.unmodifiable(SkeletonOpenQuestion.parseList(json['openQuestions'])),
    );
  }
}

/// Stage `derive_skeleton`: intent + dossier + surface map -> work packages without details (titles, goals, files, hub files, acceptance, covers, order) plus the open design questions.
class DeriveSkeletonPart implements StructuredCallPart {
  /// Creates the part.
  const DeriveSkeletonPart();

  @override
  String get systemInstructions => _kDeriveSkeletonInstructions;

  @override
  List<JsonProperty> get properties => [
    ArrayProperty(
      'workPackages',
      itemsType: JsonPropertyType.object,
      objectProperties: {
        'index': NumberProperty('index'),
        'title': StringProperty('title'),
        'goal': StringProperty('goal'),
        'deliverable': StringProperty('deliverable'),
        'files': ArrayProperty('files', itemsType: JsonPropertyType.string),
        'hubFiles': ArrayProperty('hubFiles', itemsType: JsonPropertyType.string),
        'acceptance': ArrayProperty(
          'acceptance',
          itemsType: JsonPropertyType.object,
          objectProperties: {
            'kind': StringProperty('kind'),
            'project': StringProperty('project'),
            'command': StringProperty('command'),
            'text': StringProperty('text'),
          },
        ),
        'covers': ArrayProperty('covers', itemsType: JsonPropertyType.string),
      },
    ),
    ArrayProperty(
      'openQuestions',
      itemsType: JsonPropertyType.object,
      objectProperties: {
        'question': StringProperty('question'),
        'options': ArrayProperty('options', itemsType: JsonPropertyType.string),
        'recommendation': StringProperty('recommendation'),
        'conflictsWith': ArrayProperty('conflictsWith', itemsType: JsonPropertyType.string),
      },
    ),
    StringProperty('changeSummary'),
  ];

  @override
  String get outputName => 'gantry_derive_skeleton';

  @override
  String get outputDescription =>
      'The skeleton of sequential work packages (no details): titles, goals, deliverables, files, hub files, acceptance, covered decision ids, open design questions, plus a change summary.';

  /// The skeleton input (see DerivePart.buildInput): the budget of this call, the per-package implement budget and an optional split proposal.
  static String buildInput({
    required String intent,
    required String writePolicy,
    String dossierSummary = '',
    String knowledge = '',
    String? myNote,
    List<RunDecision> decisions = const [],
    List<RunDecision> uncovered = const [],
    int budgetTokens = 0,
    int implementBudgetTokens = 0,
    String splitNote = '',
  }) => DerivePart.buildInput(
    intent: intent,
    writePolicy: writePolicy,
    dossierSummary: dossierSummary,
    knowledge: knowledge,
    myNote: myNote,
    decisions: decisions,
    uncovered: uncovered,
    budgetTokens: budgetTokens,
    implementBudgetTokens: implementBudgetTokens,
    splitNote: splitNote,
  );
}

/// The details of one derived work package as a details call returned them.
class DerivedDetails {
  /// Creates the record.
  const DerivedDetails({this.details = '', this.manualTasks = const []});

  /// Self-contained executor instructions.
  final String details;

  /// Manual steps of the package.
  final List<String> manualTasks;
}

/// Stage `derive_details`: the skeleton plus one work package -> that package's details and manual tasks.
class DeriveDetailsPart implements StructuredCallPart {
  /// Creates the part.
  const DeriveDetailsPart();

  /// Heading of the block holding the work package to detail.
  static const String wpHeading = '### THE WORK PACKAGE TO DETAIL NOW ###';

  @override
  String get systemInstructions => _kDeriveDetailsInstructions;

  @override
  List<JsonProperty> get properties => [
    StringProperty('details'),
    ArrayProperty('manualTasks', itemsType: JsonPropertyType.string),
  ];

  @override
  String get outputName => 'gantry_derive_details';

  @override
  String get outputDescription => 'Self-contained details and manual tasks of exactly one work package of the skeleton.';

  /// One line per skeleton work package: index, title, goal, files and hub files.
  static String skeletonOverview(PlanConfig skeleton) {
    final sb = StringBuffer();
    for (final wp in skeleton.workPackages) {
      sb.writeln(
        '- WP ${wp.index} ${wp.title}${wp.goal.isEmpty ? '' : ' — ${wp.goal}'} '
        '(files: ${wp.files.isEmpty ? '(none)' : wp.files.join(', ')}; '
        'hub files: ${wp.hubFiles.isEmpty ? '(none)' : wp.hubFiles.join(', ')})',
      );
    }
    return sb.toString().trim();
  }

  /// The details input of [wp]; the surface map travels as a context section and [decisions] become the binding-decisions block.
  static String buildInput({
    required String intent,
    required PlanWorkPackage wp,
    required String skeletonOverview,
    required String writePolicy,
    String dossierSummary = '',
    String knowledge = '',
    List<RunDecision> decisions = const [],
    int budgetTokens = 0,
  }) {
    final sb = StringBuffer()
      ..writeln('### RUN INTENT (what I want - highest priority) ###')
      ..writeln(intent.trim().isEmpty ? '(none)' : intent.trim())
      ..writeln('### END RUN INTENT ###');
    writeDecisionBlock(sb, decisions);
    if (dossierSummary.trim().isNotEmpty) {
      sb
        ..writeln()
        ..writeln('### INVESTIGATION DOSSIER (summary) ###')
        ..writeln(dossierSummary.trim())
        ..writeln('### END DOSSIER ###');
    }
    if (knowledge.trim().isNotEmpty) {
      sb
        ..writeln()
        ..writeln(knowledge.trim());
    }
    sb
      ..writeln()
      ..writeln('### THE PLAN SKELETON (all work packages, titles and files only) ###')
      ..writeln(skeletonOverview.trim().isEmpty ? '(empty)' : skeletonOverview.trim())
      ..writeln('### END SKELETON ###')
      ..writeln()
      ..writeln(wpHeading)
      ..write(ImplementPart.wpBlock(wp, covered: ImplementPart.coveredDecisions(wp, decisions)))
      ..writeln('### END WORK PACKAGE ###')
      ..writeln()
      ..write(writePolicy);
    if (budgetTokens > 0) {
      sb
        ..writeln()
        ..writeln('### OUTPUT BUDGET ###')
        ..writeln(
          'Keep the whole answer including your reasoning well under $budgetTokens tokens: write instructions, not code.',
        )
        ..writeln('### END ###');
    }
    sb
      ..writeln()
      ..writeln('### EXISTING CODE ###')
      ..writeln('The SURFACE MAP attached as context is what exists today: paths, imports, signatures, doc comments.');
    return sb.toString();
  }

  /// Parses the model JSON of one details call.
  static DerivedDetails parse(Map<String, dynamic> json) => DerivedDetails(
    details: json['details'] is String ? (json['details'] as String).trim() : '',
    manualTasks: _strings(json['manualTasks']),
  );
}
