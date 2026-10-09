import '../../context/surface_map.dart' show normalizeRelPath;

/// Relevance levels of a dossier file.
const List<String> kRelevanceLevels = ['high', 'medium', 'low'];

String _s(Object? v) => v == null || v is Map || v is List ? '' : '$v'.trim();

List<Map<String, dynamic>> _maps(Object? raw) => [
  if (raw is List)
    for (final x in raw)
      if (x is Map) Map<String, dynamic>.from(x),
];

List<String> _strings(Object? raw) => [
  if (raw is List)
    for (final x in raw)
      if (_s(x).isNotEmpty) _s(x),
];

/// A file the implementation will touch or must respect.
class DossierFile {
  /// Creates a dossier file.
  const DossierFile({required this.path, this.why = '', this.relevance = 'medium'});

  /// Parses one `files` entry.
  factory DossierFile.fromJson(Map<String, dynamic> json) {
    final rel = _s(json['relevance']).toLowerCase();
    return DossierFile(
      path: normalizeRelPath(_s(json['path'])),
      why: _s(json['why']),
      relevance: kRelevanceLevels.contains(rel) ? rel : 'medium',
    );
  }

  /// Project-prefixed path.
  final String path;

  /// Why it matters.
  final String why;

  /// high | medium | low.
  final String relevance;

  /// A copy with another [newPath].
  DossierFile withPath(String newPath) => DossierFile(path: newPath, why: why, relevance: relevance);

  /// JSON representation.
  Map<String, Object?> toJson() => {'path': path, 'why': why, 'relevance': relevance};
}

/// A fact the answer relies on, graded honestly.
class DossierFact {
  /// Creates a fact.
  const DossierFact({required this.text, this.source = '', this.grade = 'assumed'});

  /// Parses one `factsRelied` entry; measured without a source becomes assumed.
  factory DossierFact.fromJson(Map<String, dynamic> json) {
    final source = _s(json['source']);
    final measured = _s(json['grade']).toLowerCase() == 'measured' && source.isNotEmpty;
    return DossierFact(text: _s(json['text']), source: source, grade: measured ? 'measured' : 'assumed');
  }

  /// The fact.
  final String text;

  /// What backs it (path:line, test, knowledge section, capture).
  final String source;

  /// measured | assumed.
  final String grade;

  /// True for measured facts.
  bool get isMeasured => grade == 'measured';

  /// JSON representation.
  Map<String, Object?> toJson() => {'text': text, 'source': source, 'grade': grade};
}

/// External behaviour nothing in the run has measured.
class UnmeasuredBehaviour {
  /// Creates the record.
  const UnmeasuredBehaviour({required this.behaviour, this.system = '', this.suggestedCapture = ''});

  /// Parses one `unmeasured` entry.
  factory UnmeasuredBehaviour.fromJson(Map<String, dynamic> json) => UnmeasuredBehaviour(
    behaviour: _s(json['behaviour']),
    system: _s(json['system']),
    suggestedCapture: _s(json['suggestedCapture']),
  );

  /// The behaviour.
  final String behaviour;

  /// The external system.
  final String system;

  /// How a human could measure it.
  final String suggestedCapture;

  /// One markdown line.
  String toLine() =>
      '- $behaviour${system.isEmpty ? '' : ' ($system)'}'
      '${suggestedCapture.isEmpty ? '' : ' — suggested capture: $suggestedCapture'}';

  /// JSON representation.
  Map<String, Object?> toJson() => {'behaviour': behaviour, 'system': system, 'suggestedCapture': suggestedCapture};
}

/// The result of an investigation: what the implement step can rely on.
class Dossier {
  /// Creates a dossier.
  const Dossier({
    required this.question,
    this.files = const [],
    this.facts = const [],
    this.openQuestions = const [],
    this.risks = const [],
    this.unmeasured = const [],
    this.notes = const [],
    this.rounds = 0,
    this.stopReason = '',
    this.forcedFinal = false,
    this.proceededAsAssumed = false,
  });

  /// Parses the model's `dossier` object.
  factory Dossier.fromModel(Map<String, dynamic> raw, {required String question}) => Dossier(
    question: question,
    files: [
      for (final m in _maps(raw['files']))
        if (_s(m['path']).isNotEmpty) DossierFile.fromJson(m),
    ],
    facts: [
      for (final m in _maps(raw['factsRelied']))
        if (_s(m['text']).isNotEmpty) DossierFact.fromJson(m),
    ],
    openQuestions: _strings(raw['openQuestions']),
    risks: _strings(raw['risks']),
    unmeasured: [
      for (final m in _maps(raw['unmeasured']))
        if (_s(m['behaviour']).isNotEmpty) UnmeasuredBehaviour.fromJson(m),
    ],
  );

  /// The investigated question.
  final String question;

  /// Relevant files.
  final List<DossierFile> files;

  /// Facts relied on.
  final List<DossierFact> facts;

  /// Questions only a human can decide.
  final List<String> openQuestions;

  /// What can break.
  final List<String> risks;

  /// Unmeasured external behaviour.
  final List<UnmeasuredBehaviour> unmeasured;

  /// Engine and model notes.
  final List<String> notes;

  /// AI calls made.
  final int rounds;

  /// Why the loop stopped.
  final String stopReason;

  /// True when the dossier came from the forced final call.
  final bool forcedFinal;

  /// True when a human chose to proceed with unmeasured behaviour as assumptions.
  final bool proceededAsAssumed;

  /// True when the dossier carries no content at all.
  bool get isEmpty =>
      files.isEmpty && facts.isEmpty && openQuestions.isEmpty && risks.isEmpty && unmeasured.isEmpty;

  /// A copy with the given fields replaced.
  Dossier copyWith({
    List<DossierFile>? files,
    List<DossierFact>? facts,
    List<String>? notes,
    int? rounds,
    String? stopReason,
    bool? forcedFinal,
    bool? proceededAsAssumed,
  }) => Dossier(
    question: question,
    files: files ?? this.files,
    facts: facts ?? this.facts,
    openQuestions: openQuestions,
    risks: risks,
    unmeasured: unmeasured,
    notes: notes ?? this.notes,
    rounds: rounds ?? this.rounds,
    stopReason: stopReason ?? this.stopReason,
    forcedFinal: forcedFinal ?? this.forcedFinal,
    proceededAsAssumed: proceededAsAssumed ?? this.proceededAsAssumed,
  );

  /// A copy with [note] appended.
  Dossier withNote(String note) => copyWith(notes: [...notes, note]);

  /// A copy where every unmeasured behaviour is an explicit assumption.
  Dossier proceedAsAssumed() => copyWith(
    facts: [
      ...facts,
      for (final u in unmeasured)
        DossierFact(text: 'ASSUMED, never measured: ${u.behaviour}', source: u.system, grade: 'assumed'),
    ],
    proceededAsAssumed: true,
    notes: [...notes, 'A human chose proceed: the unmeasured behaviour is treated as assumptions.'],
  );

  /// Measured facts with a source as knowledge candidates.
  List<Map<String, Object?>> knowledgeProposals() => [
    for (final f in facts)
      if (f.isMeasured) {'source': 'investigate', 'kind': 'candidate', 'text': '${f.text} (source: ${f.source})'},
  ];

  /// The compact text the implement and derive prompts carry.
  String summary() {
    final sb = StringBuffer()..writeln('Question: $question');
    if (files.isNotEmpty) {
      sb.writeln('Relevant files:');
      for (final f in files) {
        sb.writeln('- ${f.path} (${f.relevance})${f.why.isEmpty ? '' : ': ${f.why}'}');
      }
    }
    if (facts.isNotEmpty) {
      sb.writeln('Facts relied on:');
      for (final f in facts) {
        sb.writeln('- [${f.grade}] ${f.text}${f.source.isEmpty ? '' : ' (source: ${f.source})'}');
      }
    }
    if (unmeasured.isNotEmpty) {
      sb.writeln('Unmeasured external behaviour (never guess it${proceededAsAssumed ? '; proceeding as assumptions' : ''}):');
      for (final u in unmeasured) {
        sb.writeln(u.toLine());
      }
    }
    if (openQuestions.isNotEmpty) {
      sb.writeln('Open questions:');
      for (final q in openQuestions) {
        sb.writeln('- $q');
      }
    }
    if (risks.isNotEmpty) {
      sb.writeln('Risks:');
      for (final r in risks) {
        sb.writeln('- $r');
      }
    }
    return sb.toString().trim();
  }

  /// The blackboard entry `dossier` (files as paths, read by implement).
  Map<String, Object?> toBlackboard() => {
    'question': question,
    'files': [for (final f in files) f.path],
    'facts': [for (final f in facts) f.toJson()],
    'unmeasured': [for (final u in unmeasured) u.toJson()],
    'openQuestions': openQuestions,
    'risks': risks,
    'summary': summary(),
    'file': 'dossier.md',
  };

  /// JSON representation (dossier.json).
  Map<String, Object?> toJson() => {
    'question': question,
    'files': [for (final f in files) f.toJson()],
    'facts': [for (final f in facts) f.toJson()],
    'openQuestions': openQuestions,
    'risks': risks,
    'unmeasured': [for (final u in unmeasured) u.toJson()],
    'notes': notes,
    'rounds': rounds,
    'stopReason': stopReason,
    'forcedFinal': forcedFinal,
    'proceededAsAssumed': proceededAsAssumed,
  };

  /// The readable dossier (dossier.md).
  String toMarkdown() {
    final sb = StringBuffer()
      ..writeln('# Investigation dossier')
      ..writeln()
      ..writeln('Question: $question')
      ..writeln()
      ..writeln('- Rounds: $rounds')
      ..writeln('- Stop: ${stopReason.isEmpty ? '(none)' : stopReason}')
      ..writeln('- Forced final call: ${forcedFinal ? 'yes' : 'no'}');
    void section(String title, List<String> lines) {
      sb
        ..writeln()
        ..writeln('## $title')
        ..writeln();
      if (lines.isEmpty) {
        sb.writeln('none');
      } else {
        for (final l in lines) {
          sb.writeln(l);
        }
      }
    }

    section('Relevant files', [
      for (final f in files) '- `${f.path}` (${f.relevance})${f.why.isEmpty ? '' : ' — ${f.why}'}',
    ]);
    section('Facts relied on', [
      for (final f in facts) '- [${f.grade}] ${f.text}${f.source.isEmpty ? '' : ' — source: ${f.source}'}',
    ]);
    section('Unmeasured external behaviour', [for (final u in unmeasured) u.toLine()]);
    section('Open questions', [for (final q in openQuestions) '- $q']);
    section('Risks', [for (final r in risks) '- $r']);
    section('Notes', [for (final n in notes) '- $n']);
    return sb.toString();
  }
}
