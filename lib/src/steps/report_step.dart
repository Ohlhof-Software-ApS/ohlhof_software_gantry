import '../config/plan_config.dart';
import '../config/run_config.dart';
import '../config/validation.dart';
import '../context/decision_block.dart';
import '../engine/artifact_keys.dart' show kReviewKey;
import '../engine/escalation.dart';
import '../engine/run_engine.dart' show computeRunStatus;
import '../engine/run_state.dart';
import '../engine/step_context.dart';
import '../events/run_event.dart';
import '../sandbox/git_client.dart' show GitClient;
import '../sandbox/workspace_sandbox.dart';
import 'implement/implement_step.dart';
import 'implement/manual_tasks.dart';
import 'review/review_step.dart' show ReviewStep;

/// The `report` step: writes the full REPORT.md for pasting into sparring.
class ReportStep implements RunStep {
  /// Creates the step.
  const ReportStep([this.spec]);

  /// The step settings (no options in v1).
  final ReportSpec? spec;

  @override
  String get type => 'report';

  @override
  Future<StepOutcome> run(StepContext ctx) async {
    final markdown = await ReportBuilder.build(ctx);
    ctx.folder.writeText('REPORT.md', markdown);
    return StepOutcome.succeeded(
      note: 'REPORT.md written (${markdown.length} chars)',
      artifacts: const {'reportPath': 'REPORT.md', 'reportIsMinimal': false},
    );
  }
}

String _cell(Object? v) => '${v ?? ''}'.replaceAll('|', '/').replaceAll(RegExp(r'\s+'), ' ').trim();

List<Object?> _list(Object? raw) => raw is List ? raw : const <Object?>[];

Map<String, String> _stringMap(Object? raw) =>
    raw is Map ? {for (final e in raw.entries) '${e.key}': '${e.value}'} : <String, String>{};

num _num(Object? v) => v is num ? v : num.tryParse('${v ?? ''}') ?? 0;

bool _hasUsage(Map<String, Object?> data) =>
    data['inputTokens'] != null || data['outputTokens'] != null || data['thoughtsTokens'] != null || data['costUsd'] != null;

String _oneLine(String s, {int max = 300}) {
  final t = s.replaceAll(RegExp(r'\s+'), ' ').trim();
  return t.length <= max ? t : '${t.substring(0, max)}...';
}

typedef _UnitCoverage = ({
  String project,
  String unit,
  int count,
  List<String> files,
  List<String> surface,
  int tokens,
});

/// Builds REPORT.md: intent, outcome, decisions, steps, files, gates,
/// findings, review coverage, assumptions, escalations, manual tasks, the
/// models-per-WP table (every attempt with route, outcome, cause and input
/// tokens, plus non-WP fallback calls), cost (failed calls with reported
/// usage priced), lessons, pointers.
abstract final class ReportBuilder {
  /// Upper bound of the report size.
  static const int maxChars = 60000;

  /// Max file paths listed per review coverage line before `+K more`.
  static const int coverageMaxListedFiles = 10;

  static final RegExp _workspaceCitation = RegExp(r'(^|[\s,;(])[A-Za-z0-9_.-]+/[^\s,;:]+:\d+');

  static final RegExp _codeSegment = RegExp(r'(^|[^A-Za-z0-9_])(lib|test|src)/');

  static final RegExp _lineRef = RegExp(r':\d+');

  static const List<String> _codeMarkers = ['grep', 'surface map', 'knowledge §'];

  /// The status the run will end with as far as known while the report
  /// step runs (the merge hook rewrites it with the final status).
  static String provisionalStatus(StepContext ctx) => provisional(ctx).status.jsonName;

  /// The provisional status and its reason, computed exactly like the engine:
  /// only engine-skipped steps (no start time) count as an abort.
  static ({RunStatus status, String? reason}) provisional(StepContext ctx) {
    final results = ctx.state.stepResults.where((r) => r.status != 'running').toList();
    final aborted = results.any((r) => r.status == StepStatus.skipped.name && r.startedAt == null);
    return computeRunStatus(
      cancelled: ctx.cancel.isCancelled,
      aborted: aborted,
      results: results,
      blackboard: ctx.blackboard,
    );
  }

  /// The outcome lines listing the findings a human accepted on the review ('' when none).
  static String acceptedFindingsSection(Map<String, Object?> blackboard) {
    final findings = <String>[];
    final direct = blackboard[ReviewStep.acceptedFindingsKey];
    if (direct is List) {
      for (final f in direct) {
        final t = '${f ?? ''}'.trim();
        if (t.isNotEmpty) findings.add(t);
      }
    } else {
      final record = blackboard[kReviewKey];
      if (record is Map) {
        final accepted = record['accepted'];
        if (accepted is List) {
          for (final f in accepted) {
            final t = '${f ?? ''}'.trim();
            if (t.isNotEmpty) findings.add(t);
          }
        }
      }
    }
    if (findings.isEmpty) return '';
    final sb = StringBuffer()..writeln('Accepted findings (accepted by a human):');
    for (final f in findings) {
      sb.writeln('- ${_oneLine(f)}');
    }
    return sb.toString();
  }

  static _UnitCoverage _coverageEntry(Map<dynamic, dynamic> e) {
    final rawFiles = e['fullFiles'] ?? e['filesInFull'] ?? e['files'];
    var files = <String>[];
    var count = 0;
    if (rawFiles is List) {
      files = [
        for (final f in rawFiles)
          if (_str(f).isNotEmpty) _str(f),
      ];
      count = files.length;
    } else if (rawFiles is num) {
      count = rawFiles.toInt();
    }
    final rawSurface = e['surfaceUnits'] ?? e['surface'];
    final surface = [
      for (final s in _list(rawSurface))
        if (_str(s).isNotEmpty) _str(s),
    ];
    final tokens = _intOf(e['estimatedTokens']) ?? _intOf(e['estimatedInputTokens']) ?? 0;
    return (
      project: _str(e['project']),
      unit: _str(e['unit']),
      count: count,
      files: files,
      surface: surface,
      tokens: tokens,
    );
  }

  /// The review coverage lines per touched project and unit from the review record ('' when the record has none).
  static String reviewCoverageSection(Map<String, Object?> blackboard) {
    final record = blackboard[kReviewKey];
    if (record is! Map) return '';
    final raw = record[ReviewStep.unitCoverageKey];
    if (raw is! List || raw.isEmpty) return '';
    final entries = [
      for (final e in raw)
        if (e is Map) _coverageEntry(e),
    ]..sort((a, b) {
        final c = a.project.compareTo(b.project);
        return c != 0 ? c : a.unit.compareTo(b.unit);
      });
    if (entries.isEmpty) return '';
    final sb = StringBuffer()
      ..writeln('### Review coverage')
      ..writeln();
    for (final e in entries) {
      final shown = e.files.take(coverageMaxListedFiles).toList();
      final more = e.files.length - shown.length;
      final names = shown.isEmpty ? '' : ' (${shown.join(', ')}${more > 0 ? ', +$more more' : ''})';
      sb.writeln(
        '- ${e.project}/${e.unit}: ${e.count} files in full$names, '
        'surface: ${e.surface.isEmpty ? 'none' : e.surface.join(', ')}, est. input ${e.tokens} tokens',
      );
    }
    return sb.toString();
  }

  /// The per-project diffstat of section 4: committed changes base..HEAD only.
  static Future<String> projectDiffStat(GitClient git, String projectRoot, String baseCommit) =>
      git.diffStatRange(projectRoot, baseCommit);

  /// Section 2 lines stating that a review fix round was reverted and why (empty when it was not).
  static List<String> reviewRevertLines(Map<String, Object?> blackboard) {
    // The review record lives under kReviewKey ('review').
    final record = blackboard[kReviewKey];
    if (record is! Map || record['fixRoundReverted'] != true) return const <String>[];
    final raw = record['fixRevertReason'];
    final reason = raw is String && raw.trim().isNotEmpty ? raw.trim() : 'reason not recorded';
    return [
      '- **Review fix round reverted:** $reason',
      if (record['reReviewSkipped'] == true) '- Re-review skipped (final gates still red); verdict NOT PASSED.',
    ];
  }

  /// True when [source] looks like a workspace code citation (`project/path:line`).
  static bool looksLikeWorkspacePath(String source) => _workspaceCitation.hasMatch(source.trim());

  /// True when [text] (a proposal's source and text) is a code fact: it names a workspace project of
  /// [projects], a lib/, test/ or src/ path segment, a colon line reference, grep, the surface map or a
  /// knowledge section reference; such facts go stale the moment the branch merges.
  static bool isCodeFact(String text, {Iterable<String> projects = const []}) {
    final t = text.trim();
    if (t.isEmpty) return false;
    if (looksLikeWorkspacePath(t) || _codeSegment.hasMatch(t) || _lineRef.hasMatch(t)) return true;
    final lower = t.toLowerCase();
    if (_codeMarkers.any(lower.contains)) return true;
    for (final p in projects) {
      final name = p.trim();
      if (name.isEmpty) continue;
      if (RegExp('(^|[^A-Za-z0-9_])${RegExp.escape(name)}([^A-Za-z0-9_]|\$)').hasMatch(t)) return true;
    }
    return false;
  }

  static PlanConfig? _planOf(StepContext ctx) {
    final bundled = ctx.bundle.plan;
    if (bundled != null) return bundled;
    final derived = ctx.blackboard[ImplementStep.derivedPlanKey];
    if (derived is! Map) return null;
    return PlanConfig.fromMap(Map<String, dynamic>.from(derived), 'derived.plan.json', <ValidationIssue>[]);
  }

  static String _sourceLabel(RunDecision d) {
    if (d.source.isEmpty) return 'run.yaml';
    if (d.source == 'plan') return 'plan';
    if (d.source == 'rescue') return 'rescue';
    return 'answer ${d.source}';
  }

  static int? _intOf(Object? v) {
    if (v is int) return v;
    if (v is num) return v.toInt();
    if (v is String) return int.tryParse(v.trim()) ?? double.tryParse(v.trim())?.toInt();
    return null;
  }

  static String _str(Object? v) => v == null || v is Map || v is List ? '' : '$v'.trim();

  /// True when a call_finished event belongs to a work package: the call log sink writes `wp` only for
  /// implement-stage calls inside a work package.
  static bool _isWpEvent(Map<String, Object?> data) => data['wp'] != null;

  static String _modelsSection(List<Object?> wpResults, List<RunEvent> events) {
    final tables = StringBuffer();
    for (final w in wpResults) {
      if (w is! Map) continue;
      final rawLog = w['attemptLog'] is List ? w['attemptLog'] : w['routeAttempts'];
      if (rawLog is! List) continue;
      final attempts = [
        for (final a in rawLog)
          if (a is Map) a,
      ];
      if (attempts.isEmpty) continue;
      var finished = _str(w['finishedRoute']);
      if (finished.isEmpty) finished = _str(w['finishingRoute']);
      tables
        ..writeln(
          '**WP ${w['index']} ${_oneLine('${w['title'] ?? ''}', max: 120)}**: '
          '${finished.isEmpty ? 'not finished' : 'finished on `$finished`'}',
        )
        ..writeln()
        ..writeln('| # | route | outcome | cause | input tokens |')
        ..writeln('|---|---|---|---|---|');
      for (var i = 0; i < attempts.length; i++) {
        final a = attempts[i];
        final cause = _str(a['cause']);
        final tokens = _intOf(a['inputTokens']);
        tables.writeln(
          '| ${i + 1} | ${_cell(_str(a['route']))} | ${_cell(_str(a['outcome']))} | '
          '${cause.isEmpty ? '-' : _cell(cause)} | ${tokens == null || tokens == 0 ? '-' : tokens} |',
        );
      }
      tables.writeln();
    }

    final fallbacks = <String>[];
    for (final e in events) {
      if (e.type != RunEventType.callFinished) continue;
      final data = e.data;
      if (data['fallback'] != true || _isWpEvent(data)) continue;
      var route = _str(data['route']);
      if (route.isEmpty) {
        var provider = _str(data['provider']);
        if (provider.isEmpty) provider = _str(data['providerId']);
        route = '$provider:${_str(data['model'])}';
      }
      var stage = _str(data['stage']);
      if (stage.isEmpty) stage = e.step ?? _str(data['role']);
      if (stage.isEmpty) stage = '-';
      final okRaw = data['ok'];
      final bool ok;
      if (okRaw is bool) {
        ok = okRaw;
      } else if (data['error'] != null) {
        ok = false;
      } else {
        final status = _str(data['status']).toLowerCase();
        ok = !(status == 'failed' || status == 'error' || status == 'false');
      }
      var tokens = _intOf(data['inputTokens']);
      final usage = data['usage'];
      if (tokens == null && usage is Map) tokens = _intOf(usage['inputTokens']);
      fallbacks.add(
        '- ${_cell(stage)}: `$route` ${ok ? 'ok' : 'failed'}${tokens == null ? '' : ', $tokens input tokens'}',
      );
    }

    if (tables.isEmpty && fallbacks.isEmpty) return '';
    final sb = StringBuffer()
      ..writeln()
      ..writeln('## Models per WP')
      ..writeln();
    sb.write(tables.toString());
    if (fallbacks.isNotEmpty) {
      sb
        ..writeln('### Fallback calls outside WPs')
        ..writeln();
      for (final l in fallbacks) {
        sb.writeln(l);
      }
    }
    return sb.toString().trimRight();
  }

  static List<({String text, String line})> _dossierAssumptions(StepContext ctx) {
    Object? raw = ctx.blackboard['dossier'];
    if (raw is! Map) raw = ctx.folder.readJson('dossier.json');
    if (raw is! Map) return const <({String text, String line})>[];
    final out = <({String text, String line})>[];
    final seen = <String>{};
    void add(Object? item, {required bool fromAssumptions}) {
      if (item is! Map) return;
      final text = _oneLine('${item['behaviour'] ?? item['text'] ?? item['assumption'] ?? ''}');
      if (text.isEmpty || seen.contains(text)) return;
      final coveredBy = '${item['coveredBy'] ?? ''}'.trim();
      final covered = coveredBy.isNotEmpty && coveredBy != 'none';
      final proceeded = item['proceeded'] == true;
      final independent = item['dependsOnAnswer'] == false;
      if (!fromAssumptions && !proceeded && !independent && !covered) return;
      seen.add(text);
      final reason = _oneLine('${item['reason'] ?? ''}');
      final String how;
      if (proceeded) {
        how = 'proceeded by a human as an assumption';
      } else if (covered) {
        how = 'covered by $coveredBy';
      } else if (independent) {
        how = 'the code does not depend on the answer';
      } else {
        how = 'recorded as an assumption';
      }
      out.add((text: text, line: '- $text — $how${reason.isEmpty ? '' : ': $reason'}'));
    }

    for (final a in _list(raw['assumptions'])) {
      add(a, fromAssumptions: true);
    }
    for (final u in _list(raw['unmeasured'])) {
      add(u, fromAssumptions: false);
    }
    return out;
  }

  /// The report markdown (capped at [maxChars]).
  static Future<String> build(StepContext ctx) async {
    final run = ctx.bundle.run;
    final bb = ctx.blackboard;
    final plan = _planOf(ctx);
    final escalations = ctx.escalations.list();
    final reviewRaw = ctx.folder.readJson('review.json');
    final review = reviewRaw is Map ? reviewRaw : null;
    final sb = StringBuffer()
      ..writeln('# Gantry report — ${ctx.folder.runId}')
      ..writeln()
      ..writeln('Paste this report into the next sparring conversation. Details live in the run folder (see Pointers).')
      ..writeln();

    // 1. Intent
    sb
      ..writeln('## 1. Intent')
      ..writeln()
      ..writeln(run.intent.trim())
      ..writeln()
      ..writeln('- Run: ${run.name} (workspace ${run.workspace})');
    if (plan != null) {
      final derived = bb[ImplementStep.derivedPlanKey] is Map && ctx.bundle.plan == null;
      sb.writeln(
        '- Plan: ${plan.name.isEmpty ? '(unnamed)' : plan.name}${derived ? ' (derived by Gantry)' : ''} — '
        '${plan.workPackages.length} work package(s)',
      );
    }

    // 2. Outcome
    final targets = _stringMap(bb['targetBranches']);
    final runBranch = '${bb['runBranch'] ?? WorkspaceSandbox.branchFor(ctx.folder.runId)}';
    final status = provisional(ctx);
    final String mergeLine;
    if (status.status == RunStatus.needsChanges) {
      mergeLine =
          'not merged - the run needs changes (review findings left open by a human); '
          'the run branches are pushed for review';
    } else if (status.status == RunStatus.failed || status.status == RunStatus.cancelled) {
      mergeLine = 'not merged - the run did not succeed (${status.status.jsonName}); the run branches are pushed for review';
    } else {
      mergeLine = run.merge == 'auto' ? 'pending — see the Merge section appended after the run' : 'manual';
    }
    sb
      ..writeln()
      ..writeln('## 2. Outcome')
      ..writeln()
      ..writeln('- Status: ${status.status.jsonName}');
    if (status.reason != null) sb.writeln('- Status reason: ${status.reason}');
    sb
      ..writeln('- Run id: ${ctx.folder.runId}')
      ..writeln('- Run branch: $runBranch')
      ..writeln('- Merge: $mergeLine');
    for (final e in escalations.where((e) => e.escalationClass == EscalationClass.reviewRed)) {
      final answer = ctx.escalations.readAnswer(e.id);
      final choice = answer == null ? '' : (answer.optionId ?? answer.text).trim().toLowerCase();
      final meaning = switch (choice) {
        'fix' => ' (fix rounds ran)',
        'accept' => ' (open findings accepted - the review step succeeds)',
        'stop' => ' (review stays red - with green gates the run ends needs_changes)',
        _ => '',
      };
      sb.writeln('- Review red escalation `${e.id}`: ${answer == null ? 'unanswered' : 'answered $choice'}$meaning');
    }
    final acceptedSection = acceptedFindingsSection(bb);
    if (acceptedSection.isNotEmpty) {
      sb
        ..writeln()
        ..write(acceptedSection);
    }
    if (targets.isEmpty) {
      sb.writeln('- Target branches: (workspace sandbox not prepared)');
    } else {
      sb
        ..writeln()
        ..writeln('| project | run branch | target branch |')
        ..writeln('|---|---|---|');
      for (final e in targets.entries) {
        sb.writeln('| ${e.key} | $runBranch | ${e.value} |');
      }
    }
    final revertLines = reviewRevertLines(bb);
    if (revertLines.isNotEmpty) {
      sb.writeln();
      for (final l in revertLines) {
        sb.writeln(l);
      }
    }

    // 2a. Decisions
    final decisions = orderDecisions([...run.decisions, ...?plan?.decisions, ...ctx.decisions]);
    final coveredBy = <String, List<String>>{};
    for (final wp in plan?.workPackages ?? const <PlanWorkPackage>[]) {
      for (final id in wp.covers) {
        coveredBy.putIfAbsent(id.trim(), () => <String>[]).add('WP ${wp.index}');
      }
    }
    for (final f in _list(review?['fixes'])) {
      if (f is! Map) continue;
      for (final id in _list(f['covers'])) {
        final list = coveredBy.putIfAbsent('$id'.trim(), () => <String>[]);
        final label = 'WP ${f['wp']} (review fix)';
        if (!list.contains(label)) list.add(label);
      }
    }
    final coverage = <String, Map<dynamic, dynamic>>{
      for (final r in _list(review?['coverage']))
        if (r is Map && '${r['decisionId'] ?? ''}'.isNotEmpty) '${r['decisionId']}'.trim(): r,
    };
    sb
      ..writeln()
      ..writeln('## 2a. Decisions')
      ..writeln();
    if (decisions.isEmpty) {
      sb.writeln('none');
    } else {
      sb
        ..writeln('| decision | text | source | covering WPs | review coverage |')
        ..writeln('|---|---|---|---|---|');
      for (final d in decisions) {
        final id = d.id.trim();
        final wps = coveredBy[id] ?? const <String>[];
        final String wpCell;
        if (d.isConstraint) {
          wpCell = 'constraint';
        } else {
          wpCell = wps.isNotEmpty ? wps.join(', ') : 'NONE';
        }
        final row = coverage[id];
        String reviewCell;
        if (d.isConstraint) {
          reviewCell = 'constraint';
        } else if (review == null) {
          reviewCell = 'no review';
        } else if (row == null) {
          reviewCell = 'not checked';
        } else {
          final st = '${row['status'] ?? 'uncovered'}';
          final evidence = [for (final e in _list(row['evidence'])) '$e'];
          final note = '${row['note'] ?? ''}'.trim();
          reviewCell =
              '${st == 'covered' ? 'covered' : st.toUpperCase()}'
              '${evidence.isEmpty ? '' : ': ${evidence.join(', ')}'}'
              '${note.isEmpty ? '' : ' (${_oneLine(note, max: 120)})'}';
        }
        sb.writeln(
          '| $id | ${_cell(_oneLine(d.text, max: 120))} | ${_cell(_sourceLabel(d))} | ${_cell(wpCell)} | '
          '${_cell(reviewCell)} |',
        );
      }
    }

    // 3. Per-step summary
    sb
      ..writeln()
      ..writeln('## 3. Per-step summary')
      ..writeln()
      ..writeln('| # | step | status | note |')
      ..writeln('|---|---|---|---|');
    for (final r in ctx.state.stepResults) {
      final stepStatus = r.status == 'running' ? 'running (this report)' : r.status;
      sb.writeln('| ${r.index + 1} | ${r.type} | $stepStatus | ${_cell(r.note)} |');
    }
    final wps = _list(bb['wpResults']);
    if (wps.isNotEmpty) {
      sb
        ..writeln()
        ..writeln('Work packages:');
      for (final w in wps) {
        if (w is! Map) continue;
        final applied = _list(w['applied']);
        final skipped = _list(w['skipped']);
        final stop = w['stopReason'] == null ? '' : ' — ${w['stopReason']}';
        sb.writeln(
          '- WP ${w['index']} ${w['title']}: ${w['red'] == true ? 'RED' : 'green'} — '
          '${applied.length} file(s) written, ${skipped.length} skipped, ${w['attempts']} attempt(s)$stop',
        );
        final summary = '${w['summary'] ?? ''}'.trim();
        if (summary.isNotEmpty) sb.writeln('  - summary: ${_oneLine(summary)}');
      }
    }

    // 4. Files changed
    sb
      ..writeln()
      ..writeln('## 4. Files changed')
      ..writeln();
    final sandbox = ctx.services.maybe<WorkspaceSandbox>();
    if (sandbox == null || !sandbox.isPrepared) {
      sb.writeln('(workspace sandbox not prepared - no worktrees to diff)');
    } else {
      for (final p in sandbox.projects) {
        try {
          final stat = (await projectDiffStat(sandbox.git, sandbox.projectRoot(p), sandbox.baseCommit(p))).trim();
          if (stat.isEmpty) {
            sb.writeln('- $p: no changes');
          } else {
            sb
              ..writeln('### $p (base ${sandbox.baseCommit(p).substring(0, 7)}..HEAD)')
              ..writeln('```')
              ..writeln(stat)
              ..writeln('```');
          }
        } catch (error) {
          sb.writeln('- $p: diff failed: ${_oneLine('$error')}');
        }
      }
    }
    final skippedAll = [
      for (final w in wps)
        if (w is Map)
          for (final s in _list(w['skipped']))
            if (s is Map) 'WP ${w['index']}: `${s['path']}` — ${s['reason']}',
    ];
    if (skippedAll.isNotEmpty) {
      sb
        ..writeln()
        ..writeln('Skipped files (blocked by the write policy, never written):');
      for (final s in skippedAll) {
        sb.writeln('- $s');
      }
    }

    // 5. Gates
    sb
      ..writeln()
      ..writeln('## 5. Gates')
      ..writeln();
    final finalGates = _list(bb['finalGates']);
    if (finalGates.isEmpty) {
      sb.writeln('(no gate step ran)');
    } else {
      sb
        ..writeln('| project | level | baseline | now new / persisting | status |')
        ..writeln('|---|---|---|---|---|');
      for (final g in finalGates) {
        if (g is! Map) continue;
        final newCount = _list(g['newSignatures']).length;
        sb.writeln(
          '| ${g['project']} | ${g['level']} | ${g['baselineStatus']} (${g['baselineCount']}) | '
          '$newCount / ${g['persistingCount']} | ${g['status']} |',
        );
      }
      for (final g in finalGates) {
        if (g is! Map) continue;
        for (final s in _list(g['newSignatures'])) {
          if (s is Map) sb.writeln('- new in ${g['project']}/${g['level']}: ${s['file']} [${s['code']}] ${s['message']}');
        }
      }
    }
    final wpGateLines = [
      for (final w in wps)
        if (w is Map)
          for (final g in _list(w['gates']))
            if (g is Map)
              'WP ${w['index']}: ${g['project']}/${g['level']} ${g['status']} (${_list(g['newSignatures']).length} new)',
    ];
    if (wpGateLines.isNotEmpty) {
      sb
        ..writeln()
        ..writeln('Per-WP gates (last attempt):');
      for (final l in wpGateLines) {
        sb.writeln('- $l');
      }
    }

    // 6. Findings (investigate assumptions live in 6a)
    final assumptions = _dossierAssumptions(ctx);
    final assumptionTexts = [for (final a in assumptions) a.text];
    bool isAssumptionFinding(Map<dynamic, dynamic> f) {
      if ('${f['source'] ?? ''}' != 'investigate') return false;
      if (f['kind'] == 'assumption') return true;
      final text = '${f['text'] ?? ''}';
      return assumptionTexts.any((t) => t.isNotEmpty && text.contains(t));
    }

    sb
      ..writeln()
      ..writeln('## 6. Findings')
      ..writeln();
    final findings = [
      for (final f in _list(bb['findings']))
        if (f is Map && !isAssumptionFinding(f)) f,
    ];
    if (findings.isEmpty) {
      sb.writeln('none');
    } else {
      for (final severity in const ['blocker', 'major', 'minor']) {
        final group = findings.where((f) => '${f['severity']}' == severity).toList();
        if (group.isEmpty) continue;
        sb.writeln('### $severity');
        for (final f in group) {
          sb.writeln('- [${f['source'] ?? '-'}] ${f['text']}');
        }
      }
      final other = findings.where((f) => !const ['blocker', 'major', 'minor'].contains('${f['severity']}')).toList();
      for (final f in other) {
        sb.writeln('- [${f['severity']}] ${f['text']}');
      }
    }
    final coverageSection = reviewCoverageSection(bb);
    if (coverageSection.isNotEmpty) {
      sb
        ..writeln()
        ..write(coverageSection);
    }

    // 6a. Assumptions
    final proceededEscalations = [
      for (final e in escalations)
        if (e.escalationClass == EscalationClass.unmeasuredExternalBehaviour &&
            (ctx.escalations.readAnswer(e.id)?.optionId ?? '').trim().toLowerCase() == 'proceed')
          e,
    ];
    sb
      ..writeln()
      ..writeln('## 6a. Assumptions')
      ..writeln();
    if (assumptions.isEmpty && proceededEscalations.isEmpty) {
      sb.writeln('none');
    } else {
      for (final a in assumptions) {
        sb.writeln(a.line);
      }
      for (final e in proceededEscalations) {
        sb.writeln('- `${e.id}` (${e.escalationClass}): ${_oneLine(e.question)} → proceed (human-proceeded assumption)');
      }
    }

    // 7. Escalations
    sb
      ..writeln()
      ..writeln('## 7. Escalations and answers')
      ..writeln();
    if (escalations.isEmpty) {
      sb.writeln('none');
    } else {
      for (final e in escalations) {
        final answer = ctx.escalations.readAnswer(e.id);
        final a = answer == null
            ? 'unanswered'
            : '${answer.optionId ?? '(free text)'}${answer.text.trim().isEmpty ? '' : ' — ${_oneLine(answer.text)}'}';
        sb.writeln('- `${e.id}` (${e.escalationClass}): ${_oneLine(e.question)} → $a');
      }
    }

    // 8. Manual tasks
    sb
      ..writeln()
      ..writeln('## 8. Parked manual tasks')
      ..writeln();
    final hints = [
      for (final h in _list(bb['manifestHints']))
        if (h is Map)
          ManualTask(kind: 'package', target: '${h['project']}:${h['package']}', text: '${h['task'] ?? ''}'),
    ];
    final tasks = ManualTasks.dedupe([
      ...ManualTasks.fromBlackboard(bb[ManualTasks.blackboardKey]),
      ...ManualTasks.fromPlan(plan),
      ...hints,
    ]);
    if (tasks.isEmpty) {
      sb.writeln('none');
    } else {
      for (final t in tasks) {
        sb.writeln(t.toLine());
      }
    }

    // Models per WP: every attempt per WP, then non-WP calls on a fallback route
    final events = ctx.folder.readEvents();
    final models = _modelsSection(wps, events);
    if (models.isNotEmpty) sb.writeln(models);

    // 9. Cost and duration: ok calls plus failed calls whose usage the provider reported
    final byKey = <String, List<num>>{};
    final failedCalls = <Map<String, Object?>>[];
    var calls = 0;
    var unpriced = 0;
    var failedPriced = 0;
    var failedNoPrice = 0;
    var failedUnknown = 0;
    for (final e in events) {
      if (e.type != RunEventType.callFinished) continue;
      final ok = e.data['ok'];
      if (ok != true && ok != false) continue;
      final failed = ok == false;
      if (failed) {
        failedCalls.add(e.data);
        if (!_hasUsage(e.data)) {
          failedUnknown++;
          continue;
        }
      } else {
        calls++;
      }
      final key = '${e.data['role'] ?? '-'}|${e.data['model'] ?? '-'}';
      final agg = byKey.putIfAbsent(key, () => <num>[0, 0, 0, 0, 0]);
      agg[failed ? 4 : 0] += 1;
      agg[1] += _num(e.data['inputTokens']);
      agg[2] += _num(e.data['outputTokens']) + _num(e.data['thoughtsTokens']);
      if (e.data['costUsd'] == null) {
        if (failed) {
          failedNoPrice++;
        } else {
          unpriced++;
        }
      } else if (failed) {
        failedPriced++;
      }
      agg[3] += _num(e.data['costUsd']);
    }
    final failedParts = [
      if (failedPriced > 0) '$failedPriced with reported usage, priced',
      if (failedNoPrice > 0) '$failedNoPrice with reported usage but no known price, counted as \$0',
      if (failedUnknown > 0) '$failedUnknown without reported usage, cost unknown (adds \$0)',
    ];
    sb
      ..writeln()
      ..writeln('## 9. Cost and duration')
      ..writeln()
      ..writeln(
        '- Spent: ${formatUsd(ctx.cost.spentUsd)} of an estimated ${formatUsd(ctx.cost.estimateUsd)} '
        '(cost fuse at ${ctx.cost.multiplier.toStringAsFixed(1)}x)',
      )
      ..writeln('- Active wall time: ${(ctx.clock.activeMillis / 60000).toStringAsFixed(1)} min (waiting for humans excluded)')
      ..writeln(
        '- AI calls: $calls${unpriced == 0 ? '' : ' ($unpriced without a known price, counted as \$0)'}'
        '${failedCalls.isEmpty ? '' : '; ${failedCalls.length} failed (${failedParts.join('; ')})'}',
      );
    if (failedCalls.isNotEmpty) {
      sb.writeln(
        '- Failed calls whose usage the provider reported are priced: their tokens and cost are in the table below '
        'and in the spent total; failed calls without reported usage add no cost (unknown).',
      );
    }
    if (byKey.isNotEmpty) {
      sb
        ..writeln()
        ..writeln('| role | model | calls | input tokens | output tokens | cost |')
        ..writeln('|---|---|---|---|---|---|');
      for (final e in byKey.entries) {
        final parts = e.key.split('|');
        final v = e.value;
        final callsCell = '${v[0].toInt()}${v[4] > 0 ? ' (+${v[4].toInt()} failed)' : ''}';
        sb.writeln(
          '| ${parts.first} | ${parts.last} | $callsCell | ${v[1].toInt()} | ${v[2].toInt()} | '
          '${formatUsd(v[3].toDouble(), digits: 4)} |',
        );
      }
    }
    if (failedCalls.isNotEmpty) {
      sb
        ..writeln()
        ..writeln('Failed calls:')
        ..writeln()
        ..writeln('| role | model | ok | attempts | error code | failed call file |')
        ..writeln('|---|---|---|---|---|---|');
      for (final f in failedCalls) {
        final code = f['detailsCode'] ?? f['errorClass'] ?? '-';
        sb.writeln(
          '| ${_cell(f['role'] ?? '-')} | ${_cell(f['model'] ?? '-')} | false | ${_cell(f['attempts'] ?? '-')} | '
          '${_cell(code)} | ${_cell(f['file'] ?? '-')} |',
        );
      }
    }
    sb
      ..writeln()
      ..writeln('Estimate heuristic:');
    if (ctx.state.estimateNotes.isEmpty) {
      sb.writeln('- (no AI steps estimated)');
    } else {
      for (final n in ctx.state.estimateNotes) {
        sb.writeln('- $n');
      }
    }

    // 10. Knowledge proposals: lessons and non-code facts only
    sb
      ..writeln()
      ..writeln('## 10. Proposed knowledge updates')
      ..writeln();
    final projects = ctx.bundle.workspace.projectNames;
    final proposals = _list(bb['knowledgeProposals']);
    final kept = <String>[];
    var droppedFacts = 0;
    for (final p in proposals) {
      if (p is Map) {
        final source = '${p['source'] ?? ''}';
        final text = '${p['text'] ?? p['proposal'] ?? ''}';
        final lesson = source == 'review' || p['kind'] == 'lesson';
        if (!lesson && isCodeFact('$source\n$text', projects: projects)) {
          droppedFacts++;
          continue;
        }
        final file = '${p['file'] ?? ''}';
        kept.add('- ${file.isEmpty ? '' : '$file: '}${text.isEmpty ? p : text}');
      } else {
        if (isCodeFact('$p', projects: projects)) {
          droppedFacts++;
          continue;
        }
        kept.add('- $p');
      }
    }
    if (kept.isEmpty) {
      sb.writeln('none');
    } else {
      for (final k in kept) {
        sb.writeln(k);
      }
    }
    if (droppedFacts > 0) {
      sb
        ..writeln()
        ..writeln(
          '($droppedFacts code fact(s) left out - they cite workspace code and go stale on merge; they live in the dossier, not in the knowledge)',
        );
    }

    // 11. Pointers
    final path = ctx.folder.path;
    sb
      ..writeln()
      ..writeln('## 11. Pointers')
      ..writeln()
      ..writeln('- Run folder: $path')
      ..writeln('- REPORT.md: ${ctx.folder.reportPath}')
      ..writeln('- Events (every event): ${ctx.folder.eventsPath}')
      ..writeln('- Log (one line per event): ${ctx.folder.logPath}')
      ..writeln('- AI calls: ${ctx.folder.callsDir}')
      ..writeln('- Gate reports and baselines: ${ctx.folder.gatesDir}')
      ..writeln('- Work package attempts: $path/wps')
      ..writeln('- Escalations / answers: ${ctx.folder.escalationsDir} / ${ctx.folder.answersDir}')
      ..writeln('- Blackboard: ${ctx.folder.artifactsPath}');
    if (review != null) sb.writeln('- Review: $path/review.md');
    if (bb[ImplementStep.derivedPlanKey] is Map) sb.writeln('- Derived plan: $path/derived.plan.json');
    for (final p in targets.keys) {
      sb.writeln('- Worktree $p: $path/ws/$p');
    }

    var text = sb.toString();
    if (text.length > maxChars) {
      text = '${text.substring(0, maxChars - 200)}\n\n[... report truncated at $maxChars chars - see the run folder ...]\n';
    }
    return text;
  }
}
