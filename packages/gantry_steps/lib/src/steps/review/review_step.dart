import 'dart:io';

import 'package:gantry_platform_base/gantry_platform_base.dart';
import 'package:gantry_platform_kernel/gantry_platform_kernel.dart';
import 'package:gantry_platform_upper/gantry_platform_upper.dart';
import 'package:ohlhof_software_ai_core/call.dart' show FileAttachment;

import '../gate_step.dart';
import '../implement/implement_parts.dart' show DecisionCoverage;
import '../implement/implement_step.dart';
import '../implement/wp_executor.dart';
import '../investigate/investigate_step.dart';
import '../triage/triage_step.dart';
import 'citation_validator.dart';
import 'review_impact.dart';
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
    this.unitCoverage = const <Map<String, Object?>>[],
    this.contractDiffs = const <UnitContractDiff>[],
    this.sizeWarnings = const <String>[],
    this.skippedUnits = const <String>[],
  });

  final List<ReviewMapOutput> maps;
  final List<ReviewFinding> kept;
  final ReviewReduceOutput review;
  final bool gatesRed;
  final List<RunDecision> coverDecisions;
  final ReReviewContext? reReview;
  final List<Map<String, Object?>> unitCoverage;
  final List<UnitContractDiff> contractDiffs;
  final List<String> sizeWarnings;
  final List<String> skippedUnits;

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

  String get skippedNote => skippedUnits.isEmpty ? '' : ' · skipped units: ${skippedUnits.join(', ')}';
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

/// One planned review mapper call: a whole project (unit null) or one touched unit of it.
class _MapperPlan {
  _MapperPlan({
    required this.project,
    this.unit,
    required this.selection,
    required this.input,
    required this.estimatedTokens,
    required this.fullPaths,
    required this.surfaceUnits,
  });

  final String project;
  final String? unit;
  final ContextSelection selection;
  final String input;
  final int estimatedTokens;
  final List<String> fullPaths;
  final List<String> surfaceUnits;

  String get label => '$project/${unit ?? kWholeProjectUnitName}';

  Map<String, Object?> toCoverageJson() => {
    'project': project,
    'unit': unit ?? kWholeProjectUnitName,
    'fullFiles': fullPaths,
    'surfaceUnits': surfaceUnits,
    'estimatedTokens': estimatedTokens,
  };
}

typedef _Candidates = ({
  List<PlanWorkPackage> wps,
  List<Map<String, Object?>> dropped,
  List<Map<String, Object?>> tooLarge,
});

typedef _GitAccess = ({GitClient git, String Function(String project) root, List<String> projects});

typedef _InputBuilder =
    String Function(String project, String diff, ContextSelection selection, String? unit, List<String> surfaceUnits);

/// The review scope of one touched project: its diff (projects without units), diff blocks, changed paths,
/// membership and touched units (projects with units).
typedef _Scope = ({
  String project,
  String diff,
  Map<String, String> blocks,
  Set<String> changed,
  UnitMembership? membership,
  List<String> units,
});

/// Max chars of the error text kept in the reason of a not computed contract diff.
const int _kContractDiffErrorChars = 200;

/// The `review` step (mode map_reduce): one mapper per touched project with
/// that project in full - or, for a project that declares review units, one
/// mapper per touched unit with that unit in full and the other units as
/// surface (single-package units through their barrel API) - citations
/// validated by the tool, a reducer that
/// sees mapper outputs + seams + final gates (no code) and builds the
/// decision coverage table, and the honest oracle: the tool verdict fails
/// on a red final gate, the failOn severities (blockers and majors need a
/// reachable trigger) and coverage gaps. Units declared with `review: false`
/// get no mapper and are listed as skipped; when every touched unit has
/// `review: false` no call runs and the skip is recorded. Every mapper input is estimated
/// first; a mapper above reviewBudgetTokens escalates instead of shrinking,
/// a mapper above reviewWarnTokens only warns. Every pass computes the
/// public contract diff per touched unit (barrel-exported symbols for
/// single-package units; contract-diff.json, review.md) and gives each mapper
/// the contract changes of the other touched units; a touched unit with a
/// non-empty contract diff gets one capped impact call per dependent unit
/// with usage sites, whose findings join the reduce input.
/// A red verdict raises a review_red
/// escalation offering `kReviewRedOptions`: fix records the pre-fix commit of
/// every project, runs the blocker/major follow-ups as fix WPs on routing role
/// fix with the implement fixAttempts (each sized against the implement output
/// budget first), re-runs the final gates, triages red final gates with the
/// triage step logic, resets every touched project to its pre-fix commit when
/// they are still red (and re-gates), and reviews again in re-review mode only
/// while every final gate is green - otherwise the last verdict stands (NOT
/// PASSED) and only accept or stop is offered. accept succeeds with the
/// findings listed as accepted, stop leaves the step red so the run ends
/// needs_changes. Writes review.json/review.md (with the per-unit coverage).
/// In review-only mode (the `gantry review` command) exactly one mapper and
/// reducer pass runs, without escalation, fix round or needs_changes flag.
class ReviewStep implements RunStep {
  /// Creates the step; [diffOf] overrides the sandbox diff,
  /// [changedFilesOf] the changed files of the final gate re-run (tests),
  /// [reviewOnly] runs one review pass only, [projectRootOf] reads the
  /// project snapshot from these roots instead of the sandbox and
  /// [baselineRootOf] gives the base-commit roots of the contract diff.
  ReviewStep(
    this.spec, {
    this.diffOf,
    this.changedFilesOf,
    this.reviewOnly = false,
    this.projectRootOf,
    this.baselineRootOf,
  });

  /// Blackboard key of the review record.
  static const String reviewKey = kReviewKey;

  /// Blackboard key set to true when a human answered stop on a red review.
  static const String needsChangesKey = kReviewNeedsChangesKey;

  /// Blackboard key of the findings a human accepted on a red review (list of strings).
  static const String acceptedFindingsKey = 'reviewAcceptedFindings';

  /// Blackboard key of the project to commit map recorded before the first review fix WP.
  static const String preFixCommitsKey = 'reviewPreFixCommits';

  /// Key of the per-mapper coverage list (project, unit, fullFiles, surfaceUnits, estimatedTokens) in the review record and review.json.
  static const String unitCoverageKey = 'unitCoverage';

  /// Key of the `project/unit` list of touched units skipped by `review: false` in the review record and review.json.
  static const String skippedUnitsKey = 'skippedUnits';

  /// Heading of the review.md section listing the touched units skipped by `review: false`.
  static const String skippedUnitsHeading = '## Skipped units';

  /// The reason recorded when every touched unit has `review: false`.
  static const String allSkippedReason = 'all touched units have review: false';

  /// The human decision recorded by a review-only pass.
  static const String reviewOnlyDecision = 'review-only';

  /// Run-folder file of the per-unit public contract diff of the last review pass.
  static const String contractDiffFile = 'contract-diff.json';

  /// Heading of the review.md section listing the mapper calls above reviewWarnTokens.
  static const String sizeWarningsHeading = '## Size warnings';

  /// Kind of the warning event of a mapper call above reviewWarnTokens.
  static const String inputSizeWarningKind = 'review_input_size';

  /// Diff cap per project.
  static const int diffCapChars = 60000;

  /// Diff cap of the whole project diff of a project with units (the per-unit cap applies after filtering).
  static const int unitProjectDiffCapChars = 4000000;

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

  /// Project to its base-commit root override (tests); default `WorkspaceSandbox.baselineRoot`.
  final Future<String> Function(String project)? baselineRootOf;

  /// The review_red options offered: the shared `kReviewRedOptions`, without
  /// fix when [canFix] is false.
  static List<EscalationOption> offeredOptions({required bool canFix}) => [
    for (final o in kReviewRedOptions)
      if (canFix || o.id != 'fix') o,
  ];

  /// Splits a unified diff at its `diff --git` headers into project-relative path to block (the b-path, the a-path when no b-path exists); text before the first header is dropped.
  static Map<String, String> splitDiffByFile(String diff) {
    final out = <String, String>{};
    final starts = RegExp(r'^diff --git ', multiLine: true).allMatches(diff).map((m) => m.start).toList();
    for (var i = 0; i < starts.length; i++) {
      final end = i + 1 < starts.length ? starts[i + 1] : diff.length;
      final block = diff.substring(starts[i], end);
      final nl = block.indexOf('\n');
      final header = nl < 0 ? block : block.substring(0, nl);
      final path = _diffHeaderPath(header);
      if (path.isEmpty) continue;
      out[path] = '${out[path] ?? ''}$block';
    }
    return out;
  }

  static String _diffHeaderPath(String header) {
    final rest = header.substring('diff --git '.length).trim();
    var idx = rest.lastIndexOf(' "b/');
    if (idx < 0) idx = rest.lastIndexOf(' b/');
    final a = idx >= 0 ? rest.substring(0, idx) : rest;
    final b = idx >= 0 ? rest.substring(idx + 1) : '';
    String strip(String s, String prefix) {
      var t = s.trim();
      if (t.length >= 2 && t.startsWith('"') && t.endsWith('"')) t = t.substring(1, t.length - 1);
      if (t.startsWith(prefix)) t = t.substring(prefix.length);
      return normalizeRelPath(t);
    }

    final bp = strip(b, 'b/');
    if (bp.isNotEmpty && bp != 'dev/null') return bp;
    return strip(a, 'a/');
  }

  /// The blocks of [blocks] whose path is in [paths], joined in diff order and capped at [maxChars].
  static String unitDiff(Map<String, String> blocks, Iterable<String> paths, {int maxChars = diffCapChars}) {
    final wanted = paths.map(normalizeRelPath).toSet();
    final sb = StringBuffer();
    for (final e in blocks.entries) {
      if (wanted.contains(e.key)) sb.write(e.value);
    }
    final d = sb.toString();
    return d.length > maxChars ? '${d.substring(0, maxChars)}\n[... diff truncated ...]' : d;
  }

  /// One review.md coverage line of a coverage entry: unit, files in full, surface-only units and estimated input tokens.
  static String coverageLine(Map<String, Object?> entry) {
    final full = [for (final f in _list(entry['fullFiles'])) '$f'];
    final surface = [for (final s in _list(entry['surfaceUnits'])) '$s'];
    final preview = full.isEmpty ? '' : ' (${full.take(3).join(', ')}${full.length > 3 ? ', …' : ''})';
    return '- ${entry['project']}/${entry['unit']}: ${full.length} files in full$preview; '
        'surface only: ${surface.isEmpty ? 'none' : surface.join(', ')}; '
        'estimated input ~${entry['estimatedTokens']} tokens';
  }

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
        ' - no fix round${pass.skippedNote}';
    return StepOutcome.succeeded(note: note, artifacts: {reviewKey: record});
  }

  /// Records a review that ran no call because every touched unit has `review: false`: review.md, review.json,
  /// the review record, an info event and a succeeded outcome naming the skipped units.
  StepOutcome _skipAll(StepContext ctx, List<String> skipped) {
    final list = skipped.join(', ');
    ctx.emit(RunEventType.info, {
      'message': 'review skipped: $allSkippedReason ($list)',
      'reviewSkipped': true,
      skippedUnitsKey: skipped,
    });
    final md = StringBuffer()
      ..writeln('# Review — ${ctx.folder.runId}')
      ..writeln()
      ..writeln('Review skipped: every touched unit has review: false.')
      ..writeln()
      ..writeln(skippedUnitsHeading);
    for (final u in skipped) {
      md.writeln('- $u (review: false)');
    }
    ctx.folder.writeText('review.md', md.toString());
    ctx.folder.writeJson('review.json', {
      'passed': true,
      'skipped': true,
      'reason': allSkippedReason,
      skippedUnitsKey: skipped,
      'findings': const <Object?>[],
      'mappers': const <Object?>[],
      'coverage': const <Object?>[],
      unitCoverageKey: const <Object?>[],
    });
    final record = <String, Object?>{
      'passed': true,
      'skipped': true,
      'reason': allSkippedReason,
      'file': 'review.md',
      skippedUnitsKey: skipped,
      'followUps': 0,
      'seamConflicts': 0,
      'findings': 0,
      'fixRounds': 0,
      'fixWps': 0,
      'coverage': {'decisions': 0, 'uncovered': 0, 'partial': 0},
      unitCoverageKey: const <Object?>[],
    };
    ctx.blackboard[reviewKey] = record;
    ctx.folder.writeArtifacts(ctx.blackboard);
    return StepOutcome.succeeded(
      note: 'review skipped: $allSkippedReason ($list)',
      artifacts: {reviewKey: record, if (!reviewOnly) needsChangesKey: false},
    );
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

  static int _estimate(String input, ContextSelection selection, double ratio) => estimateTextsTokens([
    const ReviewMapPart().systemInstructions,
    input,
    for (final a in selection.attachments) a.toMarkerText(),
    ...selection.contextSections,
  ], charsPerToken: ratio);

  /// [input] plus the contract changes of every other touched unit with a non-empty diff; unchanged when none.
  static String _withContractBlock(String input, List<UnitContractDiff> diffs, String project, String unit) {
    final others = [
      for (final d in diffs)
        if (!d.isEmpty && !(d.project == project && d.unit == unit)) d,
    ];
    if (others.isEmpty) return input;
    final block = contractDiffPromptBlock(others);
    if (block.trim().isEmpty) return input;
    return '$input\n\n$block';
  }

  /// Unit name to its project-prefixed files for every non-empty unit of [membership].
  static Map<String, List<String>> _unitFiles(String project, UnitMembership membership) => {
    for (final u in membership.unitNames)
      if (membership.filesOf(u).isNotEmpty) u: [for (final r in membership.filesOf(u)) '$project/$r'],
  };

  /// The barrel path `project/packages/pkg/lib/pkg.dart` when every path lies in one package folder, else null.
  static String? _barrelPathOf(String project, Iterable<String> paths) {
    final list = paths.toList();
    if (list.isEmpty) return null;
    final pkg = impactPackageOf(list);
    return pkg == null ? null : '$project/packages/$pkg/lib/$pkg.dart';
  }

  /// The key of a package pubspec in the map `impactDependents` reads: the package folder `project/packages/pkg`.
  static String pubspecFolderKey(String project, String pkg) => '$project/packages/$pkg';

  /// The package pubspecs of the package units of [project], read from disk under its root (missing files skipped),
  /// keyed by unit name, by project-prefixed path and by the package folder `impactDependents` looks up.
  static Map<String, String> _pubspecs(WpExecutor executor, String project, Map<String, List<String>> unitFiles) {
    final out = <String, String>{};
    final String root;
    try {
      root = executor.projectRootFor(project);
    } catch (_) {
      return out;
    }
    for (final e in unitFiles.entries) {
      final pkg = impactPackageOf(e.value);
      if (pkg == null) continue;
      final rel = 'packages/$pkg/pubspec.yaml';
      try {
        final file = File('$root/$rel');
        if (!file.existsSync()) continue;
        final content = file.readAsStringSync();
        out[e.key] = content;
        out['$project/$rel'] = content;
        out[pubspecFolderKey(project, pkg)] = content;
      } catch (_) {
        continue;
      }
    }
    return out;
  }

  /// The base-commit root of [project]: the override, else the prepared sandbox; null when unavailable.
  Future<String?> _baseRootOf(StepContext ctx, String project) async {
    try {
      final override = baselineRootOf;
      if (override != null) return await override(project);
      final sandbox = ctx.services.maybe<WorkspaceSandbox>();
      if (sandbox == null || !sandbox.isPrepared) return null;
      return await sandbox.baselineRoot(project);
    } on RunCancelled {
      rethrow;
    } catch (error) {
      ctx.emit(RunEventType.warning, {
        'message': 'review: contract diff of $project skipped - no base root: $error',
        'project': project,
      });
      return null;
    }
  }

  /// The public contract diff of every touched unit of [scopes] (base from the base-commit root, head from
  /// [snap]); single-package units count only barrel-exported declarations; a project without a base root or with
  /// unreadable base files gets not computed diffs with a reason, a failing diff a warning event and a not computed
  /// diff - never a failure.
  Future<List<UnitContractDiff>> _contractDiffs(StepContext ctx, WpSnapshot snap, List<_Scope> scopes) async {
    final out = <UnitContractDiff>[];
    for (final s in scopes) {
      ctx.cancel.throwIfCancelled();
      final p = s.project;
      final prefix = '$p/';
      final membership = s.membership;
      final groups = <String, Set<String>>{};
      if (membership == null) {
        groups[''] = {
          for (final f in snap.files)
            if (normalizeRelPath(f.path).startsWith(prefix)) normalizeRelPath(f.path),
          for (final k in splitDiffByFile(s.diff).keys) '$prefix$k',
        };
      } else {
        for (final u in s.units) {
          groups[u] = {for (final r in membership.filesOf(u)) normalizeRelPath('$prefix$r')};
        }
      }
      final root = await _baseRootOf(ctx, p);
      List<SourceFile>? baseFiles;
      if (root != null) {
        try {
          final all = {for (final g in groups.values) ...g}.toList()..sort();
          baseFiles = SnapshotReader(
            workspace: ctx.bundle.workspace,
            stacks: ctx.bundle.stacks,
            projectRoot: (_) => root,
          ).readFiles(all).files;
        } on RunCancelled {
          rethrow;
        } catch (error) {
          baseFiles = null;
          ctx.emit(RunEventType.warning, {
            'message': 'review: contract diff of $p skipped - base files unreadable: $error',
            'project': p,
          });
        }
      }
      for (final e in groups.entries) {
        final base = baseFiles;
        if (base == null) {
          out.add(
            UnitContractDiff.notComputed(
              project: p,
              unit: e.key,
              reason: root == null ? 'no base snapshot' : 'base files unreadable',
            ),
          );
          continue;
        }
        final wanted = e.value;
        try {
          out.add(
            computeUnitContractDiff(
              project: p,
              unit: e.key,
              baseFiles: [
                for (final f in base)
                  if (wanted.contains(normalizeRelPath(f.path))) f,
              ],
              headFiles: [
                for (final f in snap.files)
                  if (wanted.contains(normalizeRelPath(f.path))) f,
              ],
              barrelPath: membership == null ? null : _barrelPathOf(p, wanted),
            ),
          );
        } catch (e2) {
          final label = e.key.isEmpty ? p : '$p/${e.key}';
          ctx.emit(RunEventType.warning, {
            'message': 'review: contract diff of $label failed - not computed: $e2',
            'what': 'contract_diff_failed',
            'project': p,
            'unit': e.key,
            'error': '$e2',
          });
          var reason = 'error: $e2';
          if (reason.length > _kContractDiffErrorChars) reason = reason.substring(0, _kContractDiffErrorChars);
          out.add(UnitContractDiff.notComputed(project: p, unit: e.key, reason: reason));
        }
      }
    }
    return out;
  }

  /// Builds every mapper plan before any call: projects without units exactly as before, projects with units one
  /// plan per touched reviewable unit (other single-package units as barrel surface; touched `review: false` units
  /// are dropped and returned as `project/unit` in skipped); every input gets the contract changes of the other
  /// touched units; a unit overlap returns a failure note.
  Future<
    ({
      List<_MapperPlan> plans,
      String? failure,
      List<UnitContractDiff> diffs,
      List<_Scope> scopes,
      List<String> skipped,
    })
  >
  _planMappers(
    StepContext ctx,
    WpSnapshot snap,
    List<String> touched, {
    required int budget,
    required int reviewBudget,
    required double ratio,
    required _InputBuilder inputFor,
  }) async {
    final allProjects = [for (final p in ctx.bundle.workspace.projects) p.name];
    final scopes = <_Scope>[];
    final skipped = <String>[];
    for (final p in touched) {
      ctx.cancel.throwIfCancelled();
      final project = ctx.bundle.workspace.project(p);
      if (project == null || !project.hasUnits) {
        scopes.add((
          project: p,
          diff: await _diff(ctx, p),
          blocks: const <String, String>{},
          changed: const <String>{},
          membership: null,
          units: const <String>[],
        ));
        continue;
      }
      final blocks = splitDiffByFile(await _projectDiff(ctx, p));
      final changed = <String>{...blocks.keys, ...await _changedPaths(ctx, p)};
      final prefix = '$p/';
      final snapPaths = <String>{
        for (final f in snap.files)
          if (normalizeRelPath(f.path).startsWith(prefix)) normalizeRelPath(f.path).substring(prefix.length),
      };
      final membership = computeUnitMembership(project, {...snapPaths, ...changed});
      if (membership.hasOverlaps) {
        final lines = [for (final o in membership.overlaps) '${o.path} matches units ${o.first} and ${o.second}'];
        return (
          plans: const <_MapperPlan>[],
          failure: 'review unit overlap: ${lines.join('; ')} (project $p)',
          diffs: const <UnitContractDiff>[],
          scopes: const <_Scope>[],
          skipped: const <String>[],
        );
      }
      var units = [
        for (final u in membership.unitNames)
          if (changed.any((c) => membership.unitOf(c) == u)) u,
      ];
      if (units.isEmpty) {
        units = [
          for (final u in membership.unitNames)
            if (membership.filesOf(u).isNotEmpty) u,
        ];
        ctx.emit(RunEventType.warning, {
          'message': 'review: no changed file of $p could be assigned to a unit - every unit of $p is reviewed',
          'project': p,
        });
      }
      final noReview = {
        for (final unitSpec in project.units)
          if (!unitSpec.review) unitSpec.name,
      };
      if (noReview.isNotEmpty) {
        for (final u in units) {
          if (noReview.contains(u)) skipped.add('$p/$u');
        }
        units = [
          for (final u in units)
            if (!noReview.contains(u)) u,
        ];
      }
      if (units.isEmpty) continue;
      scopes.add((project: p, diff: '', blocks: blocks, changed: changed, membership: membership, units: units));
    }

    final diffs = await _contractDiffs(ctx, snap, scopes);

    final plans = <_MapperPlan>[];
    for (final s in scopes) {
      final p = s.project;
      final otherProjects = [
        for (final n in allProjects)
          if (n != p) n,
      ];
      final membership = s.membership;
      if (membership == null) {
        final selection = ContextSelector.forProject(snap.files, snap.map, p, budgetTokens: budget);
        final input = _withContractBlock(inputFor(p, s.diff, selection, null, const <String>[]), diffs, p, '');
        plans.add(
          _MapperPlan(
            project: p,
            selection: selection,
            input: input,
            estimatedTokens: _estimate(input, selection, ratio),
            fullPaths: selection.fullPaths,
            surfaceUnits: otherProjects,
          ),
        );
        continue;
      }
      final unitFiles = _unitFiles(p, membership);
      _warnBarrelFallbacks(ctx, snap, p, unitFiles, s.units);
      for (final u in s.units) {
        final full = unitFiles[u] ?? const <String>[];
        final others = renderOtherUnitsSurface(
          map: snap.map,
          files: snap.files,
          unitPaths: full,
          otherUnits: {
            for (final e in unitFiles.entries)
              if (e.key != u) e.key: e.value,
          },
        );
        final selection = ContextSelector.forUnit(
          snap.files,
          snap.map,
          full,
          unitName: u,
          budgetTokens: reviewBudget,
          charsPerToken: ratio,
          surface: others.barrelUnits.isEmpty ? null : others.text,
        );
        final unitSurface = [
          for (final o in membership.unitNames)
            if (o != u && membership.filesOf(o).isNotEmpty) o,
        ];
        final diff = unitDiff(s.blocks, [
          for (final c in s.changed)
            if (membership.unitOf(c) == u) c,
        ]);
        final input = _withContractBlock(inputFor(p, diff, selection, u, unitSurface), diffs, p, u);
        plans.add(
          _MapperPlan(
            project: p,
            unit: u,
            selection: selection,
            input: input,
            estimatedTokens: _estimate(input, selection, ratio),
            fullPaths: selection.fullPaths,
            surfaceUnits: [...unitSurface, ...otherProjects],
          ),
        );
      }
    }
    return (plans: plans, failure: null, diffs: diffs, scopes: scopes, skipped: skipped);
  }

  /// One warning event per unit of [project] that some touched unit sees as surface and whose barrel fell back to
  /// the full surface.
  static void _warnBarrelFallbacks(
    StepContext ctx,
    WpSnapshot snap,
    String project,
    Map<String, List<String>> unitFiles,
    List<String> touchedUnits,
  ) {
    for (final e in unitFiles.entries) {
      if (!touchedUnits.any((u) => u != e.key)) continue;
      final r = resolveUnitBarrel(unit: e.key, unitPaths: e.value, files: snap.files);
      if (r.kind != BarrelResolutionKind.fallback) continue;
      ctx.emit(RunEventType.warning, {
        'message': 'review: barrel of $project/${e.key} could not be resolved - full surface used: ${r.warning ?? ''}',
        'reason': 'barrel_surface_fallback',
        'project': project,
        'unit': e.key,
        'detail': r.warning ?? '',
      });
    }
  }

  /// Runs one capped impact call per dependent unit with usage sites of every touched unit whose contract diff is
  /// non-empty; validated outputs join [maps], attached paths [attachedAll]; returns the failed outcome of a failed call.
  Future<StepOutcome?> _impactCalls(
    StepContext ctx,
    WpExecutor executor,
    WpSnapshot snap,
    List<_Scope> scopes,
    List<UnitContractDiff> diffs,
    List<ReviewMapOutput> maps,
    Map<String, int> attachedAll, {
    required int round,
    required ReReviewContext? reReview,
    required double ratio,
  }) async {
    final calls = <ImpactCandidate>[];
    final dropped = <ImpactCandidate>[];
    for (final s in scopes) {
      final membership = s.membership;
      if (membership == null) continue;
      final changed = [
        for (final d in diffs)
          if (d.project == s.project && !d.isEmpty && s.units.contains(d.unit)) d,
      ];
      if (changed.isEmpty) continue;
      final unitFiles = _unitFiles(s.project, membership);
      final plan = planImpactCalls(
        diffs: changed,
        unitFiles: unitFiles,
        files: snap.files,
        pubspecs: _pubspecs(executor, s.project, unitFiles),
        packageToProject: snap.packages,
      );
      calls.addAll(plan.calls);
      dropped.addAll(plan.dropped);
    }
    if (calls.length > kImpactMaxCalls) {
      dropped.insertAll(0, calls.sublist(kImpactMaxCalls));
      calls.removeRange(kImpactMaxCalls, calls.length);
    }
    if (dropped.isNotEmpty) {
      ctx.emit(RunEventType.warning, {
        'message': 'review: ${dropped.length} impact call(s) over the cap of $kImpactMaxCalls not run: '
            '${dropped.map((c) => c.label).join(', ')}',
        'reason': 'impact_cap',
        'cap': kImpactMaxCalls,
        'skipped': [for (final c in dropped) c.label],
      });
    }
    final byPath = {for (final f in snap.files) normalizeRelPath(f.path): f};
    for (final c in calls) {
      ctx.cancel.throwIfCancelled();
      final sources = [
        for (final path in c.usage.paths)
          if (byPath[normalizeRelPath(path)] != null) byPath[normalizeRelPath(path)]!,
      ];
      final attachments = [
        for (final f in sources) FileAttachment(path: f.path, content: f.content, readOnly: true),
      ];
      final input = _impactInput(ctx.bundle.run.intent, c, ctx.decisions);
      final estimated = estimateTextsTokens([
        const ReviewImpactPart().systemInstructions,
        input,
        for (final a in attachments) a.toMarkerText(),
      ], charsPerToken: ratio);
      ReviewMapOutput out;
      try {
        final result = await ctx.stageRunner('review').execute(
          stage: kReviewImpactStage,
          part: const ReviewImpactPart(),
          input: input,
          files: attachments,
          tags: {
            'project': c.project,
            'unit': c.dependentUnit,
            'impact': '${c.changedUnit}->${c.dependentUnit}',
            'reviewRound': round,
            if (reReview != null) 'reReview': true,
            if (reviewOnly) kNoEscalateTag: true,
          },
        );
        out = ReviewMapOutput.parse(result.json, project: c.project, unit: c.dependentUnit);
      } on RunCancelled {
        rethrow;
      } catch (error) {
        if (ctx.cancel.isCancelled) rethrow;
        return StepOutcome.failed('review impact call for ${c.project}/${c.label} failed: $error');
      }
      final counts = CitationValidator.lineCounts(sources);
      attachedAll.addAll(counts);
      final checked = CitationValidator.validate<ReviewFinding>(out.findings, counts, (f) => f.citation);
      final contributions = ReviewDecisionContribution.validate(out.contributions, counts);
      CitationValidator.record(ctx, source: 'review_impact', rejected: [
        for (final r in checked.rejected)
          {
            'text': r.item.text,
            'citation': r.citation,
            'reason': r.reason,
            'project': c.project,
            'unit': c.dependentUnit,
            'severity': r.item.severity,
          },
        for (final r in contributions.rejected) {...r, 'project': c.project},
      ]);
      maps.add(
        out
            .withFindings(applyTriggerRule(checked.kept), rejectedCount: checked.rejected.length)
            .withContributions(contributions.kept),
      );
      ctx.emit(RunEventType.info, {
        'message': 'review: impact call ${c.project}/${c.label} - ${checked.kept.length} finding(s) kept',
        'reason': 'review_impact',
        'unit': c.changedUnit,
        'dependent': c.dependentUnit,
        'symbols': impactChangedSymbols(c.diff).length,
        'usageSites': c.usage.sites.length,
        'estimatedTokens': estimated,
      });
    }
    return null;
  }

  /// The impact call input: the one question, intent, decisions, the API diff of the changed unit and the usage
  /// sites in the dependent unit.
  static String _impactInput(String intent, ImpactCandidate c, List<RunDecision> decisions) {
    final sb = StringBuffer()
      ..writeln(
        '### REVIEW IMPACT — project ${c.project}: unit ${c.changedUnit} changed its exported API; '
        'dependent unit ${c.dependentUnit} ###',
      )
      ..writeln(kReviewImpactQuestion)
      ..writeln('Only the files of unit ${c.dependentUnit} with usage sites are attached in full; cite them as path:line.')
      ..writeln('### END ###')
      ..writeln()
      ..writeln('### RUN INTENT ###')
      ..writeln(intent.trim().isEmpty ? '(none)' : intent.trim())
      ..writeln('### END RUN INTENT ###');
    writeDecisionBlock(sb, decisions);
    sb
      ..writeln()
      ..write(renderContractDiffSection([c.diff]))
      ..writeln()
      ..writeln('### USAGE SITES OF THE CHANGED SYMBOLS IN UNIT ${c.dependentUnit} ###');
    for (final site in c.usage.sites) {
      sb.writeln(site.toPromptLine());
    }
    if (c.usage.droppedSites > 0) sb.writeln('- ... ${c.usage.droppedSites} more usage site(s) not shown');
    sb.writeln('### END USAGE SITES ###');
    return sb.toString();
  }

  /// Escalates the touched units above the review budget (never shrinking them) and returns the failed outcome.
  Future<StepOutcome> _overBudget(StepContext ctx, List<_MapperPlan> over, int budget) async {
    final note = 'review unit over budget: ${[for (final o in over) '${o.label} ~${o.estimatedTokens} > $budget'].join('; ')}';
    ctx.emit(RunEventType.warning, {
      'message': 'review: $note',
      'budget': budget,
      'units': [
        for (final o in over) {'unit': o.label, 'estimatedTokens': o.estimatedTokens},
      ],
    });
    if (!reviewOnly) {
      final first = over.first;
      final context = StringBuffer()
        ..writeln('Touched units over the review budget of $budget estimated input tokens:');
      for (final o in over) {
        context.writeln('- ${o.label}: ~${o.estimatedTokens} tokens (${o.fullPaths.length} file(s) in full)');
      }
      context
        ..writeln()
        ..writeln(
          'The review never shrinks a unit: every file of a touched unit is attached in full. Split the unit in '
          'workspace.yaml (the units of the project) or raise reviewBudgetTokens in the run file (review step) or '
          'in machine.yaml (limits), then resume the run.',
        );
      await ctx.escalate(
        Escalation(
          escalationClass: EscalationClass.other,
          question:
              'Review unit ${first.label} needs ~${first.estimatedTokens} estimated input tokens, more than the review '
              'budget of $budget tokens${over.length > 1 ? ' (${over.length} units over budget)' : ''}. Split the unit '
              'in workspace.yaml or raise reviewBudgetTokens in the run file or machine.yaml.',
          context: context.toString(),
          options: const [
            EscalationOption(
              id: 'stop',
              label: 'Stop',
              consequence: 'the review step fails; split the unit or raise the budget, then resume',
            ),
          ],
          recommendation: 'stop',
          signature: 'review_budget:${[for (final o in over) '${o.label}:${o.estimatedTokens}'].join(',')}:$budget',
        ),
      );
    }
    return StepOutcome.failed(note);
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
    final limits = ctx.bundle.machine.limits;
    final ratio = limits.charsPerToken;
    final reviewBudget = resolveReviewBudgetTokens(
      runValue: spec.reviewBudgetTokens,
      machineValue: limits.reviewBudgetTokens,
    );
    final warnLimit = resolveReviewWarnTokens(machineValue: limits.reviewWarnTokens);

    String inputFor(String p, String diff, ContextSelection selection, String? unit, List<String> surfaceUnits) =>
        ReviewMapPart.buildInput(
          intent: ctx.bundle.run.intent,
          project: p,
          planOverview: overview,
          diff: diff,
          gateLines: _gateLines(finalGates, project: p),
          contextExplanation: selection.explanation,
          dossierSummary: dossier,
          decisions: decisions,
          coverDecisions: coverDecisions,
          reReview: reReview,
          unit: unit,
          unitsInFull: unit == null ? const <String>[] : [unit],
          surfaceUnits: surfaceUnits,
        );

    final planned = await _planMappers(
      ctx,
      snap,
      touched,
      budget: budget,
      reviewBudget: reviewBudget,
      ratio: ratio,
      inputFor: inputFor,
    );
    final planFailure = planned.failure;
    if (planFailure != null) {
      ctx.emit(RunEventType.warning, {'message': 'review: $planFailure'});
      return (pass: null, failure: StepOutcome.failed(planFailure));
    }
    final skippedUnits = planned.skipped;
    if (planned.scopes.isEmpty && skippedUnits.isNotEmpty) {
      // Every touched unit has review: false - the skip outcome ends the step without any call.
      return (pass: null, failure: _skipAll(ctx, skippedUnits));
    }
    if (skippedUnits.isNotEmpty) {
      ctx.emit(RunEventType.info, {
        'message': 'review: units with review: false skipped: ${skippedUnits.join(', ')}',
        'reviewSkippedUnits': skippedUnits,
      });
    }
    final plans = planned.plans;
    final contractDiffs = planned.diffs;
    ctx.folder.writeJson(contractDiffFile, contractDiffJson(contractDiffs));

    final sizeWarnings = <String>[];
    for (final m in plans) {
      if (m.estimatedTokens <= warnLimit) continue;
      sizeWarnings.add('${m.label}: ~${m.estimatedTokens} estimated input tokens > reviewWarnTokens $warnLimit');
      ctx.emit(RunEventType.warning, {
        'message':
            'review: mapper ${m.label} input ~${m.estimatedTokens} estimated tokens exceeds reviewWarnTokens $warnLimit',
        'kind': inputSizeWarningKind,
        'mapper': m.label,
        'estimatedTokens': m.estimatedTokens,
        'reviewWarnTokens': warnLimit,
      });
    }

    final over = [
      for (final m in plans)
        if (m.estimatedTokens > reviewBudget) m,
    ];
    if (over.isNotEmpty) return (pass: null, failure: await _overBudget(ctx, over, reviewBudget));

    final maps = <ReviewMapOutput>[];
    for (final mapper in plans) {
      ctx.cancel.throwIfCancelled();
      final p = mapper.project;
      final unit = mapper.unit;
      final selection = mapper.selection;
      ReviewMapOutput out;
      try {
        final result = await ctx.stageRunner('review').execute(
          stage: 'review_map',
          part: const ReviewMapPart(),
          input: mapper.input,
          files: selection.attachments,
          contextSections: selection.contextSections,
          tags: {
            'project': p,
            'unit': ?unit,
            'reviewRound': round,
            if (reReview != null) 'reReview': true,
            if (reviewOnly) kNoEscalateTag: true,
          },
        );
        out = ReviewMapOutput.parse(result.json, project: p, unit: unit ?? '');
      } on RunCancelled {
        rethrow;
      } catch (error) {
        if (ctx.cancel.isCancelled) rethrow;
        return (
          pass: null,
          failure: StepOutcome.failed('review mapper for ${unit == null ? p : mapper.label} failed: $error'),
        );
      }
      final counts = CitationValidator.lineCounts(selection.fullFiles);
      attachedAll.addAll(counts);
      final checked = CitationValidator.validate<ReviewFinding>(out.findings, counts, (f) => f.citation);
      final contributions = ReviewDecisionContribution.validate(out.contributions, counts);
      CitationValidator.record(ctx, source: 'review', rejected: [
        for (final r in checked.rejected)
          {
            'text': r.item.text,
            'citation': r.citation,
            'reason': r.reason,
            'project': p,
            'unit': ?unit,
            'severity': r.item.severity,
          },
        for (final r in contributions.rejected) {...r, 'project': p},
      ]);
      maps.add(
        out
            .withFindings(applyTriggerRule(checked.kept), rejectedCount: checked.rejected.length)
            .withContributions(contributions.kept),
      );
    }

    final impactFailure = await _impactCalls(
      ctx,
      executor,
      snap,
      planned.scopes,
      contractDiffs,
      maps,
      attachedAll,
      round: round,
      reReview: reReview,
      ratio: ratio,
    );
    if (impactFailure != null) return (pass: null, failure: impactFailure);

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
        unitCoverage: [for (final m in plans) m.toCoverageJson()],
        contractDiffs: contractDiffs,
        sizeWarnings: sizeWarnings,
        skippedUnits: skippedUnits,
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
        '${stopped ? ' - stopped by a human (needs changes)' : ''}'
        '${pass.skippedNote}';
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
      unitCoverageKey: pass.unitCoverage,
      skippedUnitsKey: pass.skippedUnits,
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
      unitCoverageKey: pass.unitCoverage,
      skippedUnitsKey: pass.skippedUnits,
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

  /// The whole diff of a project with units (uncapped override, large sandbox cap); '' when unavailable.
  Future<String> _projectDiff(StepContext ctx, String project) async {
    try {
      final override = diffOf;
      if (override != null) return await override(project);
      final sandbox = ctx.services.maybe<WorkspaceSandbox>();
      if (sandbox == null || !sandbox.isPrepared) return '';
      return await sandbox.diff(project, maxChars: unitProjectDiffCapChars);
    } on RunCancelled {
      rethrow;
    } catch (error) {
      ctx.emit(RunEventType.warning, {'message': 'review: diff of $project failed: $error', 'project': project});
      return '';
    }
  }

  /// Project-relative changed files of [project] from the sandbox (empty without a prepared sandbox).
  Future<List<String>> _changedPaths(StepContext ctx, String project) async {
    final sandbox = ctx.services.maybe<WorkspaceSandbox>();
    if (sandbox == null || !sandbox.isPrepared) return const <String>[];
    try {
      return [for (final c in await sandbox.changedFiles(project)) normalizeRelPath(c.path)];
    } on RunCancelled {
      rethrow;
    } catch (_) {
      return const <String>[];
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

  static String _mapLabel(ReviewMapOutput m) => m.unit.isEmpty ? m.project : '${m.project}/${m.unit}';

  static final String _contractDiffHeading =
      kContractDiffSectionHeading.trimLeft().startsWith('#') ? kContractDiffSectionHeading : '## $kContractDiffSectionHeading';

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
      ..writeln('- Mappers: ${maps.map(_mapLabel).join(', ')}')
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
        ..writeln(m.unit.isEmpty ? '### ${m.project}' : '### ${m.project} / unit ${m.unit}')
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
    if (pass.unitCoverage.isNotEmpty) {
      sb
        ..writeln()
        ..writeln('## Coverage');
      for (final e in pass.unitCoverage) {
        sb.writeln(coverageLine(e));
      }
    }
    if (pass.skippedUnits.isNotEmpty) {
      sb
        ..writeln()
        ..writeln(skippedUnitsHeading);
      for (final u in pass.skippedUnits) {
        sb.writeln('- $u (review: false)');
      }
    }
    final diffs = pass.contractDiffs;
    if (diffs.every((d) => d.isEmpty)) {
      sb
        ..writeln()
        ..writeln(_contractDiffHeading)
        ..writeln()
        ..writeln('no public surface changes');
      for (final d in diffs) {
        if (!d.computed) sb.writeln('- ${d.label}: ${notComputedLine(d)}');
      }
    } else {
      final section = renderContractDiffSection(diffs);
      sb
        ..writeln()
        ..write(section.endsWith('\n') ? section : '$section\n');
    }
    if (pass.sizeWarnings.isNotEmpty) {
      sb
        ..writeln()
        ..writeln(sizeWarningsHeading);
      for (final w in pass.sizeWarnings) {
        sb.writeln('- $w');
      }
    }
    return sb.toString();
  }
}
