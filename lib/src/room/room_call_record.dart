/// Persistent records of voice calls in the commando room: one record per call
/// with route, model, tokens, cost, duration, error and the redacted request,
/// plus usage totals per call, room and day.
library;

/// Number of days call records are kept at least.
const int kCallRecordRetentionDays = 30;

final DateTime _epoch = DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);

/// The retention cutoff for [nowUtc]: records created strictly before it may be pruned.
DateTime callRecordRetentionCutoff(DateTime nowUtc) =>
    nowUtc.toUtc().subtract(const Duration(days: kCallRecordRetentionDays));

/// The UTC day of [t] as `yyyy-mm-dd`, zero padded.
String callRecordDayKey(DateTime t) {
  final d = t.toUtc();
  String two(int n) => n.toString().padLeft(2, '0');
  return '${d.year.toString().padLeft(4, '0')}-${two(d.month)}-${two(d.day)}';
}

int _int(Object? v) {
  if (v is int) return v;
  if (v is num) return v.toInt();
  if (v is String) return int.tryParse(v.trim()) ?? 0;
  return 0;
}

int? _intOrNull(Object? v) {
  if (v == null) return null;
  if (v is int) return v;
  if (v is num) return v.toInt();
  if (v is String) return int.tryParse(v.trim());
  return null;
}

double? _doubleOrNull(Object? v) {
  if (v == null) return null;
  if (v is num) return v.toDouble();
  if (v is String) return double.tryParse(v.trim());
  return null;
}

String _str(Object? v) => v == null ? '' : '$v';

/// One stored voice call: room, turn, voice, route, model, tokens, cost, duration, error and the redacted assembled request.
class RoomCallRecord {
  /// Creates a record; [id] 0 means not stored yet, an epoch [created] lets the store assign now.
  const RoomCallRecord({
    this.id = 0,
    required this.roomId,
    this.turnId,
    required this.voice,
    this.route = '',
    this.model = '',
    this.inputTokens = 0,
    this.outputTokens = 0,
    this.costUsd,
    this.durationMs = 0,
    this.error = '',
    this.request = '',
    required this.created,
  });

  /// Id assigned by the store (0 means not stored yet).
  final int id;

  /// The room of the call.
  final String roomId;

  /// The turn the call produced or belongs to; null for background calls such as the condenser.
  final int? turnId;

  /// The voice id.
  final String voice;

  /// The `providerId:model` route label ('' when none).
  final String route;

  /// The provider model id.
  final String model;

  /// Input tokens of the call.
  final int inputTokens;

  /// Billable output tokens of the call.
  final int outputTokens;

  /// Cost in USD; null when unknown.
  final double? costUsd;

  /// Wall time of the call in milliseconds.
  final int durationMs;

  /// Error text ('' means success).
  final String error;

  /// The full redacted assembled request ('' in list results).
  final String request;

  /// When the call was recorded (UTC; epoch means unset).
  final DateTime created;

  /// True when the call failed.
  bool get failed => error.isNotEmpty;

  /// A copy with [id], [request] and [created] replaced (null keeps the current value).
  RoomCallRecord copyWith({int? id, String? request, DateTime? created}) => RoomCallRecord(
    id: id ?? this.id,
    roomId: roomId,
    turnId: turnId,
    voice: voice,
    route: route,
    model: model,
    inputTokens: inputTokens,
    outputTokens: outputTokens,
    costUsd: costUsd,
    durationMs: durationMs,
    error: error,
    request: request ?? this.request,
    created: created ?? this.created,
  );

  /// A copy without the request body.
  RoomCallRecord withoutRequest() => copyWith(request: '');

  /// JSON representation; `request` only appears when [includeRequest] is true.
  Map<String, Object?> toJson({bool includeRequest = true}) => {
    'id': id,
    'room': roomId,
    'turnId': turnId,
    'voice': voice,
    'route': route,
    'model': model,
    'inputTokens': inputTokens,
    'outputTokens': outputTokens,
    'costUsd': costUsd,
    'durationMs': durationMs,
    'error': error,
    'created': created.toUtc().toIso8601String(),
    if (includeRequest) 'request': request,
  };

  /// Parses a record tolerantly: missing ints become 0, a missing turnId stays null, a bad created becomes epoch.
  factory RoomCallRecord.fromJson(Map<String, dynamic> json) {
    final rawCreated = json['created'];
    return RoomCallRecord(
      id: _int(json['id']),
      roomId: _str(json['room'] ?? json['roomId']),
      turnId: _intOrNull(json['turnId']),
      voice: _str(json['voice']),
      route: _str(json['route']),
      model: _str(json['model']),
      inputTokens: _int(json['inputTokens']),
      outputTokens: _int(json['outputTokens']),
      costUsd: _doubleOrNull(json['costUsd']),
      durationMs: _int(json['durationMs']),
      error: _str(json['error']),
      request: _str(json['request']),
      created: (rawCreated == null ? null : DateTime.tryParse('$rawCreated'.trim()))?.toUtc() ?? _epoch,
    );
  }
}

/// Summed usage of a set of calls: count, tokens, known cost and the number of calls with unknown cost.
class RoomUsageTotals {
  /// Creates totals.
  const RoomUsageTotals({
    required this.calls,
    required this.inputTokens,
    required this.outputTokens,
    required this.costUsd,
    required this.unknownCostCalls,
  });

  /// Totals of no calls.
  const RoomUsageTotals.zero() : calls = 0, inputTokens = 0, outputTokens = 0, costUsd = 0, unknownCostCalls = 0;

  /// Number of calls.
  final int calls;

  /// Summed input tokens.
  final int inputTokens;

  /// Summed output tokens.
  final int outputTokens;

  /// Sum of the known costs in USD.
  final double costUsd;

  /// Number of calls whose cost is unknown.
  final int unknownCostCalls;

  /// New totals with [r] added.
  RoomUsageTotals add(RoomCallRecord r) => RoomUsageTotals(
    calls: calls + 1,
    inputTokens: inputTokens + r.inputTokens,
    outputTokens: outputTokens + r.outputTokens,
    costUsd: costUsd + (r.costUsd ?? 0),
    unknownCostCalls: unknownCostCalls + (r.costUsd == null ? 1 : 0),
  );

  /// JSON representation.
  Map<String, Object?> toJson() => {
    'calls': calls,
    'inputTokens': inputTokens,
    'outputTokens': outputTokens,
    'costUsd': costUsd,
    'unknownCostCalls': unknownCostCalls,
  };
}

/// The result of a usage query: per-call rows (oldest first, no request) plus totals per room, per day and overall.
class RoomUsage {
  /// Creates a usage result.
  const RoomUsage({required this.calls, required this.byRoom, required this.byDay, required this.total});

  /// The per-call rows, oldest first, request stripped.
  final List<RoomCallRecord> calls;

  /// Totals keyed by room id.
  final Map<String, RoomUsageTotals> byRoom;

  /// Totals keyed by the UTC day `yyyy-mm-dd` of created.
  final Map<String, RoomUsageTotals> byDay;

  /// The overall totals.
  final RoomUsageTotals total;

  /// Builds rows and totals from [records].
  static RoomUsage fromRecords(Iterable<RoomCallRecord> records) {
    final rows = [for (final r in records) r.withoutRequest()]
      ..sort((a, b) {
        final c = a.created.compareTo(b.created);
        return c != 0 ? c : a.id.compareTo(b.id);
      });
    final byRoom = <String, RoomUsageTotals>{};
    final byDay = <String, RoomUsageTotals>{};
    var total = const RoomUsageTotals.zero();
    for (final r in rows) {
      byRoom[r.roomId] = (byRoom[r.roomId] ?? const RoomUsageTotals.zero()).add(r);
      final day = callRecordDayKey(r.created);
      byDay[day] = (byDay[day] ?? const RoomUsageTotals.zero()).add(r);
      total = total.add(r);
    }
    return RoomUsage(
      calls: List<RoomCallRecord>.unmodifiable(rows),
      byRoom: Map.unmodifiable(byRoom),
      byDay: Map.unmodifiable(byDay),
      total: total,
    );
  }

  /// JSON representation.
  Map<String, Object?> toJson() => {
    'calls': [for (final r in calls) r.toJson(includeRequest: false)],
    'byRoom': {for (final e in byRoom.entries) e.key: e.value.toJson()},
    'byDay': {for (final e in byDay.entries) e.key: e.value.toJson()},
    'total': total.toJson(),
  };
}
