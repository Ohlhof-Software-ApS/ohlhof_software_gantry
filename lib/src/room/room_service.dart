import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:gantry_platform_kernel/gantry_platform_kernel.dart' show providerKeyForRoute, usageOfError;
import 'package:ohlhof_software_ai_core/call.dart';
import 'package:ohlhof_software_ai_core/providers.dart' show StructuredProvider;
import 'package:ohlhof_software_ai_core/schema.dart';
import 'package:ohlhof_software_ai_core/usage.dart';

import 'condenser.dart';
import 'context_assembler.dart';
import 'escalation_inbox.dart';
import 'recall_tools.dart';
import 'room_actions.dart';
import 'room_call_record.dart';
import 'room_debug_log.dart';
import 'room_docs.dart';
import 'room_manual_tasks.dart';
import 'room_models.dart';
import 'room_redactor.dart';
import 'room_rules.dart';
import 'room_store.dart';
import 'room_tools.dart';
import 'voice_caller.dart';
import 'voice_config.dart';

/// Maximum number of tool rounds of one voice call before the answer is forced.
const int kRoomMaxToolRounds = 4;

/// Maximum number of tool requests executed per round.
const int kRoomMaxToolRequestsPerRound = 6;

/// Refusals of the same proposal signature (kind plus its target) in one turn after which a re-proposal of it is refused without validation; new, different proposals of the kind are never affected.
const int kRoomMaxProposeAttemptsPerKind = 2;

/// Max chars of the error stored with a failed user turn.
const int kFailedTurnErrorChars = 500;

/// Maximum number of image attachments of one turn.
const int kRoomMaxImagesPerTurn = 6;

/// Maximum size of one image attachment in bytes (5 MB).
const int kRoomMaxImageBytes = 5 * 1024 * 1024;

/// The mime types an image attachment may have.
const Set<String> kRoomImageMimeTypes = {'image/png', 'image/jpeg', 'image/webp'};

/// The note a voice on a route without image input gets instead of the images.
const String kRoomImagesUnreadableNote = 'images attached but cannot be read on this route';

/// The prefix of the single action summary line the server appends to an answer.
const String kRoomActionSummaryPrefix = '[server] actions: ';

/// Max debug-log lines one read_log tool call returns.
const int kRoomReadLogMaxLines = 100;

/// The heading of the context block listing the open manual tasks of finished runs (lead calls only).
const String kRoomManualTasksHeading = '## Open manual tasks from runs';

/// The instruction of the open manual tasks block: raise them until Frank resolves or dismisses them.
const String kRoomManualTasksInstruction =
    'These manual tasks from finished runs are still open. Raise them with Frank (run id, what to do) in your answer '
    'until he marks them done or dismisses them in the Inbox; never claim one is done yourself.';

/// The instruction paragraph of the escalation draft call naming the structured draft fields.
const String kRoomDraftFieldsInstruction =
    'Fill the structured fields: answerText = exactly the text passed to gantry answer, with nothing else in it '
    '(no preamble, no reasoning, no markdown headings); option = one of the escalation option ids, or empty; '
    'reasoning = your markdown explanation; answer = the same as answerText.';

// The note of the draft call input: read tools refresh live figures, proposals are never processed in a draft.
const String _kDraftToolsNote =
    'This is a draft: use the read tools (run_status, run_escalations, read_spend, recall, ...) to refresh live '
    'figures before you write answerText instead of quoting them from the conversation. Do not propose actions - '
    'proposedActions are ignored in a draft; Frank answers himself.';

/// The lead context block of [open] manual tasks: '' when empty, else heading, instruction and one line per task.
String roomManualTasksBlock(List<RoomManualTask> open) {
  if (open.isEmpty) return '';
  final sb = StringBuffer()
    ..writeln(kRoomManualTasksHeading)
    ..writeln(kRoomManualTasksInstruction);
  for (var i = 0; i < open.length; i++) {
    final t = open[i];
    final target = t.target.trim();
    final head = target.isEmpty ? '- [${t.runId}] ${t.kind}' : '- [${t.runId}] ${t.kind} $target';
    final line = '$head: ${t.text.trim()} (#${t.id})';
    if (i == open.length - 1) {
      sb.write(line);
    } else {
      sb.writeln(line);
    }
  }
  return sb.toString();
}

/// The input line telling a voice that [count] images were attached but cannot be read on its route.
String roomImagesUnreadableLine(int count) => '[$count image(s) from Frank: $kRoomImagesUnreadableNote]';

/// The provenance rule appended to the input of every voice call.
const String kRoomProvenanceRule = '''
## Provenance rule
Items labelled [condensed tN] or [journal YYYY-MM-DD] are summaries, not the original words. Phrase knowledge from them as such ("earlier we condensed that ...", "the journal of that day says ...").
Before you assert a specific (a number, a path, a quote, the wording of a decision) that you only know from a summary, fetch it first: recall(turnId) returns the verbatim turn, open(artefactRef) returns bounded file content. Keep the provenance label with every claim.''';

const String _kProposalFeedback =
    'Each proposal is answered under "Tool results" as "proposed action #id" or "refused" with the reason. You may '
    'propose up to maxProposalsPerKind actions of one kind per answer (room/room.yaml, default 8), and you may correct '
    'a refused proposal once. Your answer must name exactly the actions that were proposed (with their #id) and those '
    'that were refused - never claim a proposal that is not listed as proposed.';

/// The tool help shown while tools are open (the action part is generated from the action definitions).
final String kRoomToolHelp = '''
You may request read-only tools via toolRequests (each {tool, arg}); results come back in the next call under "Tool results". Leave toolRequests empty when you can answer.
- recall: arg = turn id (e.g. 143) - the verbatim turn
- open: arg = path, path:line or path:from-to - bounded file content
- list: arg = directory path
- read: arg = path, path:line or path:from-to
- grep: arg = "pattern [path]" (regular expression, no spaces in the pattern)
- git_log: arg = "repoPath [file]"; git_show: arg = "repoPath [rev]"; git_diff: arg = "repoPath [from] [to]"
- run_list: arg empty; run_status, run_escalations, run_review, run_report: arg = run id
- read_call: arg = "turnId [filter]" - the stored call record(s) and the exact assembled request that produced that turn; with a filter only the request lines containing it (use it to check what you really saw)
- read_log: arg = filter text - matching lines of the server debug log (newest $kRoomReadLogMaxLines)
- read_spend: arg = "[from] [to] [group]" (from/to yyyy-mm-dd, group day|week|month; defaults this month, day) - spend totals for room voices and Gantry runs, split by source, model and workspace - read-only
${roomActionHelpText()}
$_kProposalFeedback''';

/// The line shown when tools are closed and the answer is forced.
const String kRoomForcedFinalLine =
    'Tools are closed now. Answer now with what you have; any toolRequests are ignored. Proposals in this round are '
    'still processed but cannot be corrected any more - do not claim their outcome, the server appends the real '
    'outcome to your answer. Say clearly what you could not verify.';

/// The provenance block of a voice call input: the provenance rules file text, else `kRoomProvenanceRule`.
String roomProvenanceBlock(RoomRules rules) => rules.provenanceOr(kRoomProvenanceRule);

/// The Tools block of a voice call input: the `## Tools` heading, then for [forced] `kRoomForcedFinalLine` plus the action help, else the open tool help; the tools rules file replaces the help part of both variants.
String roomToolsBlock({required bool forced, RoomRules rules = const RoomRules.none()}) {
  final body = forced
      ? '$kRoomForcedFinalLine\n${rules.toolsOr(roomActionHelpText())}'
      : rules.toolsOr(kRoomToolHelp);
  return '## Tools\n$body';
}

/// The note appended to an answer whose tool rounds were stopped early by the answer cost cap of [capUsd].
String roomAnswerCapNote(double capUsd) =>
    'Note: the answer cost cap of ${PriceTable.formatUsd(capUsd)} was reached; tool rounds stopped early and this '
    'answer uses what was gathered so far.';

/// The server-local day of [t] as `yyyy-mm-dd`, zero padded (honours the TZ env of the server).
String roomLocalDayKey(DateTime t) {
  final d = t.toLocal();
  String two(int n) => n.toString().padLeft(2, '0');
  return '${d.year.toString().padLeft(4, '0')}-${two(d.month)}-${two(d.day)}';
}

/// Thrown before a voice call when the daily room cost cap is reached; new voice calls are refused until the next server-local day.
class RoomDailyCapReached implements Exception {
  /// Creates the exception for the configured [capUsd] and today's [spentUsd].
  const RoomDailyCapReached({required this.capUsd, required this.spentUsd});

  /// The configured daily cap in USD.
  final double capUsd;

  /// The room voice spend of today in USD.
  final double spentUsd;

  /// The clear refusal message shown to Frank.
  String get message =>
      'Daily room cost cap of ${PriceTable.formatUsd(capUsd)} reached (${PriceTable.formatUsd(spentUsd)} spent today, '
      'server local time); new voice calls are refused until tomorrow.';

  @override
  String toString() => message;
}

/// One server-sent event of a room turn.
class RoomTurnEvent {
  /// Creates an event.
  const RoomTurnEvent(this.name, this.data);

  /// The event name (started, context, tool, answer, warning, error, done).
  final String name;

  /// The JSON payload of the event.
  final Map<String, Object?> data;
}

/// The context section with the server date, time and timezone of [nowUtc] plus the UTC instant.
String serverClockSection(DateTime nowUtc) {
  final utc = nowUtc.toUtc();
  final local = utc.toLocal();
  String two(int n) => n.toString().padLeft(2, '0');
  String date(DateTime d) => '${d.year.toString().padLeft(4, '0')}-${two(d.month)}-${two(d.day)}';
  String time(DateTime d) => '${two(d.hour)}:${two(d.minute)}:${two(d.second)}';
  final offset = local.timeZoneOffset;
  final sign = offset.isNegative ? '-' : '+';
  final minutes = offset.inMinutes.abs();
  final zone = local.timeZoneName.trim();
  return '## Server clock\nCurrent server time: ${date(local)} ${time(local)}${zone.isEmpty ? '' : ' $zone'} '
      '(UTC$sign${two(minutes ~/ 60)}:${two(minutes % 60)}); UTC: ${date(utc)}T${time(utc)}Z.';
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

class _PendingCall {
  const _PendingCall({
    required this.voice,
    required this.route,
    required this.model,
    required this.inputTokens,
    required this.outputTokens,
    required this.costUsd,
    required this.durationMs,
    required this.error,
    required this.request,
  });

  final String voice;
  final String route;
  final String model;
  final int inputTokens;
  final int outputTokens;
  final double? costUsd;
  final int durationMs;
  final String error;
  final String request;

  RoomCallRecord toRecord({required String roomId, int? turnId, required DateTime created}) => RoomCallRecord(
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
    request: request,
    created: created,
  );
}

double? _costOf(PriceTable? prices, CallUsage? usage) {
  if (usage == null) return null;
  try {
    return prices?.costUsd(usage) ?? PriceTable.defaults().costUsd(usage);
  } catch (_) {
    return null;
  }
}

String _requestText(
  RoomRedactor? redactor, {
  required String model,
  required int maxTokens,
  required String system,
  required List<String> sections,
  required String input,
  required int imageCount,
}) {
  final body = <String, Object?>{
    'model': model,
    'maxTokens': maxTokens,
    'contextSections': List<String>.of(sections),
    'input': input,
    'systemInstructions': system,
    'images': imageCount,
  };
  try {
    return jsonEncode((redactor ?? RoomRedactor.none()).redactJson(body));
  } catch (e) {
    return 'request could not be encoded: $e';
  }
}

void _logVoiceCall(RoomDebugLog? log, _PendingCall call, {String room = ''}) {
  if (log == null) return;
  try {
    log.add(
      voiceCallLogLine(
        voice: call.voice,
        route: call.route,
        inputTokens: call.inputTokens,
        outputTokens: call.outputTokens,
        costUsd: call.costUsd,
        ms: call.durationMs,
        error: call.error,
        room: room,
        model: call.model,
      ),
    );
  } catch (_) {
    // Logging never breaks a voice call.
  }
}

Future<Map<String, dynamic>> _callVoice({
  required VoiceCaller caller,
  required VoiceSpec spec,
  required StructuredCallPart part,
  required String input,
  required List<String> sections,
  RoomDebugLog? debugLog,
  PriceTable? prices,
  List<ContextImage> images = const [],
  RoomRedactor? redactor,
  String room = '',
  void Function(_PendingCall call)? onCall,
}) async {
  final watch = Stopwatch()..start();
  final route = spec.routeLabel;
  final model = spec.route?.model ?? '';
  final request = _requestText(
    redactor,
    model: model,
    maxTokens: spec.maxTokens,
    system: part.systemInstructions,
    sections: sections,
    input: input,
    imageCount: images.length,
  );
  void report(CallUsage? usage, String error) {
    final call = _PendingCall(
      voice: spec.id,
      route: route,
      model: model.isNotEmpty ? model : (usage?.model ?? ''),
      inputTokens: usage?.inputTokens ?? 0,
      outputTokens: usage?.billableOutputTokens ?? 0,
      costUsd: _costOf(prices, usage),
      durationMs: watch.elapsedMilliseconds,
      error: error.isEmpty ? '' : (redactor ?? RoomRedactor.none()).redact(error),
      request: request,
    );
    _logVoiceCall(debugLog, call, room: room);
    try {
      onCall?.call(call);
    } catch (_) {
      // Collecting never breaks a voice call.
    }
  }

  final Map<String, dynamic> json;
  try {
    final provider = resolveVoiceProvider(caller, spec);
    final result = await provider.execute(
      StructuredRequest(
        part: part,
        input: input,
        model: spec.route!.model,
        maxTokens: spec.maxTokens,
        images: images,
        contextSections: sections,
      ),
    );
    report(result.usage, '');
    json = result.json;
  } catch (e) {
    report(usageOfError(e), '$e');
    rethrow;
  }
  return json;
}

/// A condenser invoke that calls the voice [voiceId] (default condenser) through [caller] with the server clock as the first context section and one [debugLog] line per call (machine [prices] first, built-in prices as fallback); with [store] every call (also a failing one) is saved as a call record of [roomId] with turn id null.
VoiceInvoke roomVoiceInvoke(
  VoiceCaller caller, {
  String voiceId = 'condenser',
  DateTime Function()? now,
  RoomDebugLog? debugLog,
  PriceTable? prices,
  RoomStore? store,
  String roomId = '',
  RoomRedactor? redactor,
}) =>
    (StructuredCallPart part, String input, List<String> contextSections) async {
      final spec = caller.config.voice(voiceId);
      final clock = (now ?? DateTime.now)().toUtc();
      final calls = <_PendingCall>[];
      try {
        return await _callVoice(
          caller: caller,
          spec: spec,
          part: part,
          input: input,
          sections: [serverClockSection(clock), ...contextSections],
          debugLog: debugLog,
          prices: prices,
          redactor: redactor,
          room: roomId,
          onCall: calls.add,
        );
      } finally {
        final s = store;
        if (s != null) {
          for (final c in calls) {
            try {
              await s.saveCallRecord(c.toRecord(roomId: roomId, created: clock));
            } catch (e) {
              final msg = 'room: call record save failed: voice ${c.voice} (background call): $e';
              if (debugLog != null) {
                debugLog.add(msg);
              } else {
                stderr.writeln(msg);
              }
            }
          }
        }
      }
    };

/// Per-room condenser invokes for a shared `Condenser`: the returned function gives a `roomVoiceInvoke` bound to the given room id, so every background call is recorded (turn id null) for the room it condenses.
VoiceInvoke Function(String roomId) roomVoiceInvokeFor(
  VoiceCaller caller, {
  String voiceId = 'condenser',
  DateTime Function()? now,
  RoomDebugLog? debugLog,
  PriceTable? prices,
  RoomStore? store,
  RoomRedactor? redactor,
}) =>
    (String roomId) => roomVoiceInvoke(
      caller,
      voiceId: voiceId,
      now: now,
      debugLog: debugLog,
      prices: prices,
      store: store,
      roomId: roomId,
      redactor: redactor,
    );

class _ToolCall {
  const _ToolCall({required this.tool, required this.arg, required this.label, required this.text, this.truncated = false});

  final String tool;
  final String arg;
  final String label;
  final String text;
  final bool truncated;
}

typedef _Proposal = ({String kind, Map<String, String> params});

typedef _Outcome = ({int? id, String kind, String reason});

typedef _Assembly = ({AssembledContext ctx, List<Turn> included});

typedef _ProposeResult = ({_ToolCall call, int? actionId, String reason, String? warning});

/// Orchestrates the commando room: turns with layered memory and a bounded tool loop, search, voice state, inbox and approval-gated actions, guarded by the answer and daily cost caps of `room.yaml`. Knows nothing about HTTP.
class RoomService {
  /// Creates the service; every collaborator is injected ([debugLog] defaults to a stdout ring buffer, [prices] to the core defaults, [redactor] to a no-op, [imageCapable] to the provider-based default rule); `actionOutputChars`, `toolResultChars` and `maxProposalsPerKind` override the room.yaml settings when given; [rules] fixes the prompt rules (null = read `room/rules` of the config root per call).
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
    RoomDebugLog? debugLog,
    PriceTable? prices,
    RoomRedactor? redactor,
    this.imageCapable,
    this._actionOutputChars,
    this._toolResultChars,
    this._maxProposalsPerKind,
    this.rules,
  }) : _now = now ?? _utcNow,
       debugLog = debugLog ?? RoomDebugLog(),
       prices = prices ?? PriceTable.defaults(),
       redactor = redactor ?? RoomRedactor.none();

  /// The room store.
  final RoomStore store;

  /// The voice configuration.
  final VoiceConfig voices;

  /// The voice caller (providers and machine of the voices).
  final VoiceCaller caller;

  /// The context assembler: the only code that selects the layered memory of a voice call.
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

  /// The debug log receiving one line per voice call (and turn failures).
  final RoomDebugLog debugLog;

  /// Prices used for the cost of a voice call in the debug log and the call records (built-in prices are the fallback per model).
  final PriceTable prices;

  /// Redacts secret values before text reaches a voice, the store or an event.
  final RoomRedactor redactor;

  /// Decides whether the route of a voice accepts image input (null = the default rule of `routeSupportsImages`).
  final bool Function(VoiceSpec spec)? imageCapable;

  /// Fixed prompt rules (tests); null loads `room/rules` of the config root on every call.
  final RoomRules? rules;

  final DateTime Function() _now;

  final int? _actionOutputChars;

  final int? _toolResultChars;

  final int? _maxProposalsPerKind;

  final Map<String, Map<String, List<String>>> _pendingToolResults = {};

  final Map<int, String> _proposers = {};

  static DateTime _utcNow() => DateTime.now().toUtc();

  static final RegExp _dayPattern = RegExp(r'^\d{4}-\d{2}-\d{2}$');

  static final RegExp _turnLabelPattern = RegExp(r'^\[(?:verbatim|condensed) t(\d+)\]$');

  RoomRules get _rules => rules ?? RoomRules.load(voices.configRoot);

  /// Max chars of the action output fed back to voices (head plus tail): the constructor override, else room.yaml `actionOutputChars`.
  int get actionOutputChars => _actionOutputChars ?? voices.settings.actionOutputChars;

  /// Max chars of one read-tool result fed back to voices (head plus tail): the constructor override, else room.yaml `toolResultChars`.
  int get toolResultChars => _toolResultChars ?? voices.settings.toolResultChars;

  /// Max accepted proposals of one action kind per answer: the constructor override, else room.yaml `maxProposalsPerKind`.
  int get maxProposalsPerKind => _maxProposalsPerKind ?? voices.settings.maxProposalsPerKind;

  /// True when the route of [spec] accepts images: the injected rule, else provider kind anthropic, else a provider with id claude.
  bool routeSupportsImages(VoiceSpec spec) {
    final rule = imageCapable;
    if (rule != null) return rule(spec);
    final route = spec.route;
    if (route == null) return false;
    final kind = caller.machine?.providers[route.providerId]?.kind;
    if (kind != null) return kind == 'anthropic';
    try {
      return resolveVoiceProvider(caller, spec).id == 'claude';
    } catch (_) {
      return false;
    }
  }

  /// The summed known cost in USD of all room call records (every room) created on the current server-local day of the injected clock; unknown costs count as 0.
  Future<double> todayVoiceCostUsd() async {
    final today = roomLocalDayKey(_now());
    var sum = 0.0;
    for (final r in await store.listCallRecords()) {
      if (roomLocalDayKey(r.created) == today) sum += r.costUsd ?? 0;
    }
    return sum;
  }

  Future<void> _checkDailyCap() async {
    final cap = voices.settings.dailyCostCapUsd;
    if (cap == null) return;
    final spent = await todayVoiceCostUsd();
    if (spent >= cap) throw RoomDailyCapReached(capUsd: cap, spentUsd: spent);
  }

  static double _knownCost(List<_PendingCall> calls) {
    var sum = 0.0;
    for (final c in calls) {
      sum += c.costUsd ?? 0;
    }
    return sum;
  }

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

  /// The newest [limit] turns of [roomId], oldest first (failed turns included so they can be retried).
  Future<List<Turn>> turns(String roomId, {int limit = 50}) => store.listTurns(roomId, last: limit);

  /// The verbatim turn [turnId], or null.
  Future<Turn?> recall(int turnId) => store.turn(turnId);

  /// The stored bytes and mime type of turn attachment [id], or null when unknown.
  Future<TurnAttachmentData?> attachment(int id) => store.attachment(id);

  /// The tool trace of answer turn [turnId]: tool name, arguments, bounded result and artefact ref per call.
  Future<List<ArtefactRef>> toolTrace(int turnId) => store.artefactRefsForTurn(turnId);

  /// Bounded content of artefact [ref] inside the configured roots (same rules as the open tool); a blank ref throws ArgumentError.
  Future<RecallResult> artefact(String ref) async {
    if (ref.trim().isEmpty) throw ArgumentError('ref must not be empty');
    return recallTools.open(ref.trim());
  }

  /// The journal of [roomId] for [day] (`yyyy-mm-dd`), or null when none; a bad day or an unknown room throws ArgumentError.
  Future<JournalEntry?> journal(String roomId, String day) async {
    final d = day.trim();
    final parsed = _dayPattern.hasMatch(d) ? DateTime.tryParse(d) : null;
    if (parsed == null || dayKey(DateTime.utc(parsed.year, parsed.month, parsed.day)) != d) {
      throw ArgumentError('day must be yyyy-mm-dd');
    }
    if (await store.room(roomId) == null) throw ArgumentError('unknown room $roomId');
    return store.journalFor(roomId, d);
  }

  /// Full-text search; without [roomId] it spans all rooms.
  Future<List<SearchHit>> search(String query, {String? roomId, int limit = 20}) =>
      store.search(query, roomId: roomId, limit: limit);

  /// True when [id] is a configured voice.
  bool isKnownVoice(String id) => voices.has(id);

  /// Collects the manual tasks of finished runs below the Gantry home into the store (collector errors are logged, never thrown) and returns every stored task.
  Future<List<RoomManualTask>> syncManualTasks() async {
    try {
      await collectManualTasks(store, home: actions.home);
    } catch (e) {
      debugLog.add(redactor.redact('room: collecting manual tasks failed: $e'));
    }
    return store.listManualTasks();
  }

  /// The stored manual tasks in state open.
  Future<List<RoomManualTask>> openManualTasks() => store.listManualTasks(state: ManualTaskState.open);

  /// Sets the state of manual task [id]; null for an unknown id, an unknown state throws ArgumentError.
  Future<RoomManualTask?> setManualTaskState(int id, String state) async {
    try {
      return await store.setManualTaskState(id, state);
    } on RoomStoreException {
      return null;
    }
  }

  Future<String> _manualTasksBlock() async {
    try {
      await syncManualTasks();
      return roomManualTasksBlock(await openManualTasks());
    } catch (e) {
      debugLog.add(redactor.redact('room: reading the open manual tasks failed: $e'));
      return '';
    }
  }

  /// Per voice: turns since it last spoke, whether the nudge threshold is exceeded, its availability and its missing or unreadable docs.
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
      final spec = voices.voice(id);
      var available = true;
      var reason = '';
      try {
        resolveVoiceProvider(caller, spec);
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
          docErrors: checkRoomDocs(spec.docs, configRoot: voices.configRoot, roots: tools.roots),
        ).toJson(),
      );
    }
    return out;
  }

  /// Runs one turn with optional image [attachments]: throws ArgumentError at once for an unknown voice, an empty prompt or invalid attachments; the stream always ends with `done`.
  Stream<RoomTurnEvent> postTurn({
    required String roomId,
    required String prompt,
    String voice = 'lead',
    List<TurnAttachment> attachments = const [],
  }) {
    if (!isKnownVoice(voice)) throw ArgumentError.value(voice, 'voice', 'unknown voice');
    if (prompt.trim().isEmpty) throw ArgumentError.value(prompt, 'prompt', 'must not be empty');
    _validateAttachments(attachments);
    return _postTurn(roomId, prompt.trim(), voice, attachments);
  }

  static void _validateAttachments(List<TurnAttachment> attachments) {
    if (attachments.length > kRoomMaxImagesPerTurn) {
      throw ArgumentError('at most $kRoomMaxImagesPerTurn images per turn, got ${attachments.length}');
    }
    for (var i = 0; i < attachments.length; i++) {
      final a = attachments[i];
      if (!kRoomImageMimeTypes.contains(a.mimeType)) {
        throw ArgumentError('image ${i + 1} has mime type "${a.mimeType}" (allowed: ${kRoomImageMimeTypes.join(', ')})');
      }
      final data = a.base64Data ?? '';
      final padding = data.endsWith('==') ? 2 : (data.endsWith('=') ? 1 : 0);
      final decoded = data.isEmpty ? 0 : (data.length * 3 ~/ 4) - padding;
      if (a.sizeBytes > kRoomMaxImageBytes || decoded > kRoomMaxImageBytes) {
        throw ArgumentError('image ${i + 1} is larger than $kRoomMaxImageBytes bytes');
      }
    }
  }

  /// Retries the failed user turn [turnId] on [voice], reusing the same turn; throws before streaming for an unknown turn or voice (ArgumentError) or a turn that is not a failed user turn (StateError).
  Future<Stream<RoomTurnEvent>> retryTurn(int turnId, {String voice = 'lead'}) async {
    final turn = await store.turn(turnId);
    if (turn == null) throw ArgumentError('unknown turn $turnId');
    if (turn.role != TurnRole.user || !turn.isFailed) {
      throw StateError('turn $turnId is not a failed user turn');
    }
    if (!isKnownVoice(voice)) throw ArgumentError.value(voice, 'voice', 'unknown voice');
    final reset = await store.updateTurnState(turnId, state: TurnState.ok);
    return _runTurn(await _withImageData(reset), voice, retry: true);
  }

  Future<Turn> _withImageData(Turn turn) async {
    if (turn.attachments.isEmpty) return turn;
    final out = <TurnAttachment>[];
    for (final a in turn.attachments) {
      final data = await store.attachment(a.id);
      out.add(
        TurnAttachment(
          id: a.id,
          mimeType: a.mimeType,
          sizeBytes: a.sizeBytes,
          base64Data: data == null ? null : base64.encode(data.bytes),
        ),
      );
    }
    return turn.copyWith(attachments: out);
  }

  Stream<RoomTurnEvent> _postTurn(String roomId, String prompt, String voice, List<TurnAttachment> attachments) async* {
    final user = await store.appendTurn(
      roomId: roomId,
      role: TurnRole.user,
      content: prompt,
      created: _now(),
      attachments: attachments,
    );
    final stored = user.attachments;
    final withData = attachments.isEmpty
        ? user
        : user.copyWith(
            attachments: [
              for (var i = 0; i < attachments.length; i++)
                TurnAttachment(
                  id: i < stored.length ? stored[i].id : 0,
                  mimeType: attachments[i].mimeType,
                  sizeBytes: attachments[i].sizeBytes,
                  base64Data: attachments[i].base64Data,
                ),
            ],
          );
    yield* _runTurn(withData, voice);
  }

  static String _cut(String s, int max) => s.length <= max ? s : s.substring(0, max);

  static String _oneLine(String s) => s.replaceAll(RegExp(r'\s+'), ' ').trim();

  static String _proposalKey(_Proposal p) {
    final keys = p.params.keys.toList()..sort();
    return '${p.kind}|${[for (final k in keys) '$k=${p.params[k]}'].join('&')}';
  }

  static String _refusalSignature(_Proposal p) {
    String v(String key) => _oneLine(p.params[key] ?? '');
    final target = switch (p.kind) {
      ActionKind.command => v('command'),
      ActionKind.writeFile => v('path'),
      ActionKind.validate || ActionKind.run => v('runFile'),
      ActionKind.cancel || ActionKind.merge => v('runId'),
      ActionKind.answer => v('escalationId'),
      _ => _proposalKey(p),
    };
    return '${p.kind}|$target';
  }

  _ToolCall _redacted(_ToolCall c) => _ToolCall(
    tool: c.tool,
    arg: redactor.redact(c.arg),
    label: redactor.redact(c.label),
    text: redactor.redact(c.text),
    truncated: c.truncated,
  );

  static List<ContextImage> _contextImages(List<TurnAttachment> attachments) {
    final out = <ContextImage>[];
    final total = attachments.length;
    for (var i = 0; i < total; i++) {
      final data = (attachments[i].base64Data ?? '').trim();
      if (data.isEmpty) continue;
      out.add(
        ContextImage(
          description: 'Image ${i + 1} of $total attached by Frank to this turn',
          base64: data,
          mimeType: attachments[i].mimeType,
        ),
      );
    }
    return out;
  }

  List<String> _takePendingToolResults(String roomId, String voice) {
    final byVoice = _pendingToolResults[roomId];
    final list = byVoice?.remove(voice);
    if (byVoice != null && byVoice.isEmpty) _pendingToolResults.remove(roomId);
    return list ?? const <String>[];
  }

  void _queueToolResults(String roomId, String voice, List<String> texts, {bool front = false}) {
    if (texts.isEmpty) return;
    final list = _pendingToolResults.putIfAbsent(roomId, () => <String, List<String>>{}).putIfAbsent(voice, () => <String>[]);
    if (front) {
      list.insertAll(0, texts);
    } else {
      list.addAll(texts);
    }
  }

  Future<List<String>> _saveCalls(String roomId, int? turnId, List<_PendingCall> calls) async {
    final failures = <String>[];
    for (final c in calls) {
      try {
        await store.saveCallRecord(c.toRecord(roomId: roomId, turnId: turnId, created: _now()));
      } catch (e) {
        final msg = redactor.redact('call record save failed: voice ${c.voice} turn ${turnId ?? '-'}: $e');
        debugLog.add('room: $msg');
        failures.add(msg);
      }
    }
    calls.clear();
    return failures;
  }

  Future<String> _actionSummaryLine(List<_Outcome> outcomes) async {
    if (outcomes.isEmpty) return '';
    final parts = <String>[];
    for (final o in outcomes) {
      final kind = o.kind.isEmpty ? '(no kind)' : o.kind;
      final id = o.id;
      if (id == null) {
        parts.add('$kind: refused (${o.reason})');
        continue;
      }
      RoomAction? a;
      try {
        a = await store.action(id);
      } catch (e) {
        parts.add('#$id $kind: state unreadable ($e)');
        continue;
      }
      if (a == null) {
        parts.add('#$id $kind: no action record');
        continue;
      }
      final target = actionShortTarget(a);
      final status = a.status.trim().isEmpty ? 'unknown' : a.status.trim();
      final at = formatServerTime(actionLastChange(a), toServerTime: assembler.toServerTime);
      parts.add('#${a.id} ${a.kind}${target.isEmpty ? '' : ' $target'}: $status ($at)');
    }
    return _oneLine('$kRoomActionSummaryPrefix${parts.join('; ')}');
  }

  Stream<RoomTurnEvent> _runTurn(Turn user, String voice, {bool retry = false}) async* {
    final roomId = user.roomId;
    final prompt = user.content;
    var doneId = user.id;
    var answerStored = false;
    final proposedIds = <int>[];
    final pendingCalls = <_PendingCall>[];
    var pending = const <String>[];
    yield RoomTurnEvent('started', {'turnId': user.id, 'voice': voice, if (retry) 'retry': true});
    try {
      final spec = voices.voice(voice);
      pending = _takePendingToolResults(roomId, voice);
      final images = <ContextImage>[];
      var imageNote = '';
      final attachments = user.attachments;
      if (attachments.isNotEmpty) {
        if (routeSupportsImages(spec)) images.addAll(_contextImages(attachments));
        if (images.isEmpty) imageNote = roomImagesUnreadableLine(attachments.length);
      }
      final assembly = await _assemble(roomId, spec, prompt, beforeTurnId: user.id);
      final ctx = assembly.ctx;
      final items = [...ctx.verbatim, ...ctx.memory, ...ctx.docs];
      yield RoomTurnEvent('context', {
        'items': items.length,
        'labels': [for (final i in items) i.label],
        'memoryTokens': ctx.memoryTokens,
      });
      final system = _systemFor(spec);
      final tasksBlock = voice == 'lead' ? await _manualTasksBlock() : '';
      final calls = <_ToolCall>[];
      final proposedByKind = <String, int>{};
      final refusedBySignature = <String, int>{};
      final seen = <String>{};
      final outcomes = <_Outcome>[];
      final answerCap = voices.settings.answerCostCapUsd;
      var capReached = false;
      var round = 0;
      Map<String, dynamic> json;
      while (true) {
        final forced = round >= kRoomMaxToolRounds || capReached;
        final sections = [
          ...await _liveSections(roomId, spec, assembly),
          if (tasksBlock.isNotEmpty) redactor.redact(tasksBlock),
        ];
        json = await _invoke(
          spec,
          system,
          _input(prompt, calls, forced: forced, pending: pending, imageNote: imageNote),
          sections,
          tools: !forced,
          images: images,
          roomId: roomId,
          onCall: pendingCalls.add,
        );
        final requests = forced ? const <({String tool, String arg})>[] : _requestsOf(json);
        final proposals = <_Proposal>[
          for (final p in _proposalsOf(json))
            if (seen.add(_proposalKey(p))) p,
        ];
        if (!forced && requests.isEmpty && proposals.isEmpty) break;
        if (!forced) round++;
        for (final r in requests.take(kRoomMaxToolRequestsPerRound)) {
          final call = _redacted(await _runTool(r.tool, r.arg, roomId));
          calls.add(call);
          yield RoomTurnEvent('tool', {
            'round': round,
            'tool': call.tool,
            'label': call.label,
            'truncated': call.truncated,
          });
        }
        for (final p in proposals) {
          final r = await _propose(p, voice, roomId, proposedByKind, refusedBySignature);
          final call = _redacted(r.call);
          calls.add(call);
          if (r.actionId != null) proposedIds.add(r.actionId!);
          outcomes.add((id: r.actionId, kind: p.kind, reason: r.reason));
          final warning = r.warning;
          if (warning != null) yield RoomTurnEvent('warning', {'message': redactor.redact(warning)});
          yield RoomTurnEvent('tool', {
            'round': round,
            'tool': 'propose',
            'label': call.label,
            'truncated': false,
            'kind': p.kind,
            'proposed': r.actionId != null,
          });
        }
        if (forced) break;
        if (_knownCost(pendingCalls) > answerCap) {
          capReached = true;
          final note = roomAnswerCapNote(answerCap);
          debugLog.add('room: turn ${user.id} (voice $voice): $note');
          yield RoomTurnEvent('warning', {'message': note});
        }
      }
      var answerText = '${json['answer'] ?? ''}'.trim();
      if (answerText.isEmpty) answerText = '(no answer)';
      final summary = await _actionSummaryLine(outcomes);
      if (summary.isNotEmpty) answerText = '$answerText\n\n$summary';
      if (capReached) answerText = '$answerText\n\n${roomAnswerCapNote(answerCap)}';
      answerText = redactor.redact(answerText);
      final model = spec.route?.model ?? '';
      final answer = await store.appendTurn(
        roomId: roomId,
        role: TurnRole.assistant,
        voice: voice,
        model: model,
        content: answerText,
        created: _now(),
      );
      answerStored = true;
      doneId = answer.id;
      for (final w in await _saveCalls(roomId, answer.id, pendingCalls)) {
        yield RoomTurnEvent('warning', {'message': w});
      }
      final warnings = <String>[];
      for (final c in calls) {
        final bounded = capOutput(c.text);
        try {
          await store.addArtefactRef(
            ArtefactRef(
              roomId: roomId,
              turnId: answer.id,
              tool: c.tool,
              ref: c.label,
              content: bounded,
              created: _now(),
              arguments: c.arg,
              truncated: c.truncated || bounded.length != c.text.length,
            ),
          );
        } catch (e) {
          warnings.add(redactor.redact('tool trace ${c.label} of turn ${answer.id} was not stored: $e'));
        }
      }
      for (final w in warnings) {
        debugLog.add('room: $w');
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
          failure = redactor.redact('condenser failed: $e');
        }
        if (failure != null) {
          debugLog.add('room: $failure');
          yield RoomTurnEvent('warning', {'message': failure});
        }
      }
    } catch (e) {
      final msg = redactor.redact('$e');
      if (pendingCalls.isNotEmpty) {
        for (final w in await _saveCalls(roomId, answerStored ? doneId : user.id, pendingCalls)) {
          yield RoomTurnEvent('warning', {'message': w});
        }
      }
      if (answerStored) {
        debugLog.add('room: turn ${user.id} failed after its answer $doneId was stored: $msg');
        yield RoomTurnEvent('error', {
          'message': 'turn ${user.id} failed after the answer was stored: $msg',
          'turnId': doneId,
          'retryable': false,
          'proposedActionIds': proposedIds,
        });
      } else {
        _queueToolResults(roomId, voice, pending, front: true);
        try {
          await store.updateTurnState(user.id, state: TurnState.failed, error: _cut(msg, kFailedTurnErrorChars));
        } catch (e2) {
          debugLog.add(redactor.redact('room: marking turn ${user.id} as failed did not work: $e2'));
        }
        debugLog.add('room: turn ${user.id} failed (voice $voice): ${_cut(msg, kFailedTurnErrorChars)}');
        yield RoomTurnEvent('error', {
          'message': 'voice $voice failed: $msg. Retry: POST /room/turns/${user.id}/retry',
          'turnId': user.id,
          'retryable': true,
          'proposedActionIds': proposedIds,
        });
      }
    }
    yield RoomTurnEvent('done', {'turnId': doneId});
  }

  Future<_ProposeResult> _propose(
    _Proposal p,
    String voice,
    String roomId,
    Map<String, int> proposedByKind,
    Map<String, int> refusedBySignature,
  ) async {
    final kind = p.kind;
    final kindLabel = kind.isEmpty ? '(no kind)' : kind;
    final args = jsonEncode({'kind': kind, 'params': p.params});
    final label = '[propose $kindLabel]';
    _ProposeResult refuse(String reason) => (
      call: _ToolCall(tool: 'propose', arg: args, label: label, text: 'refused ($kind): $reason'),
      actionId: null,
      reason: reason,
      warning: 'proposed action $kind refused: $reason',
    );
    final limit = maxProposalsPerKind;
    if ((proposedByKind[kind] ?? 0) >= limit) {
      return refuse('at most $limit proposals of kind $kindLabel per answer');
    }
    final signature = _refusalSignature(p);
    final priorRefusals = refusedBySignature[signature] ?? 0;
    if (priorRefusals >= kRoomMaxProposeAttemptsPerKind) {
      return refuse('it repeats a refused $kindLabel proposal; no further correction allowed in this turn');
    }
    try {
      final action = await actions.propose(kind: kind, params: p.params, proposedBy: voice, roomId: roomId);
      _proposers[action.id] = voice;
      proposedByKind[kind] = (proposedByKind[kind] ?? 0) + 1;
      return (
        call: _ToolCall(
          tool: 'propose',
          arg: args,
          label: label,
          text: 'proposed action #${action.id} ($kind): ${action.argv.join(' ')}',
        ),
        actionId: action.id,
        reason: '',
        warning: null,
      );
    } catch (e) {
      final refused = priorRefusals + 1;
      refusedBySignature[signature] = refused;
      final reason = e is RoomActionException ? e.message : 'propose failed: $e';
      return refuse(
        refused >= kRoomMaxProposeAttemptsPerKind ? '$reason; no further correction allowed in this turn' : reason,
      );
    }
  }

  /// The waiting escalations.
  Future<List<InboxItem>> inboxItems() => inbox.waiting();

  /// A lead draft text for [escId] (stored in the decision record), or null for an unknown escalation; the voice call is stored as a call record with turn id null and is refused with `RoomDailyCapReached` when the daily cap is reached.
  Future<String?> draftEscalation(String escId, {String roomId = kGeneralRoomId}) async =>
      (await draftEscalationParts(escId, roomId: roomId))?.answerText;

  /// A structured lead draft for [escId]: answerText (stored as draftAnswer), option and reasoning (stored as a lead turn in [roomId] when non-empty); the lead call gets the open manual tasks block like every lead call and runs the same read-only tool loop as a lead turn (rounds, requests per round and the answer cost cap reused), proposals are ignored and every round is recorded as a call record with turn id null; null for an unknown escalation.
  Future<EscalationDraft?> draftEscalationParts(String escId, {String roomId = kGeneralRoomId}) async {
    if (await inbox.find(escId) == null) return null;
    final spec = voices.voice('lead');
    final draft = await inbox.draftStructured(escId, (item) async {
      final assembly = await _assemble(roomId, spec, item.escalation.question);
      final tasksBlock = await _manualTasksBlock();
      final head = StringBuffer()
        ..writeln('Draft Frank\'s answer to this Gantry escalation. Name the option you recommend and why; Frank decides.')
        ..writeln()
        ..writeln(const JsonEncoder.withIndent('  ').convert(item.toJson()))
        ..writeln();
      final system = _systemFor(spec);
      final recorded = <_PendingCall>[];
      final calls = <_ToolCall>[];
      final answerCap = voices.settings.answerCostCapUsd;
      var capReached = false;
      var round = 0;
      var json = <String, dynamic>{};
      try {
        while (true) {
          final forced = round >= kRoomMaxToolRounds || capReached;
          json = await _invoke(
            spec,
            system,
            _draftInput(head.toString(), calls, forced: forced),
            [
              ...await _liveSections(roomId, spec, assembly),
              if (tasksBlock.isNotEmpty) redactor.redact(tasksBlock),
            ],
            tools: !forced,
            draftFields: true,
            roomId: roomId,
            onCall: recorded.add,
          );
          // proposedActions of a draft round are dropped on purpose: a draft never proposes or executes
          // anything, so the approval rule (nothing runs without an approve call) stays intact.
          final requests = forced ? const <({String tool, String arg})>[] : _requestsOf(json);
          if (requests.isEmpty) break;
          round++;
          for (final r in requests.take(kRoomMaxToolRequestsPerRound)) {
            final call = _redacted(await _runTool(r.tool, r.arg, roomId));
            calls.add(call);
            debugLog.add(
              'room: draft $escId round $round tool ${call.tool} ${call.label}${call.truncated ? ' (truncated)' : ''}',
            );
          }
          if (_knownCost(recorded) > answerCap) {
            capReached = true;
            debugLog.add('room: draft $escId: ${roomAnswerCapNote(answerCap)}');
          }
        }
      } finally {
        await _saveCalls(roomId, null, recorded);
      }
      final parsed = EscalationDraft.fromModel(
        json,
        optionIds: [for (final o in item.escalation.options) o.id],
      );
      return EscalationDraft(
        answerText: redactor.redact(parsed.answerText),
        option: parsed.option,
        reasoning: redactor.redact(parsed.reasoning),
      );
    });
    if (draft.reasoning.isNotEmpty) await _storeDraftReasoning(roomId, draft.reasoning, spec.route?.model ?? '');
    return draft;
  }

  // The input of one draft round: draft head, provenance, tools block with the no-proposals note, the draft fields
  // instruction and the tool results gathered so far.
  String _draftInput(String head, List<_ToolCall> calls, {required bool forced}) {
    final rules = _rules;
    final sb = StringBuffer()
      ..write(head)
      ..writeln(roomProvenanceBlock(rules))
      ..writeln()
      ..writeln(roomToolsBlock(forced: forced, rules: rules))
      ..writeln(_kDraftToolsNote)
      ..writeln()
      ..writeln(kRoomDraftFieldsInstruction);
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

  Future<void> _storeDraftReasoning(String roomId, String reasoning, String model) async {
    try {
      if (await store.room(roomId) == null) {
        if (roomId == kGeneralRoomId) {
          await store.ensureRoom();
        } else if (roomId.startsWith('ws-') && roomId.length > 3) {
          await store.ensureRoom(workspace: roomId.substring(3));
        }
      }
      await store.appendTurn(
        roomId: roomId,
        role: TurnRole.assistant,
        voice: 'lead',
        model: model,
        content: reasoning,
        created: _now(),
      );
    } catch (e) {
      debugLog.add(redactor.redact('room: storing the draft reasoning in room $roomId failed: $e'));
    }
  }

  /// Only creates a PROPOSED answer action for Frank's text and option (nothing runs, no handled row); null for an unknown escalation.
  Future<RoomAction?> answerEscalation(
    String escId, {
    String text = '',
    String? option,
    String roomId = kGeneralRoomId,
  }) async {
    if (await inbox.find(escId) == null) return null;
    return actions.propose(
      kind: ActionKind.answer,
      params: {
        'escalationId': escId,
        if (option != null && option.trim().isNotEmpty) 'option': option.trim(),
        if (text.trim().isNotEmpty) 'text': text,
      },
      proposedBy: 'frank',
      roomId: roomId,
    );
  }

  /// Actions newest first, optionally filtered by room and status.
  Future<List<RoomAction>> listActions({String? roomId, String? status}) =>
      store.listActions(roomId: roomId, status: status);

  /// Approves and executes the proposed action [id] (the only path that executes anything; a dangerous command needs [confirm]); an answer action executed with exit code 0 records its escalation as handled, and every executed or failed action of any kind is stored as a tool turn and fed back to the proposing voice.
  Future<RoomAction> approveAction(String id, {bool confirm = false}) async {
    final action = await actions.approve(id, confirm: confirm);
    if (_isExecutedAnswer(action)) await _recordHandled(action);
    await _feedBack(action);
    return action;
  }

  /// Rejects the proposed action [id] for good; a rejected answer never records a handled row.
  Future<RoomAction> rejectAction(String id) => actions.reject(id);

  static bool _isExecutedAnswer(RoomAction a) =>
      a.kind == ActionKind.answer && a.status == ActionStatus.executed && a.exitCode == 0;

  String _toolResultText(RoomAction a) {
    final tail = a.outputTail.trim();
    final error = a.error.trim();
    final String head;
    final String body;
    if (a.kind == ActionKind.command || a.kind == ActionKind.writeFile) {
      final sb = StringBuffer();
      if (tail.isNotEmpty) sb.write(a.outputTail);
      if (error.isNotEmpty) {
        if (sb.isNotEmpty) sb.write('\n');
        sb.write('error: ${a.error}');
      }
      body = sb.toString();
      if (a.kind == ActionKind.command) {
        head = 'tool result (command #${a.id}, exit ${a.exitCode ?? '-'}):';
      } else {
        head = 'tool result (write_file #${a.id}, ${a.status}, ${a.params['path'] ?? ''}):';
      }
    } else {
      final exit = a.exitCode == null ? '' : ', exit ${a.exitCode}';
      head = 'tool result (${a.kind} #${a.id}, ${a.status}$exit):';
      body = tail.isNotEmpty ? a.outputTail : (error.isNotEmpty ? 'error: ${a.error}' : '(no output)');
    }
    final capped = body.isEmpty ? '' : capHeadTail(body, maxChars: actionOutputChars);
    return redactor.redact(capped.isEmpty ? head : '$head\n$capped');
  }

  Future<void> _feedBack(RoomAction action) async {
    if (action.status != ActionStatus.executed && action.status != ActionStatus.failed) return;
    final text = _toolResultText(action);
    final voice = _proposers.remove(action.id) ?? 'lead';
    try {
      await store.appendTurn(
        roomId: action.roomId,
        role: TurnRole.tool,
        voice: voice,
        content: text,
        created: _now(),
      );
    } catch (e) {
      debugLog.add(redactor.redact('room: storing the tool result of action #${action.id} failed: $e'));
    }
    _queueToolResults(action.roomId, voice, [text]);
  }

  Future<void> _recordHandled(RoomAction action) async {
    final params = action.params;
    final escId = '${params['escalationId'] ?? ''}'.trim();
    if (escId.isEmpty) return;
    final text = '${params['text'] ?? ''}';
    final option = '${params['option'] ?? ''}'.trim();
    try {
      await inbox.recordHandled(escId, finalText: text, option: option.isEmpty ? null : option);
    } catch (e) {
      stderr.writeln('room: recording escalation $escId as handled failed: $e');
    }
  }

  String _systemFor(VoiceSpec spec) {
    final base = voices.systemPromptFor(spec.id);
    if (spec.id == 'lead') return leadSystemPrompt(base, memoryInstructions: _rules.memory);
    return base;
  }

  VoiceAnswerPart _part(String system, {required bool tools, bool draftFields = false}) => VoiceAnswerPart(
    instructions: system,
    extraProperties: [
      if (tools)
        ArrayProperty(
          'toolRequests',
          itemsType: JsonPropertyType.object,
          objectProperties: {'tool': StringProperty('tool'), 'arg': StringProperty('arg')},
        ),
      roomProposalProperty(),
      if (draftFields) ...[
        StringProperty('answerText'),
        StringProperty('option'),
        StringProperty('reasoning'),
      ],
    ],
  );

  Future<Map<String, dynamic>> _invoke(
    VoiceSpec spec,
    String system,
    String input,
    List<String> sections, {
    required bool tools,
    bool draftFields = false,
    List<ContextImage> images = const [],
    String roomId = '',
    void Function(_PendingCall call)? onCall,
  }) async {
    await _checkDailyCap();
    return _callVoice(
      caller: caller,
      spec: spec,
      part: _part(system, tools: tools, draftFields: draftFields),
      input: input,
      sections: [serverClockSection(_now()), ...sections],
      debugLog: debugLog,
      prices: prices,
      images: images,
      redactor: redactor,
      room: roomId,
      onCall: onCall,
    );
  }

  String _input(
    String prompt,
    List<_ToolCall> calls, {
    required bool forced,
    List<String> pending = const [],
    String imageNote = '',
  }) {
    final rules = _rules;
    final sb = StringBuffer();
    if (pending.isNotEmpty) {
      sb.writeln('## Tool results of approved actions');
      for (final p in pending) {
        sb
          ..writeln()
          ..writeln(redactor.redact(p));
      }
      sb.writeln();
    }
    sb
      ..writeln('## Prompt')
      ..writeln(prompt);
    if (imageNote.isNotEmpty) sb.writeln(imageNote);
    sb
      ..writeln()
      ..writeln(roomProvenanceBlock(rules))
      ..writeln()
      ..writeln(roomToolsBlock(forced: forced, rules: rules));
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

  static List<_Proposal> _proposalsOf(Map<String, dynamic> json) {
    final raw = json['proposedActions'];
    if (raw is! List) return const [];
    final out = <_Proposal>[];
    for (final r in raw) {
      if (r is! Map) continue;
      final p = proposalFromJson(r.map((k, v) => MapEntry('$k', v)));
      if (p.kind.isEmpty && p.params.isEmpty) continue;
      out.add(p);
    }
    return out;
  }

  static List<String> _words(String s) => s.split(RegExp(r'\s+')).where((w) => w.isNotEmpty).toList();

  static String _refLabel(String ref) => '[artefact $ref]';

  _ToolCall _fromResult(String tool, String arg, String label, RoomToolResult r) =>
      _capped(tool, arg, label, r.text, truncated: r.truncated);

  static String _prettyRequest(String raw) {
    try {
      return const JsonEncoder.withIndent('  ').convert(jsonDecode(raw));
    } catch (_) {
      return raw;
    }
  }

  _ToolCall _capped(String tool, String arg, String label, String text, {bool truncated = false}) {
    final capped = capToolResult(text, maxChars: toolResultChars);
    return _ToolCall(
      tool: tool,
      arg: arg,
      label: label,
      text: capped,
      truncated: truncated || capped.length != text.length,
    );
  }

  Future<_ToolCall> _readCall(String roomId, String arg) async {
    const tool = 'read_call';
    final trimmed = arg.trim();
    final w = _words(trimmed);
    final id = w.isEmpty ? null : int.tryParse(w.first.replaceAll(RegExp(r'[^0-9]'), ''));
    if (id == null) {
      return _ToolCall(tool: tool, arg: arg, label: '[read_call $arg]', text: 'error: read_call needs a turn id');
    }
    final space = trimmed.indexOf(RegExp(r'\s'));
    final filter = space < 0 ? '' : trimmed.substring(space).trim();
    final label = '[read_call t$id${filter.isEmpty ? '' : ' "$filter"'}]';
    final list = await store.listCallRecords(roomId: roomId, turnId: id);
    if (list.isEmpty) return _ToolCall(tool: tool, arg: arg, label: label, text: 'no call record for t$id');
    final sb = StringBuffer();
    for (final r in list.reversed) {
      final full = await store.callRecord(r.id) ?? r;
      final cost = r.costUsd == null ? 'unknown' : '\$${r.costUsd!.toStringAsFixed(4)}';
      sb.writeln(
        'call #${r.id} voice ${r.voice} route ${r.route.isEmpty ? '-' : r.route} model ${r.model.isEmpty ? '-' : r.model} '
        'in ${r.inputTokens} out ${r.outputTokens} cost $cost ms ${r.durationMs} '
        'error ${r.error.isEmpty ? '-' : _oneLine(r.error)}',
      );
      final lines = _prettyRequest(full.request).split('\n');
      if (filter.isEmpty) {
        sb.writeln('request:');
        for (final l in lines) {
          sb.writeln(l);
        }
      } else {
        final f = filter.toLowerCase();
        final kept = [for (final l in lines) if (l.toLowerCase().contains(f)) l];
        sb.writeln('request lines containing "$filter" (${kept.length}):');
        for (final l in kept) {
          sb.writeln(l);
        }
      }
      sb.writeln();
    }
    return _capped(tool, arg, label, sb.toString());
  }

  _ToolCall _readLog(String arg) {
    const tool = 'read_log';
    final lines = debugLog.matching(arg, limit: kRoomReadLogMaxLines);
    final label = '[read_log ${arg.trim()}]';
    if (lines.isEmpty) return _ToolCall(tool: tool, arg: arg, label: label, text: 'no log lines matching "$arg"');
    return _capped(tool, arg, label, lines.join('\n'));
  }

  Future<_ToolCall> _readSpend(String arg) async {
    const tool = 'read_spend';
    final days = <String>[];
    var group = '';
    for (final w in _words(arg)) {
      if (RegExp(r'^\d').hasMatch(w)) {
        days.add(w);
      } else {
        group = w;
      }
    }
    final label = _refLabel('read_spend ${arg.trim()}'.trim());
    if (days.length > 2) {
      return _ToolCall(tool: tool, arg: arg, label: label, text: 'error: read_spend takes at most two dates (from to)');
    }
    final r = await tools.dispatch({
      'tool': tool,
      'from': days.isNotEmpty ? days[0] : '',
      'to': days.length > 1 ? days[1] : '',
      'group': group,
    });
    return _fromResult(tool, arg, label, r);
  }

  Future<_ToolCall> _runTool(String tool, String arg, String roomId) async {
    try {
      switch (tool) {
        case 'recall':
          final id = int.tryParse(arg.replaceAll(RegExp(r'[^0-9]'), ''));
          if (id == null) {
            return _ToolCall(tool: tool, arg: arg, label: '[recall $arg]', text: 'error: recall needs a turn id');
          }
          final r = await recallTools.recall(id);
          return _capped(
            tool,
            arg,
            r.label,
            r.ok ? r.text : 'error: ${r.error}',
            truncated: r.text.contains(kRoomTruncationMarker),
          );
        case 'open':
          final r = await recallTools.open(arg);
          return _capped(
            tool,
            arg,
            r.label,
            r.ok ? r.text : 'error: ${r.error}',
            truncated: r.text.contains(kRoomTruncationMarker),
          );
        case 'read_call':
          return await _readCall(roomId, arg);
        case 'read_log':
          return _readLog(arg);
        case 'read_spend':
          return await _readSpend(arg);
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
              r = runs.runList(maxChars: toolResultChars);
            case 'run_status':
              r = await runs.status(arg, maxChars: toolResultChars);
            case 'run_escalations':
              r = await runs.escalations(arg, maxChars: toolResultChars);
            case 'run_review':
              r = await runs.review(arg, maxChars: toolResultChars);
            default:
              r = await runs.report(arg, maxChars: toolResultChars);
          }
          return _fromResult(tool, arg, _refLabel('$tool $arg'.trim()), r);
        default:
          return _fromResult(tool, arg, '[$tool]', RoomToolResult.denied(tool, 'unknown tool "$tool"'));
      }
    } catch (e) {
      return _ToolCall(tool: tool, arg: arg, label: '[$tool $arg]', text: 'error: $e');
    }
  }

  Future<List<String>> _liveSections(String roomId, VoiceSpec spec, _Assembly assembly) async {
    ContextItem? action;
    if (assembly.included.isNotEmpty || spec.memory == VoiceMemoryPolicy.full) {
      action = await assembler.actionStateFor(roomId, includedTurns: assembly.included);
    }
    final ctx = assembly.ctx;
    return [
      for (final i in ctx.memory) i.render(),
      for (final i in ctx.verbatim) i.render(),
      if (action != null) redactor.redact(action.render()),
      for (final i in ctx.docs) i.render(),
    ];
  }

  Future<_Assembly> _assemble(String roomId, VoiceSpec spec, String prompt, {int? beforeTurnId}) async {
    String? lastLeadAnswer;
    int? lastLeadTurnId;
    if (spec.memory == VoiceMemoryPolicy.none) {
      final before = await store.listTurns(roomId, beforeId: beforeTurnId, excludeFailed: true);
      for (var i = before.length - 1; i >= 0; i--) {
        final t = before[i];
        if (t.role == TurnRole.assistant && t.voice == 'lead') {
          lastLeadAnswer = t.content;
          lastLeadTurnId = t.id;
          break;
        }
      }
    }
    final docs = <String>[];
    final docLabels = <String>[];
    final loaded = loadRoomDocsChecked(
      spec.docs,
      configRoot: voices.configRoot,
      roots: tools.roots,
      budgetTokens: voices.settings.docsBudgetTokens,
    );
    for (final d in loaded.docs) {
      docs.add(redactor.redact(d.text));
      docLabels.add(d.label);
    }
    for (final e in loaded.errors) {
      docs.add(redactor.redact(e.reason));
      docLabels.add(docMissingLabel(e.path));
    }
    final ctx = await assembler.assemble(
      roomId: roomId,
      policy: spec.memory,
      prompt: prompt,
      docs: docs,
      docLabels: docLabels,
      lastLeadAnswer: lastLeadAnswer,
      lastLeadTurnId: lastLeadTurnId,
      beforeTurnId: beforeTurnId,
      fullContextBudget: voices.settings.fullContextBudget,
    );
    final ids = <int>{};
    for (final i in [...ctx.verbatim, ...ctx.memory]) {
      final m = _turnLabelPattern.firstMatch(i.label);
      if (m != null) ids.add(int.parse(m.group(1)!));
    }
    final leadId = lastLeadTurnId;
    if (leadId != null && ctx.verbatim.any((i) => i.label == kLastLeadAnswerLabel)) ids.add(leadId);
    final included = ids.isEmpty
        ? <Turn>[]
        : [
            for (final t in await store.listTurns(roomId))
              if (ids.contains(t.id)) t,
          ];
    return (ctx: ctx, included: included);
  }
}
