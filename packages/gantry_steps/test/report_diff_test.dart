import 'dart:io';

import 'package:gantry_platform_base/gantry_platform_base.dart';
import 'package:gantry_steps/gantry_steps.dart';
import 'package:ohlhof_software_ai_core/workspace.dart' show ShellRunner;
import 'package:test/test.dart';

void main() {
  late Directory tmp;
  late String dir;
  late GitClient git;

  Future<String> sh(List<String> args) async {
    final r = await Process.run('git', args, workingDirectory: dir);
    if (r.exitCode != 0) fail('git ${args.join(' ')} failed: ${r.stdout}${r.stderr}');
    return '${r.stdout}'.trim();
  }

  Future<String> commit(String message) async {
    await sh(['add', '-A']);
    await sh([
      '-c',
      'user.name=t',
      '-c',
      'user.email=t@t',
      '-c',
      'commit.gpgsign=false',
      'commit',
      '-q',
      '-m',
      message,
    ]);
    return sh(['rev-parse', 'HEAD']);
  }

  void write(String name, String content) => File('$dir/$name').writeAsStringSync(content);

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('gantry_report_diff_');
    dir = tmp.path;
    await sh(['init', '-q']);
    git = GitClient(const ShellRunner(), {'PATH': Platform.environment['PATH'] ?? '/usr/bin:/bin', 'HOME': dir});
  });

  tearDown(() => tmp.deleteSync(recursive: true));

  test('section 4 diffstat lists committed changes base..HEAD only', () async {
    write('a.txt', 'a\n');
    final base = await commit('base');
    write('committed.txt', 'one\ntwo\nthree\n');
    await commit('add committed');
    write('loose.txt', 'untracked\n');
    write('a.txt', 'a changed\n');

    final stat = await ReportBuilder.projectDiffStat(git, dir, base);
    expect(stat, contains('committed.txt'));
    expect(stat, contains('1 file changed'));
    expect(stat, isNot(contains('loose.txt')));
    expect(stat, isNot(contains('a.txt')));
  });

  test('section 2 revert lines come from the review record', () {
    final lines = ReportBuilder.reviewRevertLines({
      'review': {'fixRoundReverted': true, 'fixRevertReason': 'final gates still red after triage'},
    });
    expect(lines.any((l) => l.contains('reverted') && l.contains('final gates still red after triage')), isTrue);

    final skipped = ReportBuilder.reviewRevertLines({
      'review': {'fixRoundReverted': true, 'reReviewSkipped': true},
    });
    expect(skipped.first, contains('reason not recorded'));
    expect(skipped.any((l) => l.contains('Re-review skipped')), isTrue);

    expect(ReportBuilder.reviewRevertLines(const {}), isEmpty);
    expect(
      ReportBuilder.reviewRevertLines({
        'review': {'passed': true},
      }),
      isEmpty,
    );
  });

  test('resetHard moves HEAD back and removes untracked files', () async {
    write('a.txt', 'a\n');
    final a = await commit('A');
    write('b.txt', 'b\n');
    await commit('B');
    write('junk.txt', 'junk\n');

    await git.resetHard(dir, a);

    expect(await sh(['rev-parse', 'HEAD']), a);
    expect(File('$dir/b.txt').existsSync(), isFalse);
    expect(File('$dir/junk.txt').existsSync(), isFalse);
    expect(File('$dir/a.txt').existsSync(), isTrue);
  });
}
