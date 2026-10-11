import 'dart:convert';

import '../engine/escalation.dart';
import '../engine/run_state.dart';
import 'run_queue.dart';

const String _css = '''
body{font-family:-apple-system,BlinkMacSystemFont,"Segoe UI",Roboto,sans-serif;margin:24px;color:#1d2330;background:#f7f8fa}
h1{font-size:20px}h2{font-size:16px;margin-top:28px}
table{border-collapse:collapse;width:100%;background:#fff}
th,td{border:1px solid #dde1e7;padding:6px 8px;text-align:left;font-size:13px;vertical-align:top}
th{background:#eef1f5}
a{color:#2456c4;text-decoration:none}
.status{padding:2px 6px;border-radius:4px;background:#e4e7ec;font-size:12px}
.s-succeeded{background:#d6f2dc}.s-failed{background:#f8d7d7}.s-running{background:#d9e6fb}
.s-waiting_human{background:#fff0c2}.s-cancelled,.s-interrupted{background:#ececec}
pre{background:#fff;border:1px solid #dde1e7;padding:12px;white-space:pre-wrap;font-size:12px;overflow:auto}
textarea{width:100%;font-family:ui-monospace,Menlo,monospace;font-size:12px}
.esc{background:#fff;border:1px solid #e6c34a;padding:12px;margin:12px 0}
.muted{color:#6b7280}dl.meta{display:grid;grid-template-columns:max-content auto;gap:4px 16px;font-size:13px}
dt{font-weight:600}button{padding:6px 12px;margin-top:6px}
''';

const String _script = r'''
document.querySelectorAll('form.answer').forEach(function (f) {
  f.addEventListener('submit', function (e) {
    e.preventDefault();
    var o = f.querySelector('[name=option]');
    var body = {text: f.querySelector('[name=text]').value};
    if (o && o.value) { body.option = o.value; }
    fetch('/escalations/' + encodeURIComponent(f.dataset.id) + '/answer', {
      method: 'POST',
      credentials: 'same-origin',
      headers: {'Content-Type': 'application/json', 'X-Gantry-UI': '1'},
      body: JSON.stringify(body)
    }).then(function (r) {
      f.querySelector('.msg').textContent = r.ok ? 'answered' : 'failed (' + r.status + ')';
      if (r.ok) { setTimeout(function () { location.reload(); }, 600); }
    });
  });
});
function copyLog() {
  var t = document.getElementById('runlog');
  var m = document.getElementById('copymsg');
  navigator.clipboard.writeText(t.value).then(function () { m.textContent = 'copied'; },
    function () { t.select(); m.textContent = 'select the text and copy it by hand'; });
}
''';

/// Server-rendered HTML of the tiny read-only run view: no external
/// resources, every dynamic text escaped.
abstract final class HtmlView {
  static const HtmlEscape _escape = HtmlEscape();

  /// [value] HTML-escaped.
  static String esc(Object? value) => _escape.convert('${value ?? ''}');

  static String _time(DateTime? t) {
    if (t == null) return '-';
    final iso = t.toUtc().toIso8601String().replaceFirst('T', ' ');
    return '${iso.length >= 19 ? iso.substring(0, 19) : iso} UTC';
  }

  static String _status(RunStatus s) => '<span class="status s-${esc(s.jsonName)}">${esc(s.jsonName)}</span>';

  /// A whole page around [bodyHtml].
  static String page(String title, String bodyHtml) =>
      '<!doctype html><html lang="en"><head><meta charset="utf-8">'
      '<meta name="viewport" content="width=device-width, initial-scale=1">'
      '<title>${esc(title)}</title><style>$_css</style></head><body>$bodyHtml</body></html>';

  /// The 401 page.
  static String unauthorized() => page(
    'Gantry - unauthorized',
    '<h1>Unauthorized</h1><p>Open <code>/ui?token=&lt;GANTRY_SERVER_TOKEN&gt;</code> once to get a session cookie.</p>',
  );

  /// A 404 page for [what].
  static String notFound(String what) => page('Gantry - not found', '<h1>Not found</h1><p>${esc(what)}</p>');

  /// The run list: status, workspace, run, started, cost.
  static String runList(List<RunSummary> runs) {
    final sb = StringBuffer()..writeln('<h1>Gantry runs</h1>');
    if (runs.isEmpty) {
      sb.writeln('<p class="muted">No runs yet.</p>');
    } else {
      sb.writeln(
        '<table><thead><tr><th>Run</th><th>Status</th><th>Workspace</th><th>Run name</th>'
        '<th>Started</th><th>Cost</th></tr></thead><tbody>',
      );
      for (final r in runs) {
        final href = esc('/ui/runs/${Uri.encodeComponent(r.runId)}');
        sb.writeln(
          '<tr><td><a href="$href">${esc(r.runId)}</a></td><td>${_status(r.status)}</td>'
          '<td>${esc(r.workspace)}</td><td>${esc(r.run)}</td>'
          '<td>${esc(r.startedAt == null ? 'queued ${_time(r.state.createdAt)}' : _time(r.startedAt))}</td>'
          '<td>${esc('${formatUsd(r.state.spentUsd)} / est ${formatUsd(r.state.estimateUsd)}')}</td></tr>',
        );
      }
      sb.writeln('</tbody></table>');
    }
    return page('Gantry runs', sb.toString());
  }

  /// The run detail: state, step results, open escalations with answer
  /// form, REPORT.md, run.log with a copy button.
  static String runDetail({
    required RunSummary run,
    required List<Escalation> escalations,
    required Map<String, EscalationAnswer> answers,
    required String report,
    required String log,
  }) {
    final s = run.state;
    final sb = StringBuffer()
      ..writeln('<p><a href="/ui">&larr; all runs</a></p>')
      ..writeln('<h1>${esc(run.runId)}</h1>')
      ..writeln('<dl class="meta">')
      ..writeln('<dt>Status</dt><dd>${_status(s.status)}</dd>')
      ..writeln('<dt>Workspace / run</dt><dd>${esc('${run.workspace} / ${run.run}')}</dd>')
      ..writeln('<dt>Created</dt><dd>${esc(_time(s.createdAt))}</dd>')
      ..writeln('<dt>Started</dt><dd>${esc(_time(s.startedAt))}</dd>')
      ..writeln('<dt>Updated</dt><dd>${esc(_time(s.updatedAt))}</dd>')
      ..writeln(
        '<dt>Cost</dt><dd>${esc('${formatUsd(s.spentUsd)} of an estimated ${formatUsd(s.estimateUsd)} '
        '(fuse ${s.fuseMultiplier.toStringAsFixed(1)}x)')}</dd>',
      )
      ..writeln('<dt>Active time</dt><dd>${esc('${(s.activeMillis / 60000).toStringAsFixed(1)} min')}</dd>')
      ..writeln('<dt>Pid</dt><dd>${esc(s.pid ?? '-')}</dd>')
      ..writeln('</dl>');

    sb.writeln('<h2>Steps</h2>');
    if (s.stepResults.isEmpty) {
      sb.writeln('<p class="muted">No step has run yet.</p>');
    } else {
      sb.writeln('<table><thead><tr><th>#</th><th>Step</th><th>Status</th><th>Note</th></tr></thead><tbody>');
      for (final r in s.stepResults) {
        sb.writeln(
          '<tr><td>${r.index + 1}</td><td>${esc(r.type)}</td><td>${esc(r.status)}</td><td>${esc(r.note)}</td></tr>',
        );
      }
      sb.writeln('</tbody></table>');
    }

    final open = [for (final e in escalations) if (!answers.containsKey(e.id)) e];
    final answered = [for (final e in escalations) if (answers.containsKey(e.id)) e];
    sb.writeln('<h2>Open escalations</h2>');
    if (open.isEmpty) sb.writeln('<p class="muted">none</p>');
    for (final e in open) {
      sb
        ..writeln('<div class="esc">')
        ..writeln('<p><strong>${esc(e.id)}</strong> (${esc(e.escalationClass)})</p>')
        ..writeln('<pre>${esc(e.question)}</pre>');
      if (e.context.trim().isNotEmpty) {
        sb.writeln('<details><summary>Context</summary><pre>${esc(e.context)}</pre></details>');
      }
      sb
        ..writeln('<p>Recommendation: ${esc(e.recommendation.isEmpty ? '(none)' : e.recommendation)}</p>')
        ..writeln('<form class="answer" data-id="${esc(e.id)}">');
      if (e.options.isNotEmpty) {
        sb.writeln('<select name="option">');
        for (final o in e.options) {
          final selected = o.id == e.recommendation ? ' selected' : '';
          sb.writeln(
            '<option value="${esc(o.id)}"$selected>${esc(o.label)}${o.consequence.isEmpty ? '' : ' - ${esc(o.consequence)}'}</option>',
          );
        }
        sb.writeln('</select>');
      }
      sb
        ..writeln('<textarea name="text" rows="3" placeholder="optional note / free text answer"></textarea>')
        ..writeln('<button type="submit">Answer</button> <span class="msg muted"></span>')
        ..writeln('</form></div>');
    }
    if (answered.isNotEmpty) {
      sb.writeln('<h2>Answered escalations</h2><ul>');
      for (final e in answered) {
        final a = answers[e.id]!;
        sb.writeln(
          '<li><strong>${esc(e.id)}</strong> ${esc(e.question)} &rarr; ${esc(a.optionId ?? '(free text)')}'
          '${a.text.trim().isEmpty ? '' : ' - ${esc(a.text)}'}</li>',
        );
      }
      sb.writeln('</ul>');
    }

    sb
      ..writeln('<h2>REPORT.md</h2>')
      ..writeln('<pre class="report">${esc(report.trim().isEmpty ? '(no REPORT.md yet)' : report)}</pre>')
      ..writeln('<h2>run.log</h2>')
      ..writeln('<textarea id="runlog" readonly rows="24">${esc(log)}</textarea>')
      ..writeln('<button type="button" onclick="copyLog()">copy run log</button> <span id="copymsg" class="muted"></span>')
      ..writeln('<script>$_script</script>');
    return page('Gantry ${run.runId}', sb.toString());
  }
}
