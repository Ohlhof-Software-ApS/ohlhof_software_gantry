/// Data types of the commando room: rooms, verbatim turns, M1 summaries, M2
/// journal entries, artefact references, actions, escalation decisions and
/// search hits. All models are immutable and serialise to plain JSON.
library;

import 'dart:convert';

final DateTime _epoch = DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);

String _str(Map<String, dynamic> json, String key) {
  final v = json[key];
  return v == null ? '' : '$v';
}

int _int(Map<String, dynamic> json, String key) {
  final v = json[key];
  if (v is int) return v;
  if (v is num) return v.toInt();
  if (v is String) return int.tryParse(v.trim()) ?? 0;
  return 0;
}

int? _intOrNull(Map<String, dynamic> json, String key) {
  final v = json[key];
  if (v == null) return null;
  if (v is int) return v;
  if (v is num) return v.toInt();
  if (v is String) return int.tryParse(v.trim());
  return null;
}

bool _boolOf(Object? v) {
  if (v is bool) return v;
  if (v is num) return v != 0;
  if (v is String) {
    final s = v.trim().toLowerCase();
    return s == 'true' || s == '1';
  }
  return false;
}

DateTime? _dateOrNull(Map<String, dynamic> json, String key) {
  final v = json[key];
  if (v is String) {
    final d = DateTime.tryParse(v.trim());
    if (d != null) return d.toUtc();
  }
  return null;
}

DateTime _date(Map<String, dynamic> json, String key) => _dateOrNull(json, key) ?? _epoch;

List<String> _strings(Map<String, dynamic> json, String key) {
  final v = json[key];
  if (v is! List) return const <String>[];
  return List<String>.unmodifiable([for (final e in v) '$e']);
}

String? _iso(DateTime? d) => d?.toUtc().toIso8601String();

Object? _jsonEncodable(Object? v) => v is DateTime ? v.toUtc().toIso8601String() : '$v';

/// The id of the room that is not bound to a workspace.
const String kGeneralRoomId = 'general';

/// The kinds a room can have.
abstract final class RoomKind {
  /// A room bound to one Gantry workspace.
  static const String workspace = 'workspace';

  /// The general room.
  static const String general = 'general';

  /// Every room kind.
  static const List<String> all = [workspace, general];
}

/// The roles of a turn.
abstract final class TurnRole {
  /// Frank's prompt.
  static const String user = 'user';

  /// A voice answer.
  static const String assistant = 'assistant';

  /// A stored tool call note.
  static const String tool = 'tool';

  /// Every turn role.
  static const List<String> all = [user, assistant, tool];
}

/// The states of a turn.
abstract final class TurnState {
  /// A normal stored turn.
  static const String ok = 'ok';

  /// A user turn whose voice call failed (excluded from memory, retryable).
  static const String failed = 'failed';

  /// Every turn state.
  static const List<String> all = [ok, failed];
}

/// The kinds of actions a voice may propose.
abstract final class ActionKind {
  /// gantry answer.
  static const String answer = 'answer';

  /// gantry validate.
  static const String validate = 'validate';

  /// gantry run.
  static const String run = 'run';

  /// gantry cancel.
  static const String cancel = 'cancel';

  /// git merge --ff-only of a run branch.
  static const String merge = 'merge';

  /// Write one file inside the write roots.
  static const String writeFile = 'write_file';

  /// One shell command line.
  static const String command = 'command';

  /// Every action kind.
  static const List<String> all = [answer, validate, run, cancel, merge, writeFile, command];
}

/// The statuses of an action (transitions are enforced by the action service, not here).
abstract final class ActionStatus {
  /// Proposed by a voice, waiting for Frank.
  static const String proposed = 'proposed';

  /// Approved by Frank.
  static const String approved = 'approved';

  /// Executed successfully.
  static const String executed = 'executed';

  /// Rejected by Frank (terminal).
  static const String rejected = 'rejected';

  /// Approved and executed with a non-zero exit or error (terminal).
  static const String failed = 'failed';

  /// Every action status.
  static const List<String> all = [proposed, approved, executed, rejected, failed];
}

/// The kinds of items a search can return.
abstract final class SearchKind {
  /// A verbatim turn.
  static const String turn = 'turn';

  /// An M1 turn summary.
  static const String summary = 'summary';

  /// An M2 journal entry.
  static const String journal = 'journal';

  /// Every search kind.
  static const List<String> all = [turn, summary, journal];
}

/// A room: one per Gantry workspace plus the general room.
class Room {
  /// Creates a room.
  const Room({required this.id, required this.kind, this.workspace = '', required this.created});

  /// The room id (`general` or `ws-` plus the workspace name).
  final String id;

  /// A `RoomKind` value.
  final String kind;

  /// The workspace name ('' for the general room).
  final String workspace;

  /// When the room was created (UTC).
  final DateTime created;

  /// The room id for [workspace]: the general room for null or blank, else `ws-` plus the trimmed name.
  static String idFor(String? workspace) {
    final w = workspace?.trim() ?? '';
    return w.isEmpty ? kGeneralRoomId : 'ws-$w';
  }

  /// Parses a room tolerantly.
  factory Room.fromJson(Map<String, dynamic> json) => Room(
    id: _str(json, 'id'),
    kind: _str(json, 'kind'),
    workspace: _str(json, 'workspace'),
    created: _date(json, 'created'),
  );

  /// JSON representation.
  Map<String, Object?> toJson() => {'id': id, 'kind': kind, 'workspace': workspace, 'created': _iso(created)};
}

/// An image attached to a turn: metadata from the store, plus the bytes only while the current turn is processed.
class TurnAttachment {
  /// Creates an attachment; [id] 0 means not stored yet.
  const TurnAttachment({this.id = 0, required this.mimeType, required this.sizeBytes, this.base64Data});

  /// Id assigned by the store (0 before it is stored).
  final int id;

  /// The mime type (image/png, image/jpeg or image/webp).
  final String mimeType;

  /// The size of the image in bytes.
  final int sizeBytes;

  /// The base64 image bytes, held in memory only for the voice call of the current turn; stores never return it and JSON never contains it (the bytes live in the turn_attachments table).
  final String? base64Data;

  /// Parses an attachment tolerantly; missing values become 0 or ''.
  factory TurnAttachment.fromJson(Map<String, dynamic> json) => TurnAttachment(
    id: _int(json, 'id'),
    mimeType: _str(json, 'mimeType'),
    sizeBytes: _int(json, 'sizeBytes'),
  );

  /// JSON representation: id and mime type only, never the bytes.
  Map<String, Object?> toJson() => {'id': id, 'mimeType': mimeType};
}

/// The stored bytes of one turn attachment, served by GET /room/attachments/`id`.
class TurnAttachmentData {
  /// Creates the record.
  const TurnAttachmentData({required this.id, required this.turnId, required this.mimeType, required this.bytes});

  /// The attachment id.
  final int id;

  /// The turn the attachment belongs to.
  final int turnId;

  /// The mime type of the bytes.
  final String mimeType;

  /// The raw image bytes.
  final List<int> bytes;
}

/// A verbatim conversation row (M0).
class Turn {
  /// Creates a turn; [id] 0 means not stored yet, [state] defaults to ok.
  const Turn({
    this.id = 0,
    required this.roomId,
    required this.role,
    this.voice = '',
    this.model = '',
    required this.content,
    required this.created,
    this.state = TurnState.ok,
    this.error = '',
    this.attachments = const [],
  });

  /// Global, increasing id assigned by the store.
  final int id;

  /// The room of the turn.
  final String roomId;

  /// A `TurnRole` value.
  final String role;

  /// The voice id ('' for user turns).
  final String voice;

  /// The route label such as `claude:opus` ('' for user turns).
  final String model;

  /// The verbatim content.
  final String content;

  /// When the turn was written (UTC).
  final DateTime created;

  /// A `TurnState` value.
  final String state;

  /// The error of a failed turn ('' when none).
  final String error;

  /// Image attachments of the turn (empty when none).
  final List<TurnAttachment> attachments;

  /// True when the turn's voice call failed.
  bool get isFailed => state == TurnState.failed;

  /// A copy with [state], [error] and [attachments] replaced (null keeps the current value).
  Turn copyWith({String? state, String? error, List<TurnAttachment>? attachments}) => Turn(
    id: id,
    roomId: roomId,
    role: role,
    voice: voice,
    model: model,
    content: content,
    created: created,
    state: state ?? this.state,
    error: error ?? this.error,
    attachments: attachments ?? this.attachments,
  );

  /// Parses a turn tolerantly; a missing or unknown state becomes ok.
  factory Turn.fromJson(Map<String, dynamic> json) {
    final state = _str(json, 'state').trim();
    final rawAttachments = json['attachments'];
    return Turn(
      id: _int(json, 'id'),
      roomId: _str(json, 'roomId'),
      role: _str(json, 'role'),
      voice: _str(json, 'voice'),
      model: _str(json, 'model'),
      content: _str(json, 'content'),
      created: _date(json, 'created'),
      state: TurnState.all.contains(state) ? state : TurnState.ok,
      error: _str(json, 'error'),
      attachments: rawAttachments is List
          ? List<TurnAttachment>.unmodifiable([
              for (final a in rawAttachments)
                if (a is Map) TurnAttachment.fromJson(a.map((k, v) => MapEntry('$k', v))),
            ])
          : const <TurnAttachment>[],
    );
  }

  /// JSON representation; `attachments` only appears when the turn has some.
  Map<String, Object?> toJson() => {
    'id': id,
    'roomId': roomId,
    'role': role,
    'voice': voice,
    'model': model,
    'content': content,
    'created': _iso(created),
    'state': state,
    'error': error,
    if (attachments.isNotEmpty) 'attachments': [for (final a in attachments) a.toJson()],
  };
}

/// A condensed summary of one turn (M1).
class TurnSummary {
  /// Creates a summary; [id] 0 and an epoch [created] are assigned by the store.
  const TurnSummary({
    this.id = 0,
    required this.roomId,
    required this.turnId,
    this.consensus = '',
    this.decisions = const [],
    this.status = '',
    this.openPoints = const [],
    this.tags = const [],
    required this.created,
  });

  /// Row id assigned by the store.
  final int id;

  /// The room of the summary.
  final String roomId;

  /// The turn it condenses.
  final int turnId;

  /// The consensus at the time.
  final String consensus;

  /// Decisions taken.
  final List<String> decisions;

  /// The status at the time.
  final String status;

  /// Points left open.
  final List<String> openPoints;

  /// Search tags.
  final List<String> tags;

  /// When the summary was written (UTC).
  final DateTime created;

  /// Consensus, decisions, status, open points and tags joined with spaces (used for search).
  String get searchText => [consensus, ...decisions, status, ...openPoints, ...tags].join(' ');

  /// Parses a summary tolerantly.
  factory TurnSummary.fromJson(Map<String, dynamic> json) => TurnSummary(
    id: _int(json, 'id'),
    roomId: _str(json, 'roomId'),
    turnId: _int(json, 'turnId'),
    consensus: _str(json, 'consensus'),
    decisions: _strings(json, 'decisions'),
    status: _str(json, 'status'),
    openPoints: _strings(json, 'openPoints'),
    tags: _strings(json, 'tags'),
    created: _date(json, 'created'),
  );

  /// JSON representation.
  Map<String, Object?> toJson() => {
    'id': id,
    'roomId': roomId,
    'turnId': turnId,
    'consensus': consensus,
    'decisions': List<String>.of(decisions),
    'status': status,
    'openPoints': List<String>.of(openPoints),
    'tags': List<String>.of(tags),
    'created': _iso(created),
  };
}

/// A day journal of one room (M2); exactly one per room and day.
class JournalEntry {
  /// Creates a journal entry.
  const JournalEntry({this.id = 0, required this.roomId, required this.day, required this.content, required this.created});

  /// Row id assigned by the store.
  final int id;

  /// The room of the entry.
  final String roomId;

  /// The day as `yyyy-mm-dd`.
  final String day;

  /// The rolled-up content.
  final String content;

  /// When the entry was first written (UTC).
  final DateTime created;

  /// Parses a journal entry tolerantly.
  factory JournalEntry.fromJson(Map<String, dynamic> json) => JournalEntry(
    id: _int(json, 'id'),
    roomId: _str(json, 'roomId'),
    day: _str(json, 'day'),
    content: _str(json, 'content'),
    created: _date(json, 'created'),
  );

  /// JSON representation.
  Map<String, Object?> toJson() => {'id': id, 'roomId': roomId, 'day': day, 'content': content, 'created': _iso(created)};
}

/// A stored tool call result attached to a turn, so provenance labels point at real data.
class ArtefactRef {
  /// Creates an artefact reference.
  const ArtefactRef({
    this.id = 0,
    required this.roomId,
    required this.turnId,
    required this.tool,
    required this.ref,
    this.content = '',
    required this.created,
    this.arguments = '',
    this.truncated = false,
  });

  /// Row id assigned by the store.
  final int id;

  /// The room of the reference.
  final String roomId;

  /// The turn the tool call belongs to.
  final int turnId;

  /// The tool, for example `read`, `grep`, `recall` or `run_status`.
  final String tool;

  /// The reference, for example `path:line` or a run id.
  final String ref;

  /// The bounded result text, stored as given.
  final String content;

  /// When the reference was stored (UTC).
  final DateTime created;

  /// The tool request argument as the voice sent it ('' when none).
  final String arguments;

  /// True when the result text was cut by the tool output cap.
  final bool truncated;

  /// The data column text: [data] plus the `arguments` and `truncated` trace fields, as JSON.
  static String dataJsonOf(Map<String, Object?> data, {String arguments = '', bool truncated = false}) =>
      jsonEncode({...data, 'arguments': arguments, 'truncated': truncated}, toEncodable: _jsonEncodable);

  /// The tool arguments and truncated flag read from a data column value; defaults for anything unreadable, never throws.
  static ({String arguments, bool truncated}) traceFromData(Object? data) {
    Object? decoded = data;
    if (data is String) {
      if (data.trim().isEmpty) return (arguments: '', truncated: false);
      try {
        decoded = jsonDecode(data);
      } catch (_) {
        return (arguments: '', truncated: false);
      }
    }
    if (decoded is! Map) return (arguments: '', truncated: false);
    final args = decoded['arguments'];
    return (arguments: args == null ? '' : '$args', truncated: _boolOf(decoded['truncated']));
  }

  /// The data column text of this reference (its JSON including the trace fields).
  String get dataJson => dataJsonOf(toJson(), arguments: arguments, truncated: truncated);

  /// Parses an artefact reference tolerantly.
  factory ArtefactRef.fromJson(Map<String, dynamic> json) => ArtefactRef(
    id: _int(json, 'id'),
    roomId: _str(json, 'roomId'),
    turnId: _int(json, 'turnId'),
    tool: _str(json, 'tool'),
    ref: _str(json, 'ref'),
    content: _str(json, 'content'),
    created: _date(json, 'created'),
    arguments: _str(json, 'arguments'),
    truncated: _boolOf(json['truncated']),
  );

  /// JSON representation.
  Map<String, Object?> toJson() => {
    'id': id,
    'roomId': roomId,
    'turnId': turnId,
    'tool': tool,
    'ref': ref,
    'content': content,
    'created': _iso(created),
    'arguments': arguments,
    'truncated': truncated,
  };
}

/// An action a voice proposed; it executes only through an explicit approve call.
class RoomAction {
  /// Creates an action.
  const RoomAction({
    this.id = 0,
    required this.roomId,
    this.turnId = 0,
    required this.kind,
    this.params = const {},
    this.status = ActionStatus.proposed,
    this.argv = const [],
    this.outputTail = '',
    this.exitCode,
    this.error = '',
    required this.proposedAt,
    this.approvedAt,
    this.executedAt,
    this.rejectedAt,
  });

  /// Row id assigned by the store.
  final int id;

  /// The room the action was proposed in.
  final String roomId;

  /// The proposing turn (0 when none).
  final int turnId;

  /// An `ActionKind` value.
  final String kind;

  /// Parameters such as runId, escalationId, text or option.
  final Map<String, Object?> params;

  /// An `ActionStatus` value.
  final String status;

  /// The exact argv once executed (empty before).
  final List<String> argv;

  /// Bounded tail of the command output.
  final String outputTail;

  /// The exit code (null until executed).
  final int? exitCode;

  /// Error text ('' when none).
  final String error;

  /// When the action was proposed (UTC).
  final DateTime proposedAt;

  /// When the action was approved.
  final DateTime? approvedAt;

  /// When the action was executed.
  final DateTime? executedAt;

  /// When the action was rejected.
  final DateTime? rejectedAt;

  /// A copy with the given fields replaced (null keeps the current value).
  RoomAction copyWith({
    int? id,
    String? roomId,
    int? turnId,
    String? kind,
    Map<String, Object?>? params,
    String? status,
    List<String>? argv,
    String? outputTail,
    int? exitCode,
    String? error,
    DateTime? proposedAt,
    DateTime? approvedAt,
    DateTime? executedAt,
    DateTime? rejectedAt,
  }) => RoomAction(
    id: id ?? this.id,
    roomId: roomId ?? this.roomId,
    turnId: turnId ?? this.turnId,
    kind: kind ?? this.kind,
    params: params ?? this.params,
    status: status ?? this.status,
    argv: argv ?? this.argv,
    outputTail: outputTail ?? this.outputTail,
    exitCode: exitCode ?? this.exitCode,
    error: error ?? this.error,
    proposedAt: proposedAt ?? this.proposedAt,
    approvedAt: approvedAt ?? this.approvedAt,
    executedAt: executedAt ?? this.executedAt,
    rejectedAt: rejectedAt ?? this.rejectedAt,
  );

  /// Parses an action tolerantly.
  factory RoomAction.fromJson(Map<String, dynamic> json) {
    final rawParams = json['params'];
    return RoomAction(
      id: _int(json, 'id'),
      roomId: _str(json, 'roomId'),
      turnId: _int(json, 'turnId'),
      kind: _str(json, 'kind'),
      params: rawParams is Map
          ? Map<String, Object?>.unmodifiable({for (final e in rawParams.entries) '${e.key}': e.value})
          : const <String, Object?>{},
      status: _str(json, 'status'),
      argv: _strings(json, 'argv'),
      outputTail: _str(json, 'outputTail'),
      exitCode: _intOrNull(json, 'exitCode'),
      error: _str(json, 'error'),
      proposedAt: _date(json, 'proposedAt'),
      approvedAt: _dateOrNull(json, 'approvedAt'),
      executedAt: _dateOrNull(json, 'executedAt'),
      rejectedAt: _dateOrNull(json, 'rejectedAt'),
    );
  }

  /// JSON representation.
  Map<String, Object?> toJson() => {
    'id': id,
    'roomId': roomId,
    'turnId': turnId,
    'kind': kind,
    'params': Map<String, Object?>.of(params),
    'status': status,
    'argv': List<String>.of(argv),
    'outputTail': outputTail,
    'exitCode': exitCode,
    'error': error,
    'proposedAt': _iso(proposedAt),
    'approvedAt': _iso(approvedAt),
    'executedAt': _iso(executedAt),
    'rejectedAt': _iso(rejectedAt),
  };
}

/// How one escalation was handled: the dataset for future auto-answer rules.
class EscalationDecision {
  /// Creates a decision record.
  const EscalationDecision({
    this.id = 0,
    required this.escalationId,
    required this.runId,
    this.category = '',
    this.recommendation = '',
    this.draftAnswer = '',
    this.finalText = '',
    this.finalOption = '',
    this.outcome = '',
    required this.created,
    required this.updated,
  });

  /// Row id assigned by the store.
  final int id;

  /// The escalation id (`runId.eN`).
  final String escalationId;

  /// The run id.
  final String runId;

  /// The escalation class.
  final String category;

  /// Gantry's recommendation.
  final String recommendation;

  /// The lead's drafted answer.
  final String draftAnswer;

  /// Frank's final text.
  final String finalText;

  /// Frank's final option.
  final String finalOption;

  /// The run outcome ('' until known).
  final String outcome;

  /// When the record was created (UTC).
  final DateTime created;

  /// When the record was last updated (UTC).
  final DateTime updated;

  /// A copy with the given fields replaced (null keeps the current value).
  EscalationDecision copyWith({
    int? id,
    String? escalationId,
    String? runId,
    String? category,
    String? recommendation,
    String? draftAnswer,
    String? finalText,
    String? finalOption,
    String? outcome,
    DateTime? created,
    DateTime? updated,
  }) => EscalationDecision(
    id: id ?? this.id,
    escalationId: escalationId ?? this.escalationId,
    runId: runId ?? this.runId,
    category: category ?? this.category,
    recommendation: recommendation ?? this.recommendation,
    draftAnswer: draftAnswer ?? this.draftAnswer,
    finalText: finalText ?? this.finalText,
    finalOption: finalOption ?? this.finalOption,
    outcome: outcome ?? this.outcome,
    created: created ?? this.created,
    updated: updated ?? this.updated,
  );

  /// Parses a decision record tolerantly.
  factory EscalationDecision.fromJson(Map<String, dynamic> json) => EscalationDecision(
    id: _int(json, 'id'),
    escalationId: _str(json, 'escalationId'),
    runId: _str(json, 'runId'),
    category: _str(json, 'category'),
    recommendation: _str(json, 'recommendation'),
    draftAnswer: _str(json, 'draftAnswer'),
    finalText: _str(json, 'finalText'),
    finalOption: _str(json, 'finalOption'),
    outcome: _str(json, 'outcome'),
    created: _date(json, 'created'),
    updated: _date(json, 'updated'),
  );

  /// JSON representation.
  Map<String, Object?> toJson() => {
    'id': id,
    'escalationId': escalationId,
    'runId': runId,
    'category': category,
    'recommendation': recommendation,
    'draftAnswer': draftAnswer,
    'finalText': finalText,
    'finalOption': finalOption,
    'outcome': outcome,
    'created': _iso(created),
    'updated': _iso(updated),
  };
}

/// One full-text search result.
class SearchHit {
  /// Creates a hit.
  const SearchHit({
    required this.kind,
    required this.id,
    required this.roomId,
    required this.text,
    required this.score,
    this.turnId = 0,
    this.day = '',
    required this.created,
  });

  /// A `SearchKind` value.
  final String kind;

  /// The row id.
  final int id;

  /// The room of the item.
  final String roomId;

  /// The matched text (content, summary searchText or journal content).
  final String text;

  /// The score (higher is better).
  final double score;

  /// The turn id for turn and summary hits (0 for journal hits).
  final int turnId;

  /// The journal day ('' otherwise).
  final String day;

  /// When the item was created (UTC).
  final DateTime created;

  /// JSON representation.
  Map<String, Object?> toJson() => {
    'kind': kind,
    'id': id,
    'roomId': roomId,
    'text': text,
    'score': score,
    'turnId': turnId,
    'day': day,
    'created': _iso(created),
  };
}

/// A room store failure: unknown rooms or ids on writes, connection or migration failures.
class RoomStoreException implements Exception {
  /// Creates the exception.
  const RoomStoreException(this.message);

  /// Human-readable reason.
  final String message;

  @override
  String toString() => 'RoomStoreException: $message';
}
