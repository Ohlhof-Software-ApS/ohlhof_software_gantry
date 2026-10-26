import '../engine/escalation.dart';
import '../engine/run_state.dart';
import '../server/run_queue.dart';
import 'room_actions.dart';
import 'room_models.dart';
import 'room_store.dart';

/// One waiting escalation with the run it belongs to.
class InboxItem {
  /// Creates an item.
  const InboxItem({required this.runId, this.workspace = '', this.run = '', required this.escalation});

  /// The run id.
  final String runId;

  /// Workspace of the run ('' when unknown).
  final String workspace;

  /// Run name ('' when unknown).
  final String run;

  /// The parsed escalation.
  final Escalation escalation;

  /// JSON representation: run fields plus the escalation.
  Map<String, Object?> toJson() => {
    'runId': runId,
    'workspace': workspace,
    'run': run,
    ...escalation.toJson(),
  };
}

/// Drafts an answer to an inbox item (wired to the lead voice later).
typedef EscalationDrafter = Future<String> Function(InboxItem item);

/// A structured lead draft of an escalation answer: the exact answer text, an optional option id and the markdown reasoning.
class EscalationDraft {
  /// Creates a draft.
  const EscalationDraft({required this.answerText, this.option, this.reasoning = ''});

  /// Parses a model answer tolerantly: `answerText` (else `answer`), a known `option` (else null) and `reasoning`; never throws.
  factory EscalationDraft.fromModel(Map<String, dynamic> json, {List<String> optionIds = const []}) {
    String s(Object? v) => v is String ? v.trim() : '';
    var answer = s(json['answerText']);
    if (answer.isEmpty) answer = s(json['answer']);
    String? option = s(json['option']);
    if (option.isEmpty || (optionIds.isNotEmpty && !optionIds.contains(option))) option = null;
    return EscalationDraft(answerText: answer, option: option, reasoning: s(json['reasoning']));
  }

  /// Exactly the text for `gantry answer` (no preamble, no reasoning).
  final String answerText;

  /// The recommended option id, or null.
  final String? option;

  /// The markdown explanation ('' when none).
  final String reasoning;

  /// JSON representation: answerText, option and reasoning.
  Map<String, Object?> toJson() => {'answerText': answerText, 'option': option, 'reasoning': reasoning};
}

/// Drafts a structured answer to an inbox item.
typedef StructuredEscalationDrafter = Future<EscalationDraft> Function(InboxItem item);

/// Read-only escalation inbox over the run folders plus the escalation_decisions dataset.
class EscalationInbox {
  /// Creates the inbox below [home].
  EscalationInbox({required String home, required this.store, DateTime Function()? now})
    : queue = RunQueue(home: home),
      _now = now ?? _utcNow;

  /// The file-based run queue.
  final RunQueue queue;

  /// The room store holding the decision records.
  final RoomStore store;

  final DateTime Function() _now;

  static DateTime _utcNow() => DateTime.now().toUtc();

  /// Every unanswered escalation a run is waiting on, newest run first.
  Future<List<InboxItem>> waiting() async {
    final out = <InboxItem>[];
    for (final s in queue.list()) {
      final id = s.state.waitingEscalationId;
      if (s.state.status != RunStatus.waitingHuman || id == null) continue;
      final escalations = EscalationStore(await queue.open(s.runId));
      final escalation = escalations.read(id);
      if (escalation == null || escalations.readAnswer(id) != null) continue;
      out.add(InboxItem(runId: s.runId, workspace: s.workspace, run: s.run, escalation: escalation));
    }
    return out;
  }

  /// The item of [escalationId], or null when the run or escalation is unknown.
  Future<InboxItem?> find(String escalationId) async {
    final id = escalationId.trim();
    final runId = EscalationStore.runIdOf(id);
    if (runId == null || !RunQueue.isValidRunId(runId) || !queue.exists(runId)) return null;
    final escalation = EscalationStore(await queue.open(runId)).read(id);
    if (escalation == null) return null;
    final s = queue.summary(runId);
    return InboxItem(runId: runId, workspace: s?.workspace ?? '', run: s?.run ?? '', escalation: escalation);
  }

  Future<EscalationDecision> _record(String escalationId, String runId) async {
    final existing = await store.escalationDecision(escalationId);
    if (existing != null) return existing;
    final at = _now().toUtc();
    return EscalationDecision(escalationId: escalationId, runId: runId, created: at, updated: at);
  }

  Future<void> _saveDraft(String id, InboxItem item, String text) async {
    final record = await _record(id, item.runId);
    await store.saveEscalationDecision(
      record.copyWith(
        runId: item.runId,
        category: item.escalation.escalationClass,
        recommendation: item.escalation.recommendation,
        draftAnswer: text,
      ),
    );
  }

  /// Drafts an answer through [drafter], stores it in the decision record and returns it.
  Future<String> draft(String escalationId, EscalationDrafter drafter) async {
    final id = escalationId.trim();
    final item = await find(id);
    if (item == null) throw RoomActionException(404, 'unknown escalation $id');
    final text = await drafter(item);
    await _saveDraft(id, item, text);
    return text;
  }

  /// Drafts a structured answer through [drafter], stores only its answerText as draftAnswer and returns the draft.
  Future<EscalationDraft> draftStructured(String escalationId, StructuredEscalationDrafter drafter) async {
    final id = escalationId.trim();
    final item = await find(id);
    if (item == null) throw RoomActionException(404, 'unknown escalation $id');
    final d = await drafter(item);
    await _saveDraft(id, item, d.answerText);
    return d;
  }

  /// Records Frank's final text and option (keeping an existing draft).
  Future<void> recordHandled(String escalationId, {required String finalText, String? option}) async {
    final id = escalationId.trim();
    final item = await find(id);
    final existing = await store.escalationDecision(id);
    if (item == null && existing == null) throw RoomActionException(404, 'unknown escalation $id');
    var record = existing ?? await _record(id, item!.runId);
    if (item != null) {
      record = record.copyWith(
        runId: item.runId,
        category: item.escalation.escalationClass,
        recommendation: item.escalation.recommendation,
      );
    }
    await store.saveEscalationDecision(record.copyWith(finalText: finalText, finalOption: option ?? ''));
  }

  /// Stores the terminal run status as outcome of records without one; returns how many were updated.
  Future<int> refreshOutcomes() async {
    var updated = 0;
    for (final d in await store.listEscalationDecisions()) {
      if (d.outcome.trim().isNotEmpty) continue;
      var runId = d.runId.trim();
      if (runId.isEmpty) runId = EscalationStore.runIdOf(d.escalationId) ?? '';
      if (runId.isEmpty) continue;
      final state = queue.readState(runId);
      if (state == null || !state.status.isTerminal) continue;
      await store.saveEscalationDecision(d.copyWith(runId: runId, outcome: state.status.jsonName));
      updated++;
    }
    return updated;
  }
}
