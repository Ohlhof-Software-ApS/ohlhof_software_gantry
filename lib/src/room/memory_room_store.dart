import 'dart:convert';

import 'room_call_record.dart';
import 'room_manual_tasks.dart';
import 'room_models.dart';
import 'room_store.dart';

/// In-memory `RoomStore` for unit tests and as a fallback when PostgreSQL is unavailable.
class MemoryRoomStore implements RoomStore {
  /// Creates an empty store; [clock] defaults to the current UTC time.
  MemoryRoomStore({DateTime Function()? clock}) : _clock = clock ?? _utcNow;

  static DateTime _utcNow() => DateTime.now().toUtc();

  static final RegExp _splitter = RegExp(r'[^\p{L}\p{N}]+', unicode: true);

  final DateTime Function() _clock;
  final Map<String, Room> _rooms = {};
  final List<Turn> _turns = [];
  final List<TurnSummary> _summaries = [];
  final List<JournalEntry> _journal = [];
  final List<ArtefactRef> _artefacts = [];
  final Map<int, RoomAction> _actions = {};
  final Map<String, EscalationDecision> _decisions = {};
  final Map<int, TurnAttachmentData> _attachmentData = {};
  final List<RoomCallRecord> _calls = [];
  final List<RoomManualTask> _manualTasks = [];
  int _nextTurn = 1;
  int _nextSummary = 1;
  int _nextJournal = 1;
  int _nextArtefact = 1;
  int _nextAction = 1;
  int _nextDecision = 1;
  int _nextAttachment = 1;
  int _nextCall = 1;
  int _nextManualTask = 1;

  /// The shared search tokenizer of both room stores: lowercased distinct tokens of [text] in order, split on every run of non-letter, non-digit characters.
  static List<String> tokenize(String text) {
    final seen = <String>{};
    final out = <String>[];
    for (final t in text.toLowerCase().split(_splitter)) {
      if (t.isEmpty) continue;
      if (seen.add(t)) out.add(t);
    }
    return out;
  }

  DateTime _now() => _clock().toUtc();

  static bool _isEpoch(DateTime d) => d.millisecondsSinceEpoch == 0;

  void _requireRoom(String roomId) {
    if (!_rooms.containsKey(roomId)) throw RoomStoreException('unknown room "$roomId"');
  }

  @override
  Future<Room> ensureRoom({String? workspace}) async {
    final id = Room.idFor(workspace);
    final existing = _rooms[id];
    if (existing != null) return existing;
    final general = id == kGeneralRoomId;
    final room = Room(
      id: id,
      kind: general ? RoomKind.general : RoomKind.workspace,
      workspace: general ? '' : workspace!.trim(),
      created: _now(),
    );
    _rooms[id] = room;
    return room;
  }

  @override
  Future<Room?> room(String id) async => _rooms[id];

  @override
  Future<List<Room>> listRooms() async {
    final out = _rooms.values.toList();
    out.sort((a, b) {
      final c = a.created.compareTo(b.created);
      return c != 0 ? c : a.id.compareTo(b.id);
    });
    return out;
  }

  @override
  Future<Turn> appendTurn({
    required String roomId,
    required String role,
    String voice = '',
    String model = '',
    required String content,
    DateTime? created,
    String state = TurnState.ok,
    String error = '',
    List<TurnAttachment> attachments = const [],
  }) async {
    _requireRoom(roomId);
    final decoded = <List<int>?>[];
    for (final a in attachments) {
      final data = a.base64Data;
      try {
        decoded.add(data == null ? null : base64.decode(data));
      } on FormatException {
        throw const RoomStoreException('attachment data is not valid base64');
      }
    }
    final turnId = _nextTurn++;
    final meta = <TurnAttachment>[];
    for (var i = 0; i < attachments.length; i++) {
      final a = attachments[i];
      final bytes = decoded[i] ?? const <int>[];
      final id = _nextAttachment++;
      _attachmentData[id] = TurnAttachmentData(
        id: id,
        turnId: turnId,
        mimeType: a.mimeType,
        bytes: List<int>.unmodifiable(bytes),
      );
      meta.add(TurnAttachment(id: id, mimeType: a.mimeType, sizeBytes: decoded[i] == null ? a.sizeBytes : bytes.length));
    }
    final turn = Turn(
      id: turnId,
      roomId: roomId,
      role: role,
      voice: voice,
      model: model,
      content: content,
      created: created?.toUtc() ?? _now(),
      state: state,
      error: error,
      attachments: List<TurnAttachment>.unmodifiable(meta),
    );
    _turns.add(turn);
    return turn;
  }

  @override
  Future<Turn?> turn(int id) async {
    for (final t in _turns) {
      if (t.id == id) return t;
    }
    return null;
  }

  @override
  Future<List<Turn>> listTurns(String roomId, {int? last, int? afterId, int? beforeId, bool excludeFailed = false}) async {
    final out = [
      for (final t in _turns)
        if (t.roomId == roomId &&
            (afterId == null || t.id > afterId) &&
            (beforeId == null || t.id < beforeId) &&
            (!excludeFailed || !t.isFailed))
          t,
    ]..sort((a, b) => a.id.compareTo(b.id));
    if (last != null) {
      if (last <= 0) return <Turn>[];
      if (out.length > last) return out.sublist(out.length - last);
    }
    return out;
  }

  @override
  Future<Turn> updateTurnState(int turnId, {required String state, String error = ''}) async {
    if (!TurnState.all.contains(state)) throw ArgumentError.value(state, 'state', 'unknown turn state');
    final idx = _turns.indexWhere((t) => t.id == turnId);
    if (idx < 0) throw RoomStoreException('unknown turn $turnId');
    final updated = _turns[idx].copyWith(state: state, error: error);
    _turns[idx] = updated;
    return updated;
  }

  @override
  Future<int> countTurns(String roomId) async => _turns.where((t) => t.roomId == roomId).length;

  @override
  Future<TurnAttachmentData?> attachment(int id) async => _attachmentData[id];

  @override
  Future<TurnSummary> addSummary(TurnSummary summary) async {
    _requireRoom(summary.roomId);
    final stored = TurnSummary(
      id: summary.id == 0 ? _nextSummary++ : summary.id,
      roomId: summary.roomId,
      turnId: summary.turnId,
      consensus: summary.consensus,
      decisions: List<String>.unmodifiable(summary.decisions),
      status: summary.status,
      openPoints: List<String>.unmodifiable(summary.openPoints),
      tags: List<String>.unmodifiable(summary.tags),
      created: _isEpoch(summary.created) ? _now() : summary.created.toUtc(),
    );
    _summaries
      ..removeWhere((s) => s.id == stored.id)
      ..add(stored);
    return stored;
  }

  @override
  Future<TurnSummary?> summaryForTurn(int turnId) async {
    TurnSummary? found;
    for (final s in _summaries) {
      if (s.turnId == turnId) found = s;
    }
    return found;
  }

  @override
  Future<List<TurnSummary>> listSummaries(String roomId, {DateTime? from, DateTime? to}) async {
    final out = [
      for (final s in _summaries)
        if (s.roomId == roomId && (from == null || !s.created.isBefore(from)) && (to == null || s.created.isBefore(to)))
          s,
    ];
    out.sort((a, b) {
      final c = a.turnId.compareTo(b.turnId);
      return c != 0 ? c : a.id.compareTo(b.id);
    });
    return out;
  }

  @override
  Future<JournalEntry> upsertJournal({required String roomId, required String day, required String content}) async {
    _requireRoom(roomId);
    final idx = _journal.indexWhere((j) => j.roomId == roomId && j.day == day);
    if (idx >= 0) {
      final old = _journal[idx];
      final updated = JournalEntry(id: old.id, roomId: roomId, day: day, content: content, created: old.created);
      _journal[idx] = updated;
      return updated;
    }
    final entry = JournalEntry(id: _nextJournal++, roomId: roomId, day: day, content: content, created: _now());
    _journal.add(entry);
    return entry;
  }

  @override
  Future<JournalEntry?> journalFor(String roomId, String day) async {
    for (final j in _journal) {
      if (j.roomId == roomId && j.day == day) return j;
    }
    return null;
  }

  @override
  Future<List<JournalEntry>> listJournal(String roomId) async =>
      [for (final j in _journal) if (j.roomId == roomId) j]..sort((a, b) => a.day.compareTo(b.day));

  @override
  Future<ArtefactRef> addArtefactRef(ArtefactRef ref) async {
    final stored = ArtefactRef(
      id: _nextArtefact++,
      roomId: ref.roomId,
      turnId: ref.turnId,
      tool: ref.tool,
      ref: ref.ref,
      content: ref.content,
      created: _isEpoch(ref.created) ? _now() : ref.created.toUtc(),
      arguments: ref.arguments,
      truncated: ref.truncated,
    );
    _artefacts.add(stored);
    return stored;
  }

  @override
  Future<ArtefactRef?> artefactRef(int id) async {
    for (final a in _artefacts) {
      if (a.id == id) return a;
    }
    return null;
  }

  @override
  Future<List<ArtefactRef>> artefactRefsForTurn(int turnId) async =>
      [for (final a in _artefacts) if (a.turnId == turnId) a]..sort((a, b) => a.id.compareTo(b.id));

  @override
  Future<RoomAction> saveAction(RoomAction action) async {
    if (action.id == 0) {
      final stored = action.copyWith(id: _nextAction++);
      _actions[stored.id] = stored;
      return stored;
    }
    if (!_actions.containsKey(action.id)) throw RoomStoreException('unknown action ${action.id}');
    _actions[action.id] = action;
    return action;
  }

  @override
  Future<RoomAction?> action(int id) async => _actions[id];

  @override
  Future<List<RoomAction>> listActions({String? roomId, String? status}) async => [
    for (final a in _actions.values)
      if ((roomId == null || a.roomId == roomId) && (status == null || a.status == status)) a,
  ]..sort((a, b) => b.id.compareTo(a.id));

  @override
  Future<EscalationDecision> saveEscalationDecision(EscalationDecision d) async {
    final now = _now();
    final existing = _decisions[d.escalationId];
    final stored = existing == null
        ? d.copyWith(id: _nextDecision++, created: now, updated: now)
        : d.copyWith(id: existing.id, created: existing.created, updated: now);
    _decisions[d.escalationId] = stored;
    return stored;
  }

  @override
  Future<EscalationDecision?> escalationDecision(String escalationId) async => _decisions[escalationId];

  @override
  Future<List<EscalationDecision>> listEscalationDecisions() async {
    final out = _decisions.values.toList();
    out.sort((a, b) {
      final c = b.updated.compareTo(a.updated);
      return c != 0 ? c : b.id.compareTo(a.id);
    });
    return out;
  }

  /// Full-text search with OR semantics: any shared token matches, ranked by the count of shared tokens (then newest first).
  @override
  Future<List<SearchHit>> search(
    String query, {
    String? roomId,
    Set<String> kinds = const {SearchKind.turn, SearchKind.summary, SearchKind.journal},
    int limit = 20,
  }) async {
    final tokens = tokenize(query);
    if (tokens.isEmpty || limit <= 0) return <SearchHit>[];
    int scoreOf(String text) {
      final set = tokenize(text).toSet();
      return tokens.where(set.contains).length;
    }

    bool inRoom(String r) => roomId == null || r == roomId;
    final hits = <SearchHit>[];
    if (kinds.contains(SearchKind.turn)) {
      for (final t in _turns) {
        if (!inRoom(t.roomId)) continue;
        final s = scoreOf(t.content);
        if (s == 0) continue;
        hits.add(SearchHit(
          kind: SearchKind.turn,
          id: t.id,
          roomId: t.roomId,
          text: t.content,
          score: s.toDouble(),
          turnId: t.id,
          created: t.created,
        ));
      }
    }
    if (kinds.contains(SearchKind.summary)) {
      for (final m in _summaries) {
        if (!inRoom(m.roomId)) continue;
        final text = m.searchText;
        final s = scoreOf(text);
        if (s == 0) continue;
        hits.add(SearchHit(
          kind: SearchKind.summary,
          id: m.id,
          roomId: m.roomId,
          text: text,
          score: s.toDouble(),
          turnId: m.turnId,
          created: m.created,
        ));
      }
    }
    if (kinds.contains(SearchKind.journal)) {
      for (final j in _journal) {
        if (!inRoom(j.roomId)) continue;
        final s = scoreOf(j.content);
        if (s == 0) continue;
        hits.add(SearchHit(
          kind: SearchKind.journal,
          id: j.id,
          roomId: j.roomId,
          text: j.content,
          score: s.toDouble(),
          day: j.day,
          created: j.created,
        ));
      }
    }
    hits.sort((a, b) {
      var c = b.score.compareTo(a.score);
      if (c != 0) return c;
      c = b.created.compareTo(a.created);
      return c != 0 ? c : b.id.compareTo(a.id);
    });
    return hits.length > limit ? hits.sublist(0, limit) : hits;
  }

  @override
  Future<RoomCallRecord> saveCallRecord(RoomCallRecord record) async {
    final stored = record.copyWith(
      id: _nextCall++,
      created: _isEpoch(record.created) ? _now() : record.created.toUtc(),
    );
    _calls.add(stored);
    return stored;
  }

  @override
  Future<List<RoomCallRecord>> listCallRecords({String? roomId, int? turnId}) async => [
    for (final r in _calls)
      if ((roomId == null || r.roomId == roomId) && (turnId == null || r.turnId == turnId)) r.withoutRequest(),
  ]..sort((a, b) => b.id.compareTo(a.id));

  @override
  Future<RoomCallRecord?> callRecord(int id) async {
    for (final r in _calls) {
      if (r.id == id) return r;
    }
    return null;
  }

  @override
  Future<RoomUsage> callUsage({String? roomId, String? day}) async => RoomUsage.fromRecords([
    for (final r in _calls)
      if ((roomId == null || r.roomId == roomId) && (day == null || callRecordDayKey(r.created) == day.trim())) r,
  ]);

  @override
  Future<int> pruneCallRecords({required DateTime olderThan}) async {
    final before = _calls.length;
    _calls.removeWhere((r) => r.created.isBefore(olderThan));
    return before - _calls.length;
  }

  @override
  Future<RoomManualTask> upsertManualTask(RoomManualTask task) async {
    final key = task.key;
    for (final t in _manualTasks) {
      if (t.key == key) return t;
    }
    final now = _now();
    final created = _isEpoch(task.created) ? now : task.created.toUtc();
    final updated = _isEpoch(task.updated) ? created : task.updated.toUtc();
    final stored = RoomManualTask(
      id: _nextManualTask++,
      runId: task.runId,
      kind: task.kind,
      target: task.target,
      text: task.text.trim(),
      state: task.state,
      created: created,
      updated: updated,
    );
    _manualTasks.add(stored);
    return stored;
  }

  @override
  Future<List<RoomManualTask>> listManualTasks({String? state}) async => [
    for (final t in _manualTasks)
      if (state == null || t.state == state) t,
  ]..sort((a, b) => a.id.compareTo(b.id));

  @override
  Future<RoomManualTask> setManualTaskState(int id, String state) async {
    if (!ManualTaskState.all.contains(state)) {
      throw ArgumentError.value(state, 'state', 'unknown manual task state');
    }
    final idx = _manualTasks.indexWhere((t) => t.id == id);
    if (idx < 0) throw RoomStoreException('unknown manual task $id');
    final updated = _manualTasks[idx].copyWith(state: state, updated: _now());
    _manualTasks[idx] = updated;
    return updated;
  }

  @override
  Future<void> close() async {}
}
