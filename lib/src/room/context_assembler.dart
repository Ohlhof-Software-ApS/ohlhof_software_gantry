import 'dart:io';

import 'room_models.dart';
import 'room_store.dart';
import 'voice_config.dart';

/// Number of most recent turns the condenser leaves uncondensed; older turns get M1 summaries ahead of time for the full-context fallback.
const int kM0WindowTurns = 10;

/// Default token budget of the FTS-selected M1/M2 items of one summary-policy call.
const int kDefaultMemoryBudgetTokens = 4000;

/// Default token budget of the turns of one full-context call (mirrors the room.yaml default of `fullContextBudget`).
const int kAssemblerFullContextBudgetTokens = 300000;

/// Label of the last lead answer given to a voice with memory policy none.
const String kLastLeadAnswerLabel = '[last lead answer]';

/// Label of the action-state item of an assembled context.
const String kActionStateLabel = '[action state]';

/// Label of the note naming the older turns a full-context call left out.
const String kOmittedLabel = '[omitted]';

/// Max chars of the short target of an action-state line.
const int kActionTargetMaxChars = 80;

/// Maximum number of query terms [buildFtsQuery] keeps.
const int kFtsMaxTerms = 12;

/// Rough token estimate of [text]: chars / 4, rounded up.
int estimateTokens(String text) => (text.length + 3) ~/ 4;

/// The provenance label of a verbatim turn, e.g. `[verbatim t143]`.
String verbatimLabel(int turnId) => '[verbatim t$turnId]';

/// The provenance label of a condensed turn summary, e.g. `[condensed t87]`.
String condensedLabel(int turnId) => '[condensed t$turnId]';

/// The UTC day of [day] as `yyyy-mm-dd`.
String dayKey(DateTime day) {
  final d = day.toUtc();
  String two(int n) => n.toString().padLeft(2, '0');
  return '${d.year.toString().padLeft(4, '0')}-${two(d.month)}-${two(d.day)}';
}

/// The provenance label of a day journal, e.g. `[journal 2026-10-19]`.
String journalLabel(DateTime day) => '[journal ${dayKey(day)}]';

/// The journal label of a stored day key (falls back to the raw key when it does not parse).
String journalLabelForKey(String day) {
  final parsed = DateTime.tryParse(day.trim());
  return parsed == null ? '[journal ${day.trim()}]' : journalLabel(DateTime.utc(parsed.year, parsed.month, parsed.day));
}

/// The provenance label of opened file content, e.g. `[artefact path:line]`.
String artefactLabel(String path, int line) => '[artefact $path:$line]';

DateTime _toLocal(DateTime d) => d.toLocal();

/// The instant rendered as `yyyy-MM-dd HH:mm ZONE` in server time (default `toLocal`), e.g. `2026-10-21 14:41 CEST`.
String formatServerTime(DateTime instant, {DateTime Function(DateTime)? toServerTime}) {
  final d = (toServerTime ?? _toLocal)(instant);
  String two(int n) => n.toString().padLeft(2, '0');
  final base = '${d.year.toString().padLeft(4, '0')}-${two(d.month)}-${two(d.day)} ${two(d.hour)}:${two(d.minute)}';
  final zone = d.timeZoneName.trim();
  return zone.isEmpty ? base : '$base $zone';
}

String _capitalised(String raw) {
  final s = raw.trim();
  if (s.isEmpty) return '';
  return '${s[0].toUpperCase()}${s.substring(1)}';
}

/// The author of a turn as shown in its prefix: `Frank` for user turns, the capitalised voice for answers, `Tool` (plus the voice) for tool turns.
String turnAuthor(Turn t) {
  final voice = _capitalised(t.voice);
  if (t.role == TurnRole.user) return 'Frank';
  if (t.role == TurnRole.assistant) return voice.isEmpty ? 'Assistant' : voice;
  if (t.role == TurnRole.tool) return voice.isEmpty ? 'Tool' : 'Tool · $voice';
  final role = _capitalised(t.role);
  return role.isEmpty ? 'Unknown' : role;
}

/// The prefix of a turn in an assembled context: id, server time and author, e.g. `[t12 · 2026-10-21 14:41 CEST · Lead]`.
String turnPrefix(Turn t, {DateTime Function(DateTime)? toServerTime}) =>
    '[t${t.id} · ${formatServerTime(t.created, toServerTime: toServerTime)} · ${turnAuthor(t)}]';

/// The short target of an action (path, command line with cwd, run file, run or escalation id, else argv), whitespace collapsed and capped at 80 chars.
String actionShortTarget(RoomAction a) {
  String p(String key) => '${a.params[key] ?? ''}'.trim();
  var raw = '';
  if (a.kind == ActionKind.writeFile) {
    raw = p('path');
  } else if (a.kind == ActionKind.command) {
    final cmd = p('command');
    final cwd = p('cwd');
    raw = cwd.isEmpty ? cmd : '$cmd in $cwd';
  } else if (a.kind == ActionKind.run || a.kind == ActionKind.validate) {
    raw = p('runFile');
  } else if (a.kind == ActionKind.answer) {
    raw = p('escalationId');
  } else if (a.kind == ActionKind.cancel || a.kind == ActionKind.merge) {
    raw = p('runId');
  }
  if (raw.isEmpty) raw = a.argv.join(' ');
  raw = raw.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (raw.length > kActionTargetMaxChars) raw = '${raw.substring(0, kActionTargetMaxChars - 1)}…';
  return raw;
}

/// The time of the last state change of an action: the latest of proposed, approved, executed and rejected.
DateTime actionLastChange(RoomAction a) {
  var latest = a.proposedAt;
  void consider(DateTime? d) {
    if (d != null && d.isAfter(latest)) latest = d;
  }

  consider(a.approvedAt);
  final raw = a.params['approvedAt'];
  if (raw is String) consider(DateTime.tryParse(raw.trim())?.toUtc());
  consider(a.executedAt);
  consider(a.rejectedAt);
  return latest;
}

/// One action-state line from the action record: `#id kind target — status since time`.
String actionStateLine(RoomAction a, {DateTime Function(DateTime)? toServerTime}) {
  final target = actionShortTarget(a);
  final status = a.status.trim().isEmpty ? 'unknown' : a.status.trim();
  final head = target.isEmpty ? '#${a.id} ${a.kind}' : '#${a.id} ${a.kind} $target';
  return '$head — $status since ${formatServerTime(actionLastChange(a), toServerTime: toServerTime)}';
}

/// The memory block appended to the lead system prompt.
const String kLeadMemoryInstructions = '''
## Memory and provenance
Every context item starts with a provenance label:
- [verbatim tN] is the exact text of turn N; verbatim items may be quoted directly.
- [condensed tN] is a condensed summary of turn N. It is blurred memory: phrase that knowledge as such, e.g. "as condensed from t87".
- [journal yyyy-mm-dd] is a day journal rolled up from condensed summaries. It is blurred memory too: phrase it as such, e.g. "according to the journal of 2026-10-19".
- [artefact path:line] is file content that was opened for you.
Before you assert specifics (exact wording, numbers, paths, decisions) that you only know from condensed or journal items, fetch them first: recall(turnId) returns the verbatim turn, open(artefactRef) returns bounded file content.
Every claim keeps its provenance label.''';

/// The lead system prompt note that run ids and run-folder timestamps are UTC.
const String kRunFolderUtcNote =
    'Run ids (yyyy-mm-dd_hhmm prefix) and every timestamp in run folders are UTC; convert with the server time given in your context.';

/// [base] with the memory block ([memoryInstructions] when given, else [kLeadMemoryInstructions]) and then [kRunFolderUtcNote] appended (each only when missing).
String leadSystemPrompt(String base, {String? memoryInstructions}) {
  final memory = memoryInstructions ?? kLeadMemoryInstructions;
  final parts = <String>[
    if (base.trim().isNotEmpty) base.trimRight(),
    if (!base.contains(memory)) memory,
    if (!base.contains(kRunFolderUtcNote)) kRunFolderUtcNote,
  ];
  return parts.join('\n\n');
}

const Set<String> _kStopWords = {
  'the', 'and', 'for', 'are', 'but', 'not', 'you', 'all', 'any', 'can', 'had', 'her', 'was', 'one', 'our', 'out',
  'has', 'his', 'how', 'its', 'let', 'may', 'who', 'did', 'get', 'got', 'use', 'that', 'this', 'with', 'from',
  'have', 'what', 'when', 'where', 'which', 'will', 'would', 'should', 'could', 'about', 'there', 'their', 'them',
  'then', 'than', 'they', 'into', 'your', 'just', 'also', 'some', 'more', 'does', 'been', 'were', 'is', 'why',
  'der', 'die', 'das', 'und', 'ist', 'nicht', 'ein', 'eine', 'einen', 'einem', 'einer', 'mit', 'auf', 'für',
  'von', 'den', 'dem', 'des', 'sich', 'auch', 'wie', 'wir', 'ihr', 'sie', 'aber', 'oder', 'wenn', 'noch',
  'nur', 'bei', 'aus', 'nach', 'zum', 'zur', 'dass', 'hat', 'haben', 'wird', 'sind', 'war', 'kann', 'soll',
};

List<String> _tokens(String text) => text
    .toLowerCase()
    .split(RegExp(r'[^\p{L}\p{N}]+', unicode: true))
    .where((t) => t.isNotEmpty)
    .toList();

/// The full-text query of [prompt]: lower-case word tokens of at least 3 chars without stop words, deduped, the first 12, space-separated.
String buildFtsQuery(String prompt) {
  final seen = <String>{};
  for (final t in _tokens(prompt)) {
    if (t.length < 3 || _kStopWords.contains(t)) continue;
    seen.add(t);
    if (seen.length >= kFtsMaxTerms) break;
  }
  return seen.join(' ');
}

String _words(String key) => key.replaceAllMapped(RegExp(r'([a-z])([A-Z])'), (m) => '${m[1]} ${m[2]!.toLowerCase()}');

String _valueText(Object? v) {
  if (v == null) return '';
  if (v is List) return v.map((e) => '$e'.trim()).where((e) => e.isNotEmpty).join('; ');
  return '$v'.trim();
}

/// The short text lines of an M1 summary (consensus, decisions, status, open points, tags).
String renderSummaryText(TurnSummary summary) {
  const skip = {'id', 'roomId', 'room_id', 'turnId', 'turn_id', 'created', 'day', 'data'};
  final lines = <String>[];
  for (final e in summary.toJson().entries) {
    if (skip.contains(e.key)) continue;
    final text = _valueText(e.value);
    if (text.isEmpty) continue;
    lines.add('${_words(e.key)}: $text');
  }
  return lines.join('\n');
}

void _stderrLog(String message) => stderr.writeln(message);

/// The kinds of a context item.
abstract final class ContextKind {
  /// A verbatim turn (or the last lead answer).
  static const String verbatim = 'verbatim';

  /// A condensed M1 summary.
  static const String condensed = 'condensed';

  /// An M2 day journal.
  static const String journal = 'journal';

  /// Opened file content.
  static const String artefact = 'artefact';

  /// A configured doc.
  static const String doc = 'doc';

  /// The current prompt.
  static const String prompt = 'prompt';

  /// The live state of the room actions proposed in the included turns.
  static const String actionState = 'action_state';
}

/// One provenance-labelled item of an assembled context.
class ContextItem {
  /// Creates an item; [prefix] is an optional line rendered before the label (the turn prefix of the last lead answer).
  const ContextItem({required this.label, required this.text, required this.kind, this.prefix = ''});

  /// The provenance label, e.g. `[verbatim t12]`.
  final String label;

  /// The item text.
  final String text;

  /// A `ContextKind` value.
  final String kind;

  /// A line rendered before the label ('' when none), e.g. `[t12 · 2026-10-21 14:41 CEST · Lead]`.
  final String prefix;

  /// The prefix line (when set), the label, a newline and the text.
  String render() => prefix.isEmpty ? '$label\n$text' : '$prefix\n$label\n$text';
}

/// The layered context of one voice call.
class AssembledContext {
  /// Creates the context.
  const AssembledContext({
    this.verbatim = const [],
    this.memory = const [],
    this.actions = const [],
    this.docs = const [],
    required this.prompt,
    this.memoryTokens = 0,
    this.summarisedTurnIds = const [],
  });

  /// Verbatim items (every turn within the full-context budget, or the last lead answer), oldest first, each carrying its id, time and author prefix.
  final List<ContextItem> verbatim;

  /// Memory items: for policy full the over-budget condensed turns oldest first (plus an `[omitted]` note), for policy summary the FTS-selected M1/M2 items.
  final List<ContextItem> memory;

  /// At most one `[action state]` item read from the action records at assembly time.
  final List<ContextItem> actions;

  /// Configured docs.
  final List<ContextItem> docs;

  /// The current prompt.
  final String prompt;

  /// Estimated tokens of the rendered memory items.
  final int memoryTokens;

  /// Turn ids replaced by their M1 summaries because the full-context budget was exceeded, ascending.
  final List<int> summarisedTurnIds;

  /// One section per item (memory, verbatim, action state, docs), ready for `StructuredRequest.contextSections`.
  List<String> toContextSections() => [
    for (final i in memory) i.render(),
    for (final i in verbatim) i.render(),
    for (final i in actions) i.render(),
    for (final i in docs) i.render(),
  ];

  /// True when a verbatim item carries the label of [turnId].
  bool containsTurn(int turnId) => verbatim.any((i) => i.label == verbatimLabel(turnId));
}

/// Assembles the context of a voice call per memory policy: full gets every turn within the full-context budget (oldest over-budget turns as M1 summaries), summary FTS-selected M1/M2, none only the last lead answer; plus the live action state and docs.
class ContextAssembler {
  /// Creates the assembler over [store]; [toServerTime] converts turn and action times for display (default `toLocal`), [log] receives warnings such as a failed memory search (default stderr).
  ContextAssembler(
    this.store, {
    this.windowTurns = kM0WindowTurns,
    this.budgetTokens = kDefaultMemoryBudgetTokens,
    this.fullContextBudgetTokens = kAssemblerFullContextBudgetTokens,
    this.toServerTime,
    void Function(String message)? log,
  }) : _log = log ?? _stderrLog;

  /// The room store.
  final RoomStore store;

  /// Size of the condenser window (kept for compatibility; policy full sends all turns within the full-context budget).
  final int windowTurns;

  /// Token budget of the FTS-selected M1/M2 items of policy summary.
  final int budgetTokens;

  /// Token budget of the turns of policy full when `assemble` gets no explicit budget.
  final int fullContextBudgetTokens;

  /// Converts an instant to server time for turn prefixes and action lines (null = `toLocal`).
  final DateTime Function(DateTime)? toServerTime;

  final void Function(String message) _log;

  String _prefix(Turn t) => turnPrefix(t, toServerTime: toServerTime);

  /// The context of a call in [roomId] for a voice with [policy] (non-failed turns before [beforeTurnId] when set); [fullContextBudget] overrides the full-context budget, [docLabels] name the docs (default `[doc N]`).
  Future<AssembledContext> assemble({
    required String roomId,
    required VoiceMemoryPolicy policy,
    required String prompt,
    List<String> docs = const [],
    List<String> docLabels = const [],
    String? lastLeadAnswer,
    int? lastLeadTurnId,
    int? beforeTurnId,
    int? fullContextBudget,
  }) async {
    final docItems = [
      for (var i = 0; i < docs.length; i++)
        ContextItem(
          label: i < docLabels.length ? docLabels[i] : '[doc ${i + 1}]',
          text: docs[i],
          kind: ContextKind.doc,
        ),
    ];
    if (policy == VoiceMemoryPolicy.none) {
      final answer = lastLeadAnswer;
      final leadId = lastLeadTurnId;
      final lead = leadId == null ? null : await store.turn(leadId);
      final verbatim = <ContextItem>[];
      if (answer != null && answer.trim().isNotEmpty) {
        verbatim.add(
          ContextItem(
            label: kLastLeadAnswerLabel,
            text: answer,
            kind: ContextKind.verbatim,
            prefix: lead == null ? '' : _prefix(lead),
          ),
        );
      }
      final action = lead == null ? null : await actionStateFor(roomId, includedTurns: [lead]);
      return AssembledContext(verbatim: verbatim, actions: [?action], docs: docItems, prompt: prompt);
    }
    if (policy == VoiceMemoryPolicy.full) {
      return _assembleFull(
        roomId: roomId,
        prompt: prompt,
        docItems: docItems,
        beforeTurnId: beforeTurnId,
        budget: fullContextBudget ?? fullContextBudgetTokens,
      );
    }
    final selected = await _selectMemory(roomId, prompt);
    final action = selected.turns.isEmpty ? null : await actionStateFor(roomId, includedTurns: selected.turns);
    return AssembledContext(
      memory: selected.items,
      actions: [?action],
      docs: docItems,
      prompt: prompt,
      memoryTokens: selected.tokens,
    );
  }

  Future<AssembledContext> _assembleFull({
    required String roomId,
    required String prompt,
    required List<ContextItem> docItems,
    required int? beforeTurnId,
    required int budget,
  }) async {
    final turns = await store.listTurns(roomId, beforeId: beforeTurnId, excludeFailed: true);
    final items = [
      for (final t in turns)
        ContextItem(label: verbatimLabel(t.id), text: '${_prefix(t)}\n${t.content}', kind: ContextKind.verbatim),
    ];
    var total = 0;
    var cut = 0;
    for (var i = items.length - 1; i >= 0; i--) {
      final cost = estimateTokens(items[i].render());
      if (total + cost > budget) {
        cut = i + 1;
        break;
      }
      total += cost;
    }
    final verbatim = items.sublist(cut);
    final kept = turns.sublist(cut);
    final included = <Turn>[];
    final memory = <ContextItem>[];
    final summarised = <int>[];
    var memoryTokens = 0;
    if (cut > 0) {
      final older = turns.sublist(0, cut);
      final byTurn = {for (final s in await store.listSummaries(roomId)) s.turnId: s};
      final condensed = <ContextItem>[];
      final omitted = <Turn>[];
      var full = false;
      for (var i = older.length - 1; i >= 0; i--) {
        final t = older[i];
        final s = byTurn[t.id];
        if (s == null || full) {
          omitted.add(t);
          continue;
        }
        final item = ContextItem(
          label: condensedLabel(t.id),
          text: '${_prefix(t)}\n${renderSummaryText(s)}',
          kind: ContextKind.condensed,
        );
        final cost = estimateTokens(item.render());
        if (total + cost > budget) {
          full = true;
          omitted.add(t);
          continue;
        }
        total += cost;
        memoryTokens += cost;
        condensed.add(item);
        summarised.add(t.id);
        included.add(t);
      }
      memory.addAll(condensed.reversed);
      if (omitted.isNotEmpty) {
        final ids = [for (final t in omitted) t.id]..sort();
        final note = ContextItem(
          label: kOmittedLabel,
          text: '${omitted.length} older turns not included; use recall(turnId) for t${ids.first}-t${ids.last}',
          kind: ContextKind.condensed,
        );
        memoryTokens += estimateTokens(note.render());
        memory.add(note);
      }
    }
    included
      ..sort((a, b) => a.id.compareTo(b.id))
      ..addAll(kept);
    final action = await actionStateFor(roomId, includedTurns: included);
    return AssembledContext(
      verbatim: verbatim,
      memory: memory,
      actions: [?action],
      docs: docItems,
      prompt: prompt,
      memoryTokens: memoryTokens,
      summarisedTurnIds: summarised.reversed.toList(),
    );
  }

  /// The `[action state]` item of [roomId] read from the store now: actions proposed by an included turn (by turn id when set) or at or after the oldest of [includedTurns] (all room actions when there is none), one line per action ordered by id; null when there is no action.
  Future<ContextItem?> actionStateFor(String roomId, {required List<Turn> includedTurns}) async {
    final ids = {for (final t in includedTurns) t.id};
    DateTime? since;
    var maxId = 0;
    for (final t in includedTurns) {
      final s = since;
      if (s == null || t.created.isBefore(s)) since = t.created;
      if (t.id > maxId) maxId = t.id;
    }
    final cutoff = since;
    final actions = [
      for (final a in await store.listActions(roomId: roomId))
        if (a.turnId != 0
            ? (ids.contains(a.turnId) || a.turnId > maxId)
            : (cutoff == null || !a.proposedAt.isBefore(cutoff)))
          a,
    ]..sort((a, b) => a.id.compareTo(b.id));
    if (actions.isEmpty) return null;
    return ContextItem(
      label: kActionStateLabel,
      text: [for (final a in actions) actionStateLine(a, toServerTime: toServerTime)].join('\n'),
      kind: ContextKind.actionState,
    );
  }

  static Map<String, Object?> _hitJson(Object hit) {
    try {
      final dynamic h = hit;
      final Object? raw = h.toJson();
      if (raw is Map) return raw.map((k, v) => MapEntry('$k', v));
    } catch (_) {
      // An unreadable hit is skipped.
    }
    return const {};
  }

  static int? _int(Object? v) => v is num ? v.toInt() : int.tryParse('${v ?? ''}');

  Future<({List<ContextItem> items, int tokens, List<Turn> turns})> _selectMemory(String roomId, String prompt) async {
    final query = buildFtsQuery(prompt);
    if (query.isEmpty) return (items: <ContextItem>[], tokens: 0, turns: <Turn>[]);

    List<Object> hits;
    try {
      hits = List<Object>.of(
        await store.search(query, roomId: roomId, kinds: {SearchKind.summary, SearchKind.journal}, limit: 50),
      );
    } catch (error) {
      _log('room: memory search failed, no M1/M2 items: $error');
      return (items: <ContextItem>[], tokens: 0, turns: <Turn>[]);
    }
    if (hits.isEmpty) return (items: <ContextItem>[], tokens: 0, turns: <Turn>[]);

    final summaries = await store.listSummaries(roomId);
    final journal = await store.listJournal(roomId);
    final byId = {for (final s in summaries) s.id: s};
    final byTurn = {for (final s in summaries) s.turnId: s};
    final journalById = {for (final e in journal) e.id: e};
    final journalByDay = {for (final e in journal) e.day.toString(): e};

    final candidates = <String, ContextItem>{};
    final turnsByLabel = <String, Turn>{};

    for (final hit in hits) {
      final j = _hitJson(hit);
      final kind = '${j['kind'] ?? ''}';
      if (kind == SearchKind.summary) {
        final turnId = _int(j['turnId']);
        final ref = _int(j['refId'] ?? j['id']);
        final s = (turnId == null ? null : byTurn[turnId]) ?? (ref == null ? null : (byId[ref] ?? byTurn[ref]));
        if (s == null) continue;
        final label = condensedLabel(s.turnId);
        if (candidates.containsKey(label)) continue;
        final t = await store.turn(s.turnId);
        if (t != null) turnsByLabel[label] = t;
        candidates[label] = ContextItem(
          label: label,
          text: t == null ? renderSummaryText(s) : '${_prefix(t)}\n${renderSummaryText(s)}',
          kind: ContextKind.condensed,
        );
      } else if (kind == SearchKind.journal) {
        final ref = _int(j['refId'] ?? j['id']);
        final e = journalByDay['${j['day'] ?? ''}'] ?? (ref == null ? null : journalById[ref]);
        if (e != null) {
          final label = journalLabelForKey(e.day.toString());
          candidates.putIfAbsent(label, () => ContextItem(label: label, text: e.content, kind: ContextKind.journal));
        }
      }
    }

    final items = <ContextItem>[];
    final turns = <Turn>[];
    var tokens = 0;
    for (final item in candidates.values) {
      final cost = estimateTokens(item.render());
      if (tokens + cost > budgetTokens) continue;
      tokens += cost;
      items.add(item);
      final t = turnsByLabel[item.label];
      if (t != null) turns.add(t);
    }
    return (items: items, tokens: tokens, turns: turns);
  }
}
