import 'dart:convert';
import 'dart:io';
import 'dart:math' show max;

import 'package:ohlhof_software_ai_core/workspace.dart' show ShellRunner;

import 'path_roots.dart';
import 'run_readers.dart';

/// Default cap of every room tool output in characters (used when no configured cap is passed).
const int kRoomToolOutputCap = 8000;

/// Default cap of read-tool results returned to voices from room/room.yaml (equal to `kDefaultToolResultChars`).
const int kRoomToolResultCap = 40000;

/// The marker that ends an output cut by the room tool cap.
const String kRoomTruncationMarker = '[... output truncated by the room tool cap ...]';

/// [text] unchanged when it fits [maxChars], else its start plus a newline and [kRoomTruncationMarker] (never longer than [maxChars]).
String capOutput(String text, {int maxChars = kRoomToolOutputCap}) {
  if (text.length <= maxChars) return text;
  var keep = maxChars - kRoomTruncationMarker.length - 1;
  if (keep < 0) keep = 0;
  return '${text.substring(0, keep)}\n$kRoomTruncationMarker';
}

/// The marker placed between head and tail when [removed] characters were cut from the middle.
String headTailMarker(int removed) => '\n[... $removed characters removed ...]\n';

/// [text] unchanged when it fits [maxChars], else its head, `headTailMarker` and its tail, never longer than [maxChars].
String capHeadTail(String text, {int maxChars = kRoomToolResultCap}) {
  if (text.length <= maxChars) return text;
  var markerLength = 0;
  for (var i = 0; i < 6; i++) {
    final next = headTailMarker(text.length - maxChars + markerLength).length;
    if (next == markerLength) break;
    markerLength = next;
  }
  final keep = maxChars - markerLength;
  if (keep < 2) return text.substring(0, max(0, maxChars));
  final head = (keep + 1) ~/ 2;
  final tail = keep ~/ 2;
  final removed = text.length - head - tail;
  return '${text.substring(0, head)}${headTailMarker(removed)}${text.substring(text.length - tail)}';
}

/// A voice-facing tool result cut to [maxChars]: unchanged when it fits, else head, `headTailMarker`, tail and a final `kRoomTruncationMarker` line (never longer than [maxChars]).
String capToolResult(String text, {int maxChars = kRoomToolOutputCap}) {
  if (text.length <= maxChars) return text;
  final budget = maxChars - kRoomTruncationMarker.length - 1;
  if (budget < 2) return capOutput(text, maxChars: maxChars);
  return '${capHeadTail(text, maxChars: budget)}\n$kRoomTruncationMarker';
}

/// The tools the room voices may request.
const List<String> kRoomTools = [
  'list',
  'read',
  'grep',
  'git_log',
  'git_show',
  'git_diff',
  'run_status',
  'run_escalations',
  'run_review',
  'run_report',
  'read_spend',
];

/// Executables and their allowed subcommands (the only processes room tools start).
const Map<String, Set<String>> kRoomAllowedCommands = {
  'git': {'log', 'show', 'diff'},
};

/// Argument prefixes that are refused for every allowlisted command.
const List<String> kRoomDeniedArgPrefixes = [
  '--output',
  '--ext-diff',
  '--exec',
  '-c',
  '-C',
  '--git-dir',
  '--work-tree',
  '--no-index',
];

/// The spend groups read_spend accepts.
const Set<String> kRoomSpendGroups = {'day', 'week', 'month'};

/// The note read_spend adds when only the period totals fit the tool cap.
const String kRoomSpendTruncatedNote = 'periods truncated; narrow from/to for detail';

/// Reads the `/room/spend` totals JSON for the inclusive local day range [from] to [to] (`yyyy-mm-dd`) grouped by [group].
typedef SpendTotalsReader = Future<Map<String, Object?>> Function({
  required String from,
  required String to,
  required String group,
});

const int _maxListEntries = 500;
const int _maxGrepHits = 200;
const int _maxGrepFileBytes = 1024 * 1024;
const int _maxGrepFiles = 20000;
const int _maxReadBytes = 5 * 1024 * 1024;

/// The result of one room tool call.
class RoomToolResult {
  /// Creates a result.
  const RoomToolResult({required this.tool, required this.text, this.denied = false, this.truncated = false});

  /// A denied result whose text is `denied: ` plus [reason].
  factory RoomToolResult.denied(String tool, String reason) =>
      RoomToolResult(tool: tool, text: 'denied: $reason', denied: true);

  /// A result whose [text] is cut to its head and tail at [maxChars] via `capToolResult` ([truncated] set when it was cut).
  factory RoomToolResult.capped(String tool, String text, {int maxChars = kRoomToolOutputCap}) =>
      RoomToolResult(tool: tool, text: capToolResult(text, maxChars: maxChars), truncated: text.length > maxChars);

  /// The tool name.
  final String tool;

  /// The (capped) output text shown to the voice.
  final String text;

  /// True when the request was refused.
  final bool denied;

  /// True when the output was cut by the cap.
  final bool truncated;

  /// JSON representation (stored with the turn as an artefact reference).
  Map<String, Object?> toJson() => {'tool': tool, 'text': text, 'denied': denied, 'truncated': truncated};
}

/// Read-only lookup tools for room voices: list, read, grep, git log/show/diff, run-folder readers and spend totals.
class RoomTools {
  /// Creates the tools; the child environment keeps only PATH and HOME of [environment] (default: the process environment); [maxChars] is the configured `toolResultChars` when wired by the server.
  RoomTools({
    required this.roots,
    this.runs,
    this.shell = const ShellRunner(),
    this.maxChars = kRoomToolOutputCap,
    Map<String, String>? environment,
    this.timeout = const Duration(seconds: 30),
    this.spend,
  }) : childEnvironment = Map.unmodifiable(_childEnv(environment ?? Platform.environment));

  /// The roots every path must resolve inside.
  final PathRoots roots;

  /// The run-folder readers (null denies the run tools).
  final RunReaders? runs;

  /// Runs the allowlisted git commands (argv, no shell).
  final ShellRunner shell;

  /// Output cap in characters (head plus tail with a removed-characters marker).
  final int maxChars;

  /// Timeout of one git command.
  final Duration timeout;

  /// The explicit environment of child processes.
  final Map<String, String> childEnvironment;

  /// Reads the spend totals (null denies read_spend).
  final SpendTotalsReader? spend;

  static Map<String, String> _childEnv(Map<String, String> env) => {
    if (env['PATH'] != null) 'PATH': env['PATH']!,
    if (env['HOME'] != null) 'HOME': env['HOME']!,
    'GIT_TERMINAL_PROMPT': '0',
    'GIT_PAGER': 'cat',
    'LC_ALL': 'C',
  };

  RoomToolResult _capped(String tool, String text) => RoomToolResult.capped(tool, text, maxChars: maxChars);

  String _pathOrRoot(String path) {
    if (path.trim().isNotEmpty) return path;
    if (roots.roots.isEmpty) throw const RoomToolDenied('no roots configured');
    return roots.roots.first;
  }

  static String _name(String path) => path.split('/').where((s) => s.isNotEmpty).lastOrNull ?? path;

  /// Lists the direct entries of a directory (sorted, directories with a trailing slash, dot-named entries skipped).
  RoomToolResult list(String path) {
    try {
      final dir = roots.resolve(_pathOrRoot(path));
      if (!FileSystemEntity.isDirectorySync(dir)) return RoomToolResult.denied('list', 'not a directory: $path');
      final names = <String>[];
      for (final e in Directory(dir).listSync(followLinks: false)) {
        final name = _name(e.path);
        if (name.startsWith('.')) continue;
        if (e is Directory) {
          names.add('$name/');
        } else if (e is Link) {
          names.add('$name@');
        } else {
          names.add(name);
        }
      }
      names.sort();
      final sb = StringBuffer()..writeln('$dir (${names.length} entries)');
      for (final n in names.take(_maxListEntries)) {
        sb.writeln(n);
      }
      if (names.length > _maxListEntries) sb.writeln('... ${names.length - _maxListEntries} more entries');
      return _capped('list', sb.toString());
    } on RoomToolDenied catch (e) {
      return RoomToolResult.denied('list', e.reason);
    } on FileSystemException catch (e) {
      return RoomToolResult.denied('list', e.message);
    }
  }

  /// Reads a text file with numbered lines; [fromLine] and [toLine] are 1-based (0 means start or end).
  RoomToolResult read(String path, {int fromLine = 0, int toLine = 0}) {
    try {
      final file = roots.resolve(path);
      if (!FileSystemEntity.isFileSync(file)) return RoomToolResult.denied('read', 'not a file: $path');
      final f = File(file);
      if (f.lengthSync() > _maxReadBytes) return RoomToolResult.denied('read', 'file too large: $path');
      final bytes = f.readAsBytesSync();
      if (bytes.contains(0)) return RoomToolResult.denied('read', 'binary file: $path');
      final text = utf8.decode(bytes, allowMalformed: true);
      final lines = text.split('\n');
      if (lines.isNotEmpty && lines.last.isEmpty) lines.removeLast();
      final n = lines.length;
      final from = fromLine <= 0 ? 1 : fromLine;
      final to = toLine <= 0 || toLine > n ? n : toLine;
      if (from > n || from > to) return _capped('read', 'no lines in range $from-$to ($file has $n lines)');
      final sb = StringBuffer();
      for (var i = from; i <= to; i++) {
        sb.writeln('$i: ${lines[i - 1]}');
      }
      return _capped('read', sb.toString());
    } on RoomToolDenied catch (e) {
      return RoomToolResult.denied('read', e.reason);
    } on FileSystemException catch (e) {
      return RoomToolResult.denied('read', e.message);
    }
  }

  /// Searches [pattern] (a regular expression) recursively below [path] (default: the first root) without following symlinks.
  RoomToolResult grep(String pattern, {String path = ''}) {
    try {
      if (pattern.isEmpty) return RoomToolResult.denied('grep', 'empty pattern');
      RegExp re;
      try {
        re = RegExp(pattern);
      } on FormatException catch (e) {
        return RoomToolResult.denied('grep', 'invalid regular expression: ${e.message}');
      }
      final start = roots.resolve(_pathOrRoot(path));
      final hits = <String>[];
      var files = 0;
      void scanFile(File f) {
        if (hits.length >= _maxGrepHits) return;
        files++;
        try {
          if (f.lengthSync() > _maxGrepFileBytes) return;
          final bytes = f.readAsBytesSync();
          if (bytes.contains(0)) return;
          final lines = utf8.decode(bytes, allowMalformed: true).split('\n');
          for (var i = 0; i < lines.length && hits.length < _maxGrepHits; i++) {
            if (re.hasMatch(lines[i])) {
              var line = lines[i].trim();
              if (line.length > 300) line = '${line.substring(0, 300)}...';
              hits.add('${f.path}:${i + 1}: $line');
            }
          }
        } on FileSystemException {
          // Unreadable file - skipped.
        }
      }

      void walk(Directory d) {
        List<FileSystemEntity> entries;
        try {
          entries = d.listSync(followLinks: false)..sort((a, b) => a.path.compareTo(b.path));
        } on FileSystemException {
          return;
        }
        for (final e in entries) {
          if (hits.length >= _maxGrepHits || files >= _maxGrepFiles) return;
          if (_name(e.path).startsWith('.')) continue;
          if (e is Directory) {
            walk(e);
          } else if (e is File) {
            scanFile(e);
          }
        }
      }

      if (FileSystemEntity.isDirectorySync(start)) {
        walk(Directory(start));
      } else if (FileSystemEntity.isFileSync(start)) {
        scanFile(File(start));
      } else {
        return RoomToolResult.denied('grep', 'not found: $path');
      }
      if (hits.isEmpty) return _capped('grep', 'no matches');
      final sb = StringBuffer();
      for (final h in hits) {
        sb.writeln(h);
      }
      if (hits.length >= _maxGrepHits) sb.writeln('... hit limit of $_maxGrepHits reached');
      return _capped('grep', sb.toString());
    } on RoomToolDenied catch (e) {
      return RoomToolResult.denied('grep', e.reason);
    } on FileSystemException catch (e) {
      return RoomToolResult.denied('grep', e.message);
    }
  }

  static void _checkRev(String value, String what) {
    if (value.startsWith('-') || RegExp(r'\s').hasMatch(value)) {
      throw RoomToolDenied('$what must not start with - or contain whitespace: "$value"');
    }
  }

  String _repoRelative(String filePath, String repo) {
    final file = roots.resolve(filePath);
    if (file == repo) return '.';
    if (!file.startsWith('$repo/')) throw RoomToolDenied('file is not inside the repository: $filePath');
    return file.substring(repo.length + 1);
  }

  /// `git log --oneline -n maxCount [-- file]` in [repoPath].
  Future<RoomToolResult> gitLog(String repoPath, {int maxCount = 20, String filePath = ''}) async {
    try {
      final repo = roots.resolve(repoPath);
      final count = maxCount < 1 ? 1 : (maxCount > 200 ? 200 : maxCount);
      final argv = [
        'git',
        'log',
        '--oneline',
        '-n',
        '$count',
        if (filePath.trim().isNotEmpty) ...['--', _repoRelative(filePath, repo)],
      ];
      return await runCommand(argv, workingDirectory: repo);
    } on RoomToolDenied catch (e) {
      return RoomToolResult.denied('git_log', e.reason);
    }
  }

  /// `git show --stat --patch rev --` in [repoPath] (an empty [rev] means HEAD).
  Future<RoomToolResult> gitShow(String repoPath, String rev) async {
    try {
      final r = rev.trim().isEmpty ? 'HEAD' : rev.trim();
      _checkRev(r, 'rev');
      final repo = roots.resolve(repoPath);
      return await runCommand(['git', 'show', '--stat', '--patch', r, '--'], workingDirectory: repo);
    } on RoomToolDenied catch (e) {
      return RoomToolResult.denied('git_show', e.reason);
    }
  }

  /// `git diff [from] [to] --` in [repoPath].
  Future<RoomToolResult> gitDiff(String repoPath, {String from = '', String to = ''}) async {
    try {
      final f = from.trim();
      final t = to.trim();
      if (f.isNotEmpty) _checkRev(f, 'from');
      if (t.isNotEmpty) _checkRev(t, 'to');
      final repo = roots.resolve(repoPath);
      return await runCommand([
        'git',
        'diff',
        if (f.isNotEmpty) f,
        if (t.isNotEmpty) t,
        '--',
      ], workingDirectory: repo);
    } on RoomToolDenied catch (e) {
      return RoomToolResult.denied('git_diff', e.reason);
    }
  }

  static final RegExp _dayPattern = RegExp(r'^\d{4}-\d{2}-\d{2}$');

  static bool _isDay(String d) {
    if (!_dayPattern.hasMatch(d)) return false;
    final p = DateTime.tryParse(d);
    return p != null && p.month == int.parse(d.substring(5, 7)) && p.day == int.parse(d.substring(8, 10));
  }

  static String _dayOf(DateTime d) {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${d.year.toString().padLeft(4, '0')}-${two(d.month)}-${two(d.day)}';
  }

  /// The read_spend text of [totals] below [head]: the overall total line first, then one compact JSON line per period, degraded (per-period byModel and byWorkspace dropped, then only period totals with [kRoomSpendTruncatedNote]) until it fits [maxChars]; `degraded` is true when detail was dropped.
  static ({String text, bool degraded}) spendText(String head, Map<String, Object?> totals, {int maxChars = kRoomToolOutputCap}) {
    final overall = jsonEncode({
      'group': totals['group'],
      'from': totals['from'],
      'to': totals['to'],
      'total': totals['total'],
    });
    final raw = totals['periods'];
    final periods = <Map<dynamic, dynamic>>[
      if (raw is List)
        for (final p in raw)
          if (p is Map) p,
    ];
    String render(List<Map<dynamic, dynamic>> list, String detail, {String note = ''}) {
      final sb = StringBuffer()
        ..writeln(head)
        ..writeln('overall: $overall')
        ..writeln('periods: ${list.length} ($detail)');
      if (note.isNotEmpty) sb.writeln(note);
      for (final p in list) {
        sb.writeln(jsonEncode(p));
      }
      return sb.toString();
    }

    final full = render(periods, 'full detail');
    if (full.length <= maxChars) return (text: full, degraded: false);
    final slim = render([
      for (final p in periods) {'period': p['period'], 'total': p['total'], 'bySource': p['bySource']},
    ], 'total and bySource per period');
    if (slim.length <= maxChars) return (text: slim, degraded: true);
    final bare = render(
      [
        for (final p in periods) {'period': p['period'], 'total': p['total']},
      ],
      'total per period',
      note: kRoomSpendTruncatedNote,
    );
    return (text: bare, degraded: true);
  }

  /// Spend totals of room voices and Gantry runs from [from] to [to] (`yyyy-mm-dd`, inclusive, server local time; defaults: first day of this month, today) grouped by [group] (day, week or month; default day), overall total first; read-only, never throws.
  Future<RoomToolResult> readSpend({String from = '', String to = '', String group = ''}) async {
    const tool = 'read_spend';
    final reader = spend;
    if (reader == null) return RoomToolResult.denied(tool, 'spend totals are not available');
    final rawGroup = group.trim().toLowerCase();
    final g = rawGroup.isEmpty ? 'day' : rawGroup;
    if (!kRoomSpendGroups.contains(g)) {
      return RoomToolResult.denied(tool, 'group must be day, week or month, got "$group"');
    }
    final now = DateTime.now();
    final f = from.trim().isEmpty ? _dayOf(DateTime(now.year, now.month, 1)) : from.trim();
    final t = to.trim().isEmpty ? _dayOf(now) : to.trim();
    if (!_isDay(f)) return RoomToolResult.denied(tool, 'from must be yyyy-mm-dd (e.g. 2026-01-01), got "$from"');
    if (!_isDay(t)) return RoomToolResult.denied(tool, 'to must be yyyy-mm-dd (e.g. 2026-01-31), got "$to"');
    if (f.compareTo(t) > 0) return RoomToolResult.denied(tool, 'from $f is after to $t');
    try {
      final totals = await reader(from: f, to: t, group: g);
      final head = 'spend totals from $f to $t grouped by $g (USD; computed costs are marked)';
      final r = spendText(head, totals, maxChars: maxChars);
      return RoomToolResult(
        tool: tool,
        text: capToolResult(r.text, maxChars: maxChars),
        truncated: r.degraded || r.text.length > maxChars,
      );
    } catch (e) {
      return RoomToolResult.denied(tool, 'spend totals failed: $e');
    }
  }

  /// The single process gate: allowlist, denied argument prefixes and root containment are checked before anything runs.
  Future<RoomToolResult> runCommand(List<String> argv, {required String workingDirectory}) async {
    final tool = argv.isEmpty ? 'command' : (argv.length >= 2 ? '${argv[0]}_${argv[1]}' : argv[0]);
    try {
      if (argv.isEmpty) return RoomToolResult.denied(tool, 'empty command');
      final allowed = kRoomAllowedCommands[argv[0]];
      if (allowed == null) {
        return RoomToolResult.denied(
          tool,
          'command "${argv[0]}" is not allowlisted (allowed: ${kRoomAllowedCommands.keys.join(', ')})',
        );
      }
      if (argv.length < 2 || !allowed.contains(argv[1])) {
        return RoomToolResult.denied(
          tool,
          'subcommand "${argv.length < 2 ? '' : argv[1]}" of ${argv[0]} is not allowlisted (allowed: ${allowed.join(', ')})',
        );
      }
      for (final a in argv.skip(2)) {
        for (final p in kRoomDeniedArgPrefixes) {
          if (a.startsWith(p)) return RoomToolResult.denied(tool, 'argument "$a" is not allowed');
        }
      }
      final wd = roots.resolve(workingDirectory);
      if (!FileSystemEntity.isDirectorySync(wd)) return RoomToolResult.denied(tool, 'not a directory: $workingDirectory');
      final r = await shell.runProcess(
        argv.first,
        argv.sublist(1),
        workingDirectory: wd,
        environment: childEnvironment,
        includeParentEnvironment: false,
        timeout: timeout,
      );
      final head = r.timedOut ? 'exit ${r.exitCode} (timed out)' : 'exit ${r.exitCode}';
      return _capped(tool, '$head\n${r.output}');
    } on RoomToolDenied catch (e) {
      return RoomToolResult.denied(tool, e.reason);
    }
  }

  /// Routes one model tool request to the matching tool; never throws.
  Future<RoomToolResult> dispatch(Map<String, dynamic> request) async {
    final tool = '${request['tool'] ?? ''}'.trim();
    String s(String key) => request[key] == null ? '' : '${request[key]}';
    int n(String key) {
      final v = request[key];
      if (v is num) return v.toInt();
      return int.tryParse('${v ?? ''}'.trim()) ?? 0;
    }

    try {
      switch (tool) {
        case 'list':
          return list(s('path'));
        case 'read':
          return read(s('path'), fromLine: n('fromLine'), toLine: n('toLine'));
        case 'grep':
          return grep(s('pattern'), path: s('path'));
        case 'git_log':
          final count = n('maxCount');
          return await gitLog(s('path'), maxCount: count > 0 ? count : 20, filePath: s('file'));
        case 'git_show':
          return await gitShow(s('path'), s('rev'));
        case 'git_diff':
          return await gitDiff(s('path'), from: s('from'), to: s('to'));
        case 'read_spend':
          return await readSpend(from: s('from'), to: s('to'), group: s('group'));
        case 'run_status':
        case 'run_escalations':
        case 'run_review':
        case 'run_report':
          final readers = runs;
          if (readers == null) return RoomToolResult.denied(tool, 'run-folder readers are not configured');
          final runId = s('runId').trim();
          final RoomToolResult r;
          switch (tool) {
            case 'run_status':
              r = await readers.status(runId, maxChars: maxChars);
            case 'run_escalations':
              r = await readers.escalations(runId, maxChars: maxChars);
            case 'run_review':
              r = await readers.review(runId, maxChars: maxChars);
            default:
              r = await readers.report(runId, maxChars: maxChars);
          }
          if (r.denied || r.text.length <= maxChars) return r;
          return RoomToolResult(
            tool: r.tool,
            text: capToolResult(r.text, maxChars: maxChars),
            truncated: true,
          );
        default:
          return RoomToolResult.denied(
            tool.isEmpty ? 'unknown' : tool,
            'unknown tool "$tool" (tools: ${kRoomTools.join(', ')})',
          );
      }
    } on RoomToolDenied catch (e) {
      return RoomToolResult.denied(tool, e.reason);
    } on FileSystemException catch (e) {
      return RoomToolResult.denied(tool, e.message);
    } catch (e) {
      return RoomToolResult.denied(tool, 'tool failed: $e');
    }
  }
}
