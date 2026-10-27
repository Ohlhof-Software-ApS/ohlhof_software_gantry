import '../config/machine_config.dart';

/// Removes secrets from everything a run folder writes: the values of all
/// secret environment variables the machine names (provider keys, runner
/// tokens, the SMTP password) plus Bearer / x-api-key / x-goog-api-key
/// header values, each replaced by [Redactor.mask].
class Redactor {
  /// Creates a redactor masking [secretValues] (longest first).
  Redactor(Iterable<String> secretValues) : _secrets = _normalize(secretValues);

  /// A redactor without secret values (header patterns are still masked).
  factory Redactor.none() => Redactor(const <String>[]);

  /// A redactor for every secret env var named by [machine], read from [env].
  factory Redactor.fromMachine(MachineConfig machine, Map<String, String> env) =>
      Redactor(secretEnvNames(machine).map((name) => env[name] ?? ''));

  /// The replacement text for every secret.
  static const String mask = '[REDACTED]';

  /// Secret values shorter than this are ignored (they would mask ordinary words).
  static const int minSecretLength = 6;

  static final RegExp _bearer = RegExp(r'(Bearer\s+)[A-Za-z0-9._~+/=-]+', caseSensitive: false);
  static final RegExp _apiKeyHeader = RegExp(
    r'''((?:x-api-key|x-goog-api-key)["']?\s*[:=]\s*["']?)[^"'\s,;}\]]+''',
    caseSensitive: false,
  );
  static const Set<String> _sensitiveKeys = {'authorization', 'x-api-key', 'x-goog-api-key'};

  final List<String> _secrets;

  /// Names of the environment variables holding secrets on [machine].
  static Set<String> secretEnvNames(MachineConfig machine) => {
    for (final p in machine.providers.values) p.keyEnv,
    for (final r in machine.runners.values)
      if (r.tokenEnv != null) r.tokenEnv!,
    if (machine.mail != null) machine.mail!.passEnv,
  };

  static List<String> _normalize(Iterable<String> values) {
    final set = <String>{};
    for (final v in values) {
      final t = v.trim();
      if (t.length >= minSecretLength) set.add(t);
    }
    return set.toList()..sort((a, b) => b.length.compareTo(a.length));
  }

  /// Number of secret values this redactor knows.
  int get secretCount => _secrets.length;

  /// [text] with every secret and auth header value masked.
  String redact(String text) {
    var out = text;
    for (final s in _secrets) {
      out = out.replaceAll(s, mask);
    }
    out = out.replaceAllMapped(_bearer, (m) => '${m[1]}$mask');
    return out.replaceAllMapped(_apiKeyHeader, (m) => '${m[1]}$mask');
  }

  /// A deep copy of JSON-like [value] with all strings redacted and the
  /// values of auth header keys masked.
  Object? redactJson(Object? value) {
    if (value is String) return redact(value);
    if (value is Map) {
      return <String, Object?>{
        for (final e in value.entries)
          '${e.key}': _sensitiveKeys.contains('${e.key}'.toLowerCase()) && e.value != null
              ? mask
              : redactJson(e.value),
      };
    }
    if (value is Iterable) return [for (final v in value) redactJson(v)];
    return value;
  }
}
