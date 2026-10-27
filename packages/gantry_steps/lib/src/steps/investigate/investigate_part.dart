import 'package:gantry_platform_base/gantry_platform_base.dart' show RunDecision;
import 'package:gantry_platform_upper/gantry_platform_upper.dart' show writeDecisionBlock;
import 'package:ohlhof_software_ai_core/call.dart' show StructuredCallPart;
import 'package:ohlhof_software_ai_core/schema.dart';

import '../implement/implement_parts.dart' show kGantryPreamble;
import 'dossier.dart';
import 'investigate_tools.dart';

const String _kInvestigateInstructions = '''
$kGantryPreamble
[context]
This is the INVESTIGATE step. Before anything is implemented, Gantry asks you to answer ONE question about the code by pulling exactly the context you need - instead of receiving the whole project. The prompt contains the run intent, the binding decisions if there are any, the question, the scope you may read, knowledge sections from my docs, the results of every tool you requested so far (the newest round in full; older ones may be collapsed to one line - request them again if you still need them) and the budget left. Attached as context is the SURFACE MAP of the scope: paths, imports, signatures and doc comments of every file.
[/context]
[goal]
A dossier the implement step can rely on: the files that matter and why, the facts you relied on graded honestly, the seams between projects, open questions and risks - and every external behaviour nobody measured listed as unmeasured instead of guessed, classified by whether the code really depends on it.
[/goal]
[tasks]
- You are read-only. You never write files and never run commands; you only request read-only tools. Gantry executes them and shows you the results in the next round.
- Tools (one request object each; fields you do not use are '' or 0):
  - list: path = a folder ('<project>/...'); returns its entries (max 300). path '' lists the scope roots.
  - read: path = a file, fromLine/toLine = 1-based line range (0/0 = from the start as far as the cap allows); returns line-numbered text, max 400 lines / 40000 chars per read.
  - grep: pattern = a regular expression, scope = a folder or file prefix inside the scope ('' = the whole scope); returns up to 100 hits as 'path:line: text'.
  - surface: path = a file or folder; returns signatures, doc comments and imports.
  - refs: symbol = an identifier; returns its word-boundary occurrences over the whole scope (max 100 hits).
- Paths always start with the project folder and must lie inside the scope; anything else comes back as 'refused: outside scope'. Dot-named files (.env, ...) are never readable.
- Request at most 8 tools per round. Every request carries why: one line on what you expect to learn. Do not request what you already have; read the line ranges you need rather than whole large files.
- Use the surface map first: it already shows every file of the scope and its signatures - read only where you need bodies.
- Set done = 1 as soon as you can answer the question; then requests is empty and the dossier is filled. While done = 0 the dossier is empty (empty arrays) and requests says what you need next.
- Dossier:
  - files: the files the implementation will touch or must respect, each with why and relevance high|medium|low. Exact '<project>/...' paths from the surface map or your tool results.
  - factsRelied: every fact your answer relies on. grade measured ONLY when it is backed by something you saw in this investigation - code you read, a test, a captured output, a knowledge section - and source names it (path:line, test name, knowledge section). Everything else is grade assumed. Never upgrade a guess.
  - unmeasured: any behaviour of an external system (an HTTP endpoint, a third-party API, a device, a database you cannot read here) that nothing you saw has measured goes here with behaviour, system and suggestedCapture (how a human could measure it: a curl, a recorded response, a log). Never guess it, never put it into factsRelied as measured. Classify every item:
    - dependsOnAnswer: true only when a different answer would change the code this run writes (a parser, a branch, a schema, a field name); false when the code is the same whatever the answer.
    - coveredBy: design (the code handles every possible answer by construction: unconditional redaction, a timeout, a fallback), decision (a binding decision of the run settles it), none (nothing covers it).
    - reason: one sentence why.
    Examples: the response shape of the campus API that a parser depends on -> dependsOnAnswer true, coveredBy none. A field that is redacted unconditionally, or a call wrapped in a timeout -> false, design. The deployment environment or the disk contents on a server -> false, none. A behaviour a binding decision of the run already settles -> coveredBy decision.
    Only items with dependsOnAnswer true AND coveredBy none stop the run for a human; everything else becomes a recorded assumption. Do not inflate - if you would write 'not an escalation', it is not dependsOnAnswer true with coveredBy none.
  - Name the seams between projects explicitly (which file on which side, what crosses the seam) - in files, factsRelied and risks.
  - openQuestions: what only I can decide; risks: what can break.
- notes: one or two lines on what you learned this round (they land in the trail).
- When the prompt says FINAL ROUND, tools are closed: set done = 1 and write the best dossier you can from what you have, grading everything you did not see as assumed.
<important>Read-only, at most 8 requests per round, every request with why, measured only with a source, unmeasured external behaviour is listed and classified - never guessed.</important>
[/tasks]
[output]
requests => tool requests for the next round (max 8, empty when done);
notes => short;
done => 1 when the dossier is final, else 0;
dossier => files, factsRelied, openQuestions, risks, unmeasured (behaviour, system, suggestedCapture, dependsOnAnswer, coveredBy design|decision|none, reason) (empty arrays while done = 0);
[/output]
''';

/// The parsed output of one investigate call.
class InvestigateOutput {
  /// Creates an output.
  const InvestigateOutput({
    this.requests = const [],
    this.notes = '',
    this.done = false,
    this.dossier = const <String, dynamic>{},
  });

  /// Tool requests for the next round.
  final List<InvestigateToolRequest> requests;

  /// The model's round notes.
  final String notes;

  /// True when the model declared the dossier final.
  final bool done;

  /// The raw dossier object.
  final Map<String, dynamic> dossier;

  /// True when the dossier carries any content.
  bool get hasDossier => !Dossier.fromModel(dossier, question: '').isEmpty;

  /// Parses the model JSON (done accepts 1, true or "1").
  static InvestigateOutput parse(Map<String, dynamic> json) {
    final d = json['done'];
    final done = d == true || (d is num && d >= 1) || '$d'.trim() == '1';
    final raw = json['dossier'];
    return InvestigateOutput(
      requests: InvestigateToolRequest.parseList(json['requests']),
      notes: (json['notes'] ?? '').toString().trim(),
      done: done,
      dossier: raw is Map ? Map<String, dynamic>.from(raw) : <String, dynamic>{},
    );
  }
}

/// Stage `investigate`: a structured-output tool loop (no native tool calling,
/// so Claude, Gemini and OpenAI-compatible models all work).
class InvestigatePart implements StructuredCallPart {
  /// Creates the part.
  const InvestigatePart();

  @override
  String get systemInstructions => _kInvestigateInstructions;

  @override
  List<JsonProperty> get properties => [
    ArrayProperty(
      'requests',
      itemsType: JsonPropertyType.object,
      objectProperties: {
        'tool': StringProperty('tool'),
        'path': StringProperty('path'),
        'fromLine': NumberProperty('fromLine'),
        'toLine': NumberProperty('toLine'),
        'pattern': StringProperty('pattern'),
        'scope': StringProperty('scope'),
        'symbol': StringProperty('symbol'),
        'why': StringProperty('why'),
      },
    ),
    StringProperty('notes'),
    NumberProperty('done', minimum: 0, maximum: 1),
    ObjectProperty(
      'dossier',
      properties: {
        'files': ArrayProperty(
          'files',
          itemsType: JsonPropertyType.object,
          objectProperties: {
            'path': StringProperty('path'),
            'why': StringProperty('why'),
            'relevance': StringProperty('relevance'),
          },
        ),
        'factsRelied': ArrayProperty(
          'factsRelied',
          itemsType: JsonPropertyType.object,
          objectProperties: {
            'text': StringProperty('text'),
            'source': StringProperty('source'),
            'grade': StringProperty('grade'),
          },
        ),
        'openQuestions': ArrayProperty('openQuestions', itemsType: JsonPropertyType.string),
        'risks': ArrayProperty('risks', itemsType: JsonPropertyType.string),
        'unmeasured': ArrayProperty(
          'unmeasured',
          itemsType: JsonPropertyType.object,
          objectProperties: {
            'behaviour': StringProperty('behaviour'),
            'system': StringProperty('system'),
            'suggestedCapture': StringProperty('suggestedCapture'),
            'dependsOnAnswer': BooleanProperty('dependsOnAnswer'),
            'coveredBy': StringProperty('coveredBy'),
            'reason': StringProperty('reason'),
          },
        ),
      },
    ),
  ];

  @override
  String get outputName => 'gantry_investigate';

  @override
  String get outputDescription =>
      'Read-only tool requests for the next round, or (done = 1) the final investigation dossier.';

  /// The input of one round; [finalRound] closes the tools and [decisions]
  /// become the binding-decisions block right after the intent.
  static String buildInput({
    required String intent,
    required String question,
    required List<String> scopeRoots,
    required int round,
    required int maxRounds,
    required int tokensUsed,
    required int tokenLimit,
    String knowledge = '',
    String history = '',
    bool finalRound = false,
    String stopReason = '',
    List<RunDecision> decisions = const [],
  }) {
    final sb = StringBuffer()
      ..writeln('### RUN INTENT (what this run should achieve) ###')
      ..writeln(intent.trim().isEmpty ? '(none)' : intent.trim())
      ..writeln('### END RUN INTENT ###');
    writeDecisionBlock(sb, decisions);
    sb
      ..writeln()
      ..writeln('### QUESTION TO ANSWER ###')
      ..writeln(question.trim())
      ..writeln('### END QUESTION ###')
      ..writeln()
      ..writeln('### SCOPE (you may read only below these prefixes) ###');
    for (final s in scopeRoots) {
      sb.writeln('- $s/');
    }
    sb.writeln('### END SCOPE ###');
    if (knowledge.trim().isNotEmpty) {
      sb
        ..writeln()
        ..writeln(knowledge.trim());
    }
    sb
      ..writeln()
      ..writeln('### TOOL RESULTS SO FAR ###')
      ..writeln(history.trim().isEmpty ? '(none yet - this is the first round)' : history.trim())
      ..writeln('### END TOOL RESULTS ###')
      ..writeln()
      ..writeln('### BUDGET ###');
    if (finalRound) {
      sb.writeln(
        'FINAL ROUND - tools are closed (${stopReason.isEmpty ? 'budget used up' : stopReason}). '
        'Set done = 1 and produce the dossier now from what you have; grade everything you did not see as assumed.',
      );
    } else {
      sb.writeln(
        'Round $round of $maxRounds (${maxRounds - round} more after this one). '
        'Input tokens used so far: $tokensUsed of $tokenLimit. At most 8 tool requests per round.',
      );
    }
    sb.writeln('### END BUDGET ###');
    return sb.toString();
  }
}
