import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ohlhof_software_ai_core/call.dart';
import 'package:ohlhof_software_ai_core/providers.dart' show StructuredProvider;
import 'package:ohlhof_software_ai_core/schema.dart';

import '../engine/ai_wiring.dart' show providerKeyForRoute;
import 'condenser.dart';
import 'context_assembler.dart';
import 'escalation_inbox.dart';
import 'recall_tools.dart';
import 'room_actions.dart';
import 'room_models.dart';
import 'room_store.dart';
import 'room_tools.dart';
import 'voice_caller.dart';
import 'voice_config.dart';

/// Maximum number of tool rounds of one voice call before the answer is forced.
const int kRoomMaxToolRounds = 4;

/// Maximum number of tool requests executed per round.
const int kRoomMaxToolRequestsPerRound = 6;

/// The provenance rule appended to the input of every voice call.
const String kRoomProvenanceRule = '''
## Provenance rule
Items labelled [condensed tN] or [journal YYYY-MM-DD] are summaries, not the original words. Phrase knowledge from them as such ("earlier we condensed that ...", "the journal of that day says ...").
Before you assert a specific (a number, a path, a quote, the wording of a decision) that you only know from a summary, fetch it first: recall(turnId) returns the verbatim turn, open(artefactRef) returns bounded file content. Keep the provenance label with every claim.''';

/// The tool help shown while tools are open.
const String kRoomToolHelp = '''
You may request read-only tools via toolRequests (each {tool, arg}); results come back in the next call under "Tool results". Leave toolRequests empty when you can answer.
- recall: arg = turn id (e.g. 143) - the verbatim turn
- open: arg = path, path:line or path:from-to - bounded file content
- list: arg = directory path
- read: arg = path, path:line or path:from-to
- grep: arg = "pattern [path]" (regular expression, no spaces in the pattern)
- git_log: arg = "repoPath [file]"; git_show: arg = "repoPath [rev]"; git_diff: arg = "repoPath [from] [to]"
- run_list: arg empty; run_status, run_escalations, run_review, run_report: arg = run id
You may only PROPOSE actions via proposedActions (kind answer|validate|run|cancel|merge, runId, text, option; for answer put the escalation id into runId). Frank approves or rejects them; nothing runs without his approval.''';

/// The line shown when tools are closed and the answer is forced.
const String kRoomForcedFinalLine =
    'Tools are closed now. Answer now with what you have; any toolRequests are ignored. Say clearly what you could not verify.';

/// One server-sent event of a room turn.
class RoomTurnEvent {
  /// Creates an event.
  const RoomTurnEvent(this.name, this.data);

  /// The event name (started, context, tool, answer, warning, error, done).
  final String name;

  /// The JSON payload of the event.
  final Map<String, Object?> data;
}

/// The provider that serves [spec] through [caller]; throws `VoiceUnavailableException` without route or provider.
StructuredProvider resolveVoiceProvider(VoiceCaller caller, VoiceSpec spec) {
  final route = spec.route;
  if (route == null) throw VoiceUnavailableException(spec.id, 'no route configured');
  final machine = caller.machine;
  final key = machine == null ? route.providerId : providerKeyForRoute(machine, route);
  final provider = caller.providers[key] ?? caller.providers[route.providerId];
  if (provider == null) {
    throw VoiceUnavailableException(
      spec.id,
      'provider "${route.providerId}" is not available (is its API key environment variable set?)',
    );
  }
  return provider;
}

/// A condenser invoke that calls the voice [voiceId] (default condenser) through [caller].
VoiceInvoke roomVoiceInvoke(VoiceCaller caller, {String voiceId = 'condenser'}) =>
    (StructuredCallPart part, String input, List<String> contextSections) async {
      final spec = caller.config.voice(voiceId);
      final provider = resolveVoiceProvider(caller, spec);
      final result = await provider.execute(
        StructuredRequest(
          part: part,
          input: input,
          model: spec.route!.model,
          maxTokens: spec.maxTokens,
          contextSections: contextSections,
        ),
      );
      return result.json;
    };

class _ToolCall {
  const _ToolCall({required this.tool, required this.arg, required this.label, required this.text, this.truncated = false});

  final String tool;
  final String arg;
  final String label;
  final String text;
  final bool truncated;
}

class _Candidate {
  const _Candidate(this.item, this.score, this.seq);

  final ContextItem item;
  final int score;
  final int seq;
}

/// Orchestrates the commando room: turns with layered memory and a bounded tool loop, search, voice state, inbox and approval-gated actions. Knows nothing about HTTP.
class RoomService {
  /// Creates the service; every collaborator is injected.
  RoomService({
    required this.store,
    required this.voices,
    required this.caller,
    required this.assembler,
    this.condenser,
    required this.recallTools,
    required this.tools,
    required this.inbox,
    required this.actions,
    DateTime Function()? now,
  }) : _now = now ?? _utcNow;

  /// The room store.
  final RoomStore store;

  /// The voice configuration.
  final VoiceConfig voices;

  /// The voice caller (providers and machine of the voices).
  final VoiceCaller caller;

  /// The context assembler (window size and memory budget).
  final ContextAssembler assembler;

  /// The condenser run after each lead answer (null = no condensation).
  final Condenser? condenser;

  /// The recall and open tools.
  final RecallTools recallTools;

  /// The read-only lookup tools.
  final RoomTools tools;

  /// The escalation inbox.
  final EscalationInbox inbox;

  /// The approval-gated actions.
  final RoomActions actions;

  final DateTime Function() _now;

  static DateTime _utcNow() => DateTime.now().toUtc();

  /// All rooms.
  Future<List<Room>> rooms() => store.listRooms();

  /// The room with [roomId], or null.
  Future<Room?> room(String roomId) => store.room(roomId);

  /// The room of workspace [name] (or the general room for `general` or blank), created on first use.
  Future<Room> ensureRoom(String name) {
    final n = name.trim();
    if (n.isEmpty || n == kGeneralRoomId) return store.ensureRoom();
    return store.ensureRoom(workspace: n);
  }

  /// The newest [limit] turns of [roomId], oldest first.
  Future<List<Turn>> turns(String roomId, {int limit = 50}) => store.listTurns(roomId, last: limit);

  /// The verbatim turn [turnId], or null.
  Future<Turn?> recall(int turnId) => store.turn(turnId);

  /// Full-text search; without [roomId] it spans all rooms.
  Future<List<SearchHit>> search(String query, {String? roomId, int limit = 20}) =>
      store.search(query, roomId: roomId, limit: limit);

  /// True when [id] is a configured voice.
  bool isKnownVoice(String id) => voices.has(id);

  /// Per voice: turns since it last spoke, whether the nudge threshold is exceeded and its availability.
  Future<List<Map<String, Object?>>> voiceState(String roomId) async {
    final all = await store.listTurns(roomId);
    final out = <Map<String, Object?>>[];
    for (final id in voices.ids) {
      var last = -1;
      for (var i = all.length - 1; i >= 0; i--) {
        if (all[i].role == TurnRole.assistant && all[i].voice == id) {
          last = i;
          break;
        }
      }
      final since = last < 0 ? all.length : all.length - 1 - last;
      var available = true;
      var reason = '';
      try {
        resolveVoiceProvider(caller, voices.voice(id));
      } on VoiceUnavailableException catch (e) {
        available = false;
        reason = e.reason;
      }
      out.add(
        VoiceState(
          voiceId: id,
          turnsSinceLastSpoke: since,
          everSpoke: last >= 0,
          nudge: since > voices.nudgeThreshold,
          available: available,
          reason: reason,
        ).toJson(),
      );
    }
    return out;
  }

  /// Runs one turn: throws ArgumentError at once for an unknown voice or an empty prompt; the stream always ends with `done`.
  Stream<RoomTurnEvent> postTurn({required String roomId, required String prompt, String voice = 'lead'}) {
    if (!isKnownVoice(voice)) throw ArgumentError.value(voice, 'voice', 'unknown voice');
    if (prompt.trim().isEmpty) throw ArgumentError.value(prompt, 'prompt', 'must not be empty');
    return _turn(roomId, prompt.trim(), voice);
  }

  Stream<RoomTurnEvent> _turn(String roomId, String prompt, String voice) async* {
    final user = await store.appendTurn(roomId: roomId, role: TurnRole.user, content: prompt, created: _now());
    var doneId = user.id;
    yield RoomTurnEvent('started', {'turnId': user.id, 'voice': voice});
    try {
      final spec = voices.voice(voice);
      final ctx = await _assemble(roomId, spec, prompt, beforeTurnId: user.id);
      final items = [...ctx.verbatim, ...ctx.memory, ...ctx.docs];
      yield RoomTurnEvent('context', {
        'items': items.length,
        'labels': [for (final i in items) i.label],
        'memoryTokens': ctx.memoryTokens,
      });
      final sections = ctx.toContextSections();
      final system = _systemFor(spec);
      final calls = <_ToolCall>[];
      var round = 0;
      Map<String, dynamic> json;
      while (true) {
        final forced = round >= kRoomMaxToolRounds;
        json = await _invoke(spec, system, _input(prompt, calls, forced: forced), sections, tools: !forced);
        if (forced) break;
        final requests = _requestsOf(json);
        if (requests.isEmpty) break;
        round++;
        for (final r in requests.take(kRoomMaxToolRequestsPerRound)) {
          final call = await _runTool(r.tool, r.arg);
          calls.add(call);
          yield RoomTurnEvent('tool', {
            'round': round,
            'tool': call.tool,
            'label': call.label,
            'truncated': call.truncated,
          });
        }
      }
      final answerText = '${json['answer'] ?? ''}'.trim();
      final model = spec.route?.model ?? '';
      final answer = await store.appendTurn(
        roomId: roomId,
        role: TurnRole.assistant,
        voice: voice,
        model: model,
        content: answerText.isEmpty ? '(no answer)' : answerText,
        created: _now(),
      );
      doneId = answer.id;
      for (final c in calls) {
        await store.addArtefactRef(
          ArtefactRef(roomId: roomId, turnId: answer.id, tool: c.tool, ref: c.label, content: c.text, created: _now()),
        );
      }
      final proposedIds = <int>[];
      final warnings = <String>[];
      for (final p in _proposalsOf(json)) {
        try {
          final action = await actions.propose(kind: p.kind, params: p.params, proposedBy: voice, roomId: roomId);
          proposedIds.add(action.id);
        } catch (e) {
          warnings.add('proposed action ${p.kind} refused: $e');
        }
      }
      for (final w in warnings) {
        yield RoomTurnEvent('warning', {'message': w});
      }
      yield RoomTurnEvent('answer', {
        'turnId': answer.id,
        'voice': voice,
        'model': model,
        'content': answer.content,
        'proposedActionIds': proposedIds,
      });
      final c = condenser;
      if (voice == 'lead' && c != null) {
        String? failure;
        try {
          await c.condenseAfterAnswer(roomId, now: _now());
        } catch (e) {
          failure = 'condenser failed: $e';
        }
        if (failure != null) yield RoomTurnEvent('warning', {'message': failure});
      }
    } catch (e) {
      yield RoomTurnEvent('error', {'message': '$e'});
    }
    yield RoomTurnEvent('done', {'turnId': doneId});
  }

  /// The waiting escalations.
  Future<List<InboxItem>> inboxItems() => inbox.waiting();

  /// A lead draft for [escId] (stored in the decision record), or null for an unknown escalation.
  Future<String?> draftEscalation(String escId, {String roomId = kGeneralRoomId}) async {
    if (await inbox.find(escId) == null) return null;
    final spec = voices.voice('lead');
    return inbox.draft(escId, (item) async {
      final ctx = await _assemble(roomId, spec, item.escalation.question);
      final input = StringBuffer()
        ..writeln('Draft Frank\'s answer to this Gantry escalation. Name the option you recommend and why; Frank decides.')
        ..writeln()
        ..writeln(const JsonEncoder.withIndent('  ').convert(item.toJson()))
        ..writeln()
        ..writeln(kRoomProvenanceRule);
      final json = await _invoke(spec, _systemFor(spec), input.toString(), ctx.toContextSections(), tools: false);
      return '${json['answer'] ?? ''}'.trim();
    });
  }

  /// Records Frank's final text and option and creates a PROPOSED answer action; null for an unknown escalation.
  Future<RoomAction?> answerEscalation(
    String escId, {
    String text = '',
    String? option,
    String roomId = kGeneralRoomId,
  }) async {
    if (await inbox.find(escId) == null) return null;
    final action = await actions.propose(
      kind: ActionKind.answer,
      params: {
        'escalationId': escId,
        if (option != null && option.trim().isNotEmpty) 'option': option.trim(),
        if (text.trim().isNotEmpty) 'text': text,
      },
      proposedBy: 'frank',
      roomId: roomId,
    );
    await inbox.recordHandled(escId, finalText: text, option: option);
    return action;
  }

  /// Actions newest first, optionally filtered by room and status.
  Future<List<RoomAction>> listActions({String? roomId, String? status}) =>
      store.listActions(roomId: roomId, status: status);

  /// Approves and executes the proposed action [id] (the only path that executes anything).
  Future<RoomAction> approveAction(String id) => actions.approve(id);

  /// Rejects the proposed action [id] for good.
  Future<RoomAction> rejectAction(String id) => actions.reject(id);

  String _systemFor(VoiceSpec spec) {
    final base = voices.systemPromptFor(spec.id);
    if (spec.id == 'lead' && !base.contains(kLeadMemoryInstructions)) return leadSystemPrompt(base);
    return base;
  }

  VoiceAnswerPart _part(String system, {required bool tools}) => VoiceAnswerPart(
    instructions: system,
    extraProperties: [
      if (tools)
        ArrayProperty(
          'toolRequests',
          itemsType: JsonPropertyType.object,
          objectProperties: {'tool': StringProperty('tool'), 'arg': StringProperty('arg')},
        ),
      ArrayProperty(
        'proposedActions',
        itemsType: JsonPropertyType.object,
        objectProperties: {
          'kind': StringProperty('kind'),
          'runId': StringProperty('runId'),
          'text': StringProperty('text'),
          'option': StringProperty('option'),
        },
      ),
    ],
  );

  Future<Map<String, dynamic>> _invoke(
    VoiceSpec spec,
    String system,
    String input,
    List<String> sections, {
    required bool tools,
  }) async {
    final provider = resolveVoiceProvider(caller, spec);
    final result = await provider.execute(
      StructuredRequest(
        part: _part(system, tools: tools),
        input: input,
        model: spec.route!.model,
        maxTokens: spec.maxTokens,
        contextSections: sections,
      ),
    );
    return result.json;
  }

  String _input(String prompt, List<_ToolCall> calls, {required bool forced}) {
    final sb = StringBuffer()
      ..writeln('## Prompt')
      ..writeln(prompt)
      ..writeln()
      ..writeln(kRoomProvenanceRule)
      ..writeln()
      ..writeln('## Tools')
      ..writeln(forced ? kRoomForcedFinalLine : kRoomToolHelp);
    if (calls.isNotEmpty) {
      sb
        ..writeln()
        ..writeln('## Tool results');
      for (final c in calls) {
        sb
          ..writeln()
          ..writeln(c.label)
          ..writeln(c.text);
      }
    }
    return sb.toString();
  }

  static List<({String tool, String arg})> _requestsOf(Map<String, dynamic> json) {
    final raw = json['toolRequests'];
    if (raw is! List) return const [];
    return [
      for (final r in raw)
        if (r is Map && '${r['tool'] ?? ''}'.trim().isNotEmpty)
          (tool: '${r['tool']}'.trim(), arg: '${r['arg'] ?? ''}'.trim()),
    ];
  }

  static List<({String kind, Map<String, String> params})> _proposalsOf(Map<String, dynamic> json) {
    final raw = json['proposedActions'];
    if (raw is! List) return const [];
    final out = <({String kind, Map<String, String> params})>[];
    for (final r in raw) {
      if (r is! Map) continue;
      final kind = '${r['kind'] ?? ''}'.trim();
      if (kind.isEmpty) continue;
      final runId = '${r['runId'] ?? ''}'.trim();
      final text = '${r['text'] ?? ''}'.trim();
      final option = '${r['option'] ?? ''}'.trim();
      out.add((
        kind: kind,
        params: {
          if (kind == ActionKind.answer && runId.isNotEmpty) 'escalationId': runId,
          if (kind != ActionKind.answer && runId.isNotEmpty) 'runId': runId,
          if (text.isNotEmpty) 'text': text,
          if (option.isNotEmpty) 'option': option,
        },
      ));
    }
    return out;
  }

  static List<String> _words(String s) => s.split(RegExp(r'\s+')).where((w) => w.isNotEmpty).toList();

  static String _refLabel(String ref) => '[artefact $ref]';

  _ToolCall _fromResult(String tool, String arg, String label, RoomToolResult r) =>
      _ToolCall(tool: tool, arg: arg, label: label, text: r.text, truncated: r.truncated);

  Future<_ToolCall> _runTool(String tool, String arg) async {
    try {
      switch (tool) {
        case 'recall':
          final id = int.tryParse(arg.replaceAll(RegExp(r'[^0-9]'), ''));
          if (id == null) {
            return _ToolCall(tool: tool, arg: arg, label: '[recall $arg]', text: 'error: recall needs a turn id');
          }
          final r = await recallTools.recall(id);
          return _ToolCall(
            tool: tool,
            arg: arg,
            label: r.label,
            text: r.ok ? r.text : 'error: ${r.error}',
            truncated: r.text.contains(kRoomTruncationMarker),
          );
        case 'open':
          final r = await recallTools.open(arg);
          return _ToolCall(
            tool: tool,
            arg: arg,
            label: r.label,
            text: r.ok ? r.text : 'error: ${r.error}',
            truncated: r.text.contains(kRoomTruncationMarker),
          );
        case 'list':
          return _fromResult(tool, arg, _refLabel(arg), tools.list(arg));
        case 'read':
          final parts = parseArtefactRef(arg);
          if (parts == null) return _ToolCall(tool: tool, arg: arg, label: '[read]', text: 'error: read needs a path');
          return _fromResult(
            tool,
            arg,
            artefactLabel(parts.path, parts.from ?? 1),
            tools.read(parts.path, fromLine: parts.from ?? 0, toLine: parts.to ?? 0),
          );
        case 'grep':
          final w = _words(arg);
          if (w.isEmpty) return _ToolCall(tool: tool, arg: arg, label: '[grep]', text: 'error: grep needs a pattern');
          return _fromResult(tool, arg, _refLabel('grep ${w.join(' ')}'), tools.grep(w.first, path: w.length > 1 ? w[1] : ''));
        case 'git_log':
        case 'git_show':
        case 'git_diff':
          final w = _words(arg);
          if (w.isEmpty) return _ToolCall(tool: tool, arg: arg, label: '[$tool]', text: 'error: $tool needs a repo path');
          final RoomToolResult r;
          if (tool == 'git_log') {
            r = await tools.gitLog(w[0], filePath: w.length > 1 ? w[1] : '');
          } else if (tool == 'git_show') {
            r = await tools.gitShow(w[0], w.length > 1 ? w[1] : '');
          } else {
            r = await tools.gitDiff(w[0], from: w.length > 1 ? w[1] : '', to: w.length > 2 ? w[2] : '');
          }
          return _fromResult(tool, arg, _refLabel('$tool ${w.join(' ')}'), r);
        case 'run_list':
        case 'run_status':
        case 'run_escalations':
        case 'run_review':
        case 'run_report':
          final runs = tools.runs;
          if (runs == null) {
            return _fromResult(tool, arg, '[$tool]', RoomToolResult.denied(tool, 'run readers are not configured'));
          }
          final RoomToolResult r;
          switch (tool) {
            case 'run_list':
              r = runs.runList();
            case 'run_status':
              r = await runs.status(arg);
            case 'run_escalations':
              r = await runs.escalations(arg);
            case 'run_review':
              r = await runs.review(arg);
            default:
              r = await runs.report(arg);
          }
          return _fromResult(tool, arg, _refLabel('$tool $arg'.trim()), r);
        default:
          return _fromResult(tool, arg, '[$tool]', RoomToolResult.denied(tool, 'unknown tool "$tool"'));
      }
    } catch (e) {
      return _ToolCall(tool: tool, arg: arg, label: '[$tool $arg]', text: 'error: $e');
    }
  }

  Future<AssembledContext> _assemble(String roomId, VoiceSpec spec, String prompt, {int? beforeTurnId}) async {
    final verbatim = <ContextItem>[];
    var memory = <ContextItem>[];
    var memoryTokens = 0;
    switch (spec.memory) {
      case VoiceMemoryPolicy.full:
        final recent = await store.listTurns(roomId, beforeId: beforeTurnId, last: assembler.windowTurns);
        for (final t in recent) {
          verbatim.add(_verbatimItem(t, verbatimLabel(t.id)));
        }
        final selected = await _selectMemory(roomId, prompt, {for (final t in recent) t.id});
        memory = selected.items;
        memoryTokens = selected.tokens;
      case VoiceMemoryPolicy.summary:
        final selected = await _selectMemory(roomId, prompt, const <int>{});
        memory = selected.items;
        memoryTokens = selected.tokens;
      case VoiceMemoryPolicy.none:
        final before = await store.listTurns(roomId, beforeId: beforeTurnId);
        for (var i = before.length - 1; i >= 0; i--) {
          final t = before[i];
          if (t.role == TurnRole.assistant && t.voice == 'lead') {
            verbatim.add(_verbatimItem(t, verbatimLabel(t.id)));
            break;
          }
        }
    }
    final docs = <ContextItem>[];
    for (final rel in spec.docs) {
      final file = File(voices.docsPath(rel));
      if (!file.existsSync()) continue;
      var text = file.readAsStringSync();
      if (text.length > kVoiceDocCapChars) text = capOutput(text, maxChars: kVoiceDocCapChars);
      docs.add(ContextItem(label: '[doc $rel]', text: text, kind: ContextKind.doc));
    }
    return AssembledContext(
      verbatim: verbatim,
      memory: memory,
      docs: docs,
      prompt: prompt,
      memoryTokens: memoryTokens,
    );
  }

  static ContextItem _verbatimItem(Turn t, String label) => ContextItem(
    label: label,
    text: '${t.role}${t.voice.isEmpty ? '' : ' (${t.voice})'}: ${t.content}',
    kind: ContextKind.verbatim,
  );

  static Set<String> _tokens(String text) =>
      text.toLowerCase().split(RegExp(r'[^\p{L}\p{N}]+', unicode: true)).where((t) => t.isNotEmpty).toSet();

  Future<({List<ContextItem> items, int tokens})> _selectMemory(String roomId, String prompt, Set<int> windowIds) async {
    final terms = _tokens(buildFtsQuery(prompt));
    if (terms.isEmpty) return (items: <ContextItem>[], tokens: 0);
    final candidates = <_Candidate>[];
    var seq = 0;
    for (final s in await store.listSummaries(roomId)) {
      seq++;
      if (windowIds.contains(s.turnId)) continue;
      final text = renderSummaryText(s);
      final score = _tokens(text).intersection(terms).length;
      if (score > 0) {
        candidates.add(
          _Candidate(ContextItem(label: condensedLabel(s.turnId), text: text, kind: ContextKind.condensed), score, seq),
        );
      }
    }
    for (final j in await store.listJournal(roomId)) {
      seq++;
      final score = _tokens(j.content).intersection(terms).length;
      if (score > 0) {
        candidates.add(
          _Candidate(ContextItem(label: journalLabelForKey(j.day), text: j.content, kind: ContextKind.journal), score, seq),
        );
      }
    }
    candidates.sort((a, b) {
      final c = b.score.compareTo(a.score);
      return c != 0 ? c : b.seq.compareTo(a.seq);
    });
    final items = <ContextItem>[];
    var used = 0;
    for (final c in candidates) {
      final cost = estimateTokens(c.item.render());
      if (used + cost > assembler.budgetTokens) continue;
      used += cost;
      items.add(c.item);
    }
    return (items: items, tokens: used);
  }
}
