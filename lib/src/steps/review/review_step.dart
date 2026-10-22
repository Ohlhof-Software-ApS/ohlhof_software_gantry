import '../../config/plan_config.dart';
import '../../config/run_config.dart';
import '../../config/validation.dart';
import '../../context/context_selector.dart';
import '../../context/output_estimate.dart';
import '../../context/surface_map.dart';
import '../../engine/ai_wiring.dart' show kNoEscalateTag;
import '../../engine/cancel_token.dart';
import '../../engine/escalation.dart';
import '../../engine/run_state.dart';
import '../../engine/step_context.dart';
import '../../events/run_event.dart';
import '../../gates/seam_check.dart';
import '../../sandbox/git_client.dart' show ChangedFile, GitClient;
import '../../sandbox/workspace_sandbox.dart';
import '../gate_step.dart';
import '../implement/implement_parts.dart' show DecisionCoverage;
import '../implement/implement_step.dart';
import '../implement/wp_executor.dart';
import '../investigate/investigate_step.dart';
import '../triage/triage_step.dart';
import 'citation_validator.dart';
import 'review_parts.dart';

List<Object?> _list(Object? raw) => raw is List ? raw : const <Object?>[];

Map<String, String> _stringMap(Object? raw) =>
    raw is Map ? {for (final e in raw.entries) '${e.key}': '${e.value}'} : <String, String>{};

class _ReviewPass {
  _ReviewPass({
    required this.maps,
    required this.kept,
    required this.review,
    required this.gatesRed,
    required this.coverDecisions,
    this.reReview,
  });

  final List<ReviewMapOutput> maps;
  final List<ReviewFinding> kept;
  final ReviewReduceOutput review;
  final bool gatesRed;
  final List<RunDecision> coverDecisions;
  final ReReviewContext? reReview;

  bool isNoted(ReviewFinding f) => review.notedFindings.any(
    (n) => identical(n, f) || (n.citation == f.citation && n.text == f.text && n.project == f.project),
  );

  List<ReviewFinding> get failing => [
    for (final f in kept)
      if (!isNoted(f)) f,
  ];

  int get blockerOrMajor => failing.where((f) => f.isFollowUpWorthy).length;

  int count(String severity) => failing.where((f) => f.severity == severity).length;

  List<String> get uncovered => [
    for (final r in review.coverage)
      if (!r.isCovered) '${r.decisionId} (${r.status})',
  ];
}

class _Loop {
  _Loop(this.maxRounds);

  final int maxRounds;
  final List<Map<String, Object?>> fixes = [];
  final List<Map<String, Object?>> history = [];
  final List<Map<String, Object?>> tooLarge = [];
  int round = 0;
  bool autoUsed = false;
  int nextIndex = ReviewStep.followUpIndexBase + 1;
  ReReviewContext? reReview;
  List<ReviewCoverageRow>? firstCoverage;
  int revertedRound = 0;
  String revertReason = '';
  bool reReviewSkipped = false;
  List<String> triageFiles = const <String>[];

  bool get reverted => revertedRound > 0;
}

typedef _Candidates = ({
  List<PlanWorkPackage> wps,
  List<Map<String, Object?>> dropped,
  List<Map<String, Object?>> tooLarge,
});

typedef _GitAccess = ({GitClient git, String Function(String project) root, List<String> projects});

/// The `review` step (mode map_reduce): one mapper per touched project with
/// that project in full, citations validated by the tool, a reducer that
/// sees mapper outputs + seams + final gates (no code) and builds the
/// decision coverage table, and the honest oracle: the tool verdict fails
/// on a red final gate, the failOn severities (blockers and majors need a
/// reachable trigger) and coverage gaps. A red verdict raises a review_red
/// escalation offering `kReviewRedOptions`: fix records the pre-fix commit of
/// every project, runs the blocker/major follow-ups as fix WPs on routing role
/// fix with the implement fixAttempts (each sized against the implement output
/// budget first), re-runs the final gates, triages red final gates with the
/// triage step logic, resets every touched project to its pre-fix commit when
/// they are still red (and re-gates), and reviews again in re-review mode only
/// while every final gate is green - otherwise the last verdict stands (NOT
/// PASSED) and only accept or stop is offered. accept succeeds with the
/// findings listed as accepted, stop leaves the step red so the run ends
/// needs_changes. Writes review.json/review.md. In review-only mode (the
/// `gantry review` command) exactly one mapper and reducer pass runs, without
/// escalation, fix round or needs_changes flag.
class ReviewStep implements RunStep {
  /// Creates the step; [diffOf] overrides the sandbox diff,
  /// [changedFilesOf] the changed files of the final gate re-run (tests),
  /// [reviewOnly] runs one review pass only and [projectRootOf] reads the
  /// project snapshot from these roots instead of the sandbox.
  ReviewStep(this.spec, {this.diffOf, this.changedFilesOf, this.reviewOnly = false, this.projectRootOf});

  /// Blackboard key of the review record.
  static const String reviewKey = 'review';

  /// Blackboard key set to true when a human answered stop on a red review.
  static const String needsChangesKey = 'reviewNeedsChanges';

  /// Blackboard key of the findings a human accepted on a red review (list of strings).
  static const String acceptedFindingsKey = 'reviewAcceptedFindings';

  /// Blackboard key of the project to commit map recorded before the first review fix WP.
  static const String preFixCommitsKey = 'reviewPreFixCommits';

  /// The human decision recorded by a review-only pass.
  static const String reviewOnlyDecision = 'review-only';

  /// Diff cap per project.
  static const int diffCapChars = 60000;

  /// First index of follow-up work packages executed as fix WPs.
  static const int followUpIndexBase = 200;

  /// Fix index base of the triage that runs after a review fix round (fix WPs 310, 320).
  static const int triageFixIndexBase = 300;

  /// Run-folder record prefix of the triage that runs after a review fix round.
  static const String triageRecordPrefix = 'review_triage/';

  /// The marker text of a follow-up that cannot be split into parts that fit one implement call.
  static const String tooLargeLabel = 'too large for one call';

  /// The step settings.
  final ReviewSpec spec;

  /// Project -> diff override.
  final Future<String> Function(String project)? diffOf;

  /// Project -> changed files override for the final gate re-run (tests).
  final Future<List<ChangedFile>> Function(String project)? changedFilesOf;

  /// True for a review-only pass: one mapper and reducer pass, no escalation, no fix round, no loop.
  final bool reviewOnly;

  /// Project -> worktree root override for the review snapshot (no workspace sandbox needed).
  final String Function(String project)? projectRootOf;

  /// The review_red options offered: the shared `kReviewRedOptions`, without
  /// fix when [canFix] is false.
  static List<EscalationOption> offeredOptions({required bool canFix}) => [
    for (final o in kReviewRedOptions)
      if (canFix || o.id != 'fix') o,
  ];

  /// Sizes one fix work package against the implement output [budget] from the
  /// sizes of [files]: a fitting package comes back unchanged as the only part;
  /// an oversized one is split by the estimate's proposal into parts titled
  /// `(part k/n)` (same details, covers and hub files, owned files chunked);
  /// when no split fits, parts is empty and tooLarge carries the reason.
  static ({List<PlanWorkPackage> parts, int estimateTokens, String? tooLarge}) sizeFixWorkPackage(
    PlanWorkPackage wp,
    List<SourceFile> files,
    int budget,
  ) {
    final split = proposeWpSplit(wp, files, budget);
    final tokens = split.estimate.tokens;
    if (split.needsNoSplit) return (parts: [wp], estimateTokens: tokens, tooLarge: null);
    if (!split.fits || split.chunks.isEmpty) {
      final why = split.unsplittable.isEmpty
          ? 'the hub files alone exceed it'
          : [for (final u in split.unsplittable) '${u.path} alone ~${u.tokens} tokens'].join(', ');
      return (
        parts: const <PlanWorkPackage>[],
        estimateTokens: tokens,
        tooLarge: '$tooLargeLabel: ~$tokens output tokens estimated against the implement output budget of '
            '$budget tokens; no split fits ($why)',
      );
    }
    final n = split.chunks.length;
    return (
      parts: [
        for (var k = 0; k < n; k++)
          PlanWorkPackage(
            index: wp.index,
            title: '${wp.title} (part ${k + 1}/$n)',
            goal: wp.goal,
            deliverable: wp.deliverable,
            files: List.unmodifiable(split.chunks[k].files),
            hubFiles: wp.hubFiles,
            details: wp.details,
            manualTasks: wp.manualTasks,
            acceptance: wp.acceptance,
            covers: wp.covers,
          ),
      ],
      estimateTokens: tokens,
      tooLarge: null,
    );
  }

  @override
  String get type => 'review';

  @override
  Future<StepOutcome> run(StepContext ctx) async {
    final rootOf = projectRootOf;
    final executor = rootOf == null ? ctx.services.maybe<WpExecutor>() : WpExecutor(projectRootOf: rootOf);
    if (executor == null) return const StepOutcome.failed('no wp executor registered');
    executor.attach(ctx);
    if (!executor.canResolveRoots) return const StepOutcome.failed('workspace sandbox is not prepared');
    var touched = await _touched(ctx);
    if (touched.isEmpty) return const StepOutcome.skipped('nothing changed - nothing to review');
    final plan = _plan(ctx);
    final loop = _Loop(spec.fixRounds > 0 ? spec.fixRounds : (spec.autoFix ? 1 : 0));
    if (reviewOnly) return _reviewOnlyPass(ctx, executor, touched, plan, loop);

    while (true) {
      ctx.cancel.throwIfCancelled();
      final result = await _reviewOnce(ctx, executor, touched, plan, loop);
      final failure = result.failure;
      if (failure != null) return failure;
      final pass = result.pass!;
      loop.firstCoverage ??= pass.review.coverage;
      _mergeLessons(ctx, pass);
      if (pass.review.passed) {
        loop.history.add(_roundJson(pass, loop.round, 'passed'));
        return _finish(ctx, pass, loop, 'passed');
      }
      final _Candidates candidates = loop.round < loop.maxRounds
          ? _fixWorkPackages(ctx, executor, pass, loop)
          : (
              wps: const <PlanWorkPackage>[],
              dropped: const <Map<String, Object?>>[],
              tooLarge: const <Map<String, Object?>>[],
            );
      final canFix = candidates.wps.isNotEmpty;
      _persist(ctx, pass, loop, null);
      final String choice;
      if (canFix && spec.autoFix && !loop.autoUsed) {
        loop.autoUsed = true;
        choice = 'fix';
        ctx.emit(RunEventType.info, {
          'message': 'review: NOT PASSED - autoFix answers fix once (fix round ${loop.round + 1})',
        });
      } else {
        choice = await _askReviewRed(ctx, pass, touched, candidates, loop);
      }
      loop.history.add(
        _roundJson(pass, loop.round, choice, dropped: candidates.dropped, tooLarge: candidates.tooLarge),
      );
      if (choice == 'fix' && canFix) {
        loop.round++;
        final fixStart = loop.fixes.length;
        final failed = await _fixRound(ctx, executor, plan, candidates.wps, loop);
        loop.nextIndex += candidates.wps.length;
        if (failed != null) {
          _persist(ctx, pass, loop, 'fix');
          return failed;
        }
        final roundFixes = loop.fixes.skip(fixStart).toList();
        final ran = _ranFollowUps(pass.review.followUps, candidates.wps);
        final revertedNow = loop.revertedRound == loop.round;
        loop.reReview = ReReviewContext(
          round: loop.round,
          followUps: ran,
          fixFiles: revertedNow ? const <String>[] : _union([_fixFilesOf(roundFixes), loop.triageFiles]),
          greenFollowUps: revertedNow
              ? const <String>[]
              : [
                  for (final up in ran)
                    if (_fixedGreen(up.title, roundFixes)) up.title,
                ],
        );
        touched = _union([touched, await _touched(ctx), _projectsOf(ctx, candidates.wps)]);
        if (ctx.blackboard['finalGatesRed'] == true) {
          return _skipReReview(ctx, pass, touched, loop);
        }
        continue;
      }
      return _finish(ctx, pass, loop, choice == 'accept' ? 'accept' : 'stop');
    }
  }

  Future<StepOutcome> _reviewOnlyPass(
    StepContext ctx,
    WpExecutor executor,
    List<String> touched,
    PlanConfig? plan,
    _Loop loop,
  ) async {
    ctx.cancel.throwIfCancelled();
    final result = await _reviewOnce(ctx, executor, touched, plan, loop);
    final failure = result.failure;
    if (failure != null) return failure;
    final pass = result.pass!;
    _mergeLessons(ctx, pass);
    loop.history.add(_roundJson(pass, 0, reviewOnlyDecision));
    final record = _persist(ctx, pass, loop, reviewOnlyDecision);
    final review = pass.review;
    final gaps = review.coverage.where((r) => !r.isCovered).length;
    final note =
        'review-only ${review.passed ? 'PASSED' : 'NOT PASSED'}: ${pass.maps.length} mapper(s), '
        '${pass.blockerOrMajor} blocker/major, ${review.followUps.length} follow-up(s)'
        '${review.coverage.isEmpty ? '' : ', ${review.coverage.length - gaps}/${review.coverage.length} decision(s) covered'}'
        ' - no fix round';
    return StepOutcome.succeeded(note: note, artifacts: {reviewKey: record});
  }

  Future<StepOutcome> _skipReReview(StepContext ctx, _ReviewPass pass, List<String> touched, _Loop loop) async {
    loop.reReviewSkipped = true;
    final red = _redGateLabels(ctx);
    ctx.emit(RunEventType.warning, {
      'message':
          'review: ${loop.reverted ? 'fix round reverted, ' : ''}re-review skipped (gates red: '
          '${red.isEmpty ? '(none listed)' : red.join(', ')}) - the last verdict stands: NOT PASSED',
      'round': loop.round,
      'redGates': red,
    });
    _persist(ctx, pass, loop, null);
    final choice = await _askReviewRed(
      ctx,
      pass,
      touched,
      (
        wps: const <PlanWorkPackage>[],
        dropped: const <Map<String, Object?>>[],
        tooLarge: const <Map<String, Object?>>[],
      ),
      loop,
    );
    loop.history.add({..._roundJson(pass, loop.round, choice), 'reReviewSkipped': true});
    return _finish(ctx, pass, loop, choice == 'accept' ? 'accept' : 'stop');
  }

  static List<String> _redGateLabels(StepContext ctx) => [
    for (final g in _list(ctx.blackboard['finalGates']))
      if (g is Map && '${g['status']}' == 'red') '${g['project']}/${g['level']}',
  ];

  static List<PlanWorkPackage> _ranFollowUps(List<PlanWorkPackage> followUps, List<PlanWorkPackage> ran) => [
    for (final up in followUps)
      if (ran.any((w) => w.title == up.title || w.title.startsWith('${up.title} (part '))) up,
  ];

  static bool _fixedGreen(String title, List<Map<String, Object?>> fixes) {
    final matching = [
      for (final f in fixes)
        if ('${f['title']}' == title || '${f['title']}'.startsWith('$title (part ')) f,
    ];
    return matching.isNotEmpty && matching.every((f) => f['red'] != true);
  }

  static List<String> _fixFilesOf(Iterable<Map<String, Object?>> fixes) {
    final out = <String>[];
    for (final f in fixes) {
      for (final p in _list(f['written'])) {
        final path = normalizeRelPath('$p');
        if (path.isNotEmpty && !out.contains(path)) out.add(path);
      }
    }
    return out;
  }

  Future<({_ReviewPass? pass, StepOutcome? failure})> _reviewOnce(
    StepContext ctx,
    WpExecutor executor,
    List<String> touched,
    PlanConfig? plan,
    _Loop loop,
  ) async {
    final round = loop.round;
    final reReview = loop.reReview;
    final finalGates = [
      for (final g in _list(ctx.blackboard['finalGates']))
        if (g is Map) g,
    ];
    final gatesRed = ctx.blackboard['finalGatesRed'] == true;
    final overview = ReviewMapPart.planOverview(plan);
    final dossier = WpExecutor.dossierSummary(ctx.blackboard);
    final decisions = ctx.decisions;
    final coverDecisions = DecisionCoverage.requiredDecisions([...?plan?.decisions, ...decisions]);
    final budget = ctx.bundle.run.stepsOf<ImplementSpec>().firstOrNull?.contextBudgetTokens ??
        ContextSelector.kDefaultBudgetTokens;
    final snap = executor.snapshot();
    final attachedAll = <String, int>{};

    final maps = <ReviewMapOutput>[];
    for (final p in touched) {
      ctx.cancel.throwIfCancelled();
      final selection = ContextSelector.forProject(snap.files, snap.map, p, budgetTokens: budget);
      final input = ReviewMapPart.buildInput(
        intent: ctx.bundle.run.intent,
        project: p,
        planOverview: overview,
        diff: await _diff(ctx, p),
        gateLines: _gateLines(finalGates, project: p),
        contextExplanation: selection.explanation,
        dossierSummary: dossier,
        decisions: decisions,
        coverDecisions: coverDecisions,
        reReview: reReview,
      );
      ReviewMapOutput out;
      try {
        final result = await ctx.stageRunner('review').execute(
          stage: 'review_map',
          part: const ReviewMapPart(),
          input: input,
          files: selection.attachments,
          contextSections: selection.contextSections,
          tags: {
            'project': p,
            'reviewRound': round,
            if (reReview != null) 'reReview': true,
            if (reviewOnly) kNoEscalateTag: true,
          },
        );
        out = ReviewMapOutput.parse(result.json, project: p);
      } on RunCancelled {
        rethrow;
      } catch (error) {
        if (ctx.cancel.isCancelled) rethrow;
        return (pass: null, failure: StepOutcome.failed('review mapper for $p failed: $error'));
      }
      final counts = CitationValidator.lineCounts(selection.fullFiles);
      attachedAll.addAll(counts);
      final checked = CitationValidator.validate<ReviewFinding>(out.findings, counts, (f) => f.citation);
      final contributions = ReviewDecisionContribution.validate(out.contributions, counts);
      CitationValidator.record(ctx, source: 'review', rejected: [
        for (final r in checked.rejected)
          {'text': r.item.text, 'citation': r.citation, 'reason': r.reason, 'project': p, 'severity': r.item.severity},
        for (final r in contributions.rejected) {...r, 'project': p},
      ]);
      maps.add(
        out
            .withFindings(applyTriggerRule(checked.kept), rejectedCount: checked.rejected.length)
            .withContributions(contributions.kept),
      );
    }

    final kept = [for (final m in maps) ...m.findings];
    ReviewReduceOutput reduced;
    try {
      final result = await ctx.stageRunner('review').execute(
        stage: 'review_reduce',
        part: const ReviewReducePart(),
        input: ReviewReducePart.buildInput(
          intent: ctx.bundle.run.intent,
          maps: maps,
          seams: _seams(ctx),
          finalGates: _gateLines(finalGates),
          finalGatesRed: gatesRed,
          planOverview: overview,
          decisions: decisions,
          coverDecisions: coverDecisions,
          reReview: reReview,
        ),
        tags: {
          'mode': 'reduce',
          'reviewRound': round,
          if (reReview != null) 'reReview': true,
          if (reviewOnly) kNoEscalateTag: true,
        },
      );
      reduced = ReviewReduceOutput.parse(result.json);
    } on RunCancelled {
      rethrow;
    } catch (error) {
      if (ctx.cancel.isCancelled) rethrow;
      return (pass: null, failure: StepOutcome.failed('review reducer failed: $error'));
    }
    if (coverDecisions.isNotEmpty) {
      final evidence = ReviewCoverageRow.validateEvidence(reduced.coverage, attachedAll);
      CitationValidator.record(ctx, source: 'review_coverage', rejected: evidence.rejected);
      reduced = reduced.withCoverage(evidence.rows);
    }
    final review = reduced.enforce(
      finalGatesRed: gatesRed,
      findings: kept,
      failOn: spec.failOn,
      decisions: coverDecisions,
      reReview: reReview,
      firstCoverage: loop.firstCoverage ?? const <ReviewCoverageRow>[],
    );
    for (final note in review.toolNotes) {
      ctx.emit(RunEventType.info, {'message': 'review: $note'});
    }
    return (
      pass: _ReviewPass(
        maps: maps,
        kept: kept,
        review: review,
        gatesRed: gatesRed,
        coverDecisions: coverDecisions,
        reReview: reReview,
      ),
      failure: null,
    );
  }

  Future<String> _askReviewRed(
    StepContext ctx,
    _ReviewPass pass,
    List<String> touched,
    _Candidates candidates,
    _Loop loop,
  ) async {
    final review = pass.review;
    final canFix = candidates.wps.isNotEmpty;
    final counts =
        'blocker ${pass.count('blocker')}, major ${pass.count('major')}, minor ${pass.count('minor')}, '
        'seam conflicts ${review.seamConflicts.length}';
    final uncovered = pass.uncovered;
    final titles = [for (final wp in review.followUps) wp.title];
    final tooLargeTitles = [for (final t in candidates.tooLarge) '${t['title']}'];
    final String whyNoFix;
    if (canFix) {
      whyNoFix = '';
    } else if (loop.reReviewSkipped) {
      whyNoFix =
          'a final gate is still red after the fix round${loop.reverted ? ' and its revert' : ''} - '
          'no re-review and no further fix round run while a final gate is red';
    } else if (review.followUps.isEmpty) {
      whyNoFix = 'no blocker/major follow-up work package exists';
    } else if (loop.round >= loop.maxRounds) {
      whyNoFix = 'no fix round left (fixRounds ${loop.maxRounds}, used ${loop.round})';
    } else if (candidates.tooLarge.isNotEmpty) {
      whyNoFix = 'every remaining follow-up is $tooLargeLabel (no split into parts fits the implement output budget)';
    } else {
      whyNoFix = 'no follow-up has a valid file inside the write scopes';
    }
    final skipped = loop.reReviewSkipped
        ? '${loop.reverted ? 'The fix round was reverted (${loop.revertReason}) and a' : 'A'} final gate is still red; '
            're-review skipped (gates red), the last verdict stands. '
        : '';
    final question =
        '${skipped}The review of ${touched.join(', ')} is NOT PASSED ($counts)'
        '${uncovered.isEmpty ? '' : '; uncovered decisions: ${uncovered.join(', ')}'}'
        '${titles.isEmpty ? '' : '; follow-ups: ${titles.join('; ')}'}'
        '${tooLargeTitles.isEmpty ? '' : '; $tooLargeLabel (not run): ${tooLargeTitles.join('; ')}'}. '
        '${canFix ? 'Fix, accept or stop?' : 'Accept or stop?'}';
    final context = StringBuffer()
      ..writeln('Why not passed:');
    for (final r in review.verdictReasons) {
      context.writeln('- $r');
    }
    context
      ..writeln()
      ..writeln('- Final gates: ${pass.gatesRed ? 'RED' : 'no red gate'}')
      ..writeln('- Findings: $counts')
      ..writeln('- Uncovered/partial decisions: ${uncovered.isEmpty ? 'none' : uncovered.join(', ')}')
      ..writeln('- Fix rounds used: ${loop.round} of ${loop.maxRounds}');
    if (loop.reverted) context.writeln('- Fix round reverted: ${loop.revertReason}');
    if (loop.reReviewSkipped) {
      context.writeln('- Re-review skipped: a final gate is still red (${_redGateLabels(ctx).join(', ')})');
    }
    if (review.reReview) {
      context.writeln('- Re-review: ${review.followUpStatus.where((r) => r.isClosed).length} of '
          '${review.followUpStatus.length} follow-up(s) closed; ${review.notes.length} note(s) outside failOn');
    }
    context
      ..writeln()
      ..writeln('Follow-up work packages:');
    if (review.followUps.isEmpty) context.writeln('- none');
    for (final wp in review.followUps) {
      context.writeln('- ${wp.title}${wp.files.isEmpty ? '' : ' (files: ${wp.files.join(', ')})'}');
    }
    if (candidates.wps.isNotEmpty) {
      context
        ..writeln()
        ..writeln('Fix WPs a fix round runs (sized against the implement output budget):');
      for (final wp in candidates.wps) {
        context.writeln('- WP ${wp.index} ${wp.title} (files: ${wp.writtenFiles.join(', ')})');
      }
    }
    if (candidates.tooLarge.isNotEmpty) {
      context
        ..writeln()
        ..writeln('Follow-ups $tooLargeLabel (never run; split them by hand or accept/stop):');
      for (final t in candidates.tooLarge) {
        context.writeln('- ${t['title']}: ${t['reason']} (files: ${_list(t['files']).join(', ')})');
      }
    }
    if (candidates.dropped.isNotEmpty) {
      context
        ..writeln()
        ..writeln('Dropped follow-up files (invalid, never written):');
      for (final d in candidates.dropped) {
        context.writeln('- ${d['title']}: ${d['file']} - ${d['reason']}');
      }
    }
    if (!canFix) {
      context
        ..writeln()
        ..writeln('Fix is not offered: $whyNoFix.');
    }
    final verdict = review.verdict.length > 3000 ? '${review.verdict.substring(0, 3000)} [...]' : review.verdict;
    context
      ..writeln()
      ..writeln('Reducer verdict:')
      ..writeln(verdict.isEmpty ? '(none)' : verdict)
      ..writeln()
      ..writeln('Details: review.md in the run folder.');
    final options = offeredOptions(canFix: canFix);
    final answer = await ctx.escalate(
      Escalation(
        escalationClass: EscalationClass.reviewRed,
        question: question,
        context: context.toString(),
        options: options,
        recommendation: canFix ? 'fix' : 'stop',
      ),
    );
    final choice = (answer.optionId ?? answer.text).trim().toLowerCase();
    if (options.any((o) => o.id == choice)) return choice;
    ctx.emit(RunEventType.warning, {'message': 'review_red: answer "$choice" is not an offered option - treated as stop'});
    return 'stop';
  }

  _Candidates _fixWorkPackages(StepContext ctx, WpExecutor executor, _ReviewPass pass, _Loop loop) {
    final review = pass.review;
    final round = loop.round;
    final wps = <PlanWorkPackage>[];
    final dropped = <Map<String, Object?>>[];
    final tooLarge = <Map<String, Object?>>[];
    final budget = WpExecutor.outputBudgetOf(ctx);
    final failing = pass.failing;
    WpSnapshot? snap;
    var index = loop.nextIndex;
    for (final up in review.followUps) {
      final files = <String>[];
      final hubs = <String>[];
      for (final (list, target) in [(up.files, files), (up.hubFiles, hubs)]) {
        for (final raw in list) {
          final path = normalizeRelPath(raw);
          final problem = _fileProblem(ctx, path);
          if (problem != null) {
            dropped.add({'title': up.title, 'file': raw, 'reason': problem});
            continue;
          }
          if (!files.contains(path) && !hubs.contains(path)) target.add(path);
        }
      }
      if (files.isEmpty && hubs.isEmpty) {
        dropped.add({
          'title': up.title,
          'file': '(work package)',
          'reason': 'no valid file left - the follow-up is not executed',
        });
        continue;
      }
      final written = {...files, ...hubs};
      var related = [
        for (final f in failing)
          if (f.isFollowUpWorthy && written.contains(normalizeRelPath(f.path))) f,
      ];
      if (related.isEmpty) related = [for (final f in failing) if (f.isFollowUpWorthy) f];
      final text = '${up.title}\n${up.details}';
      final gaps = [
        for (final r in review.coverage)
          if (!r.isCovered &&
              (_mentions(text, r.decisionId) ||
                  r.evidence.any((e) => written.contains(CitationValidator.parse(e)?.path ?? normalizeRelPath(e)))))
            r,
      ];
      final sb = StringBuffer();
      if (up.details.trim().isNotEmpty) {
        sb
          ..writeln(up.details.trim())
          ..writeln();
      }
      sb.writeln('Review findings this package fixes (review round ${round + 1}; citations validated by Gantry):');
      if (related.isEmpty) sb.writeln('- (no cited blocker/major finding - see the title)');
      for (final f in related) {
        sb.writeln(f.toPromptLine());
      }
      if (review.seamConflicts.isNotEmpty) {
        sb.writeln('Seam conflicts:');
        for (final s in review.seamConflicts) {
          sb.writeln('- $s');
        }
      }
      if (gaps.isNotEmpty) {
        sb.writeln('Decision coverage gaps:');
        for (final g in gaps) {
          sb.writeln(
            '- [${g.decisionId}] ${g.status}${g.note.isEmpty ? '' : ': ${g.note}'}'
            '${g.evidence.isEmpty ? '' : ' (evidence: ${g.evidence.join(', ')})'}',
          );
        }
      }
      sb.writeln(
        'Fix exactly these findings and keep everything else intact: only the code the follow-up names may change, '
        'and every other line of an owned file stays byte-identical - no reformatting, no reordering, no renaming, '
        'no comment edits outside the named code. Every public member you add or change gets a one-line doc comment.',
      );
      final candidate = PlanWorkPackage(
        index: index,
        title: up.title,
        goal: up.goal.isEmpty ? 'Fix the review finding: ${up.title}' : up.goal,
        deliverable: up.deliverable.isEmpty ? 'The review finding is fixed and the per-WP gates are green' : up.deliverable,
        files: List.unmodifiable(files),
        hubFiles: List.unmodifiable(hubs),
        details: sb.toString().trim(),
        manualTasks: up.manualTasks,
        acceptance: up.acceptance,
        covers: [for (final g in gaps) g.decisionId],
      );
      final current = snap ??= executor.snapshot();
      final sized = sizeFixWorkPackage(candidate, current.files, budget);
      final reason = sized.tooLarge;
      if (reason != null) {
        final entry = <String, Object?>{
          'title': up.title,
          'reason': reason,
          'estimateTokens': sized.estimateTokens,
          'budget': budget,
          'files': candidate.writtenFiles,
          'round': round,
        };
        tooLarge.add(entry);
        if (!loop.tooLarge.any((t) => t['title'] == up.title)) loop.tooLarge.add(entry);
        ctx.emit(RunEventType.warning, {
          'message': 'review follow-up "${up.title}" is $tooLargeLabel - not run: $reason',
          ...entry,
        });
        continue;
      }
      if (sized.parts.length > 1) {
        ctx.emit(RunEventType.info, {
          'message':
              'review follow-up "${up.title}": ~${sized.estimateTokens} tokens over the implement output budget '
              '($budget) - split into ${sized.parts.length} part(s)',
          'title': up.title,
          'estimateTokens': sized.estimateTokens,
          'budget': budget,
          'parts': [for (final p in sized.parts) p.files],
        });
      }
      for (final part in sized.parts) {
        wps.add(part.withIndex(index++));
      }
    }
    for (final d in dropped) {
      ctx.emit(RunEventType.warning, {
        'message': 'review follow-up "${d['title']}": dropped ${d['file']} - ${d['reason']}',
        ...d,
      });
    }
    return (wps: wps, dropped: dropped, tooLarge: tooLarge);
  }

  static bool _mentions(String text, String id) {
    final t = id.trim();
    if (t.isEmpty) return false;
    return RegExp('(?:^|[^A-Za-z0-9_-])${RegExp.escape(t)}(?:\$|[^A-Za-z0-9_-])').hasMatch(text);
  }

  static String? _fileProblem(StepContext ctx, String path) {
    final ws = ctx.bundle.workspace;
    final project = ws.project(firstPathSegment(path));
    if (project == null || !path.contains('/')) return 'unknown project (paths start with a project folder)';
    final rel = path.substring(project.name.length + 1);
    if (rel.isEmpty) return 'no path inside the project';
    if (!project.isWritable(rel)) {
      return 'outside the write scopes of ${project.name} (${project.writeScopes.join(', ')})';
    }
    final stack = ctx.bundle.stackFor(project);
    final name = rel.split('/').last;
    if (ws.isManualFile(path) || (stack != null && name == stack.manifest)) {
      return 'manual file (manifests and manual files are never written)';
    }
    if (stack != null &&
        stack.writeExtensions.isNotEmpty &&
        !stack.writeExtensions.any((e) => name.toLowerCase().endsWith(e.toLowerCase()))) {
      return 'extension not allowed (${stack.writeExtensions.join(', ')})';
    }
    return null;
  }

  static _GitAccess? _gitAccess(StepContext ctx, WpExecutor executor) {
    final sandbox = ctx.services.maybe<WorkspaceSandbox>();
    if (sandbox != null && sandbox.isPrepared) {
      return (git: sandbox.git, root: sandbox.projectRoot, projects: sandbox.projects);
    }
    final git = ctx.services.maybe<GitClient>();
    if (git == null || !executor.canResolveRoots) return null;
    return (git: git, root: executor.projectRootFor, projects: ctx.bundle.workspace.projectNames.toList());
  }

  Future<Map<String, String>> _preFixCommits(StepContext ctx, WpExecutor executor) async {
    final stored = ctx.blackboard[preFixCommitsKey];
    if (stored is Map) return _stringMap(stored);
    final out = <String, String>{};
    final access = _gitAccess(ctx, executor);
    if (access == null) {
      ctx.emit(RunEventType.warning, {
        'message': 'review: no git access - pre-fix commits not recorded; a red fix round cannot be reverted',
      });
    } else {
      for (final p in access.projects) {
        try {
          out[p] = await access.git.revParse(access.root(p), 'HEAD');
        } on RunCancelled {
          rethrow;
        } catch (error) {
          ctx.emit(RunEventType.warning, {
            'message': 'review: pre-fix commit of $p not recorded: $error',
            'project': p,
          });
        }
      }
    }
    ctx.blackboard[preFixCommitsKey] = out;
    ctx.folder.writeArtifacts(ctx.blackboard);
    if (out.isNotEmpty) {
      ctx.emit(RunEventType.info, {
        'message': 'review: pre-fix commits recorded: ${out.entries.map((e) => '${e.key} ${e.value}').join(', ')}',
        'preFixCommits': out,
      });
    }
    return out;
  }

  Future<StepOutcome?> _fixRound(
    StepContext ctx,
    WpExecutor executor,
    PlanConfig? plan,
    List<PlanWorkPackage> wps,
    _Loop loop,
  ) async {
    final round = loop.round;
    final implement = ctx.bundle.run.stepsOf<ImplementSpec>().firstOrNull;
    final perWp = implement?.perWpGates ?? const <String>[];
    final fixAttempts = implement?.fixAttempts ?? const ImplementSpec(0).fixAttempts;
    loop.triageFiles = const <String>[];
    final preFix = await _preFixCommits(ctx, executor);
    ctx.emit(RunEventType.info, {
      'message':
          'review fix round $round: ${wps.length} fix WP(s) on role ${TriageStep.fixRole} with $fixAttempts fix '
          'attempt(s): ${wps.map((w) => 'WP ${w.index} ${w.title}').join('; ')}',
      'round': round,
    });
    for (final wp in wps) {
      ctx.cancel.throwIfCancelled();
      final r = await executor.execute(
        wp,
        perWpGates: perWp,
        fixAttempts: fixAttempts,
        plan: plan,
        restrictContext: true,
        role: TriageStep.fixRole,
      );
      loop.fixes.add({
        'round': round,
        'wp': r.index,
        'title': r.title,
        'red': r.red,
        'stopReason': r.stopReason,
        'files': wp.writtenFiles,
        'written': [for (final a in r.applied) a.path, ...r.deleted],
        'covers': wp.covers,
        'committed': r.committedProjects,
      });
    }
    final gateSpec = ctx.bundle.run.stepsOf<GateSpec>().lastOrNull;
    if (gateSpec == null) {
      ctx.emit(RunEventType.info, {'message': 'review fix round $round: no gate step in the run - final gates not re-run'});
      return null;
    }
    var outcome = await _rerunFinalGates(ctx, executor, gateSpec, round, '');
    if (outcome.status == StepStatus.failed) {
      return StepOutcome.failed('final gate re-run after review fix round $round failed: ${outcome.note}');
    }
    var triageCommitted = const <String>[];
    if (ctx.blackboard['finalGatesRed'] == true) {
      final work = await _triage(ctx, round);
      loop.triageFiles = work.files;
      triageCommitted = work.committed;
      outcome = await _rerunFinalGates(ctx, executor, gateSpec, round, ' after triage');
      if (outcome.status == StepStatus.failed) {
        return StepOutcome.failed(
          'final gate re-run after the triage of review fix round $round failed: ${outcome.note}',
        );
      }
    }
    if (ctx.blackboard['finalGatesRed'] == true) {
      final red = _redGateLabels(ctx);
      final reason =
          'final gates still red after fix round $round and triage: ${red.isEmpty ? '(no gate listed)' : red.join(', ')}';
      final reset = await _revert(ctx, executor, preFix, loop, round, triageCommitted);
      if (reset.isEmpty) {
        ctx.emit(RunEventType.warning, {
          'message': 'review fix round $round: $reason - cannot revert (no pre-fix commit recorded or no reset possible)',
          'round': round,
        });
      } else {
        loop.revertedRound = round;
        loop.revertReason = reason;
        loop.triageFiles = const <String>[];
        ctx.emit(RunEventType.warning, {
          'message':
              'review fix round $round reverted: $reason - ${reset.join(', ')} reset to the pre-fix commit(s)',
          'round': round,
          'reset': reset,
          'reason': reason,
        });
        outcome = await _rerunFinalGates(ctx, executor, gateSpec, round, ' after the revert');
        if (outcome.status == StepStatus.failed) {
          return StepOutcome.failed(
            'final gate re-run after the revert of review fix round $round failed: ${outcome.note}',
          );
        }
      }
    }
    if (outcome.status != StepStatus.red) _markGatesResolved(ctx, round);
    return null;
  }

  Future<StepOutcome> _rerunFinalGates(
    StepContext ctx,
    WpExecutor executor,
    GateSpec gateSpec,
    int round,
    String phase,
  ) async {
    final override = changedFilesOf;
    final outcome = await runFinalGates(
      ctx,
      gateSpec,
      changedFilesOf: override,
      projectRootOf: override == null ? null : executor.projectRootFor,
    );
    ctx.blackboard.addAll(outcome.artifacts);
    ctx.folder.writeArtifacts(ctx.blackboard);
    ctx.emit(RunEventType.info, {
      'message': 'review fix round $round: final gates re-run$phase - ${outcome.status.name}: ${outcome.note}',
      'round': round,
    });
    return outcome;
  }

  Future<({List<String> files, List<String> committed})> _triage(StepContext ctx, int round) async {
    final triageSpec = ctx.bundle.run.stepsOf<TriageSpec>().firstOrNull ?? TriageSpec(spec.index);
    ctx.emit(RunEventType.info, {
      'message':
          'review fix round $round: final gates red - triage of the red final gates '
          '(fix WPs from ${triageFixIndexBase + 10}, records in $triageRecordPrefix)',
      'round': round,
    });
    final outcome = await TriageStep(
      triageSpec,
      diffOf: diffOf,
      fixIndexBase: triageFixIndexBase,
      recordPrefix: triageRecordPrefix,
      finalGatesOnly: true,
    ).run(ctx);
    final artifacts = Map<String, Object?>.of(outcome.artifacts)..remove(TriageStep.triageKey);
    ctx.blackboard.addAll(artifacts);
    ctx.folder.writeArtifacts(ctx.blackboard);
    ctx.emit(RunEventType.info, {
      'message': 'review fix round $round: triage ${outcome.status.name}: ${outcome.note}',
      'round': round,
    });
    final files = <String>[];
    final committed = <String>[];
    for (final w in _list(ctx.blackboard[WpExecutor.resultsKey])) {
      if (w is! Map) continue;
      final idx = w['index'];
      if (idx is! num || idx < triageFixIndexBase || idx >= triageFixIndexBase + 100) continue;
      for (final a in _list(w['applied'])) {
        if (a is! Map) continue;
        final p = normalizeRelPath('${a['path'] ?? ''}');
        if (p.isNotEmpty && !files.contains(p)) files.add(p);
      }
      for (final d in _list(w['deleted'])) {
        final p = normalizeRelPath('$d');
        if (p.isNotEmpty && !files.contains(p)) files.add(p);
      }
      for (final c in _list(w['committed'])) {
        if (!committed.contains('$c')) committed.add('$c');
      }
    }
    return (files: files, committed: committed);
  }

  Future<List<String>> _revert(
    StepContext ctx,
    WpExecutor executor,
    Map<String, String> preFix,
    _Loop loop,
    int round,
    List<String> triageCommitted,
  ) async {
    final access = _gitAccess(ctx, executor);
    if (access == null || preFix.isEmpty) return const <String>[];
    final candidates = <String>[
      for (final p in _list(ctx.blackboard['touchedProjects'])) '$p',
      for (final f in loop.fixes)
        if (f['round'] == round)
          for (final p in _list(f['committed'])) '$p',
      ...triageCommitted,
    ];
    for (final e in preFix.entries) {
      try {
        if (await access.git.revParse(access.root(e.key), 'HEAD') != e.value) candidates.add(e.key);
      } on RunCancelled {
        rethrow;
      } catch (_) {
        candidates.add(e.key);
      }
    }
    final reset = <String>[];
    for (final p in _union([candidates])) {
      if (ctx.bundle.workspace.project(p) == null) continue;
      final sha = preFix[p];
      if (sha == null) {
        ctx.emit(RunEventType.warning, {
          'message': 'review revert: no pre-fix commit recorded for $p - left as is',
          'project': p,
        });
        continue;
      }
      try {
        await access.git.resetHard(access.root(p), sha);
        reset.add(p);
      } on RunCancelled {
        rethrow;
      } catch (error) {
        ctx.emit(RunEventType.warning, {
          'message': 'review revert: reset of $p to $sha failed: $error',
          'project': p,
        });
      }
    }
    return reset;
  }

  static void _markGatesResolved(StepContext ctx, int round) {
    var changed = false;
    for (final r in List.of(ctx.state.stepResults)) {
      if (r.type != 'gate' || r.status != StepStatus.red.name) continue;
      ctx.state.putStepResult(StepResult(
        index: r.index,
        type: r.type,
        status: StepStatus.succeeded.name,
        startedAt: r.startedAt,
        finishedAt: r.finishedAt,
        note: '${r.note} - resolved by review fix round $round',
      ));
      changed = true;
    }
    if (changed) ctx.persistState();
  }

  void _mergeLessons(StepContext ctx, _ReviewPass pass) {
    ctx.blackboard[InvestigateStep.proposalsKey] = InvestigateStep.mergeProposals(
      ctx.blackboard[InvestigateStep.proposalsKey],
      [
        for (final l in pass.review.lessonCandidates) {'source': 'review', 'kind': 'lesson', 'text': l},
      ],
    );
  }

  void _recordFindings(StepContext ctx, _ReviewPass pass, _Loop loop, {required bool accepted}) {
    final suffix = accepted ? ' (accepted by a human)' : '';
    for (final f in pass.kept) {
      if (pass.isNoted(f)) {
        ctx.emit(RunEventType.info, {
          'message': 'review note (outside the fix diff, outside failOn): ${f.text}',
          'project': f.project,
          'citation': f.citation,
        });
      } else if (f.isFollowUpWorthy) {
        recordFinding(
          ctx,
          GateFinding(
            source: 'review',
            severity: f.severity,
            text: '${f.project}: ${f.text}$suffix',
            paths: [f.citation],
          ),
        );
      } else {
        ctx.emit(RunEventType.info, {
          'message': 'review minor (logged only): ${f.text}',
          'project': f.project,
          'citation': f.citation,
        });
      }
    }
    for (final s in pass.review.seamConflicts) {
      recordFinding(ctx, GateFinding(source: 'review', severity: 'major', text: 'seam conflict: $s$suffix'));
    }
    for (final n in pass.review.notes) {
      recordFinding(ctx, GateFinding(source: 'review', severity: 'note', text: 'review note (outside failOn): $n'));
    }
    for (final r in pass.review.coverage) {
      if (r.isCovered) continue;
      recordFinding(
        ctx,
        GateFinding(
          source: 'review',
          severity: 'major',
          text: 'decision ${r.decisionId} ${r.status}${r.note.isEmpty ? '' : ': ${r.note}'}$suffix',
          paths: r.evidence,
        ),
      );
    }
    for (final t in loop.tooLarge) {
      recordFinding(
        ctx,
        GateFinding(
          source: 'review',
          severity: 'major',
          text: 'review follow-up "${t['title']}" not run - ${t['reason']}$suffix',
          paths: [for (final p in _list(t['files'])) '$p'],
        ),
      );
    }
  }

  static List<String> _acceptedFindingLines(_ReviewPass pass) {
    final review = pass.review;
    return [
      for (final f in pass.failing)
        if (f.isFollowUpWorthy) '[${f.severity}] ${f.project}: ${f.text}${f.citation.isEmpty ? '' : ' (${f.citation})'}',
      for (final s in review.seamConflicts) '[major] seam conflict: $s',
      for (final r in review.coverage)
        if (!r.isCovered) '[decision] ${r.decisionId} ${r.status}${r.note.isEmpty ? '' : ': ${r.note}'}',
    ];
  }

  StepOutcome _finish(StepContext ctx, _ReviewPass pass, _Loop loop, String decision) {
    final review = pass.review;
    final accepted = !review.passed && decision == 'accept';
    final stopped = !review.passed && !accepted;
    _recordFindings(ctx, pass, loop, accepted: accepted);
    final record = _persist(ctx, pass, loop, decision);
    final gaps = review.coverage.where((r) => !r.isCovered).length;
    final note =
        '${review.passed ? 'PASSED' : 'NOT PASSED'}: ${pass.maps.length} mapper(s), ${pass.blockerOrMajor} blocker/major, '
        '${pass.failing.length - pass.blockerOrMajor} minor, ${review.followUps.length} follow-up(s)'
        '${review.coverage.isEmpty ? '' : ', ${review.coverage.length - gaps}/${review.coverage.length} decision(s) covered'}'
        '${loop.round == 0 ? '' : ', ${loop.round} fix round(s) with ${loop.fixes.length} fix WP(s)'}'
        '${loop.reverted ? ', fix round reverted' : ''}'
        '${loop.reReviewSkipped ? ', re-review skipped (gates red)' : ''}'
        '${review.notes.isEmpty ? '' : ', ${review.notes.length} note(s) outside failOn'}'
        '${loop.tooLarge.isEmpty ? '' : ', ${loop.tooLarge.length} follow-up(s) $tooLargeLabel'}'
        '${accepted ? ' - accepted by a human' : ''}'
        '${stopped ? ' - stopped by a human (needs changes)' : ''}';
    final artifacts = <String, Object?>{
      reviewKey: record,
      needsChangesKey: stopped,
      if (accepted) acceptedFindingsKey: _acceptedFindingLines(pass),
    };
    if (stopped) return StepOutcome.red(note, artifacts: artifacts);
    return StepOutcome.succeeded(note: note, artifacts: artifacts);
  }

  static Map<String, Object?> _roundJson(
    _ReviewPass pass,
    int round,
    String decision, {
    List<Map<String, Object?>> dropped = const [],
    List<Map<String, Object?>> tooLarge = const [],
  }) => {
    'round': round,
    'passed': pass.review.passed,
    'verdictReasons': pass.review.verdictReasons,
    'findings': {'blocker': pass.count('blocker'), 'major': pass.count('major'), 'minor': pass.count('minor')},
    'followUps': [for (final wp in pass.review.followUps) wp.title],
    'uncovered': pass.uncovered,
    'decision': decision,
    if (pass.reReview != null) 'reReview': true,
    if (pass.review.notes.isNotEmpty) 'notes': pass.review.notes.length,
    if (dropped.isNotEmpty) 'droppedFiles': dropped,
    if (tooLarge.isNotEmpty) 'tooLargeFollowUps': [for (final t in tooLarge) t['title']],
  };

  Map<String, Object?> _persist(StepContext ctx, _ReviewPass pass, _Loop loop, String? decision) {
    final review = pass.review;
    final preFix = _stringMap(ctx.blackboard[preFixCommitsKey]);
    final json = <String, Object?>{
      'passed': review.passed,
      'reducerPassed': review.reducerPassed,
      'finalGatesRed': pass.gatesRed,
      'failOn': spec.failOn,
      'verdictReasons': review.verdictReasons,
      'verdict': review.verdict,
      'toolNotes': review.toolNotes,
      'seamConflicts': review.seamConflicts,
      'coverage': [for (final r in review.coverage) r.toJson()],
      'followUpWorkPackages': [for (final wp in review.followUps) ReviewReduceOutput.followUpJson(wp)],
      'droppedFollowUps': review.droppedFollowUps,
      'tooLargeFollowUps': loop.tooLarge,
      'manualTasksToVerify': review.manualTasksToVerify,
      'lessonCandidates': review.lessonCandidates,
      'mappers': [for (final m in pass.maps) m.toJson()],
      'humanDecision': decision,
      'fixRounds': {'used': loop.round, 'max': loop.maxRounds},
      'autoFixUsed': loop.autoUsed,
      'fixes': loop.fixes,
      'rounds': loop.history,
      'reReview': pass.reReview?.toJson(),
      'followUpStatus': [for (final r in review.followUpStatus) r.toJson()],
      'notes': review.notes,
      'preFixCommits': preFix,
      'fixRoundReverted': loop.reverted,
      'fixRevertReason': loop.revertReason,
      'reReviewSkipped': loop.reReviewSkipped,
    };
    ctx.folder.writeJson('review.json', json);
    ctx.folder.writeText('review.md', _markdown(ctx, pass, loop, decision, spec.failOn));
    final record = <String, Object?>{
      'passed': review.passed,
      'file': 'review.md',
      'followUps': review.followUps.length,
      'seamConflicts': review.seamConflicts.length,
      'findings': pass.kept.length,
      'fixRounds': loop.round,
      'fixWps': loop.fixes.length,
      'tooLargeFollowUps': loop.tooLarge.length,
      'humanDecision': decision,
      'accepted': !review.passed && decision == 'accept',
      'coverage': {
        'decisions': review.coverage.length,
        'uncovered': review.coverage.where((r) => r.isUncovered).length,
        'partial': review.coverage.where((r) => r.isPartial).length,
      },
      if (review.notes.isNotEmpty) 'notes': review.notes.length,
      'preFixCommits': preFix,
      'fixRoundReverted': loop.reverted,
      'fixRevertReason': loop.revertReason,
      'reReviewSkipped': loop.reReviewSkipped,
    };
    ctx.blackboard[reviewKey] = record;
    ctx.folder.writeArtifacts(ctx.blackboard);
    return record;
  }

  static List<String> _union(List<Iterable<String>> lists) {
    final out = <String>[];
    for (final list in lists) {
      for (final p in list) {
        if (!out.contains(p)) out.add(p);
      }
    }
    return out;
  }

  static List<String> _projectsOf(StepContext ctx, List<PlanWorkPackage> wps) => [
    for (final p in {
      for (final wp in wps)
        for (final f in wp.writtenFiles) firstPathSegment(f),
    })
      if (ctx.bundle.workspace.project(p) != null) p,
  ];

  Future<List<String>> _touched(StepContext ctx) async {
    final listed = [
      for (final p in _list(ctx.blackboard['touchedProjects']))
        if (ctx.bundle.workspace.project('$p') != null) '$p',
    ];
    if (listed.isNotEmpty) return listed;
    final sandbox = ctx.services.maybe<WorkspaceSandbox>();
    if (sandbox == null || !sandbox.isPrepared) return const <String>[];
    final out = <String>[];
    for (final p in sandbox.projects) {
      if ((await sandbox.changedFiles(p)).isNotEmpty) out.add(p);
    }
    return out;
  }

  Future<String> _diff(StepContext ctx, String project) async {
    try {
      final override = diffOf;
      if (override != null) {
        final d = await override(project);
        return d.length > diffCapChars ? '${d.substring(0, diffCapChars)}\n[... diff truncated ...]' : d;
      }
      final sandbox = ctx.services.maybe<WorkspaceSandbox>();
      if (sandbox == null || !sandbox.isPrepared) return '(no diff available - workspace sandbox not prepared)';
      return await sandbox.diff(project, maxChars: diffCapChars);
    } catch (error) {
      return '(diff failed: $error)';
    }
  }

  static PlanConfig? _plan(StepContext ctx) {
    final bundled = ctx.bundle.plan;
    if (bundled != null) return bundled;
    final derived = ctx.blackboard[ImplementStep.derivedPlanKey];
    if (derived is! Map) return null;
    return PlanConfig.fromMap(Map<String, dynamic>.from(derived), 'derived.plan.json', <ValidationIssue>[]);
  }

  static String _gateLines(List<Map<dynamic, dynamic>> gates, {String? project}) {
    final sb = StringBuffer();
    for (final g in gates) {
      if (project != null && g['project'] != project) continue;
      final sigs = _list(g['newSignatures']);
      sb.writeln(
        '- ${g['project']}/${g['level']}: ${g['status']} (${sigs.length} new, baseline ${g['baselineStatus']} '
        'with ${g['baselineCount']}, ${g['persistingCount']} persisting)',
      );
      for (final s in sigs) {
        if (s is Map) sb.writeln('  - ${s['file']} [${s['code']}] ${s['message']}');
      }
    }
    return sb.toString();
  }

  static String _seams(StepContext ctx) {
    final ws = ctx.bundle.workspace;
    final sb = StringBuffer();
    for (final s in ws.seams) {
      sb.writeln('- seam ${s.keyPath}: ${s.paths.join(' <-> ')}');
    }
    for (final e in ws.edges) {
      sb.writeln('- edge: ${e.from} depends on ${e.to} (${e.kind})${e.files.isEmpty ? '' : ' via ${e.files.join(', ')}'}');
    }
    return sb.toString();
  }

  static String _markdown(StepContext ctx, _ReviewPass pass, _Loop loop, String? decision, List<String> failOn) {
    final review = pass.review;
    final maps = pass.maps;
    final coverDecisions = pass.coverDecisions;
    final sb = StringBuffer()
      ..writeln('# Review — ${ctx.folder.runId}')
      ..writeln()
      ..writeln('- Result: ${review.passed ? 'PASSED' : 'NOT PASSED'}')
      ..writeln('- Final gates: ${pass.gatesRed ? 'red' : 'no red gate'}')
      ..writeln('- Fails on: ${failOn.isEmpty ? '(no severity)' : failOn.join(', ')}; uncovered decisions always, partial ones count as major')
      ..writeln('- Mappers: ${maps.map((m) => m.project).join(', ')}')
      ..writeln('- Fix rounds: ${loop.round} of ${loop.maxRounds}${loop.autoUsed ? ' (one answered by autoFix)' : ''}');
    if (loop.reverted) {
      sb.writeln(
        '- fix round reverted (round ${loop.revertedRound}): ${loop.revertReason}; every touched project was reset '
        'to its pre-fix commit and the final gates re-ran',
      );
    }
    if (loop.reReviewSkipped) {
      sb.writeln(
        '- ${loop.reverted ? 'fix round reverted, ' : ''}re-review skipped (gates red): the last verdict stands - NOT PASSED',
      );
    }
    if (!review.passed) {
      final label = switch (decision) {
        'accept' => 'accept - the open findings are accepted',
        'stop' => 'stop - needs changes',
        'fix' => 'fix - the fix round did not complete',
        reviewOnlyDecision => 'none - review-only pass (no fix round, no escalation)',
        _ => 'pending (review_red escalation)',
      };
      sb.writeln('- Human decision: $label');
    }
    if (review.verdictReasons.isNotEmpty) {
      sb
        ..writeln()
        ..writeln('## Why not passed');
      for (final r in review.verdictReasons) {
        sb.writeln('- $r');
      }
    }
    final rr = pass.reReview;
    if (rr != null) {
      sb
        ..writeln()
        ..writeln('## Re-review after fix round ${rr.round}')
        ..writeln()
        ..writeln('Files changed by the fix: ${rr.fixFiles.isEmpty ? '(none)' : rr.fixFiles.join(', ')}')
        ..writeln()
        ..writeln('Follow-up status:');
      if (review.followUpStatus.isEmpty) sb.writeln('- none');
      for (final r in review.followUpStatus) {
        sb.writeln('- ${r.isClosed ? 'closed' : 'OPEN'}: ${r.title}${r.evidence.isEmpty ? '' : ' - ${r.evidence}'}');
      }
    }
    if (review.notes.isNotEmpty) {
      sb
        ..writeln()
        ..writeln('## Notes (outside failOn, never fail the review)');
      for (final n in review.notes) {
        sb.writeln('- $n');
      }
    }
    if (review.toolNotes.isNotEmpty) {
      sb
        ..writeln()
        ..writeln('## Tool enforcement');
      for (final n in review.toolNotes) {
        sb.writeln('- $n');
      }
    }
    sb
      ..writeln()
      ..writeln('## Decision coverage')
      ..writeln();
    if (coverDecisions.isEmpty) {
      sb.writeln('no binding decisions - no coverage table');
    } else {
      sb.write(ReviewCoverageRow.toMarkdown(review.coverage, coverDecisions));
    }
    sb
      ..writeln()
      ..writeln('## Verdict (reducer)')
      ..writeln()
      ..writeln(review.verdict.isEmpty ? '(none)' : review.verdict)
      ..writeln()
      ..writeln('## Seam conflicts');
    if (review.seamConflicts.isEmpty) sb.writeln('none');
    for (final s in review.seamConflicts) {
      sb.writeln('- $s');
    }
    sb
      ..writeln()
      ..writeln('## Findings by project');
    for (final m in maps) {
      sb
        ..writeln()
        ..writeln('### ${m.project}')
        ..writeln(m.summary.isEmpty ? '' : m.summary);
      if (m.findings.isEmpty) sb.writeln('- none');
      for (final f in m.findings) {
        sb.writeln('${f.toPromptLine()}${pass.isNoted(f) ? ' [note: outside the fix diff]' : ''}');
      }
      if (m.rejectedCount > 0) {
        sb.writeln('- ${m.rejectedCount} finding(s) rejected for invalid citations (never acted on; see REPORT appendix)');
      }
      if (m.contributions.isNotEmpty) {
        sb.writeln('Decision contributions:');
        for (final c in m.contributions) {
          sb.writeln(c.toPromptLine());
        }
      }
    }
    if (!review.passed && decision == 'accept') {
      sb
        ..writeln()
        ..writeln('## Accepted by a human');
      for (final f in pass.failing.where((f) => f.isFollowUpWorthy)) {
        sb.writeln(f.toPromptLine());
      }
      for (final s in review.seamConflicts) {
        sb.writeln('- [major] seam conflict: $s');
      }
      for (final r in review.coverage.where((r) => !r.isCovered)) {
        sb.writeln('- [decision] ${r.decisionId} ${r.status}${r.note.isEmpty ? '' : ': ${r.note}'}');
      }
      for (final r in review.verdictReasons) {
        sb.writeln('- reason: $r');
      }
    }
    sb
      ..writeln()
      ..writeln('## Follow-up work packages');
    if (review.followUps.isEmpty) sb.writeln('none');
    for (final wp in review.followUps) {
      sb.writeln('- ${wp.title}${wp.files.isEmpty ? '' : ' (files: ${wp.files.join(', ')})'}');
    }
    if (loop.tooLarge.isNotEmpty) {
      sb
        ..writeln()
        ..writeln('## Follow-ups $tooLargeLabel (not run)');
      for (final t in loop.tooLarge) {
        sb.writeln('- ${t['title']}: ${t['reason']} (files: ${_list(t['files']).join(', ')})');
      }
    }
    if (loop.fixes.isNotEmpty) {
      sb
        ..writeln()
        ..writeln('## Fix rounds');
      for (final f in loop.fixes) {
        final stop = f['stopReason'] == null ? '' : ' - ${f['stopReason']}';
        sb.writeln('- round ${f['round']}: WP ${f['wp']} ${f['title']}: ${f['red'] == true ? 'RED' : 'green'}$stop');
      }
      if (loop.reverted) {
        sb.writeln('- round ${loop.revertedRound}: fix round reverted - ${loop.revertReason}');
      }
    }
    if (loop.history.isNotEmpty) {
      sb
        ..writeln()
        ..writeln('## Review rounds');
      for (final h in loop.history) {
        final reasons = _list(h['verdictReasons']);
        sb.writeln(
          '- round ${h['round']}: ${h['passed'] == true ? 'PASSED' : 'NOT PASSED'} -> ${h['decision']}'
          '${h['reReviewSkipped'] == true ? ' (re-review skipped, gates red)' : ''}'
          '${reasons.isEmpty ? '' : ' (${reasons.join('; ')})'}',
        );
      }
    }
    sb
      ..writeln()
      ..writeln('## Manual tasks to verify');
    if (review.manualTasksToVerify.isEmpty) sb.writeln('none');
    for (final t in review.manualTasksToVerify) {
      sb.writeln('- $t');
    }
    sb
      ..writeln()
      ..writeln('## Lesson candidates');
    if (review.lessonCandidates.isEmpty) sb.writeln('none');
    for (final l in review.lessonCandidates) {
      sb.writeln('- $l');
    }
    return sb.toString();
  }
}
