import 'package:ohlhof_software_ai_core/usage.dart';

import 'room_call_record.dart';
import 'room_store.dart';
import 'run_spend_reader.dart';
import 'spend.dart';

/// The JSON source key of room voice entries.
const String kSpendJsonSourceRoom = 'room';

/// The JSON source key of Gantry run entries.
const String kSpendJsonSourceRuns = 'runs';

/// The workspace key rendered for entries without a workspace.
const String kSpendNoWorkspace = '(none)';

/// The model key rendered for entries without a model.
const String kSpendUnknownModel = '(unknown)';

class _Totals {
  int calls = 0;
  int inputTokens = 0;
  int outputTokens = 0;
  double costUsd = 0;
  int computedCostCalls = 0;
  int unknownCostCalls = 0;
  int durationMs = 0;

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

class _Bucket {
  final _Totals total = _Totals();
  final Map<String, _Totals> bySource = {kSpendJsonSourceRoom: _Totals(), kSpendJsonSourceRuns: _Totals()};
  final Map<String, _Totals> byModel = {};
  final Map<String, _Totals> byWorkspace = {};

  void add(SpendEntry e) {
    total.add(e);
    bySource.putIfAbsent(_sourceKey(e), _Totals.new).add(e);
    final model = e.model.trim().isEmpty ? kSpendUnknownModel : e.model;
    byModel.putIfAbsent(model, _Totals.new).add(e);
    final ws = e.workspace.trim().isEmpty ? kSpendNoWorkspace : e.workspace;
    byWorkspace.putIfAbsent(ws, _Totals.new).add(e);
  }

  static Map<String, Object?> _sorted(Map<String, _Totals> m) {
    final keys = m.keys.toList()..sort();
    return {for (final k in keys) k: m[k]!.toJson()};
  }

  Map<String, Object?> toJson() => {
    'total': total.toJson(),
    'bySource': {for (final e in bySource.entries) e.key: e.value.toJson()},
    'byModel': _sorted(byModel),
    'byWorkspace': _sorted(byWorkspace),
  };
}

String _sourceKey(SpendEntry e) => e.source == SpendSource.room ? kSpendJsonSourceRoom : kSpendJsonSourceRuns;

String _two(int n) => n.toString().padLeft(2, '0');

String _date(DateTime d) => '${d.year.toString().padLeft(4, '0')}-${_two(d.month)}-${_two(d.day)}';

/// The period key of [t] for [group] in the server's local time zone: `yyyy-mm-dd`, the Monday `yyyy-mm-dd` of the week, or `yyyy-mm`.
String spendApiPeriodKey(DateTime t, SpendGroup group) {
  final l = t.toLocal();
  return switch (group) {
    SpendGroup.day => _date(l),
    SpendGroup.week => _date(DateTime(l.year, l.month, l.day - (l.weekday - 1))),
    SpendGroup.month => '${l.year.toString().padLeft(4, '0')}-${_two(l.month)}',
  };
}

/// Combines room call records and Gantry run entries into one spend history with period totals and paged items.
class SpendService {
  /// Creates the service; [runs] null means room-only spend, [prices] default to the built-in prices.
  SpendService({required this.store, this.runs, PriceTable? prices}) : prices = prices ?? PriceTable.defaults();

  /// The room store holding the call records.
  final RoomStore store;

  /// The run-folder spend reader (null = no run entries).
  final RunSpendReader? runs;

  /// Prices for room records without a recorded cost (machine-merged in production).
  final PriceTable prices;

  SpendEntry _roomEntry(RoomCallRecord r) {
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
      costComputed: cost.costUsd != null && cost.computed,
      durationMs: r.durationMs,
      ok: !r.failed,
      error: r.error,
    );
  }

  /// All entries with time in [from] (inclusive) to [to] (exclusive), newest first (ties keep room before runs and their own order).
  Future<List<SpendEntry>> entries({DateTime? from, DateTime? to}) async {
    final out = <SpendEntry>[];
    for (final r in await store.listCallRecords()) {
      final t = r.created.toUtc();
      if (from != null && t.isBefore(from)) continue;
      if (to != null && !t.isBefore(to)) continue;
      out.add(_roomEntry(r));
    }
    final reader = runs;
    if (reader != null) out.addAll(await reader.entries(from: from, to: to));
    final indexed = [for (var i = 0; i < out.length; i++) (i, out[i])];
    indexed.sort((a, b) {
      final c = b.$2.time.compareTo(a.$2.time);
      return c != 0 ? c : a.$1.compareTo(b.$1);
    });
    return [for (final e in indexed) e.$2];
  }

  /// The JSON of GET /room/spend: totals per period (ascending) split by source, model and workspace plus the overall total; [group] is day, week or month (else ArgumentError).
  Future<Map<String, Object?>> totalsJson({DateTime? from, DateTime? to, required String group}) async {
    final g = SpendGroup.tryParse(group);
    if (g == null) throw ArgumentError('group must be day, week or month, got "$group"');
    final list = await entries(from: from, to: to);
    final periods = <String, _Bucket>{};
    final total = _Bucket();
    for (final e in list) {
      periods.putIfAbsent(spendApiPeriodKey(e.time, g), _Bucket.new).add(e);
      total.add(e);
    }
    final keys = periods.keys.toList()..sort();
    return {
      'from': from?.toUtc().toIso8601String(),
      'to': to?.toUtc().toIso8601String(),
      'group': g.name,
      'periods': [
        for (final k in keys) {'period': k, ...periods[k]!.toJson()},
      ],
      'total': total.toJson(),
    };
  }

  /// The JSON of one item of GET /room/spend/items.
  static Map<String, Object?> itemJson(SpendEntry e) {
    final room = e.source == SpendSource.room;
    return {
      'time': e.time.toUtc().toIso8601String(),
      'source': _sourceKey(e),
      'workspace': e.workspace,
      'roomId': room ? e.roomId : null,
      'runId': room ? null : e.runId,
      'turnId': e.turnId,
      'role': e.role,
      'step': e.step,
      'model': e.model,
      'inputTokens': e.inputTokens,
      'outputTokens': e.outputTokens,
      'costUsd': e.costUsd,
      'computed': e.costComputed,
      'durationMs': e.durationMs,
      'ok': e.ok,
    };
  }

  /// The JSON of GET /room/spend/items: entries newest first from [offset], at most [limit] (1..500), with total and nextOffset (null when no more).
  Future<Map<String, Object?>> itemsJson({DateTime? from, DateTime? to, int offset = 0, int limit = 50}) async {
    final o = offset < 0 ? 0 : offset;
    final l = limit < 1 ? 1 : (limit > 500 ? 500 : limit);
    final list = await entries(from: from, to: to);
    final page = o >= list.length ? const <SpendEntry>[] : list.sublist(o, o + l > list.length ? list.length : o + l);
    final next = o + page.length;
    return {
      'items': [for (final e in page) itemJson(e)],
      'total': list.length,
      'offset': o,
      'limit': l,
      'nextOffset': next < list.length && page.isNotEmpty ? next : null,
    };
  }
}
