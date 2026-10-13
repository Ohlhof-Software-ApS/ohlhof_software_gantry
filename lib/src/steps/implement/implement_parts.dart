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

/// The shared preamble of every Gantry stage instruction (Frank's voice).
const String kGantryPreamble = '''
[how_my_tool_works]
I (Frank, 36, senior software developer and entrepreneur, German, living in Denmark) build and update my own software projects with Gantry, my run-file driven build engine. Gantry works in steps and every AI stage is ONE call to you with a structured JSON answer. Between the calls you have no memory - Gantry carries the state (the run intent, a work plan, the code in isolated git worktrees, my notes) from call to call. That is why everything you write for a later stage has to be self-contained: the you that executes a work package later only sees the run intent, the plan goal, the assumptions, that one work package and a SLICE of the code. Not this conversation.

Gantry writes your files into isolated git worktrees on a run branch, runs the gates (analyze, tests) against a baseline, commits per work package, and I review the branch before anything is merged - so be bold with whole-file replacements but exact with paths. Gantry writes TEXT files only and never runs commands from your output: commands come from my stack profiles only.

Manual tasks (env variables, server changes, package installs, assets, testing) are never done mid work package: you assume they are done, continue, and list them so I do all of them after the run.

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
- Fix round: fix exactly what the gate output names, keep everything else, output every file you change as a whole file. Do not start over, do not "improve" unrelated parts. Signatures that already existed on the base commit are not shown and not yours.
- summary: markdown, short - what you delivered per file (one line each), deviations, decisions, what should compile now. Do not repeat the code.
<important>If a 'MY NOTE FOR THIS WORK PACKAGE' block is present, it is the highest-priority instruction and may override the package text. The write policy always wins over everything.</important>
[/tasks]
[output]
files => every changed or created file with exact '<project>/...' fileName and complete code;
manualTasks => parked manual steps (kind, target, text);
newDependencies => undeclared packages you import (project, package, scope, reason); empty when none;
summary => short markdown;
[/output]
''';

const String _kDeriveInstructions = '''
$kGantryPreamble
[context]
The prompt contains the run intent (what I want), the investigation dossier if there was one, knowledge sections from my docs and the WRITE POLICY of the workspace (projects, writable scopes, extensions, gate levels). Attached as context is the SURFACE MAP of the code that exists today: paths, imports, signatures, doc comments. There is no plan file - you write the work packages.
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
- acceptance: 1-4 checks. kind test = project + command, where command is a GATE LEVEL listed for that project in the write policy (e.g. unit) - never a shell command; kind code = text checkable by reading code (project and command empty).
changeSummary: a short markdown list - how many packages, what each delivers, what you deferred.
<important>Self-containment is not optional. Exclusive file ownership, hub files additive, exact project-prefixed paths inside the write policy. Manifests (pubspec.yaml, package.json) never appear in files or hubFiles - needed packages become manual tasks. Plan the change I described, not a bigger one.</important>
[/tasks]
[output]
workPackages => sequential, self-contained packages (index, title, goal, deliverable, files, hubFiles, details, manualTasks, acceptance);
changeSummary => short markdown;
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

/// The parsed output of one implement call.
class ImplementOutput {
  /// Creates an output.
  const ImplementOutput({
    this.files = const [],
    this.manualTasks = const [],
    this.newDependencies = const [],
    this.summary = '',
  });

  /// Whole files.
  final List<GeneratedFile> files;

  /// Parked manual tasks.
  final List<ManualTask> manualTasks;

  /// Undeclared packages.
  final List<NewDependency> newDependencies;

  /// Markdown summary.
  final String summary;

  /// Parses the model JSON; [wp] becomes the source of the manual tasks.
  static ImplementOutput parse(Map<String, dynamic> json, {int? wp}) => ImplementOutput(
    files: GeneratedFile.parseList(json['files']),
    manualTasks: ManualTasks.parseModelTasks(json['manualTasks'], wp: wp),
    newDependencies: NewDependency.parseList(json['newDependencies']),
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
    StringProperty('summary'),
  ];

  @override
  String get outputName => 'gantry_implement';

  @override
  String get outputDescription =>
      'Whole files for one work package plus parked manual tasks, undeclared dependencies and a summary.';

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

  /// The prompt block of one work package.
  static String wpBlock(PlanWorkPackage wp) {
    final sb = StringBuffer()
      ..writeln('WP ${wp.index} — ${wp.title}')
      ..writeln('Goal: ${wp.goal.isEmpty ? '(none)' : wp.goal}')
      ..writeln('Deliverable: ${wp.deliverable.isEmpty ? '(none)' : wp.deliverable}')
      ..writeln('Files (yours, exclusive): ${wp.files.isEmpty ? '(none)' : wp.files.join(', ')}')
      ..writeln(
        'Hub files (touch additively, keep the rest intact): ${wp.hubFiles.isEmpty ? '(none)' : wp.hubFiles.join(', ')}',
      );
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
  /// binding-decisions block right after the run intent.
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

    sb
      ..writeln()
      ..writeln('### THE WORK PACKAGE TO EXECUTE NOW ###')
      ..write(wpBlock(wp))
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
/// derived.plan.json) and the parse warnings.
class DerivedPlan {
  /// Creates the record.
  const DerivedPlan({required this.plan, required this.raw, this.issues = const [], this.changeSummary = ''});

  /// The parsed plan.
  final PlanConfig plan;

  /// The plan as JSON.
  final Map<String, Object?> raw;

  /// Warnings of the tolerant parse.
  final List<ValidationIssue> issues;

  /// The model's change summary.
  final String changeSummary;
}

/// Stage `derive`: intent + dossier + surface map -> work packages in the plan shape.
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
      },
    ),
    StringProperty('changeSummary'),
  ];

  @override
  String get outputName => 'gantry_derive';

  @override
  String get outputDescription => 'Sequential work packages in the plan shape plus a change summary.';

  /// The derive input; the surface map travels as a context section and
  /// [decisions] become the binding-decisions block right after the intent.
  static String buildInput({
    required String intent,
    required String writePolicy,
    String dossierSummary = '',
    String knowledge = '',
    String? myNote,
    List<RunDecision> decisions = const [],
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
      ..write(writePolicy)
      ..writeln()
      ..writeln('### EXISTING CODE ###')
      ..writeln(
        'The SURFACE MAP attached as context is what exists today: paths, imports, signatures, doc comments. Existing paths verbatim, new files next to their neighbours.',
      );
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

  /// Parses the model JSON into a plan (titleless WPs dropped, broken
  /// indexes renumbered by the tolerant plan parser).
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
    );
  }
}
