import 'room_call_record.dart';
import 'room_manual_tasks.dart';
import 'room_models.dart';

/// Persistence contract of the commando room. PostgreSQL is the production
/// implementation (WP 2); `MemoryRoomStore` is used for unit tests and as a
/// fallback. Every list result is a new list.
abstract interface class RoomStore {
  /// The room for `Room.idFor(workspace)`, created on first use (idempotent).
  Future<Room> ensureRoom({String? workspace});

  /// The room with [id], or null.
  Future<Room?> room(String id);

  /// All rooms, sorted by created, then id.
  Future<List<Room>> listRooms();

  /// Appends a verbatim turn with [state] and [error]; throws `RoomStoreException` for an unknown room. Ids are global and increasing. The bytes of [attachments] (their `base64Data`) are stored separately with real unique ids; the returned turn, `turn` and `listTurns` carry only id, mime type and size.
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
  });

  /// The turn with [id], or null.
  Future<Turn?> turn(int id);

  /// Turns of [roomId] ascending by id; [afterId] and [beforeId] are exclusive, [excludeFailed] drops failed turns before [last] keeps the newest N.
  Future<List<Turn>> listTurns(String roomId, {int? last, int? afterId, int? beforeId, bool excludeFailed = false});

  /// Sets state and error of turn [turnId] and returns it; an unknown id throws `RoomStoreException`, an unknown state ArgumentError.
  Future<Turn> updateTurnState(int turnId, {required String state, String error = ''});

  /// Number of turns of [roomId].
  Future<int> countTurns(String roomId);

  /// The stored bytes and mime type of attachment [id], or null when unknown.
  Future<TurnAttachmentData?> attachment(int id);

  /// Stores an M1 summary, assigning id and created when 0 or epoch; throws for an unknown room.
  Future<TurnSummary> addSummary(TurnSummary summary);

  /// The summary of [turnId], or null.
  Future<TurnSummary?> summaryForTurn(int turnId);

  /// Summaries of [roomId] ascending by turnId, filtered on created ([from] inclusive, [to] exclusive).
  Future<List<TurnSummary>> listSummaries(String roomId, {DateTime? from, DateTime? to});

  /// Inserts or replaces the journal entry of ([roomId], [day]), keeping its id; throws for an unknown room.
  Future<JournalEntry> upsertJournal({required String roomId, required String day, required String content});

  /// The journal entry of [roomId] for [day], or null.
  Future<JournalEntry?> journalFor(String roomId, String day);

  /// Journal entries of [roomId] ascending by day.
  Future<List<JournalEntry>> listJournal(String roomId);

  /// Stores an artefact reference (with tool arguments and truncated flag) and assigns its id.
  Future<ArtefactRef> addArtefactRef(ArtefactRef ref);

  /// The artefact reference with [id], or null.
  Future<ArtefactRef?> artefactRef(int id);

  /// Artefact references of [turnId] ascending by id.
  Future<List<ArtefactRef>> artefactRefsForTurn(int turnId);

  /// Inserts (id 0) or replaces an action; an unknown non-zero id throws.
  Future<RoomAction> saveAction(RoomAction action);

  /// The action with [id], or null.
  Future<RoomAction?> action(int id);

  /// Actions newest first, optionally filtered by [roomId] and [status].
  Future<List<RoomAction>> listActions({String? roomId, String? status});

  /// Upserts by escalationId: insert assigns id and created, every save sets updated to now.
  Future<EscalationDecision> saveEscalationDecision(EscalationDecision d);

  /// The decision record of [escalationId], or null.
  Future<EscalationDecision?> escalationDecision(String escalationId);

  /// All decision records, newest updated first.
  Future<List<EscalationDecision>> listEscalationDecisions();

  /// Full-text search over turns, summaries and journal; null [roomId] spans all rooms, a blank query returns nothing.
  Future<List<SearchHit>> search(
    String query, {
    String? roomId,
    Set<String> kinds = const {SearchKind.turn, SearchKind.summary, SearchKind.journal},
    int limit = 20,
  });

  /// Stores a voice call record and assigns its id; an epoch created becomes now (UTC). The room need not exist.
  Future<RoomCallRecord> saveCallRecord(RoomCallRecord record);

  /// Call records newest first (id descending), filtered by [roomId] and [turnId] when given; every request is ''.
  Future<List<RoomCallRecord>> listCallRecords({String? roomId, int? turnId});

  /// The call record [id] with its request, or null.
  Future<RoomCallRecord?> callRecord(int id);

  /// Usage rows and totals of the call records, filtered by [roomId] and by [day] (`yyyy-mm-dd`, UTC; null = all days).
  Future<RoomUsage> callUsage({String? roomId, String? day});

  /// Deletes call records created strictly before [olderThan] and returns how many were deleted.
  Future<int> pruneCallRecords({required DateTime olderThan});

  /// Inserts [task] when no stored task has the same run id, kind, target and trimmed text (assigning id and times), else returns the stored task unchanged.
  Future<RoomManualTask> upsertManualTask(RoomManualTask task);

  /// Manual tasks ascending by id, filtered by [state] when given.
  Future<List<RoomManualTask>> listManualTasks({String? state});

  /// Sets the state of manual task [id] (updated becomes now); an unknown state throws ArgumentError, an unknown id `RoomStoreException`.
  Future<RoomManualTask> setManualTaskState(int id, String state);

  /// Releases resources.
  Future<void> close();
}
