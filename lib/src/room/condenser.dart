import 'package:ohlhof_software_ai_core/call.dart';
import 'package:ohlhof_software_ai_core/schema.dart';

import 'context_assembler.dart';
import 'room_models.dart';
import 'room_store.dart';

/// Calls the condenser voice with a structured part, an input and context sections and returns the decoded JSON.
typedef VoiceInvoke = Future<Map<String, dynamic>> Function(
  StructuredCallPart part,
  String input,
  List<String> contextSections,
);

/// Condenser stage that turns verbatim turns into M1 summaries.
class CondenseTurnsPart implements StructuredCallPart {
  /// Creates the part.
  const CondenseTurnsPart();

  @override
  String get systemInstructions =>
      'You are the condenser of the commando room. Condense each given turn (each starts with its label '
      '[verbatim tN]) into: consensus, decisions, status at the time, open points and tags. Keep the turn id '
      'N as turnId. Be short and factual; never invent decisions that the turn does not contain. One entry per turn.';

  @override
  List<JsonProperty> get properties => [
    ArrayProperty(
      'summaries',
      itemsType: JsonPropertyType.object,
      objectProperties: {
        'turnId': NumberProperty('turnId'),
        'consensus': StringProperty('consensus'),
        'decisions': StringProperty('decisions'),
        'status': StringProperty('status'),
        'openPoints': ArrayProperty('openPoints', itemsType: JsonPropertyType.string),
        'tags': ArrayProperty('tags', itemsType: JsonPropertyType.string),
      },
    ),
  ];

  @override
  String get outputName => 'room_condense_turns';

  @override
  String get outputDescription => 'Condensed M1 summaries, one per turn.';
}

/// Condenser stage that rolls up one day's M1 summaries into a day journal (M2).
class JournalPart implements StructuredCallPart {
  /// Creates the part.
  const JournalPart();

  @override
  String get systemInstructions =>
      'You are the condenser of the commando room. Roll up the condensed summaries of one day (each labelled '
      '[condensed tN]) into a short day journal: what was agreed, what was decided, the status at the end of the '
      'day and the open points. Mention turn ids like t87 where a point comes from.';

  @override
  List<JsonProperty> get properties => [StringProperty('journal')];

  @override
  String get outputName => 'room_day_journal';

  @override
  String get outputDescription => 'The journal of one day.';
}

/// What one condenser pass wrote.
class CondenseResult {
  /// Creates the result.
  const CondenseResult({this.condensedTurnIds = const [], this.journalDays = const []});

  /// Turn ids that received an M1 summary.
  final List<int> condensedTurnIds;

  /// UTC days that received a journal.
  final List<DateTime> journalDays;
}

/// Pre-builds M1 summaries for every turn older than the newest `windowTurns`, so the full-context assembly can fall back to them when the budget is exceeded, and writes day journals at day change.
class Condenser {
  /// Creates the condenser; [invokeForRoom] (when set) supplies the invoke for the room being condensed, so per-call records land in that room, else [invoke] is used.
  Condenser(this.store, this.invoke, {this.windowTurns = kM0WindowTurns, this.invokeForRoom});

  /// The room store.
  final RoomStore store;

  /// Calls the condenser voice.
  final VoiceInvoke invoke;

  /// Number of newest turns left uncondensed; older turns get their M1 summary ahead of time for the full-context fallback.
  final int windowTurns;

  /// Builds the condenser invoke bound to one room id (null = always [invoke]).
  final VoiceInvoke Function(String roomId)? invokeForRoom;

  VoiceInvoke _invokeFor(String roomId) => invokeForRoom?.call(roomId) ?? invoke;

  /// Runs after each lead answer: condenses pending non-failed turns outside the window (one call) and rolls up finished days (one call per day); invoke failures propagate.
  Future<CondenseResult> condenseAfterAnswer(String roomId, {DateTime? now}) async {
    final condensed = await _condense(roomId);
    final days = await _rollUp(roomId, (now ?? DateTime.now()).toUtc());
    return CondenseResult(condensedTurnIds: condensed, journalDays: days);
  }

  static String _str(Object? v) {
    if (v == null) return '';
    if (v is List) return v.map((e) => '$e'.trim()).where((e) => e.isNotEmpty).join('; ');
    return '$v'.trim();
  }

  static List<String> _strings(Object? v) {
    if (v is List) return [for (final e in v) if ('$e'.trim().isNotEmpty) '$e'.trim()];
    if (v is String && v.trim().isNotEmpty) return [v.trim()];
    return const [];
  }

  Future<List<int>> _condense(String roomId) async {
    final turns = await store.listTurns(roomId, excludeFailed: true);
    if (turns.length <= windowTurns) return const [];
    final outside = turns.sublist(0, turns.length - windowTurns);
    final pending = <int, Turn>{};
    for (final t in outside) {
      if (await store.summaryForTurn(t.id) == null) pending[t.id] = t;
    }
    if (pending.isEmpty) return const [];
    final input = StringBuffer('Condense these ${pending.length} turn(s):\n');
    for (final t in pending.values) {
      input
        ..writeln()
        ..writeln('${verbatimLabel(t.id)} ${t.role}/${t.voice}/${t.model}/${t.created.toUtc().toIso8601String()}')
        ..writeln(t.content);
    }
    final json = await _invokeFor(roomId)(const CondenseTurnsPart(), input.toString(), const []);
    final raw = json['summaries'];
    if (raw is! List) return const [];
    final stored = <int>[];
    for (final item in raw) {
      if (item is! Map) continue;
      final idRaw = item['turnId'];
      final id = idRaw is num ? idRaw.toInt() : int.tryParse('${idRaw ?? ''}');
      if (id == null || stored.contains(id)) continue;
      final turn = pending[id];
      if (turn == null) continue;
      await store.addSummary(
        TurnSummary.fromJson(<String, dynamic>{
          'id': 0,
          'roomId': roomId,
          'turnId': id,
          'consensus': _str(item['consensus']),
          'decisions': _str(item['decisions']),
          'status': _str(item['status']),
          'openPoints': _strings(item['openPoints']),
          'tags': _strings(item['tags']),
          'created': turn.created.toUtc().toIso8601String(),
        }),
      );
      stored.add(id);
    }
    return stored;
  }

  Future<List<DateTime>> _rollUp(String roomId, DateTime now) async {
    final today = dayKey(now);
    final byDay = <String, List<TurnSummary>>{};
    for (final s in await store.listSummaries(roomId)) {
      byDay.putIfAbsent(dayKey(s.created), () => <TurnSummary>[]).add(s);
    }
    final days = byDay.keys.where((d) => d.compareTo(today) < 0).toList()..sort();
    final written = <DateTime>[];
    for (final day in days) {
      if (await store.journalFor(roomId, day) != null) continue;
      final input = StringBuffer('Write the journal of $day from these condensed summaries:\n');
      for (final s in byDay[day]!) {
        input
          ..writeln()
          ..writeln(condensedLabel(s.turnId))
          ..writeln(renderSummaryText(s));
      }
      final json = await _invokeFor(roomId)(const JournalPart(), input.toString(), const []);
      final content = _str(json['journal']);
      if (content.isEmpty) continue;
      await store.upsertJournal(roomId: roomId, day: day, content: content);
      final parsed = DateTime.parse(day);
      written.add(DateTime.utc(parsed.year, parsed.month, parsed.day));
    }
    return written;
  }
}
