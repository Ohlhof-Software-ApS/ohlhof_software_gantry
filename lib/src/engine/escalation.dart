import 'dart:convert';
import 'dart:io';

import '../events/run_folder.dart';
import 'cancel_token.dart';

/// The escalation classes (decisions Gantry is not entitled to make).
abstract final class EscalationClass {
  /// An API/DTO/seam contract would change.
  static const String contractChange = 'contract_change';

  /// Shared code vs. a split per project.
  static const String sharedVsSplit = 'shared_vs_split';

  /// External behaviour nobody can measure from here.
  static const String unmeasuredExternalBehaviour = 'unmeasured_external_behaviour';

  /// A security rule is involved.
  static const String securityRule = 'security_rule';

  /// The environment (toolchain, SDK, network) failed.
  static const String envFailure = 'env_failure';

  /// A manifest (pubspec.yaml, package.json) would change.
  static const String manifestChange = 'manifest_change';

  /// CI configuration would change.
  static const String ciConfigChange = 'ci_config_change';

  /// Captured outputs need approval.
  static const String captureApproval = 'capture_approval';

  /// The cost fuse tripped.
  static const String costFuse = 'cost_fuse';

  /// An all-or-nothing merge hit a conflict.
  static const String mergeConflict = 'merge_conflict';

  /// An AI call failed for good (retry, reroute, reroute_wp, rescue for exhausted implement calls, or abort).
  static const String callFailure = 'call_failure';

  /// A review left open findings it fails on (fix, accept or stop).
  static const String reviewRed = 'review_red';

  /// Anything else.
  static const String other = 'other';
}

/// Every escalation class.
const List<String> kEscalationClasses = [
  EscalationClass.contractChange,
  EscalationClass.sharedVsSplit,
  EscalationClass.unmeasuredExternalBehaviour,
  EscalationClass.securityRule,
  EscalationClass.envFailure,
  EscalationClass.manifestChange,
  EscalationClass.ciConfigChange,
  EscalationClass.captureApproval,
  EscalationClass.costFuse,
  EscalationClass.mergeConflict,
  EscalationClass.callFailure,
  EscalationClass.reviewRed,
  EscalationClass.other,
];

/// One answer option of an escalation.
class EscalationOption {
  /// Creates an option.
  const EscalationOption({required this.id, required this.label, this.consequence = ''});

  /// Short machine id (`continue`, `stop`, ...).
  final String id;

  /// Human label.
  final String label;

  /// What happens when this option is chosen.
  final String consequence;

  /// Parses an option.
  factory EscalationOption.fromJson(Map<String, dynamic> json) => EscalationOption(
    id: '${json['id'] ?? ''}',
    label: '${json['label'] ?? ''}',
    consequence: '${json['consequence'] ?? ''}',
  );

  /// JSON representation.
  Map<String, Object?> toJson() => {'id': id, 'label': label, 'consequence': consequence};
}

/// The run-wide options of a call_failure escalation (retry, reroute, abort); reroute expects the new route as
/// `--text 'providerId:model'`. The escalation itself offers [kCallFailureEscalationOptions].
const List<EscalationOption> kCallFailureOptions = [
  EscalationOption(id: 'retry', label: 'Retry', consequence: 'the same call runs again on the same route'),
  EscalationOption(
    id: 'reroute',
    label: 'Reroute',
    consequence:
        "the role switches to the route given with --text 'providerId:model' for the rest of the run (also after resume); the call runs again",
  ),
  EscalationOption(
    id: 'abort',
    label: 'Abort',
    consequence: 'the step fails; remaining steps are skipped (a report step still runs)',
  ),
];

/// The WP-scoped reroute option of a call_failure escalation: only the current work package (or, outside one, the
/// repeated call) runs on the route given with `--text 'providerId:model'`.
const EscalationOption kCallFailureRerouteWpOption = EscalationOption(
  id: 'reroute_wp',
  label: 'Reroute this WP',
  consequence:
      "only the current work package (all its further attempts) runs on the route given with --text 'providerId:model'; "
      'outside a work package only the repeated call; later work packages keep the role route',
);

/// The rescue option of a call_failure escalation of an implement WP call that exhausted its output: a bounded
/// diagnosis decides the approach and the WP runs as a scaffold part and a remainder part.
const EscalationOption kCallFailureRescueOption = EscalationOption(
  id: 'rescue',
  label: 'Rescue this WP',
  consequence:
      'a bounded diagnosis reads the failed reasoning tail, records the decided approach as a constraint decision and '
      'runs the WP as a scaffold part and a remainder part with the normal gates; REPORT flags the WP',
);

/// The options a call_failure escalation offers: retry, reroute (run-wide), reroute_wp (this WP only) and abort.
const List<EscalationOption> kCallFailureEscalationOptions = [
  EscalationOption(id: 'retry', label: 'Retry', consequence: 'the same call runs again on the same route'),
  EscalationOption(
    id: 'reroute',
    label: 'Reroute',
    consequence:
        "the role switches to the route given with --text 'providerId:model' for the rest of the run (also after resume); the call runs again",
  ),
  kCallFailureRerouteWpOption,
  EscalationOption(
    id: 'abort',
    label: 'Abort',
    consequence: 'the step fails; remaining steps are skipped (a report step still runs)',
  ),
];

/// The options of a call_failure escalation that may be rescued: retry, reroute, reroute_wp, rescue and abort.
const List<EscalationOption> kCallFailureRescueEscalationOptions = [
  EscalationOption(id: 'retry', label: 'Retry', consequence: 'the same call runs again on the same route'),
  EscalationOption(
    id: 'reroute',
    label: 'Reroute',
    consequence:
        "the role switches to the route given with --text 'providerId:model' for the rest of the run (also after resume); the call runs again",
  ),
  kCallFailureRerouteWpOption,
  kCallFailureRescueOption,
  EscalationOption(
    id: 'abort',
    label: 'Abort',
    consequence: 'the step fails; remaining steps are skipped (a report step still runs)',
  ),
];

/// The options of a review_red escalation and the single source of their
/// texts: fix runs the follow-ups as fix work packages, re-runs the final
/// gates and reviews again; accept lets the review step succeed with the open
/// findings listed as accepted; stop leaves the step red so the run ends
/// needs_changes when the final gates are green.
const List<EscalationOption> kReviewRedOptions = [
  EscalationOption(
    id: 'fix',
    label: 'Fix',
    consequence: 'the follow-ups run as fix WPs, the final gates re-run and the review runs again',
  ),
  EscalationOption(
    id: 'accept',
    label: 'Accept',
    consequence: 'the review step succeeds; the open findings are listed as accepted',
  ),
  EscalationOption(
    id: 'stop',
    label: 'Stop',
    consequence: 'the review stays red; with green final gates the run ends needs_changes',
  ),
];

/// A decision handed to a human.
class Escalation {
  /// Creates an escalation; an empty [id] is assigned by the store.
  const Escalation({
    this.id = '',
    required this.escalationClass,
    required this.question,
    this.context = '',
    this.options = const [],
    this.recommendation = '',
    this.signature = '',
    this.step,
    this.createdAt,
  });

  /// `runId.eN`.
  final String id;

  /// One of [kEscalationClasses].
  final String escalationClass;

  /// The question.
  final String question;

  /// Markdown context.
  final String context;

  /// Answer options.
  final List<EscalationOption> options;

  /// The recommended option id or text.
  final String recommendation;

  /// Stable identity of the question; a known signature reuses its answer.
  final String signature;

  /// The step that escalated.
  final String? step;

  /// When the escalation was written.
  final DateTime? createdAt;

  /// A copy with the given fields replaced.
  Escalation copyWith({String? id, String? step, DateTime? createdAt}) => Escalation(
    id: id ?? this.id,
    escalationClass: escalationClass,
    question: question,
    context: context,
    options: options,
    recommendation: recommendation,
    signature: signature,
    step: step ?? this.step,
    createdAt: createdAt ?? this.createdAt,
  );

  /// Parses an escalation file.
  factory Escalation.fromJson(Map<String, dynamic> json) {
    final rawOptions = json['options'];
    return Escalation(
      id: '${json['id'] ?? ''}',
      escalationClass: '${json['escalationClass'] ?? EscalationClass.other}',
      question: '${json['question'] ?? ''}',
      context: '${json['context'] ?? ''}',
      options: [
        if (rawOptions is List)
          for (final o in rawOptions)
            if (o is Map) EscalationOption.fromJson(Map<String, dynamic>.from(o)),
      ],
      recommendation: '${json['recommendation'] ?? ''}',
      signature: '${json['signature'] ?? ''}',
      step: json['step'] == null ? null : '${json['step']}',
      createdAt: DateTime.tryParse('${json['createdAt'] ?? ''}')?.toUtc(),
    );
  }

  /// JSON representation.
  Map<String, Object?> toJson() => {
    'id': id,
    'escalationClass': escalationClass,
    'question': question,
    'context': context,
    'options': [for (final o in options) o.toJson()],
    'recommendation': recommendation,
    'signature': signature,
    'step': step,
    'createdAt': createdAt?.toUtc().toIso8601String(),
  };

  /// Human/AI-readable markdown including how to answer.
  String toMarkdown() {
    final sb = StringBuffer()
      ..writeln('# Escalation $id ($escalationClass)')
      ..writeln()
      ..writeln('Question: $question')
      ..writeln();
    if (step != null) sb.writeln('Step: $step');
    if (context.trim().isNotEmpty) {
      sb
        ..writeln()
        ..writeln('## Context')
        ..writeln(context.trim());
    }
    sb
      ..writeln()
      ..writeln('## Options');
    if (options.isEmpty) {
      sb.writeln('(free text answer)');
    }
    for (final o in options) {
      sb.writeln('- `${o.id}` - ${o.label}${o.consequence.isEmpty ? '' : ': ${o.consequence}'}');
    }
    sb
      ..writeln()
      ..writeln('Recommendation: ${recommendation.isEmpty ? '(none)' : recommendation}')
      ..writeln()
      ..writeln('## How to answer')
      ..writeln('`gantry answer $id --option <optionId> [--text "..."]`, or write `answers/$id.json` in the run folder:')
      ..writeln('`{"escalationId": "$id", "optionId": "<optionId>", "text": "...", "at": "<ISO time>"}`');
    return sb.toString();
  }
}

/// A human's answer to an escalation.
class EscalationAnswer {
  /// Creates an answer.
  const EscalationAnswer({required this.escalationId, this.optionId, this.text = '', required this.at});

  /// The answered escalation.
  final String escalationId;

  /// The chosen option id (null for free text).
  final String? optionId;

  /// Free text.
  final String text;

  /// When it was answered.
  final DateTime at;

  /// Parses an answer file.
  factory EscalationAnswer.fromJson(Map<String, dynamic> json) {
    final option = json['optionId'];
    return EscalationAnswer(
      escalationId: '${json['escalationId'] ?? ''}',
      optionId: option == null || '$option'.trim().isEmpty ? null : '$option'.trim(),
      text: '${json['text'] ?? ''}',
      at: DateTime.tryParse('${json['at'] ?? ''}')?.toUtc() ?? DateTime.now().toUtc(),
    );
  }

  /// JSON representation.
  Map<String, Object?> toJson() => {
    'escalationId': escalationId,
    'optionId': optionId,
    'text': text,
    'at': at.toUtc().toIso8601String(),
  };
}

/// Escalations and answers of one run folder. Answers arrive as files
/// (`answers/ID.json`), so any process can answer; there are no timeout
/// auto-decisions.
class EscalationStore {
  /// Creates a store for [folder].
  EscalationStore(this.folder, {this.pollInterval = const Duration(seconds: 2)});

  /// The run folder.
  final RunFolder folder;

  /// How often [waitForAnswer] looks for the answer file.
  final Duration pollInterval;

  static const String _bySignatureFile = 'answers_by_signature.json';

  /// The run id part of [escalationId], or null when malformed.
  static String? runIdOf(String escalationId) {
    final idx = escalationId.lastIndexOf('.e');
    if (idx <= 0) return null;
    if (int.tryParse(escalationId.substring(idx + 2)) == null) return null;
    return escalationId.substring(0, idx);
  }

  /// The run folder path an escalation id belongs to, or null.
  static String? locate(String home, String escalationId) {
    final runId = runIdOf(escalationId.trim());
    if (runId == null) return null;
    final path = '${RunFolder.runsDirOf(home)}/$runId';
    return Directory(path).existsSync() ? path : null;
  }

  /// The id the next escalation gets.
  String nextId() => '${folder.runId}.e${list().length + 1}';

  /// Writes [escalation] (assigning an id when empty) and returns the stored copy.
  Escalation write(Escalation escalation, {String? step}) {
    final id = escalation.id.trim().isEmpty ? nextId() : escalation.id.trim();
    final stored = escalation.copyWith(
      id: id,
      step: step ?? escalation.step,
      createdAt: escalation.createdAt ?? DateTime.now().toUtc(),
    );
    folder.writeText('escalations/$id.md', stored.toMarkdown());
    folder.writeJson('escalations/$id.json', stored.toJson());
    return stored;
  }

  /// All escalations of the run, oldest first.
  List<Escalation> list() {
    final dir = Directory(folder.escalationsDir);
    if (!dir.existsSync()) return const <Escalation>[];
    final prefix = '${folder.runId}.e';
    final found = <(int, Escalation)>[];
    for (final entity in dir.listSync()) {
      if (entity is! File) continue;
      final name = entity.uri.pathSegments.last;
      if (!name.startsWith(prefix) || !name.endsWith('.json')) continue;
      final n = int.tryParse(name.substring(prefix.length, name.length - '.json'.length));
      if (n == null) continue;
      try {
        final decoded = jsonDecode(entity.readAsStringSync());
        if (decoded is Map) found.add((n, Escalation.fromJson(Map<String, dynamic>.from(decoded))));
      } catch (_) {
        // Unreadable escalation file — skipped.
      }
    }
    found.sort((a, b) => a.$1.compareTo(b.$1));
    return [for (final f in found) f.$2];
  }

  /// The escalation with [escalationId], or null.
  Escalation? read(String escalationId) {
    final raw = folder.readJson('escalations/$escalationId.json');
    return raw is Map ? Escalation.fromJson(Map<String, dynamic>.from(raw)) : null;
  }

  /// Writes `answers/ID.json`.
  void writeAnswer(EscalationAnswer answer) => folder.writeJson('answers/${answer.escalationId}.json', answer.toJson());

  /// The answer to [escalationId], or null.
  EscalationAnswer? readAnswer(String escalationId) {
    final raw = folder.readJson('answers/$escalationId.json');
    return raw is Map ? EscalationAnswer.fromJson(Map<String, dynamic>.from(raw)) : null;
  }

  Map<String, Object?> _signatureMap() {
    final raw = folder.readJson(_bySignatureFile);
    return raw is Map ? raw.map((k, v) => MapEntry('$k', v)) : <String, Object?>{};
  }

  /// The stored answer for [signature], or null.
  EscalationAnswer? answerForSignature(String signature) {
    final raw = _signatureMap()[signature];
    return raw is Map ? EscalationAnswer.fromJson(Map<String, dynamic>.from(raw)) : null;
  }

  /// Stores [answer] under [signature] so the question is not asked again.
  void rememberSignature(String signature, EscalationAnswer answer) {
    final map = _signatureMap();
    map[signature] = answer.toJson();
    folder.writeJson(_bySignatureFile, map);
  }

  /// Polls for the answer every [pollInterval]; null when [cancel] fires first.
  Future<EscalationAnswer?> waitForAnswer(String escalationId, {CancelToken? cancel}) async {
    while (true) {
      final answer = readAnswer(escalationId);
      if (answer != null) return answer;
      if (cancel != null && cancel.isCancelled) return null;
      await Future.any<void>([
        Future<void>.delayed(pollInterval),
        if (cancel != null) cancel.whenCancelled,
      ]);
    }
  }
}
