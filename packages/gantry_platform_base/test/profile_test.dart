import 'dart:io';

import 'package:gantry_platform_base/gantry_platform_base.dart';
import 'package:ohlhof_software_ai_core/workspace.dart' show ShellRunner;
import 'package:test/test.dart';

Map<String, dynamic> _machine(Map<String, dynamic>? models) => <String, dynamic>{
  'gantry': 0,
  'name': 'test',
  'home': '/tmp/gantry-home',
  'providers': <String, dynamic>{
    'lyceum': <String, dynamic>{'kind': 'openai_compatible', 'keyEnv': 'LYCEUM_KEY', 'baseUrl': 'https://example.test/v1'},
    'claude': <String, dynamic>{'kind': 'anthropic', 'keyEnv': 'CLAUDE_KEY'},
  },
  'models': ?models,
};

({MachineConfig? config, List<ValidationIssue> issues}) _parse(Map<String, dynamic>? models) {
  final issues = <ValidationIssue>[];
  final config = MachineConfig.fromMap(_machine(models), 'machine.yaml', issues);
  return (config: config, issues: issues);
}

const String _npmCiPrefix = '([ -d node_modules ] || {npm} ci) && ';

void main() {
  group('profile lookup order', () {
    final parsed = _parse(<String, dynamic>{
      'lyceum': <String, dynamic>{
        'maxOutputTokens': 64000,
        'budgets': <String, dynamic>{'implement': 15000},
      },
      'lyceum:deepseek-flash': <String, dynamic>{
        'maxOutputTokens': 65000,
        'budgets': <String, dynamic>{'implement': 16000},
      },
    });

    test('parses without errors', () {
      expect(parsed.issues.where((i) => i.isError), isEmpty);
      expect(parsed.config, isNotNull);
    });

    test('exact route wins over provider default', () {
      final p = parsed.config!.profileFor('lyceum:deepseek-flash');
      expect(p.key, 'lyceum:deepseek-flash');
      expect(p.budgetFor('implement'), 16000);
    });

    test('provider default applies to other models of that provider', () {
      final p = parsed.config!.profileFor('lyceum:kimi-k2');
      expect(p.key, 'lyceum');
      expect(p.budgetFor('implement'), 15000);
    });

    test('a provider without profile gets the built-ins', () {
      final p = parsed.config!.profileFor('claude:claude-opus');
      expect(p.isBuiltIn, isTrue);
      expect(p.budgetFor('implement'), kDefaultPlanningBudgets['implement']);
    });
  });

  test('missing role falls back to the built-in default', () {
    final parsed = _parse(<String, dynamic>{
      'lyceum': <String, dynamic>{
        'budgets': <String, dynamic>{'implement': 15000},
      },
    });
    final p = parsed.config!.profileFor('lyceum:x');
    expect(p.budgetFor('implement'), 15000);
    expect(p.budgetFor('investigate'), 16000);
    expect(p.budgetFor('derive_skeleton'), 8000);
    expect(p.budgetFor('derive_details'), 8000);
    expect(p.budgetFor('triage'), 12000);
    expect(p.budgetFor('review'), 12000);
  });

  test('a machine without models uses the built-in budgets', () {
    final parsed = _parse(null);
    expect(parsed.issues.where((i) => i.isError), isEmpty);
    final p = parsed.config!.profileFor('lyceum:deepseek-flash');
    expect(p.isBuiltIn, isTrue);
    expect(p.effectiveBudgets, kDefaultPlanningBudgets);
    expect(p.maxOutputTokens, isNull);
    expect(p.streamWatchdog, isNull);
    expect(p.extraBodyFor('implement'), isNull);
  });

  test('a key whose provider is not in providers is an error', () {
    final parsed = _parse(<String, dynamic>{
      'nope:model-a': <String, dynamic>{'maxOutputTokens': 1000},
    });
    final errors = parsed.issues.where((i) => i.isError).toList();
    expect(errors, hasLength(1));
    expect(errors.single.keyPath, 'models.nope:model-a');
    expect(errors.single.message, contains('unknown provider "nope"'));
  });

  test('unknown profile keys and budget roles warn', () {
    final parsed = _parse(<String, dynamic>{
      'lyceum': <String, dynamic>{
        'maxTokens': 1000,
        'budgets': <String, dynamic>{'planning': 1000},
      },
    });
    expect(parsed.issues.where((i) => i.isError), isEmpty);
    final warnings = parsed.issues.where((i) => !i.isError).map((i) => i.keyPath).toList();
    expect(warnings, contains('models.lyceum.maxTokens'));
    expect(warnings, contains('models.lyceum.budgets.planning'));
  });

  test('budgets never exceed maxOutputTokens (clamped with a warning)', () {
    final parsed = _parse(<String, dynamic>{
      'lyceum:small': <String, dynamic>{
        'maxOutputTokens': 10000,
        'budgets': <String, dynamic>{'implement': 30000, 'review': 5000},
      },
    });
    expect(parsed.issues.where((i) => i.isError), isEmpty);
    final clampWarnings = parsed.issues
        .where((i) => !i.isError && i.keyPath == 'models.lyceum:small.budgets.implement')
        .toList();
    expect(clampWarnings, hasLength(1));
    expect(clampWarnings.single.message, contains('clamped'));
    final p = parsed.config!.profileFor('lyceum:small');
    expect(p.budgetFor('implement'), 10000);
    expect(p.budgetFor('review'), 5000);
    expect(p.budgetFor('investigate'), 10000);
    for (final b in p.effectiveBudgets.values) {
      expect(b, lessThanOrEqualTo(10000));
    }
  });

  test('watchdog thresholds map onto the core StreamWatchdog', () {
    final parsed = _parse(<String, dynamic>{
      'lyceum': <String, dynamic>{
        'watchdog': <String, dynamic>{'minRepeats': 30, 'windowChars': 6000},
      },
      'lyceum:quiet': <String, dynamic>{'watchdog': false},
    });
    expect(parsed.issues.where((i) => i.isError), isEmpty);
    final w = parsed.config!.profileFor('lyceum:any').streamWatchdog!;
    expect(w.enabled, isTrue);
    expect(w.minRepeats, 30);
    expect(w.windowChars, 6000);
    expect(w.checkEveryChars, 2000);
    final off = parsed.config!.profileFor('lyceum:quiet').streamWatchdog!;
    expect(off.enabled, isFalse);
  });

  test('invalid watchdog minRepeats is an error', () {
    final parsed = _parse(<String, dynamic>{
      'lyceum': <String, dynamic>{
        'watchdog': <String, dynamic>{'minRepeats': 1},
      },
    });
    expect(parsed.issues.where((i) => i.isError).map((i) => i.keyPath), contains('models.lyceum.watchdog.minRepeats'));
  });

  test('extraBody merges default with the role and drops reserved keys', () {
    final parsed = _parse(<String, dynamic>{
      'lyceum': <String, dynamic>{
        'extraBody': <String, dynamic>{
          'default': <String, dynamic>{'temperature': 0.1, 'max_tokens': 5},
          'implement': <String, dynamic>{'temperature': 0.3, 'top_p': 0.9},
        },
      },
    });
    expect(parsed.issues.where((i) => i.isError), isEmpty);
    expect(
      parsed.issues.where((i) => !i.isError).map((i) => i.keyPath),
      contains('models.lyceum.extraBody.default.max_tokens'),
    );
    final p = parsed.config!.profileFor('lyceum:any');
    expect(p.extraBodyFor('implement'), {'temperature': 0.3, 'top_p': 0.9});
    expect(p.extraBodyFor('review'), {'temperature': 0.1});
  });

  group('vite-react profile', () {
    final profile = builtinStacks()['vite-react']!;

    test('lists the web write extensions', () {
      expect(profile.writeExtensions, ['.ts', '.tsx', '.css', '.html', '.webmanifest', '.json', '.svg']);
    });

    test('every gate installs dependencies only when node_modules is missing', () {
      expect(profile.gates.keys, containsAll(['static', 'build']));
      for (final entry in profile.gates.entries) {
        final template = entry.value;
        expect(template, startsWith(_npmCiPrefix), reason: entry.key);
        final check = template.substring(template.indexOf(') && ') + ') && '.length).trim();
        expect(check, isNotEmpty, reason: entry.key);
      }
      expect(profile.gates['static'], endsWith('&& {npx} tsc --noEmit'));
      expect(profile.gates['build'], endsWith('&& {npm} run build'));
    });

    test('the rendered conditional command is an allowlisted stack command', () {
      final rendered = profile.renderGate('static', {'npm': 'npm', 'npx': 'npx'})!;
      expect(rendered, '([ -d node_modules ] || npm ci) && npx tsc --noEmit');
      final allowlist = CommandAllowlist(stackCommands: [rendered]);
      expect(allowlist.isAllowed(rendered), isTrue);
      expect(allowlist.isAllowed('$rendered src/a.test.ts'), isTrue);
    });

    test('the conditional installs only without node_modules (real shell)', () async {
      final tmp = Directory.systemTemp.createTempSync('gantry_vite_gate_');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });
      final cmd = profile.renderGate('static', {'npm': 'echo npm', 'npx': 'echo npx'})!;
      const shell = ShellRunner();
      final fresh = await shell.run(cmd, workingDirectory: tmp.path, environment: {'PATH': '/usr/bin:/bin'});
      expect(fresh.exitCode, 0, reason: fresh.output);
      expect(fresh.output, contains('npm ci'));
      expect(fresh.output, contains('npx tsc --noEmit'));

      Directory('${tmp.path}/node_modules').createSync();
      final reused = await shell.run(cmd, workingDirectory: tmp.path, environment: {'PATH': '/usr/bin:/bin'});
      expect(reused.exitCode, 0, reason: reused.output);
      expect(reused.output, isNot(contains('npm ci')));
      expect(reused.output, contains('npx tsc --noEmit'));
    });
  });
}
