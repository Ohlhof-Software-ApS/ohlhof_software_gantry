import 'dart:io';

import '../../config/run_config.dart';
import '../../context/knowledge_projection.dart';
import '../../context/surface_extractor.dart';
import '../../context/surface_map.dart';
import '../../engine/cancel_token.dart';
import '../../engine/escalation.dart';
import '../../engine/step_context.dart';
import '../../events/run_event.dart';
import '../../sandbox/workspace_sandbox.dart';
import 'dossier.dart';
import 'investigate_part.dart';
import 'investigate_tools.dart';

/// The `investigate` step: a read-only, provider-agnostic tool loop that
/// answers the run's question with a dossier (dossier.json, dossier.md,
/// blackboard `dossier`) and escalates only unmeasured external behaviour the
/// code depends on and nothing covers; the rest become recorded assumptions.
class InvestigateStep implements RunStep {
  /// Creates the step; [projectRootOf] overrides the sandbox roots (tests).
  InvestigateStep(this.spec, {this.projectRootOf});

  /// The step settings.
  final InvestigateSpec spec;

  /// Project -> worktree root override.
  final String Function(String project)? projectRootOf;

  /// The stopIf rule name for unmeasured external behaviour.
  static const String stopIfUnmeasured = 'unmeasured_external_behaviour';

  /// Tool requests executed per round.
  static const int maxRequestsPerRound = 8;

  /// Surface map budget (~30k tokens).
  static const int surfaceBudgetChars = 120000;

  /// Budget of full older tool results in the round input.
  static const int historyBudgetChars = 120000;

  /// Cumulative input tokens may reach this multiple of the context budget.
  static const int tokenBudgetMultiple = 6;

  /// Context budget when the run has no implement step.
  static const int defaultContextBudgetTokens = 150000;

  /// Blackboard key of the dossier.
  static const String dossierKey = 'dossier';

  /// Blackboard key of knowledge proposals.
  static const String proposalsKey = 'knowledgeProposals';

  @override
  String get type => 'investigate';

  /// The cumulative input token limit of [run].
  static int tokenLimitFor(RunConfig run) {
    final implement = run.stepsOf<ImplementSpec>().firstOrNull;
    return tokenBudgetMultiple * (implement?.contextBudgetTokens ?? defaultContextBudgetTokens);
  }

  /// True when the unmeasured-behaviour rule applies (default, or listed in stopIf).
  static bool unmeasuredRuleActive(InvestigateSpec spec) =>
      spec.stopIf.isEmpty || spec.stopIf.contains(stopIfUnmeasured);

  /// True when [run] has a capture step after [spec].
  static bool hasLaterCapture(RunConfig run, InvestigateSpec spec) =>
      run.steps.any((s) => s is CaptureSpec && s.index > spec.index);

  /// The recommended option of an unmeasured escalation: capture only when a
  /// later capture step exists, else proceed.
  static String recommendationFor(RunConfig run, InvestigateSpec spec) =>
      hasLaterCapture(run, spec) ? 'capture' : 'proceed';

  /// The unmeasured items of [dossier] that escalate: the rule is active, no
  /// later capture step exists and the item is dependent and uncovered.
  static List<UnmeasuredBehaviour> escalationItems(Dossier dossier, InvestigateSpec spec, RunConfig run) {
    if (!unmeasuredRuleActive(spec) || hasLaterCapture(run, spec)) return const <UnmeasuredBehaviour>[];
    return dossier.escalating;
  }

  /// The surface map capped at [maxChars] (whole files dropped with a note).
  static String renderSurface(SurfaceMap map, {int maxChars = surfaceBudgetChars}) {
    final full = map.render();
    if (full.length <= maxChars) return full;
    final sb = StringBuffer()
      ..writeln(SurfaceMap.header)
      ..writeln();
    var shown = 0;
    for (final e in map.entries) {
      final body = SurfaceMap([e]).render().replaceFirst(SurfaceMap.header, '').replaceFirst(SurfaceMap.footer, '').trim();
      if (sb.length + body.length + 400 > maxChars) break;
      sb
        ..writeln(body)
        ..writeln();
      shown++;
    }
    sb
      ..writeln(
        '[surface map truncated: $shown of ${map.entries.length} files shown (budget ~${maxChars ~/ 4} tokens) - '
        'use the list and surface tools for the rest]',
      )
      ..writeln(SurfaceMap.footer);
    return sb.toString();
  }

  /// All tool results: the newest round in full, older ones in full until
  /// [budgetChars] is used up, the rest collapsed to one line each.
  static String renderHistory(List<InvestigateToolResult> results, {int budgetChars = historyBudgetChars}) {
    if (results.isEmpty) return '';
    final newest = results.last.round;
    final rendered = List<String>.filled(results.length, '');
    var used = 0;
    var exhausted = false;
    for (var i = results.length - 1; i >= 0; i--) {
      final r = results[i];
      final full = r.render();
      if (r.round == newest || (!exhausted && used + full.length <= budgetChars)) {
        rendered[i] = full;
        used += full.length;
      } else {
        exhausted = true;
        rendered[i] = r.collapsedLine();
      }
    }
    return rendered.join('\n\n');
  }

  /// Merges [fresh] proposals into [existing] (deduplicated by text).
  static List<Object?> mergeProposals(Object? existing, List<Map<String, Object?>> fresh) {
    final list = <Object?>[if (existing is List) ...existing];
    for (final p in fresh) {
      if (list.any((e) => e is Map && e['text'] == p['text'])) continue;
      list.add(p);
    }
    return list;
  }

  String Function(String)? _roots(StepContext ctx) {
    final explicit = projectRootOf;
    if (explicit != null) return explicit;
    final sandbox = ctx.services.maybe<WorkspaceSandbox>();
    if (sandbox == null || !sandbox.isPrepared) return null;
    return sandbox.projectRoot;
  }

  String _knowledge(StepContext ctx, String Function(String) root) {
    final workspace = ctx.bundle.workspace;
    final refs = <KnowledgeRef>[
      ...ctx.bundle.run.knowledge,
      for (var i = 0; i < workspace.knowledge.length; i++)
        KnowledgeRef(file: workspace.knowledge[i], keyPath: 'knowledge[$i]'),
    ];
    if (refs.isEmpty) return '';
    final projection = KnowledgeProjection.project(refs, (path) {
      final project = workspace.project(firstPathSegment(path));
      if (project == null || !path.contains('/')) return null;
      final file = File('${root(project.name)}/${path.substring(project.name.length + 1)}');
      return file.existsSync() ? file.readAsStringSync() : null;
    }, sourceFile: ctx.bundle.run.file);
    return projection.markdown;
  }

  Future<(InvestigateOutput, int)> _call(StepContext ctx, String input, String surface, int call, bool finalRound) async {
    final result = await ctx.stageRunner('investigate').execute(
      stage: 'investigate',
      part: const InvestigatePart(),
      input: input,
      contextSections: [if (surface.trim().isNotEmpty) surface],
      tags: {'round': call, 'final': finalRound},
    );
    final used = result.usage.inputTokens;
    final tokens = used > 0 ? used : (input.length + surface.length + const InvestigatePart().systemInstructions.length) ~/ 4;
    return (InvestigateOutput.parse(result.json), tokens);
  }

  @override
  Future<StepOutcome> run(StepContext ctx) async {
    final roots = _roots(ctx);
    if (roots == null) return const StepOutcome.failed('workspace sandbox is not prepared');
    final run = ctx.bundle.run;
    final tools = InvestigateTools(workspace: ctx.bundle.workspace, projectRootOf: roots, scope: spec.scope);
    final scopeFiles = tools.scopeFiles();
    final surface = renderSurface(SurfaceExtractor.buildMap(scopeFiles));
    final knowledge = _knowledge(ctx, roots);
    final decisions = ctx.decisions;
    final limit = tokenLimitFor(run);
    ctx.emit(RunEventType.info, {
      'message':
          'investigate: ${scopeFiles.length} file(s) in scope ${tools.scopeRoots.join(', ')}, '
          'surface ~${surface.length ~/ 4} tokens, max ${spec.maxRounds} round(s), token limit $limit',
      'scope': tools.scopeRoots,
      'maxRounds': spec.maxRounds,
      'tokenLimit': limit,
    });

    final results = <InvestigateToolResult>[];
    final seen = <String>{};
    final notes = <String>[];
    var tokens = 0;
    var calls = 0;
    var noNew = 0;
    var stopReason = '';
    Map<String, dynamic>? finalDossier;

    while (true) {
      ctx.cancel.throwIfCancelled();
      calls++;
      final input = InvestigatePart.buildInput(
        intent: run.intent,
        question: spec.question,
        scopeRoots: tools.scopeRoots,
        round: calls,
        maxRounds: spec.maxRounds,
        tokensUsed: tokens,
        tokenLimit: limit,
        knowledge: knowledge,
        history: renderHistory(results),
        decisions: decisions,
      );
      (InvestigateOutput, int)? res;
      Object? failure;
      try {
        res = await _call(ctx, input, surface, calls, false);
      } on RunCancelled {
        rethrow;
      } catch (error) {
        if (ctx.cancel.isCancelled) rethrow;
        failure = error;
      }
      if (res == null) return StepOutcome.failed('investigate call $calls failed: $failure');
      final (out, used) = res;
      tokens += used;
      if (out.notes.isNotEmpty) notes.add('round $calls: ${out.notes}');
      if (out.done) {
        if (out.hasDossier) {
          finalDossier = out.dossier;
          stopReason = 'done';
        } else {
          stopReason = 'done=1 without a dossier';
        }
        break;
      }

      if (out.requests.length > maxRequestsPerRound) {
        ctx.emit(RunEventType.warning, {
          'message':
              'round $calls requested ${out.requests.length} tools - only the first $maxRequestsPerRound are executed',
          'round': calls,
        });
      }
      final requests = out.requests.take(maxRequestsPerRound).toList();
      final roundResults = [for (final r in requests) tools.run(r, calls)];
      var fresh = 0;
      for (final r in roundResults) {
        ctx.emit(RunEventType.info, {
          'message': 'tool ${r.label}: ${r.text.length} chars${r.refused ? ' (refused)' : ''}',
          'round': calls,
          'tool': r.tool,
          'path': r.path,
          'chars': r.text.length,
          'refused': r.refused,
        });
        for (final f in r.filesSeen) {
          if (seen.add(f)) fresh++;
        }
      }
      results.addAll(roundResults);
      ctx.folder.writeJson('investigate/round_${calls.toString().padLeft(2, '0')}.json', {
        'round': calls,
        'notes': out.notes,
        'requests': [for (final r in out.requests) r.toJson()],
        'results': [for (final r in roundResults) r.toJson()],
        'newFiles': fresh,
        'inputTokensSoFar': tokens,
      });
      noNew = fresh == 0 ? noNew + 1 : 0;
      if (tokens > limit) {
        stopReason = 'token budget: $tokens input tokens > $limit';
        break;
      }
      if (noNew >= 2) {
        stopReason = 'two consecutive rounds requested no file not already read';
        break;
      }
      if (calls >= spec.maxRounds) {
        stopReason = 'maxRounds (${spec.maxRounds}) reached';
        break;
      }
    }

    var forced = false;
    if (finalDossier == null) {
      ctx.emit(RunEventType.stopRule, {
        'message': 'investigate stops: $stopReason - one forced final call produces the dossier',
        'rule': 'investigate',
        'decision': 'stop',
        'round': calls,
      });
      ctx.cancel.throwIfCancelled();
      forced = true;
      calls++;
      final input = InvestigatePart.buildInput(
        intent: run.intent,
        question: spec.question,
        scopeRoots: tools.scopeRoots,
        round: calls,
        maxRounds: spec.maxRounds,
        tokensUsed: tokens,
        tokenLimit: limit,
        knowledge: knowledge,
        history: renderHistory(results),
        finalRound: true,
        stopReason: stopReason,
        decisions: decisions,
      );
      (InvestigateOutput, int)? res;
      Object? failure;
      try {
        res = await _call(ctx, input, surface, calls, true);
      } on RunCancelled {
        rethrow;
      } catch (error) {
        if (ctx.cancel.isCancelled) rethrow;
        failure = error;
      }
      if (res == null) return StepOutcome.failed('forced final investigate call failed: $failure');
      final (out, used) = res;
      tokens += used;
      if (out.notes.isNotEmpty) notes.add('final: ${out.notes}');
      finalDossier = out.dossier;
    }

    var dossier = Dossier.fromModel(finalDossier, question: spec.question);
    final kept = <DossierFile>[];
    final dropped = <String>[];
    for (final f in dossier.files) {
      final p = tools.checkPath(f.path);
      if (p == null) {
        dropped.add(f.path);
      } else if (!kept.any((k) => k.path == p)) {
        kept.add(f.withPath(p));
      }
    }
    dossier = dossier.copyWith(
      files: kept,
      rounds: calls,
      stopReason: stopReason,
      forcedFinal: forced,
      notes: [
        ...notes,
        if (dropped.isNotEmpty) 'dropped dossier paths outside the scope: ${dropped.join(', ')}',
        if (dossier.isEmpty) 'the model produced an empty dossier',
      ],
    );
    _write(ctx, dossier);

    if (dossier.unmeasured.isNotEmpty && unmeasuredRuleActive(spec)) {
      if (hasLaterCapture(run, spec)) {
        dossier = dossier.withNote(
          'unmeasured external behaviour noted; a later capture step in the run is expected to measure it',
        );
        ctx.emit(RunEventType.info, {
          'message': '${dossier.unmeasured.length} unmeasured behaviour(s) - a later capture step exists, continuing',
          'unmeasured': [for (final u in dossier.unmeasured) u.behaviour],
        });
      } else {
        final assumed = dossier.assumptions;
        if (assumed.isNotEmpty) {
          dossier = dossier.withNote(
            '${assumed.length} unmeasured behaviour(s) recorded as assumptions, not escalated '
            '(no code depends on the answer, or a design or decision covers it)',
          );
          ctx.emit(RunEventType.info, {
            'message': '${assumed.length} unmeasured behaviour(s) recorded as assumptions (not escalated)',
            'assumptions': [for (final u in assumed) u.assumptionJson()],
          });
        }
        final open = escalationItems(dossier, spec, run);
        if (open.isNotEmpty) {
          final answer = await ctx.escalate(_unmeasuredEscalation(dossier, open, recommendationFor(run, spec)));
          final choice = (answer.optionId ?? answer.text).trim().toLowerCase();
          if (choice == 'proceed') {
            dossier = dossier.proceedAsAssumed();
            ctx.emit(RunEventType.info, {
              'message':
                  'unmeasured external behaviour recorded as assumption (human chose proceed): '
                  '${open.map((u) => u.behaviour).join('; ')}',
              'proceeded': [for (final u in open) u.behaviour],
            });
          } else {
            final note = choice == 'capture'
                ? 'stopped so a capture can be added or approved for the unmeasured external behaviour'
                : 'aborted on unmeasured external behaviour';
            final stopped = dossier.withNote(note);
            _write(ctx, stopped);
            return StepOutcome.failed(note, artifacts: _artifacts(ctx, stopped));
          }
        }
      }
      _write(ctx, dossier);
    }

    final measured = dossier.facts.where((f) => f.isMeasured).length;
    final artifacts = _artifacts(ctx, dossier);
    ctx.emit(RunEventType.info, {
      'message': 'dossier written: ${dossier.files.length} file(s), ${dossier.facts.length} fact(s)',
      'file': 'dossier.md',
      'rounds': calls,
      'stopReason': stopReason,
    });
    return StepOutcome.succeeded(
      note:
          'dossier: ${dossier.files.length} file(s), ${dossier.facts.length} fact(s) ($measured measured), '
          '${dossier.escalating.length} unmeasured, ${dossier.assumptions.length} assumption(s); '
          '$calls call(s), stop: $stopReason${forced ? ' (forced final)' : ''}',
      artifacts: artifacts,
    );
  }

  void _write(StepContext ctx, Dossier d) {
    ctx.folder.writeJson('dossier.json', d.toJson());
    ctx.folder.writeText('dossier.md', d.toMarkdown());
  }

  Map<String, Object?> _artifacts(StepContext ctx, Dossier d) {
    final artifacts = <String, Object?>{
      dossierKey: d.toBlackboard(),
      proposalsKey: mergeProposals(ctx.blackboard[proposalsKey], d.knowledgeProposals()),
    };
    ctx.blackboard.addAll(artifacts);
    ctx.folder.writeArtifacts(ctx.blackboard);
    return artifacts;
  }

  Escalation _unmeasuredEscalation(Dossier d, List<UnmeasuredBehaviour> open, String recommendation) {
    final items = [for (final u in open) u.toLine()];
    final behaviours = [for (final u in open) u.behaviour]..sort();
    return Escalation(
      escalationClass: EscalationClass.unmeasuredExternalBehaviour,
      question:
          'The investigation relies on external behaviour that nothing in this run has measured and that the code '
          'depends on:\n'
          '${items.join('\n')}\n'
          'Add or approve a capture, proceed with these as assumptions, or abort?',
      context: '${d.summary()}\n\nFull dossier: dossier.md in the run folder.',
      options: const [
        EscalationOption(
          id: 'capture',
          label: 'Capture first',
          consequence: 'the run stops now so a capture step can be added or approved, then re-run',
        ),
        EscalationOption(
          id: 'proceed',
          label: 'Proceed',
          consequence: 'the run continues; the behaviour is recorded as an assumption in the dossier and the report',
        ),
        EscalationOption(id: 'abort', label: 'Abort', consequence: 'the run stops'),
      ],
      recommendation: recommendation,
      signature: 'unmeasured:${behaviours.join('|')}',
    );
  }
}
