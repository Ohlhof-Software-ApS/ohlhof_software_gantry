/// Room-only secret redaction: masks the values of secret environment
/// variables before command output, file content or tool results reach a
/// voice, the database or an API response. Independent of the run-folder
/// `Redactor` in `events/redaction.dart`.
library;

/// The replacement text for every redacted secret value.
const String kRoomRedactedMask = '[redacted]';

/// Secret values shorter than this are never redacted (they would mask ordinary words).
const int kRoomRedactMinLength = 8;

/// Environment variable name suffixes whose values count as secrets.
const List<String> kRoomSecretSuffixes = ['_KEY', '_TOKEN', '_SECRET'];

/// Exact environment variable names whose values count as secrets.
const Set<String> kRoomSecretNames = {'ROOM_DB_URL'};

/// Replaces the values of secret environment variables with `kRoomRedactedMask`.
class RoomRedactor {
  /// Creates a redactor masking the distinct [secretValues] that are at least `kRoomRedactMinLength` long after trimming (longest first).
  RoomRedactor(Iterable<String> secretValues) : _secrets = _normalize(secretValues);

  /// A redactor for every env var of [env] whose name is a secret name (see `isSecretEnvName`).
  factory RoomRedactor.fromEnvironment(Map<String, String> env) {
    final values = <String>[];
    for (final e in env.entries) {
      if (!isSecretEnvName(e.key)) continue;
      final raw = e.value;
      if (raw.length >= kRoomRedactMinLength) values.add(raw);
      final trimmed = raw.trim();
      if (trimmed != raw && trimmed.length >= kRoomRedactMinLength) values.add(trimmed);
    }
    return RoomRedactor._raw(values);
  }

  /// A redactor that knows no secrets; `redact` returns its input.
  factory RoomRedactor.none() => RoomRedactor(const <String>[]);

  RoomRedactor._raw(Iterable<String> values) : _secrets = _sorted(values);

  final List<String> _secrets;

  /// True when [name] ends with one of `kRoomSecretSuffixes` or is in `kRoomSecretNames` (case-sensitive).
  static bool isSecretEnvName(String name) {
    if (kRoomSecretNames.contains(name)) return true;
    for (final s in kRoomSecretSuffixes) {
      if (name.endsWith(s)) return true;
    }
    return false;
  }

  static List<String> _normalize(Iterable<String> values) {
    final out = <String>[];
    for (final v in values) {
      final t = v.trim();
      if (t.length >= kRoomRedactMinLength) out.add(t);
    }
    return _sorted(out);
  }

  static List<String> _sorted(Iterable<String> values) {
    final set = <String>{
      for (final v in values)
        if (v.isNotEmpty && v.length >= kRoomRedactMinLength) v,
    };
    return set.toList()..sort((a, b) => b.length.compareTo(a.length));
  }

  /// The number of secret values this redactor knows.
  int get secretCount => _secrets.length;

  /// [text] with every occurrence of every known secret value replaced by `kRoomRedactedMask`.
  String redact(String text) {
    if (_secrets.isEmpty || text.isEmpty) return text;
    var out = text;
    for (final s in _secrets) {
      out = out.replaceAll(s, kRoomRedactedMask);
    }
    return out;
  }

  /// A deep copy of JSON-like [value] with every string redacted; map keys are kept, the input is never mutated.
  Object? redactJson(Object? value) {
    if (value is String) return redact(value);
    if (value is Map) {
      return <String, Object?>{for (final e in value.entries) e.key.toString(): redactJson(e.value)};
    }
    if (value is List) return [for (final v in value) redactJson(v)];
    return value;
  }
}
