import 'dart:io';

import 'package:gantry_platform_base/gantry_platform_base.dart';
import 'package:test/test.dart';

const String _runId = '2026-01-02_0304_ws_r';

void main() {
  late Directory home;
  late List<SmtpMail> mails;

  setUp(() {
    home = Directory.systemTemp.createTempSync('gantry_notifier_links_');
    mails = <SmtpMail>[];
  });

  tearDown(() {
    if (home.existsSync()) home.deleteSync(recursive: true);
  });

  SmtpNotifier notifier({String publicUrl = 'https://gantry.example.com/'}) => SmtpNotifier(
    mail: const MailSpec(hostEnv: 'T_SMTP_HOST', userEnv: 'T_SMTP_USER', passEnv: 'T_SMTP_PASS', to: 'frank@example.com'),
    environment: const {'T_SMTP_HOST': 'smtp.example.com', 'T_SMTP_USER': 'u', 'T_SMTP_PASS': 'p'},
    workspace: 'ws',
    run: 'r',
    home: home.path,
    publicUrl: publicUrl,
    sender: (m) async {
      mails.add(m);
    },
    log: (_) {},
  );

  test('done mail links to the room without an escalation and keeps the UI line', () {
    final state = RunState.fresh(runId: _runId);
    final body = notifier().bodyFor(NotifyKind.done, state, 'ok');
    expect(body, contains('https://gantry.example.com/?run=${Uri.encodeQueryComponent(_runId)}'));
    expect(body, isNot(contains('&escalation=')));
    expect(body, isNot(contains('//?run')));
    expect(body, contains('https://gantry.example.com/ui/runs/'));
    expect(body, contains('UI: '));
  });

  test('needs_you mail carries the waiting escalation, Room line before UI line', () {
    final state = RunState.fresh(runId: _runId)..waitingEscalationId = '$_runId.e1';
    final body = notifier().bodyFor(NotifyKind.needsYou, state, 'question');
    expect(
      body,
      contains(
        '/?run=${Uri.encodeQueryComponent(_runId)}&escalation=${Uri.encodeQueryComponent('$_runId.e1')}',
      ),
    );
    expect(body, contains('/ui/runs/'));
    final room = body.indexOf('Room:');
    final ui = body.indexOf('UI:');
    expect(room, greaterThanOrEqualTo(0));
    expect(ui, greaterThan(room));
  });

  test('roomUrl encodes the run id as a query component', () {
    expect(notifier().roomUrl('a b&c'), endsWith('?run=${Uri.encodeQueryComponent('a b&c')}'));
  });

  test('without GANTRY_PUBLIC_URL the room link is the same hint as the UI link', () {
    final n = notifier(publicUrl: '');
    expect(n.roomUrl(_runId), n.uiUrl(_runId));
    expect(n.roomUrl(_runId), '(GANTRY_PUBLIC_URL not set)');
  });

  test('compose puts the escalation link into the mail body', () {
    final state = RunState.fresh(runId: _runId)..waitingEscalationId = '$_runId.e1';
    final mail = notifier().compose(NotifyKind.needsYou, state, 's');
    expect(mail, isNotNull);
    expect(mail!.body, contains('&escalation='));
  });
}
