import 'dart:io';

import 'package:mailer/mailer.dart';
import 'package:mailer/smtp_server.dart';

import '../config/machine_config.dart';
import '../engine/run_state.dart';
import 'run_notifier.dart';

/// One mail as the notifier hands it to a [MailSender] (the password is
/// only used for the SMTP login and never logged).
class SmtpMail {
  /// Creates a mail.
  const SmtpMail({
    required this.host,
    required this.port,
    required this.user,
    required this.pass,
    required this.from,
    required this.to,
    required this.subject,
    required this.body,
  });

  /// SMTP host.
  final String host;

  /// SMTP port.
  final int port;

  /// SMTP user.
  final String user;

  /// SMTP password.
  final String pass;

  /// Sender address.
  final String from;

  /// Recipients.
  final List<String> to;

  /// Subject line.
  final String subject;

  /// Plain text body.
  final String body;
}

/// Delivers one [SmtpMail] (tests inject a fake).
typedef MailSender = Future<void> Function(SmtpMail mail);

/// Sends [mail] through package:mailer (SSL on port 465, STARTTLS otherwise).
Future<void> sendSmtpMail(SmtpMail mail) async {
  final server = SmtpServer(
    mail.host,
    port: mail.port,
    username: mail.user,
    password: mail.pass,
    ssl: mail.port == 465,
  );
  final message = Message()
    ..from = Address(mail.from, 'Gantry')
    ..recipients.addAll(mail.to)
    ..subject = mail.subject
    ..text = mail.body;
  await send(message, server, timeout: const Duration(seconds: 30));
}

/// Mails done / failed / needs_you notifications via SMTP. Host, port, user
/// and password come from the env names in machine.mail, to/from from
/// machine.mail. Never throws: failures are logged to stderr.
class SmtpNotifier implements RunNotifier {
  /// Creates a notifier for one run.
  SmtpNotifier({
    required this.mail,
    required this.environment,
    required this.workspace,
    required this.run,
    required this.home,
    String? publicUrl,
    MailSender? sender,
    void Function(String message)? log,
  }) : publicUrl = (publicUrl ?? environment['GANTRY_PUBLIC_URL'] ?? '').trim(),
       _sender = sender ?? sendSmtpMail,
       _log = log ?? _stderrLog;

  /// Lines of REPORT.md included in the body.
  static const int reportHeadLines = 60;

  /// Chars of REPORT.md included in the body.
  static const int reportHeadChars = 6000;

  /// The mail settings.
  final MailSpec mail;

  /// Where the SMTP values are read from.
  final Map<String, String> environment;

  /// Workspace name (subject).
  final String workspace;

  /// Run name (subject).
  final String run;

  /// Gantry home (REPORT.md lookup).
  final String home;

  /// Public server URL for UI links ('' when unknown).
  final String publicUrl;

  final MailSender _sender;
  final void Function(String message) _log;

  static void _stderrLog(String m) => stderr.writeln(m);

  /// True when [machine] has mail settings and their host env is set.
  static bool isConfigured(MachineConfig machine, Map<String, String> env) {
    final m = machine.mail;
    return m != null && (env[m.hostEnv] ?? '').trim().isNotEmpty;
  }

  /// `[Gantry] <kind>: <workspace>/<run>`.
  String subjectFor(String kind) => '[Gantry] $kind: $workspace/$run';

  String get _base {
    var base = publicUrl;
    while (base.endsWith('/')) {
      base = base.substring(0, base.length - 1);
    }
    return base;
  }

  /// The UI link of [runId] (or a hint when GANTRY_PUBLIC_URL is not set).
  String uiUrl(String runId) {
    if (publicUrl.isEmpty) return '(GANTRY_PUBLIC_URL not set)';
    return '$_base/ui/runs/${Uri.encodeComponent(runId)}';
  }

  /// The room UI link of [runId], with the waiting escalation when given (or a hint when GANTRY_PUBLIC_URL is not set).
  String roomUrl(String runId, {String? escalationId}) {
    if (publicUrl.isEmpty) return uiUrl(runId);
    final esc = escalationId?.trim() ?? '';
    final suffix = esc.isEmpty ? '' : '&escalation=${Uri.encodeQueryComponent(esc)}';
    return '$_base/?run=${Uri.encodeQueryComponent(runId)}$suffix';
  }

  /// The first lines of the run's REPORT.md ('' when none).
  String reportHead(String runId) {
    var h = home.replaceAll('\\', '/');
    while (h.length > 1 && h.endsWith('/')) {
      h = h.substring(0, h.length - 1);
    }
    final file = File('$h/runs/$runId/REPORT.md');
    if (!file.existsSync()) return '';
    try {
      final lines = file.readAsLinesSync();
      var text = lines.take(reportHeadLines).join('\n');
      if (text.length > reportHeadChars) text = text.substring(0, reportHeadChars);
      if (lines.length > reportHeadLines || text.length >= reportHeadChars) text = '$text\n[...]';
      return text;
    } catch (_) {
      return '';
    }
  }

  /// The plain text body: summary, run id, the room link (with the waiting escalation), the old UI URL and the REPORT.md head.
  String bodyFor(String kind, RunState state, String summary) {
    final head = reportHead(state.runId);
    final sb = StringBuffer()
      ..writeln('Gantry: $kind')
      ..writeln()
      ..writeln(summary.trim().isEmpty ? '(no summary)' : summary.trim())
      ..writeln()
      ..writeln('Run id: ${state.runId}')
      ..writeln('Status: ${state.status.jsonName}')
      ..writeln('Room: ${roomUrl(state.runId, escalationId: state.waitingEscalationId)}')
      ..writeln('UI: ${uiUrl(state.runId)}')
      ..writeln()
      ..writeln('--- REPORT.md (head) ---')
      ..writeln(head.isEmpty ? '(no REPORT.md yet)' : head);
    return sb.toString();
  }

  /// The mail for [kind], or null when the SMTP host env is not set.
  SmtpMail? compose(String kind, RunState state, String summary) {
    final host = (environment[mail.hostEnv] ?? '').trim();
    if (host.isEmpty) return null;
    final portEnv = mail.portEnv;
    final port = int.tryParse((portEnv == null ? '' : environment[portEnv] ?? '').trim()) ?? 587;
    final user = (environment[mail.userEnv] ?? '').trim();
    final from = (mail.from ?? '').trim().isNotEmpty ? mail.from!.trim() : user;
    return SmtpMail(
      host: host,
      port: port,
      user: user,
      pass: environment[mail.passEnv] ?? '',
      from: from,
      to: [
        for (final t in mail.to.split(','))
          if (t.trim().isNotEmpty) t.trim(),
      ],
      subject: subjectFor(kind),
      body: bodyFor(kind, state, summary),
    );
  }

  @override
  Future<void> notify(String kind, RunState state, String summary) async {
    try {
      final m = compose(kind, state, summary);
      if (m == null) {
        _log('[gantry] mail ($kind) for ${state.runId} skipped: ${mail.hostEnv} is not set');
        return;
      }
      await _sender(m);
    } catch (error) {
      _log('[gantry] mail ($kind) for ${state.runId} failed: $error');
    }
  }
}
