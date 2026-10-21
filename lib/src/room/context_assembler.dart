import 'room_models.dart';
import 'room_store.dart';
import 'voice_config.dart';

/// Number of most recent turns a full-memory voice receives verbatim (M0).
const int kM0WindowTurns = 10;

/// Default token budget of the FTS-selected M1/M2 items of one call.
const int kDefaultMemoryBudgetTokens = 4000;

/// Label of the last lead answer when its turn id is unknown.
const String kLastLeadAnswerLabel = '[last lead answer]';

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

/// [base] with [kLeadMemoryInstructions] appended.
String leadSystemPrompt(String base) =>
    base.trim().isEmpty ? kLeadMemoryInstructions : '${base.trimRight()}\n\n$kLeadMemoryInstructions';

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
}

/// One provenance-labelled item of an assembled context.
class ContextItem {
  /// Creates an item.
  const ContextItem({required this.label, required this.text, required this.kind});

  /// The provenance label, e.g. `[verbatim t12]`.
  final String label;

  /// The item text.
  final String text;

  /// A `ContextKind` value.
  final String kind;

  /// The label, a newline and the text.
  String render() => '$label\n$text';
}

/// The layered context of one voice call.
class AssembledContext {
  /// Creates the context.
  const AssembledContext({
    this.verbatim = const [],
    this.memory = const [],
    this.docs = const [],
    required this.prompt,
    this.memoryTokens = 0,
  });

  /// Verbatim items (M0 window, or the last lead answer), oldest first.
  final List<ContextItem> verbatim;

  /// FTS-selected M1 and M2 items in rank order.
  final List<ContextItem> memory;

  /// Configured docs.
  final List<ContextItem> docs;

  /// The current prompt.
  final String prompt;

  /// Estimated tokens of the rendered memory items (never above the budget).
  final int memoryTokens;

  /// One section per item (memory, verbatim, docs), ready for `StructuredRequest.contextSections`.
  List<String> toContextSections() => [
    for (final i in memory) i.render(),
    for (final i in verbatim) i.render(),
    for (final i in docs) i.render(),
  ];

  /// True when a verbatim item carries the label of [turnId].
  bool containsTurn(int turnId) => verbatim.any((i) => i.label == verbatimLabel(turnId));
}

/// Assembles the layered context (M0 verbatim, FTS-selected M1/M2, docs) per voice memory policy.
class ContextAssembler {
  /// Creates the assembler over [store].
  ContextAssembler(this.store, {this.windowTurns = kM0WindowTurns, this.budgetTokens = kDefaultMemoryBudgetTokens});

  /// The room store.
  final RoomStore store;

  /// Size of the verbatim window.
  final int windowTurns;

  /// Token budget of the M1/M2 items.
  final int budgetTokens;

  /// The context of a call in [roomId] for a voice with [policy]: full gets M0 (turns before [beforeTurnId] when set) plus M1/M2, summary only M1/M2, none only the prompt, the last lead answer and docs; [docLabels] name the docs (default `[doc N]`).
  Future<AssembledContext> assemble({
    required String roomId,
    required VoiceMemoryPolicy policy,
    required String prompt,
    List<String> docs = const [],
    List<String> docLabels = const [],
    String? lastLeadAnswer,
    int? lastLeadTurnId,
    int? beforeTurnId,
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
      return AssembledContext(
        verbatim: [
          if (answer != null && answer.trim().isNotEmpty)
            ContextItem(
              label: lastLeadTurnId == null ? kLastLeadAnswerLabel : verbatimLabel(lastLeadTurnId),
              text: answer,
              kind: ContextKind.verbatim,
            ),
        ],
        docs: docItems,
        prompt: prompt,
      );
    }
    final verbatim = <ContextItem>[];
    final windowIds = <int>{};
    if (policy == VoiceMemoryPolicy.full && windowTurns > 0) {
      for (final t in await store.listTurns(roomId, last: windowTurns, beforeId: beforeTurnId)) {
        windowIds.add(t.id);
        verbatim.add(ContextItem(label: verbatimLabel(t.id), text: t.content, kind: ContextKind.verbatim));
      }
    }
    final selected = await _selectMemory(roomId, prompt, windowIds);
    return AssembledContext(
      verbatim: verbatim,
      memory: selected.items,
      docs: docItems,
      prompt: prompt,
      memoryTokens: selected.tokens,
    );
  }

  static Map<String, Object?> _hitJson(Object hit) {
    try {
      final dynamic h = hit;
      final Object? raw = h.toJson();
      if (raw is Map) return raw.map((k, v) => MapEntry('$k', v));
    } catch (_) {
      // An unreadable hit is skipped; the local ranking still applies.
    }
    return const {};
  }

  static int? _int(Object? v) => v is num ? v.toInt() : int.tryParse('${v ?? ''}');

  Future<({List<ContextItem> items, int tokens})> _selectMemory(String roomId, String prompt, Set<int> exclude) async {
    final query = buildFtsQuery(prompt);
    if (query.isEmpty) return (items: <ContextItem>[], tokens: 0);
    final summaries = (await store.listSummaries(roomId)).where((s) => !exclude.contains(s.turnId)).toList();
    final journal = await store.listJournal(roomId);
    final byId = {for (final s in summaries) s.id: s};
    final byTurn = {for (final s in summaries) s.turnId: s};
    final journalById = {for (final e in journal) e.id: e};
    final journalByDay = {for (final e in journal) e.day.toString(): e};

    final candidates = <String, ContextItem>{};
    void addSummary(TurnSummary s) => candidates.putIfAbsent(
      's:${s.turnId}',
      () => ContextItem(label: condensedLabel(s.turnId), text: renderSummaryText(s), kind: ContextKind.condensed),
    );
    void addJournal(JournalEntry e) => candidates.putIfAbsent(
      'j:${e.day}',
      () => ContextItem(label: journalLabelForKey(e.day.toString()), text: e.content, kind: ContextKind.journal),
    );

    List<Object> hits = const [];
    try {
      hits = List<Object>.of(
        await store.search(query, roomId: roomId, kinds: {SearchKind.summary, SearchKind.journal}, limit: 50),
      );
    } catch (_) {
      hits = const [];
    }
    for (final hit in hits) {
      final j = _hitJson(hit);
      final kind = '${j['kind'] ?? ''}';
      if (kind == SearchKind.summary) {
        final turnId = _int(j['turnId']);
        final ref = _int(j['refId'] ?? j['id']);
        final s = (turnId == null ? null : byTurn[turnId]) ?? (ref == null ? null : (byId[ref] ?? byTurn[ref]));
        if (s != null) addSummary(s);
      } else if (kind == SearchKind.journal) {
        final ref = _int(j['refId'] ?? j['id']);
        final e = journalByDay['${j['day'] ?? ''}'] ?? (ref == null ? null : journalById[ref]);
        if (e != null) addJournal(e);
      }
    }

    final terms = query.split(' ').toSet();
    int score(String text) => _tokens(text).toSet().intersection(terms).length;
    final local = <({int score, int order, void Function() add})>[];
    var order = 0;
    for (final s in summaries) {
      if (candidates.containsKey('s:${s.turnId}')) continue;
      final sc = score(renderSummaryText(s));
      if (sc > 0) local.add((score: sc, order: order++, add: () => addSummary(s)));
    }
    for (final e in journal) {
      if (candidates.containsKey('j:${e.day}')) continue;
      final sc = score(e.content);
      if (sc > 0) local.add((score: sc, order: order++, add: () => addJournal(e)));
    }
    local.sort((a, b) {
      final c = b.score.compareTo(a.score);
      return c != 0 ? c : a.order.compareTo(b.order);
    });
    for (final l in local) {
      l.add();
    }

    final items = <ContextItem>[];
    var tokens = 0;
    for (final item in candidates.values) {
      final cost = estimateTokens(item.render());
      if (tokens + cost > budgetTokens) continue;
      tokens += cost;
      items.add(item);
    }
    return (items: items, tokens: tokens);
  }
}
