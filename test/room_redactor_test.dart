import 'package:ohlhof_software_gantry/src/room/room_redactor.dart';
import 'package:test/test.dart';

void main() {
  test('suffix and exact-name values are redacted', () {
    final r = RoomRedactor.fromEnvironment(const {
      'FOO_KEY': 'abcdefgh12',
      'BAR_TOKEN': 'tok-123456789',
      'X_SECRET': 's3cr3tvalue',
      'ROOM_DB_URL': 'postgres://u:pw@host/db',
    });
    expect(r.secretCount, 4);
    final out = r.redact('a=abcdefgh12 b=tok-123456789 c=s3cr3tvalue d=postgres://u:pw@host/db');
    expect(out, 'a=[redacted] b=[redacted] c=[redacted] d=[redacted]');
    for (final v in ['abcdefgh12', 'tok-123456789', 's3cr3tvalue', 'postgres://u:pw@host/db']) {
      expect(out, isNot(contains(v)));
    }
  });

  test('values shorter than 8 chars stay, exactly 8 are redacted', () {
    final r = RoomRedactor.fromEnvironment(const {'SHORT_KEY': 'abcdefg', 'EIGHT_KEY': '12345678'});
    expect(r.redact('x abcdefg y 12345678'), 'x abcdefg y [redacted]');
  });

  test('other names stay', () {
    final r = RoomRedactor.fromEnvironment(const {
      'HOME': '/home/frank1234',
      'MY_KEYS': 'longvalue12345',
      'ROOM_DB_URL_OLD': 'postgres://old:pw@host/db',
    });
    expect(r.secretCount, 0);
    const text = '/home/frank1234 longvalue12345 postgres://old:pw@host/db';
    expect(r.redact(text), text);
  });

  test('isSecretEnvName truth table', () {
    for (final n in ['FOO_KEY', 'BAR_TOKEN', 'X_SECRET', 'ROOM_DB_URL', 'SHORT_KEY', 'API_TOKEN']) {
      expect(RoomRedactor.isSecretEnvName(n), isTrue, reason: n);
    }
    for (final n in ['HOME', 'MY_KEYS', 'ROOM_DB_URL_OLD', 'foo_key', 'PATH']) {
      expect(RoomRedactor.isSecretEnvName(n), isFalse, reason: n);
    }
  });

  test('a command echoing a secret returns [redacted]', () {
    final r = RoomRedactor.fromEnvironment(const {'API_TOKEN': 'supersecret99'});
    expect(r.redact('echo: supersecret99\n'), 'echo: [redacted]\n');
  });

  test('redactJson redacts strings deeply and keeps other values', () {
    final r = RoomRedactor.fromEnvironment(const {'API_TOKEN': 'supersecret99'});
    final input = <String, Object?>{
      'tail': 'out supersecret99',
      'n': 3,
      'ok': true,
      'none': null,
      'nested': {
        'list': ['supersecret99', 1, false, null],
        'supersecret99': 'key stays',
      },
    };
    final out = r.redactJson(input) as Map<String, Object?>;
    expect(out['tail'], 'out [redacted]');
    expect(out['n'], 3);
    expect(out['ok'], true);
    expect(out.containsKey('none'), isTrue);
    expect(out['none'], isNull);
    final nested = out['nested'] as Map<String, Object?>;
    expect(nested['list'], ['[redacted]', 1, false, null]);
    expect(nested['supersecret99'], 'key stays');
    expect(input['tail'], 'out supersecret99');
    expect((input['nested'] as Map)['list'], ['supersecret99', 1, false, null]);
  });

  test('overlapping values: the longer value is masked whole', () {
    final r = RoomRedactor.fromEnvironment(const {'A_KEY': 'abcdefgh', 'B_KEY': 'abcdefghijkl'});
    final out = r.redact('x abcdefghijkl y abcdefgh');
    expect(out, 'x [redacted] y [redacted]');
    expect(out, isNot(contains('ijkl')));
  });

  test('none returns the input unchanged', () {
    final r = RoomRedactor.none();
    expect(r.secretCount, 0);
    expect(r.redact('anything supersecret99'), 'anything supersecret99');
    expect(r.redact(''), '');
  });
}
