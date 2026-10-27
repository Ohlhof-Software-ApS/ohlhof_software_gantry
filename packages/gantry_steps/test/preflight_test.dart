import 'dart:convert';
import 'dart:io';

import 'package:gantry_platform_base/gantry_platform_base.dart';
import 'package:gantry_platform_kernel/gantry_platform_kernel.dart';
import 'package:ohlhof_software_ai_core/call.dart';
import 'package:ohlhof_software_ai_core/schema.dart';
import 'package:ohlhof_software_ai_core/usage.dart' show PriceTable;
import 'package:test/test.dart';

import 'support/fake_provider.dart';

class _Part implements StructuredCallPart {
  const _Part();

  @override
  String get systemInstructions => 'Answer the preflight test question.';

  @override
  List<JsonProperty> get properties => [StringProperty('answer')];

  @override
  String get outputName => 'preflight_test';

  @override
  String get outputDescription => 'Preflight test output.';
}

const Map<String, Object?> _ok = {'answer': 'ok'};

class _Rig {
  _Rig(this.runner, this.folder, this.primary, this.backup, this.escalations);

  final CallFailureStageRunner runner;
  final RunFolder folder;
  final FakeProvider primary;
  final FakeProvider backup;
  final List<Escalation> escalations;
}

MachineConfig _machine(String home, {double charsPerToken = kDefaultCharsPerToken, int? primaryLimit}) =>
    MachineConfig(
      file: 'machine.yaml',
      name: 'test',
      home: home,
      providers: const {
        'claude': ProviderSpec(id: 'claude', kind: 'anthropic', keyEnv: 'GANTRY_TEST_KEY'),
        'backup': ProviderSpec(id: 'backup', kind: 'anthropic', keyEnv: 'GANTRY_TEST_KEY'),
      },
      limits: MachineLimits(charsPerToken: charsPerToken),
      models: {
        if (primaryLimit != null) 'claude:small': ModelProfile(key: 'claude:small', inputLimitTokens: primaryLimit),
      },
    );

Future<_Rig> _rig(
  String root, {
  double charsPerToken = kDefaultCharsPerToken,
  int? primaryLimit,
  bool fallback = false,
}) async {
  final home = '$root/home';
  final machine = _machine(home, charsPerToken: charsPerToken, primaryLimit: primaryLimit);
  final folder = await RunFolder.create(home: home, workspace: 'pf', run: 'preflight test');
  final resolver = RunStageResolver(
    const {'default': RouteSpec(role: 'default', providerId: 'claude', model: 'small')},
    machine,
    fallback: fallback
        ? const {
            'default': [RouteSpec(role: 'default', providerId: 'backup', model: 'b1')],
          }
        : null,
  );
  final sink = EventCallLogSink(
    folder: folder,
    cost: CostTracker(estimateUsd: 0, multiplier: 3),
    priceTable: PriceTable.defaults(),
    step: 'review',
    role: 'review',
  );
  final primary = FakeProvider('claude', [_ok]);
  final backup = FakeProvider('backup', [_ok]);
  final escalations = <Escalation>[];
  final runner = CallFailureStageRunner(
    runResolver: resolver,
    role: 'review',
    providers: {'claude': primary, 'backup': backup},
    callSink: sink,
    escalate: (e) async {
      escalations.add(e);
      return EscalationAnswer(escalationId: 'x.e1', optionId: 'abort', at: DateTime.now());
    },
    sleep: (_) async {},
  );
  return _Rig(runner, folder, primary, backup, escalations);
}

List<Map<String, dynamic>> _records(RunFolder folder, {required bool failed}) => [
  for (final f in Directory(folder.callsDir).listSync().whereType<File>())
    if (f.path.endsWith('.json') && f.path.endsWith('_FAILED.json') == failed)
      jsonDecode(f.readAsStringSync()) as Map<String, dynamic>,
];

final Matcher _tooLarge10 = isA<RequestTooLargeException>().having(
  (e) => e.message,
  'message',
  matches(RegExp(r'^request too large: \d+ > 10$')),
);

void main() {
  late Directory tmp;
  late String root;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('gantry_preflight_');
    root = tmp.resolveSymbolicLinksSync();
  });

  tearDown(() => tmp.deleteSync(recursive: true));

  test('a request over the route input limit is refused: no provider request, a FAILED record with estimate and limit', () async {
    final rig = await _rig(root, primaryLimit: 10);
    await expectLater(
      rig.runner.execute(
        stage: 'review_map',
        part: const _Part(),
        input: 'x' * 200,
        tags: const {kNoEscalateTag: true},
      ),
      throwsA(_tooLarge10),
    );
    expect(rig.primary.requests, isEmpty);
    expect(rig.backup.requests, isEmpty);
    expect(rig.escalations, isEmpty);
    final failed = _records(rig.folder, failed: true).single;
    final request = failed['request'] as Map;
    expect(request['inputLimitTokens'], 10);
    expect(request['inputTokensEstimate'] as int, greaterThan(10));
    expect((failed['error'] as Map)['detailsCode'], kRequestTooLargeCode);
    expect((failed['error'] as Map)['message'], matches(RegExp(r'^request too large: \d+ > 10$')));
    expect(_records(rig.folder, failed: false), isEmpty);
  });

  test('a refused request walks the fallback chain: the fallback route (default limit) answers, the primary saw nothing', () async {
    final rig = await _rig(root, primaryLimit: 10, fallback: true);
    final result = await rig.runner.execute(stage: 'review_map', part: const _Part(), input: 'x' * 200);
    expect(result.json['answer'], 'ok');
    expect(rig.primary.requests, isEmpty);
    expect(rig.backup.requests, hasLength(1));
    expect(rig.escalations, isEmpty);
    expect(_records(rig.folder, failed: true), hasLength(1));
    expect(_records(rig.folder, failed: false), hasLength(1));
  });

  test('without a fallback route the refusal escalates as call_failure', () async {
    final rig = await _rig(root, primaryLimit: 10);
    await expectLater(
      rig.runner.execute(stage: 'review_map', part: const _Part(), input: 'x' * 200),
      throwsA(_tooLarge10),
    );
    expect(rig.primary.requests, isEmpty);
    final escalation = rig.escalations.single;
    expect(escalation.escalationClass, EscalationClass.callFailure);
    expect(escalation.question, contains('request too large'));
    expect(escalation.context, contains('_FAILED.json'));
  });

  test('a successful call record and event carry the ratio estimate next to the provider input tokens', () async {
    final rig = await _rig(root, charsPerToken: 2.0);
    const part = _Part();
    const input = 'Review this file please.';
    final files = [FileAttachment(path: 'pkg/lib/x.dart', content: 'y' * 137)];
    const sections = ['### SURFACE MAP ###\nnothing\n### END ###'];
    await rig.runner.execute(
      stage: 'review_map',
      part: part,
      input: input,
      files: files,
      contextSections: sections,
    );
    final meta = CallRequestMeta.of(part: part, input: input, files: files, contextSections: sections);
    final expected = estimateTokensForChars(meta.totalChars, charsPerToken: 2.0);
    expect(expected, (meta.totalChars / 2.0).ceil());

    final record = _records(rig.folder, failed: false).single;
    expect(record['inputTokensEstimate'], expected);
    expect((record['usage'] as Map)['inputTokens'], 1000);

    final event = rig.folder
        .readEvents()
        .singleWhere((e) => e.type == RunEventType.callFinished && e.data['ok'] == true);
    expect(event.data['inputTokensEstimate'], expected);
    expect(event.data['inputTokens'], 1000);
  });

  test('CallRequestMeta keeps its existing FAILED keys and adds estimate and limit only when set', () {
    const meta = CallRequestMeta(schemaName: 's', systemChars: 10, inputChars: 12);
    expect(meta.totalChars, 22);
    expect(meta.inputTokensEstimate(2.2), 10);
    final plain = meta.toJson();
    expect(plain.containsKey('inputTokensEstimate'), isFalse);
    expect(plain.containsKey('inputLimitTokens'), isFalse);
    expect(plain['systemTokensEstimate'], 3);
    final withLimit = meta.withEstimate(10, limit: 5).toJson();
    expect(withLimit['inputTokensEstimate'], 10);
    expect(withLimit['inputLimitTokens'], 5);
  });
}
