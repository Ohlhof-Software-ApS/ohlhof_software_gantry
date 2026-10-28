import 'dart:convert';
import 'dart:io';

import 'package:gantry_platform_base/gantry_platform_base.dart';

import 'run_queue.dart';
import 'supervisor.dart';

/// Max chars of the run.log tail in the run detail payload.
const int kRunDetailLogTailChars = 8000;

/// The step type whose runs carry a current work package.
const String kImplementStepType = 'implement';

/// The compiled-in build version (`GANTRY_VERSION`), `dev` when unstamped.
const String kServerBuildVersion = String.fromEnvironment('GANTRY_VERSION', defaultValue: 'dev');

/// The compiled-in git commit (`GANTRY_COMMIT`), `unknown` when unstamped.
const String kServerBuildCommit = String.fromEnvironment('GANTRY_COMMIT', defaultValue: 'unknown');

/// The compiled-in build timestamp (`GANTRY_BUILD_TIME`), `unknown` when unstamped.
const String kServerBuildTime = String.fromEnvironment('GANTRY_BUILD_TIME', defaultValue: 'unknown');

/// The single version payload builder of `GET /version` and `GET /room/version`: version, commit and buildTime.
Map<String, Object?> versionPayload({
  String version = kServerBuildVersion,
  String commit = kServerBuildCommit,
  String buildTime = kServerBuildTime,
}) => {'version': version, 'commit': commit, 'buildTime': buildTime};

int? _positiveInt(Object? v) {
  int? n;
  if (v is int) {
    n = v;
  } else if (v is num) {
    if (v.isFinite && v == v.roundToDouble()) n = v.toInt();
  } else if (v is String) {
    n = int.tryParse(v.trim());
  }
  return n != null && n > 0 ? n : null;
}

/// The work package index of the current step: walks [events] backwards up to the last `step_started` event and returns the first positive int of `data['wp']`, else `data['wpIndex']`; null when there is none.
int? latestWpIndex(List<RunEvent> events) {
  for (var i = events.length - 1; i >= 0; i--) {
    final e = events[i];
    final found = _positiveInt(e.data['wp']) ?? _positiveInt(e.data['wpIndex']);
    if (found != null) return found;
    if (e.type == RunEventType.stepStarted) return null;
  }
  return null;
}

/// The trimmed title of work package [index] in a decoded plan (`workPackages` entry with that `index`, else position `index - 1` when no entry carries indices); '' otherwise, never throws.
String wpTitleFrom(Object? planJson, int index) {
  try {
    if (planJson is! Map) return '';
    final raw = planJson['workPackages'];
    if (raw is! List) return '';
    final maps = [
      for (final e in raw)
        if (e is Map) e,
    ];
    var anyIndexed = false;
    for (final m in maps) {
      final i = _positiveInt(m['index']);
      if (i == null) continue;
      anyIndexed = true;
      if (i == index) return '${m['title'] ?? ''}'.trim();
    }
    if (!anyIndexed && index >= 1 && index <= maps.length) return '${maps[index - 1]['title'] ?? ''}'.trim();
    return '';
  } catch (_) {
    return '';
  }
}

/// The decoded plan of a run folder: `derived.plan.json` when present and parsable, else `plan.json`, else null; never throws.
Object? readRunPlanJson(String runFolderPath) {
  for (final name in const ['derived.plan.json', 'plan.json']) {
    try {
      final file = File('$runFolderPath/$name');
      if (!file.existsSync()) continue;
      final decoded = jsonDecode(file.readAsStringSync());
      if (decoded != null) return decoded;
    } catch (_) {
      // Unparsable plan: try the next file.
    }
  }
  return null;
}

/// [text] unchanged when it fits [maxChars], else its last [maxChars] characters.
String logTailOf(String text, {int maxChars = kRunDetailLogTailChars}) {
  if (text.length <= maxChars) return text;
  return text.substring(text.length - maxChars);
}

String _readLogTail(String path) {
  try {
    final file = File(path);
    if (!file.existsSync()) return '';
    return logTailOf(file.readAsStringSync());
  } catch (_) {
    return '';
  }
}

/// The run detail payload of `GET /runs/{id}` and `GET /room/runs/{id}`: runId, summary, state, escalations and supervisor, plus step, stepIndex and wp while the run is active (wp only in implement) and a capped logTail; null for an invalid or unknown run.
Future<Map<String, Object?>?> runDetailPayload(RunQueue queue, String runId, {Supervisor? supervisor}) async {
  if (!RunQueue.isValidRunId(runId) || !queue.exists(runId)) return null;
  final summary = queue.summary(runId);
  if (summary == null) return null;
  final folder = await queue.open(runId);
  final store = EscalationStore(folder);
  final payload = <String, Object?>{
    'runId': runId,
    'summary': summary.toJson(),
    'state': summary.state.toJson(),
    'escalations': [
      for (final e in store.list()) {...e.toJson(), 'answer': store.readAnswer(e.id)?.toJson()},
    ],
    'supervisor': {'executing': supervisor?.isExecuting(runId) ?? false, 'pid': supervisor?.pidOf(runId)},
  };
  final state = summary.state;
  if (!state.status.isTerminal) {
    try {
      final events = folder.readEvents();
      var step = '';
      for (var i = events.length - 1; i >= 0; i--) {
        if (events[i].type == RunEventType.stepStarted) {
          step = (events[i].step ?? '').trim();
          break;
        }
      }
      if (step.isNotEmpty) {
        payload['step'] = step;
        payload['stepIndex'] = state.currentStepIndex;
        if (step == kImplementStepType) {
          final index = latestWpIndex(events);
          if (index != null) {
            payload['wp'] = {'index': index, 'title': wpTitleFrom(readRunPlanJson(queue.pathOf(runId)), index)};
          }
        }
      }
    } catch (_) {
      payload
        ..remove('step')
        ..remove('stepIndex')
        ..remove('wp');
    }
  }
  payload['logTail'] = _readLogTail('${queue.pathOf(runId)}/run.log');
  return payload;
}
