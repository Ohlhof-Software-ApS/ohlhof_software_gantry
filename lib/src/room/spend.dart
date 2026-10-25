/// Spend model of the room: one entry per AI call (room voice calls and Gantry
/// run calls), the cost fallback chain and the period totals per day, ISO week
/// and month, split by source, model and workspace.
library;

import 'package:ohlhof_software_ai_core/usage.dart';

import 'room_call_record.dart';

/// The sources a spend entry can come from.
abstract final class SpendSource {
  /// A room voice call (from a call record).
  static const String room = 'room';

  /// A Gantry run call (from a call_finished event).
  static const String run = 'run';

  /// Every source.
  static const List<String> all = [room, run];
}

/// The period a spend aggregation groups by.
enum SpendGroup {
  /// One period per calendar day.
  day,

  /// One period per ISO week.
  week,

  /// One period per calendar month.
  month;

  /// The group named by [raw] (trimmed, case-insensitive), or null when unknown.
  static SpendGroup? tryParse(String raw) {
    final v = raw.trim().toLowerCase();
    for (final g in values) {
      if (g.name == v) return g;
    }
    return null;
  }
}

/// The default time converter of the spend periods: the server's local time zone.
DateTime spendLocalTime(DateTime t) => t.toLocal();

String _two(int n) => n.toString().padLeft(2, '0');

String _four(int n) => n.toString().padLeft(4, '0');

({int year, int week}) _isoWeek(DateTime local) {
  final date = DateTime.utc(local.year, local.month, local.day);
  final thursday = date.add(Duration(days: 4 - date.weekday));
  final dayOfYear = thursday.difference(DateTime.utc(thursday.year, 1, 1)).inDays + 1;
  return (year: thursday.year, week: (dayOfYear - 1) ~/ 7 + 1);
}

/// The period key of [t] for [g] in the zone of [toLocal] (default `spendLocalTime`): `yyyy-mm-dd`, `YYYY-Www` or `yyyy-mm`.
String spendPeriodKey(DateTime t, SpendGroup g, {DateTime Function(DateTime)? toLocal}) {
  final l = (toLocal ?? spendLocalTime)(t);
  switch (g) {
    case SpendGroup.day:
      return '${_four(l.year)}-${_two(l.month)}-${_two(l.day)}';
    case SpendGroup.week:
      final w = _isoWeek(l);
      return '${_four(w.year)}-W${_two(w.week)}';
    case SpendGroup.month:
      return '${_four(l.year)}-${_two(l.month)}';
  }
}

/// The start of the period of [t] for [g] in the converted zone: midnight, the Monday of the ISO week or the first of the month.
DateTime spendPeriodStart(DateTime t, SpendGroup g, {DateTime Function(DateTime)? toLocal}) {
  final l = (toLocal ?? spendLocalTime)(t);
  DateTime make(int y, int m, int d) => l.isUtc ? DateTime.utc(y, m, d) : DateTime(y, m, d);
  switch (g) {
    case SpendGroup.day:
      return make(l.year, l.month, l.day);
    case SpendGroup.week:
      return make(l.year, l.month, l.day - (l.weekday - 1));
    case SpendGroup.month:
      return make(l.year, l.month, 1);
  }
}

/// The cost of one call: USD (null when unknown) and whether it was computed instead of recorded.
typedef SpendCost = ({double? costUsd, bool computed});

/// The cost of a call: the [recorded] value when known, else computed from [prices] (machine-merged), else from the built-in prices; output plus thoughts are priced as output.
SpendCost priceSpend({
  double? recorded,
  required String model,
  required int inputTokens,
  required int outputTokens,
  int thoughtsTokens = 0,
  PriceTable? prices,
}) {
  if (recorded != null && recorded.isFinite) return (costUsd: recorded, computed: false);
  final usage = CallUsage(
    provider: '',
    model: model,
    inputTokens: inputTokens,
    outputTokens: outputTokens,
    thoughtsTokens: thoughtsTokens,
    durationMs: 0,
  );
  final tables = <PriceTable>[?prices, PriceTable.defaults()];
  for (final table in tables) {
    try {
      final c = table.costUsd(usage);
      if (c != null && c.isFinite) return (costUsd: c, computed: true);
    } catch (_) {
      // An unpriceable usage falls through to the next table.
    }
  }
  return (costUsd: null, computed: true);
}

/// The workspace of a room id: the part after `ws-`, '' otherwise.
String roomWorkspace(String roomId) => roomId.startsWith('ws-') ? roomId.substring(3) : '';

/// One AI call in the spend history: a room voice call or a Gantry run call.
class SpendEntry {
  /// Creates an entry.
  const SpendEntry({
    required this.id,
    required this.time,
    required this.source,
    this.workspace = '',
    this.roomId = '',
    this.runId = '',
    this.turnId,
    this.role = '',
    this.step = '',
    this.model = '',
    this.route = '',
    this.inputTokens = 0,
    this.outputTokens = 0,
    this.costUsd,
    this.costComputed = false,
    this.durationMs = 0,
    this.ok = true,
    this.error = '',
  });

  /// Unique within its source: `call:recordId` or `runId#seq`.
  final String id;

  /// When the call happened (UTC).
  final DateTime time;

  /// A `SpendSource` value.
  final String source;

  /// The workspace ('' when none).
  final String workspace;

  /// The room id ('' for runs).
  final String roomId;

  /// The run id ('' for room calls).
  final String runId;

  /// The turn of a room call (null for background calls and runs).
  final int? turnId;

  /// The voice id of a room call or the step role of a run call.
  final String role;

  /// The run step type ('' for room calls).
  final String step;

  /// The provider model id.
  final String model;

  /// The `providerId:model` route label.
  final String route;

  /// Input tokens.
  final int inputTokens;

  /// Billable output tokens (thoughts included).
  final int outputTokens;

  /// Cost in USD; null when unknown.
  final double? costUsd;

  /// True when the cost was computed from a price table instead of recorded.
  final bool costComputed;

  /// Wall time in milliseconds (0 when unknown).
  final int durationMs;

  /// False for a failed call.
  final bool ok;

  /// Error text ('' on success).
  final String error;

  /// The entry of room call record [r]; the recorded cost wins, else it is computed from [prices].
  factory SpendEntry.fromCallRecord(RoomCallRecord r, {PriceTable? prices}) {
    final cost = priceSpend(
      recorded: r.costUsd,
      model: r.model,
      inputTokens: r.inputTokens,
      outputTokens: r.outputTokens,
      prices: prices,
    );
    return SpendEntry(
      id: 'call:${r.id}',
      time: r.created.toUtc(),
      source: SpendSource.room,
      workspace: roomWorkspace(r.roomId),
      roomId: r.roomId,
      turnId: r.turnId,
      role: r.voice,
      model: r.model,
      route: r.route,
      inputTokens: r.inputTokens,
      outputTokens: r.outputTokens,
      costUsd: cost.costUsd,
      costComputed: cost.computed,
      durationMs: r.durationMs,
      ok: !r.failed,
      error: r.error,
    );
  }

  /// JSON representation (time as ISO-8601 UTC).
  Map<String, Object?> toJson() => {
    'id': id,
    'time': time.toUtc().toIso8601String(),
    'source': source,
    'workspace': workspace,
    'roomId': roomId,
    'runId': runId,
    'turnId': turnId,
    'role': role,
    'step': step,
    'model': model,
    'route': route,
    'inputTokens': inputTokens,
    'outputTokens': outputTokens,
    'costUsd': costUsd,
    'costComputed': costComputed,
    'durationMs': durationMs,
    'ok': ok,
    'error': error,
  };
}

/// Summed spend of a set of entries; unknown costs are counted, never summed.
class SpendTotals {
  /// Number of calls.
  int calls = 0;

  /// Summed input tokens.
  int inputTokens = 0;

  /// Summed billable output tokens.
  int outputTokens = 0;

  /// Sum of the known costs (recorded plus computed).
  double costUsd = 0;

  /// Calls whose known cost was computed.
  int computedCostCalls = 0;

  /// Calls whose cost is unknown.
  int unknownCostCalls = 0;

  /// Summed duration in milliseconds.
  int durationMs = 0;

  /// Adds [e].
  void add(SpendEntry e) {
    calls++;
    inputTokens += e.inputTokens;
    outputTokens += e.outputTokens;
    durationMs += e.durationMs;
    final c = e.costUsd;
    if (c == null) {
      unknownCostCalls++;
    } else {
      costUsd += c;
      if (e.costComputed) computedCostCalls++;
    }
  }

  /// JSON representation.
  Map<String, Object?> toJson() => {
    'calls': calls,
    'inputTokens': inputTokens,
    'outputTokens': outputTokens,
    'costUsd': costUsd,
    'computedCostCalls': computedCostCalls,
    'unknownCostCalls': unknownCostCalls,
    'durationMs': durationMs,
  };
}

/// The totals of one period with splits by source, model and workspace.
class SpendPeriod {
  /// Creates an empty period.
  SpendPeriod({required this.key, required this.start});

  /// The period key (`yyyy-mm-dd`, `YYYY-Www` or `yyyy-mm`).
  final String key;

  /// The start of the period.
  final DateTime start;

  /// The totals of the period.
  final SpendTotals total = SpendTotals();

  /// Totals by source.
  final Map<String, SpendTotals> bySource = {};

  /// Totals by model (an empty model is keyed `unknown`).
  final Map<String, SpendTotals> byModel = {};

  /// Totals by workspace (no workspace is keyed '').
  final Map<String, SpendTotals> byWorkspace = {};

  /// Adds [e] to the total and every split.
  void add(SpendEntry e) {
    total.add(e);
    bySource.putIfAbsent(e.source, SpendTotals.new).add(e);
    byModel.putIfAbsent(e.model.isEmpty ? 'unknown' : e.model, SpendTotals.new).add(e);
    byWorkspace.putIfAbsent(e.workspace, SpendTotals.new).add(e);
  }

  static Map<String, Object?> _sorted(Map<String, SpendTotals> m) {
    final keys = m.keys.toList()..sort();
    return {for (final k in keys) k: m[k]!.toJson()};
  }

  /// JSON representation with sorted split keys.
  Map<String, Object?> toJson() => {
    'key': key,
    'start': start.toIso8601String(),
    'total': total.toJson(),
    'bySource': _sorted(bySource),
    'byModel': _sorted(byModel),
    'byWorkspace': _sorted(byWorkspace),
  };
}

/// One period per key of [entries] for [group], ascending by key, each with all splits filled.
List<SpendPeriod> aggregateSpend(
  Iterable<SpendEntry> entries,
  SpendGroup group, {
  DateTime Function(DateTime)? toLocal,
}) {
  final byKey = <String, SpendPeriod>{};
  for (final e in entries) {
    final key = spendPeriodKey(e.time, group, toLocal: toLocal);
    byKey
        .putIfAbsent(key, () => SpendPeriod(key: key, start: spendPeriodStart(e.time, group, toLocal: toLocal)))
        .add(e);
  }
  final keys = byKey.keys.toList()..sort();
  return [for (final k in keys) byKey[k]!];
}

/// The totals of all [entries].
SpendTotals totalOf(Iterable<SpendEntry> entries) {
  final t = SpendTotals();
  for (final e in entries) {
    t.add(e);
  }
  return t;
}
