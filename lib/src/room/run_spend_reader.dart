import 'dart:io';

import 'package:ohlhof_software_ai_core/usage.dart';

import '../events/run_event.dart';
import '../events/run_folder.dart';
import '../server/run_queue.dart';
import 'spend.dart';

final RegExp _folderStamp = RegExp(r'^\d{4}-\d{2}-\d{2}_\d{4}_');

int _int(Object? v) {
  if (v is int) return v;
  if (v is num) return v.toInt();
  if (v is String) return int.tryParse(v.trim()) ?? double.tryParse(v.trim())?.toInt() ?? 0;
  return 0;
}

double? _doubleOrNull(Object? v) {
  double? d;
  if (v is num) d = v.toDouble();
  if (v is String) d = double.tryParse(v.trim());
  return d != null && d.isFinite ? d : null;
}

String _str(Object? v) => v == null ? '' : '$v'.trim();

/// Read-only reader of the call_finished events of every run folder below `home/runs`, cached per run folder by the events.jsonl modification time.
class RunSpendReader {
  /// Creates the reader; [prices] default to the built-in prices, [queue] to a `RunQueue` over [home].
  RunSpendReader({required this.home, PriceTable? prices, RunQueue? queue})
    : prices = prices ?? PriceTable.defaults(),
      queue = queue ?? RunQueue(home: home);

  /// The Gantry home.
  final String home;

  /// Prices for calls without a recorded cost (machine-merged in production).
  final PriceTable prices;

  /// The run queue used for the workspace of a run.
  final RunQueue queue;

  final Map<String, (DateTime, List<SpendEntry>)> _cache = {};

  int _folderReads = 0;

  /// How often an events.jsonl was actually parsed (test hook for the cache).
  int get folderReads => _folderReads;

  /// The run entries with time in [from] (inclusive) to [to] (exclusive), newest first; broken folders are skipped.
  Future<List<SpendEntry>> entries({DateTime? from, DateTime? to}) async {
    final dir = Directory(RunFolder.runsDirOf(home));
    if (!dir.existsSync()) return <SpendEntry>[];
    final out = <SpendEntry>[];
    List<FileSystemEntity> children;
    try {
      children = dir.listSync();
    } catch (_) {
      return <SpendEntry>[];
    }
    for (final child in children) {
      if (child is! Directory) continue;
      final segments = child.uri.pathSegments.where((s) => s.isNotEmpty).toList();
      if (segments.isEmpty) continue;
      final runId = segments.last;
      if (runId.startsWith('.')) continue;
      try {
        final events = File('${child.path}/events.jsonl');
        if (!events.existsSync()) continue;
        final mtime = events.lastModifiedSync();
        if (from != null && mtime.isBefore(from)) continue;
        final cached = _cache[runId];
        List<SpendEntry> list;
        if (cached != null && cached.$1 == mtime) {
          list = cached.$2;
        } else {
          list = await _read(runId);
          _cache[runId] = (mtime, list);
          _folderReads++;
        }
        for (final e in list) {
          if (from != null && e.time.isBefore(from)) continue;
          if (to != null && !e.time.isBefore(to)) continue;
          out.add(e);
        }
      } catch (_) {
        // A broken run folder is skipped.
      }
    }
    out.sort((a, b) {
      final c = b.time.compareTo(a.time);
      return c != 0 ? c : b.id.compareTo(a.id);
    });
    return out;
  }

  Future<List<SpendEntry>> _read(String runId) async {
    final folder = await RunFolder.open(home, runId);
    final workspace = _workspaceOf(runId);
    return [
      for (final e in folder.readEvents())
        if (e.type == RunEventType.callFinished) _entryOf(e, runId, workspace),
    ];
  }

  String _workspaceOf(String runId) {
    try {
      final ws = queue.summary(runId)?.workspace ?? '';
      if (ws.isNotEmpty) return ws;
    } catch (_) {
      // Fall back to the folder name.
    }
    if (!_folderStamp.hasMatch(runId)) return '';
    final rest = runId.substring(16);
    final idx = rest.indexOf('_');
    return idx <= 0 ? '' : rest.substring(0, idx);
  }

  SpendEntry _entryOf(RunEvent e, String runId, String workspace) {
    final d = e.data;
    final input = _int(d['inputTokens']);
    final output = _int(d['outputTokens']);
    final thoughts = _int(d['thoughtsTokens']);
    final ok = d['ok'] != false;
    final recorded = _doubleOrNull(d['costUsd']);
    var model = _str(d['model']);
    final route = _str(d['route']);
    if (model.isEmpty) {
      final i = route.indexOf(':');
      if (i >= 0) model = route.substring(i + 1);
    }
    var role = _str(d['role']);
    if (role.isEmpty) role = _str(d['stage']);
    if (role.isEmpty) role = e.step ?? '';
    final SpendCost cost;
    if (!ok && recorded == null && input == 0 && output == 0 && thoughts == 0) {
      cost = (costUsd: 0.0, computed: true);
    } else {
      cost = priceSpend(
        recorded: recorded,
        model: model,
        inputTokens: input,
        outputTokens: output,
        thoughtsTokens: thoughts,
        prices: prices,
      );
    }
    return SpendEntry(
      id: '$runId#${e.seq}',
      time: e.ts.toUtc(),
      source: SpendSource.run,
      workspace: workspace,
      runId: runId,
      role: role,
      step: e.step ?? '',
      model: model,
      route: route,
      inputTokens: input,
      outputTokens: output + thoughts,
      costUsd: cost.costUsd,
      costComputed: cost.computed,
      durationMs: _int(d['durationMs']),
      ok: ok,
      error: d['error'] == null ? '' : '${d['error']}',
    );
  }
}
