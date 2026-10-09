import 'validation.dart';

/// The fixed step vocabulary; a run file can only use these names.
const List<String> kStepTypes = ['investigate', 'capture', 'implement', 'gate', 'triage', 'review', 'report'];

/// Roles that can be routed to a provider/model.
const List<String> kRoutingRoles = ['default', 'investigate', 'implement', 'triage', 'review'];

/// Events a run can notify about.
const List<String> kNotifyEvents = ['done', 'failed', 'needs_you'];

/// One routing entry: role -> `providerId:model`.
class RouteSpec {
  /// The routed role.
  final String role;

  /// Machine provider id.
  final String providerId;

  /// Provider model id.
  final String model;

  /// Creates a route.
  const RouteSpec({required this.role, required this.providerId, required this.model});

  /// `providerId:model`.
  String get label => '$providerId:$model';

  /// Parses `providerId:model` (split at the first colon).
  static RouteSpec? parse(String role, Object? raw, String file, String keyPath, List<ValidationIssue> issues) {
    final text = raw is String ? raw.trim() : '';
    final idx = text.indexOf(':');
    final provider = idx <= 0 ? '' : text.substring(0, idx).trim();
    final model = idx <= 0 ? '' : text.substring(idx + 1).trim();
    if (provider.isEmpty || model.isEmpty) {
      issues.add(ValidationIssue.error(file, keyPath, 'must be "providerId:model", got ${describeType(raw)}'));
      return null;
    }
    return RouteSpec(role: role, providerId: provider, model: model);
  }
}

/// A knowledge file a run attaches (optionally only some sections).
class KnowledgeRef {
  /// Project-prefixed file path.
  final String file;

  /// Markdown section headings to include; empty = whole file.
  final List<String> sections;

  /// Key path of the file entry in the run file.
  final String keyPath;

  /// Creates a knowledge reference.
  const KnowledgeRef({required this.file, this.sections = const [], this.keyPath = ''});
}

/// When loops stop or escalate.
class StopRules {
  /// Rounds without progress before stopping a loop.
  final int noProgressRounds;

  /// stop | escalate when the same error appears twice.
  final String sameErrorTwice;

  /// escalate_once | stop on an environment failure.
  final String envFailure;

  /// Escalate when cost exceeds this multiple of the estimate.
  final double costFuseMultiple;

  /// Creates stop rules.
  const StopRules({
    this.noProgressRounds = 2,
    this.sameErrorTwice = 'stop',
    this.envFailure = 'escalate_once',
    this.costFuseMultiple = 3,
  });

  /// Parses `stopRules` (defaults when [r] is null).
  static StopRules fromReader(FieldReader? r) {
    if (r == null) return const StopRules();
    r.warnUnknownKeys(const ['noProgressRounds', 'sameErrorTwice', 'envFailure', 'costFuse']);
    return StopRules(
      noProgressRounds: r.intOr('noProgressRounds', 2, min: 1),
      sameErrorTwice: r.oneOf('sameErrorTwice', const ['stop', 'escalate'], fallback: 'stop') ?? 'stop',
      envFailure: r.oneOf('envFailure', const ['escalate_once', 'stop'], fallback: 'escalate_once') ?? 'escalate_once',
      costFuseMultiple: _costFuse(r),
    );
  }

  static double _costFuse(FieldReader r) {
    final raw = r.data['costFuse'];
    if (raw == null) return 3;
    if (raw is num && raw >= 1) return raw.toDouble();
    final m = RegExp(r'^(\d+(?:\.\d+)?)\s*x(?:_estimate)?$').firstMatch('$raw'.trim().toLowerCase());
    final value = m == null ? null : double.tryParse(m.group(1)!);
    if (value == null || value < 1) {
      r.error('costFuse', 'must look like "3x_estimate" (a multiple >= 1 of the cost estimate), got ${describeType(raw)}');
      return 3;
    }
    return value;
  }
}

/// One step of a run (fixed vocabulary, see [kStepTypes]).
sealed class StepSpec {
  /// Position in the run file's `steps` list.
  final int index;

  /// Creates a step.
  const StepSpec(this.index);

  /// The step type name.
  String get type;

  /// `steps[i].<type>`.
  String get keyPath => 'steps[$index].$type';
}

/// Pull-based exploration that answers a question with a dossier.
final class InvestigateSpec extends StepSpec {
  /// The question to answer.
  final String question;

  /// Project-prefixed paths the investigation may read.
  final List<String> scope;

  /// Tool-loop round budget.
  final int maxRounds;

  /// Conditions that end the investigation early.
  final List<String> stopIf;

  /// Creates an investigate step.
  const InvestigateSpec(super.index, {required this.question, this.scope = const [], this.maxRounds = 6, this.stopIf = const []});

  @override
  String get type => 'investigate';
}

/// Runs a consented command and collects its outputs.
final class CaptureSpec extends StepSpec {
  /// Runner id.
  final String runner;

  /// The command (needs consent via --accept-commands).
  final String command;

  /// human | none: whether a human approves the captured outputs.
  final String approve;

  /// Output globs to collect.
  final List<String> outputs;

  /// Creates a capture step.
  const CaptureSpec(super.index, {this.runner = 'local', required this.command, this.approve = 'human', this.outputs = const []});

  @override
  String get type => 'capture';
}

/// Implements the plan's work packages (or derives them).
final class ImplementSpec extends StepSpec {
  /// plan | derive.
  final String mode;

  /// Gate levels run after every work package.
  final List<String> perWpGates;

  /// Fix rounds per work package.
  final int fixAttempts;

  /// Token budget of the context selector.
  final int contextBudgetTokens;

  /// Creates an implement step.
  const ImplementSpec(super.index, {this.mode = 'plan', this.perWpGates = const [], this.fixAttempts = 2, this.contextBudgetTokens = 150000});

  @override
  String get type => 'implement';
}

/// An extra gate on one project.
class GateExtra {
  /// Project name.
  final String project;

  /// Gate level of the project's stack.
  final String gate;

  /// Key path in the run file.
  final String keyPath;

  /// Creates an extra gate.
  const GateExtra({required this.project, required this.gate, this.keyPath = ''});
}

/// Baseline-aware gates over the touched projects.
final class GateSpec extends StepSpec {
  /// auto | off.
  final String blastRadius;

  /// Gate levels to run.
  final List<String> levels;

  /// Additional project gates.
  final List<GateExtra> extra;

  /// Creates a gate step.
  const GateSpec(super.index, {this.blastRadius = 'auto', this.levels = const [], this.extra = const []});

  @override
  String get type => 'gate';
}

/// Classifies findings and escalates what Gantry may not decide.
final class TriageSpec extends StepSpec {
  /// Finding kinds that always escalate.
  final List<String> escalate;

  /// Creates a triage step.
  const TriageSpec(super.index, {this.escalate = const []});

  @override
  String get type => 'triage';
}

/// Map-reduce review of the result.
final class ReviewSpec extends StepSpec {
  /// map_reduce.
  final String mode;

  /// Whether review findings are fixed automatically.
  final bool autoFix;

  /// Creates a review step.
  const ReviewSpec(super.index, {this.mode = 'map_reduce', this.autoFix = false});

  @override
  String get type => 'review';
}

/// Writes REPORT.md.
final class ReportSpec extends StepSpec {
  /// Creates a report step.
  const ReportSpec(super.index);

  @override
  String get type => 'report';
}

/// `*.run.yaml`: the human-authored contract of one run.
class RunConfig {
  /// The file this config was loaded from.
  final String file;

  /// Run name.
  final String name;

  /// What the run should achieve.
  final String intent;

  /// Workspace name (`workspaces/<name>/workspace.yaml`).
  final String workspace;

  /// Plan path relative to the run file (optional).
  final String? planPath;

  /// Knowledge files.
  final List<KnowledgeRef> knowledge;

  /// Role -> route; contains `default` when valid.
  final Map<String, RouteSpec> routing;

  /// auto | manual.
  final String merge;

  /// Notify events.
  final List<String> notify;

  /// Loop stop rules.
  final StopRules stopRules;

  /// The steps in order.
  final List<StepSpec> steps;

  /// Extra commands the run may execute (consented via --accept-commands).
  final List<String> commands;

  /// Creates a run config.
  const RunConfig({
    required this.file,
    required this.name,
    required this.intent,
    required this.workspace,
    this.planPath,
    this.knowledge = const [],
    this.routing = const {},
    this.merge = 'manual',
    this.notify = const [],
    this.stopRules = const StopRules(),
    this.steps = const [],
    this.commands = const [],
  });

  /// The route of [role], falling back to `default`.
  RouteSpec? routeFor(String role) => routing[role] ?? routing['default'];

  /// All steps of type [T].
  Iterable<T> stepsOf<T extends StepSpec>() => steps.whereType<T>();

  /// Parses a run file; null when unusable (issues recorded).
  static RunConfig? fromMap(Map<String, dynamic> map, String file, List<ValidationIssue> issues) {
    checkFormatVersion(map, file, issues);
    final r = FieldReader(map, file, '', issues);
    r.warnUnknownKeys(const [
      'gantry',
      'run',
      'intent',
      'workspace',
      'plan',
      'knowledge',
      'routing',
      'merge',
      'notify',
      'stopRules',
      'steps',
      'commands',
    ]);
    final name = r.str('run', required: true);
    final intent = r.str('intent', required: true);
    final workspace = r.str('workspace', required: true);
    final validWorkspace = workspace != null && kSimpleNamePattern.hasMatch(workspace);
    if (workspace != null && !validWorkspace) {
      r.error('workspace', '"$workspace" is not a valid workspace name (a folder under <config-root>/workspaces)');
    }
    final planPath = r.str('plan');

    final knowledge = <KnowledgeRef>[];
    final rawKnowledge = r.list('knowledge') ?? const <dynamic>[];
    for (var i = 0; i < rawKnowledge.length; i++) {
      final item = rawKnowledge[i];
      final keyPath = 'knowledge[$i]';
      if (item is String && item.trim().isNotEmpty) {
        knowledge.add(KnowledgeRef(file: item.trim(), keyPath: keyPath));
      } else if (item is Map) {
        final kr = FieldReader(item.map((k, v) => MapEntry(k.toString(), v)), file, keyPath, issues);
        kr.warnUnknownKeys(const ['file', 'sections']);
        final f = kr.str('file', required: true);
        final sections = kr.stringList('sections');
        if (f != null) knowledge.add(KnowledgeRef(file: f, sections: List.unmodifiable(sections), keyPath: kr.path('file')));
      } else {
        issues.add(ValidationIssue.error(file, keyPath, 'must be a path or a map {file, sections}, got ${describeType(item)}'));
      }
    }

    final routing = r.mapOf<RouteSpec>('routing', (role, v, kp) {
      if (!kRoutingRoles.contains(role)) {
        issues.add(ValidationIssue.error(file, kp, 'unknown role "$role" (roles: ${kRoutingRoles.join(', ')})'));
        return null;
      }
      return RouteSpec.parse(role, v, file, kp, issues);
    }, required: true);
    if (r.data['routing'] is Map && !(r.data['routing'] as Map).containsKey('default')) {
      issues.add(ValidationIssue.error(file, 'routing.default', 'is required (the fallback route of every role)'));
    }

    final merge = r.oneOf('merge', const ['auto', 'manual'], fallback: 'manual') ?? 'manual';
    final notify = r.stringList('notify');
    for (var k = 0; k < notify.length; k++) {
      if (!kNotifyEvents.contains(notify[k])) {
        issues.add(ValidationIssue.error(file, 'notify[$k]', 'unknown event "${notify[k]}" (events: ${kNotifyEvents.join(', ')})'));
      }
    }
    final stopRules = StopRules.fromReader(r.child('stopRules'));
    final steps = _parseSteps(r, planPath != null);
    final commands = r.stringList('commands');

    if (name == null || intent == null || !validWorkspace) return null;
    return RunConfig(
      file: file,
      name: name,
      intent: intent,
      workspace: workspace,
      planPath: planPath,
      knowledge: List.unmodifiable(knowledge),
      routing: Map.unmodifiable(routing),
      merge: merge,
      notify: List.unmodifiable(notify),
      stopRules: stopRules,
      steps: List.unmodifiable(steps),
      commands: List.unmodifiable(commands),
    );
  }

  static List<StepSpec> _parseSteps(FieldReader r, bool hasPlan) {
    final out = <StepSpec>[];
    final raw = r.list('steps', required: true);
    if (raw == null) return out;
    if (raw.isEmpty) {
      r.error('steps', 'must contain at least one step');
      return out;
    }
    for (var i = 0; i < raw.length; i++) {
      final item = raw[i];
      final keyPath = 'steps[$i]';
      String type;
      var body = <String, dynamic>{};
      if (item is String && item.trim().isNotEmpty) {
        type = item.trim();
      } else if (item is Map) {
        if (item.length != 1) {
          r.issues.add(
            ValidationIssue.error(
              r.file,
              keyPath,
              'each step is a single-key map like "- implement: {...}", got keys: ${item.keys.join(', ')}',
            ),
          );
          continue;
        }
        type = item.keys.first.toString();
        final value = item.values.first;
        if (value is Map) {
          body = value.map((k, v) => MapEntry(k.toString(), v));
        } else if (value != null) {
          r.issues.add(ValidationIssue.error(r.file, '$keyPath.$type', 'step settings must be a map, got ${describeType(value)}'));
          continue;
        }
      } else {
        r.issues.add(ValidationIssue.error(r.file, keyPath, 'must be a step name or a single-key map, got ${describeType(item)}'));
        continue;
      }
      if (!kStepTypes.contains(type)) {
        r.issues.add(
          ValidationIssue.error(r.file, keyPath, 'unknown step type $type (fixed vocabulary: ${kStepTypes.join(', ')})'),
        );
        continue;
      }
      final sr = FieldReader(body, r.file, '$keyPath.$type', r.issues);
      final StepSpec? step = switch (type) {
        'investigate' => _investigate(i, sr),
        'capture' => _capture(i, sr),
        'implement' => _implement(i, sr, hasPlan),
        'gate' => _gate(i, sr),
        'triage' => _triage(i, sr),
        'review' => _review(i, sr),
        _ => _report(i, sr),
      };
      if (step != null) out.add(step);
    }
    return out;
  }

  static InvestigateSpec? _investigate(int i, FieldReader r) {
    r.warnUnknownKeys(const ['question', 'scope', 'maxRounds', 'stopIf']);
    final question = r.str('question', required: true);
    final scope = r.stringList('scope');
    final maxRounds = r.intOr('maxRounds', 6, min: 1);
    final stopIf = r.stringList('stopIf');
    if (question == null) return null;
    return InvestigateSpec(i, question: question, scope: List.unmodifiable(scope), maxRounds: maxRounds, stopIf: List.unmodifiable(stopIf));
  }

  static CaptureSpec? _capture(int i, FieldReader r) {
    r.warnUnknownKeys(const ['runner', 'command', 'approve', 'outputs']);
    final runner = r.strOr('runner', 'local');
    final command = r.str('command', required: true);
    final approve = r.oneOf('approve', const ['human', 'none'], fallback: 'human') ?? 'human';
    final outputs = r.stringList('outputs');
    if (command == null) return null;
    return CaptureSpec(i, runner: runner, command: command, approve: approve, outputs: List.unmodifiable(outputs));
  }

  static ImplementSpec _implement(int i, FieldReader r, bool hasPlan) {
    r.warnUnknownKeys(const ['mode', 'perWpGates', 'fixAttempts', 'contextBudgetTokens']);
    final mode = r.oneOf('mode', const ['plan', 'derive'], fallback: hasPlan ? 'plan' : 'derive') ?? 'derive';
    if (mode == 'plan' && !hasPlan) {
      r.error('mode', 'mode plan needs a plan file - set `plan:` in the run file or use mode derive');
    }
    return ImplementSpec(
      i,
      mode: mode,
      perWpGates: List.unmodifiable(r.stringList('perWpGates')),
      fixAttempts: r.intOr('fixAttempts', 2, min: 0),
      contextBudgetTokens: r.intOr('contextBudgetTokens', 150000, min: 1000),
    );
  }

  static GateSpec _gate(int i, FieldReader r) {
    r.warnUnknownKeys(const ['blastRadius', 'levels', 'extra']);
    final blastRadius = r.oneOf('blastRadius', const ['auto', 'off'], fallback: 'auto') ?? 'auto';
    final levels = r.stringList('levels');
    final extra = <GateExtra>[];
    for (final er in r.mapItems('extra')) {
      er.warnUnknownKeys(const ['project', 'gate']);
      final project = er.str('project', required: true);
      final gate = er.str('gate', required: true);
      if (project != null && gate != null) extra.add(GateExtra(project: project, gate: gate, keyPath: er.pathPrefix));
    }
    return GateSpec(i, blastRadius: blastRadius, levels: List.unmodifiable(levels), extra: List.unmodifiable(extra));
  }

  static TriageSpec _triage(int i, FieldReader r) {
    r.warnUnknownKeys(const ['escalate']);
    return TriageSpec(i, escalate: List.unmodifiable(r.stringList('escalate')));
  }

  static ReviewSpec _review(int i, FieldReader r) {
    r.warnUnknownKeys(const ['mode', 'autoFix']);
    return ReviewSpec(
      i,
      mode: r.oneOf('mode', const ['map_reduce'], fallback: 'map_reduce') ?? 'map_reduce',
      autoFix: r.boolOr('autoFix', false),
    );
  }

  static ReportSpec _report(int i, FieldReader r) {
    r.warnUnknownKeys(const <String>[]);
    return ReportSpec(i);
  }
}
