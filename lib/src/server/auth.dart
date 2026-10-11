import 'dart:convert';
import 'dart:math';

import 'package:shelf/shelf.dart';

/// Constant-time comparison of [a] and [b] (time depends only on the longer
/// length, never on where the first difference is).
bool secureEquals(String a, String b) {
  final x = utf8.encode(a);
  final y = utf8.encode(b);
  var diff = x.length ^ y.length;
  final n = max(x.length, y.length);
  for (var i = 0; i < n; i++) {
    final xi = i < x.length ? x[i] : 0;
    final yi = i < y.length ? y[i] : 0;
    diff |= xi ^ yi;
  }
  return diff == 0;
}

/// Bearer-token auth of the Gantry server. API calls need
/// `Authorization: Bearer <token>` (or the UI session cookie plus the
/// `X-Gantry-UI: 1` header, which cross-site requests cannot send); the UI
/// accepts the bearer token or the HttpOnly cookie set once via `?token=`.
class ServerAuth {
  /// Creates the auth; a token shorter than [minTokenLength] throws
  /// ArgumentError (the server refuses to start).
  ServerAuth(String token, {this.secureCookie = false}) : _token = token.trim() {
    if (_token.length < minTokenLength) {
      throw ArgumentError(
        'GANTRY_SERVER_TOKEN must be at least $minTokenLength characters (got ${_token.length})',
      );
    }
  }

  /// Minimum token length.
  static const int minTokenLength = 32;

  /// Name of the UI session cookie.
  static const String cookieName = 'gantry_session';

  /// Header the UI sends with fetch calls (CSRF guard for cookie auth).
  static const String uiHeader = 'x-gantry-ui';

  /// Adds `Secure` to the cookie (https deployments).
  final bool secureCookie;

  final String _token;

  static final RegExp _bearer = RegExp(r'^\s*Bearer\s+(.+?)\s*$', caseSensitive: false);

  /// True when [candidate] equals the token (constant time).
  bool matches(String? candidate) => candidate != null && secureEquals(candidate, _token);

  /// The bearer token of [request], or null.
  String? bearerOf(Request request) {
    final h = request.headers['authorization'];
    if (h == null) return null;
    return _bearer.firstMatch(h)?.group(1);
  }

  /// The session cookie value of [request], or null.
  String? cookieOf(Request request) {
    final raw = request.headers['cookie'];
    if (raw == null) return null;
    for (final part in raw.split(';')) {
      final idx = part.indexOf('=');
      if (idx <= 0) continue;
      if (part.substring(0, idx).trim() != cookieName) continue;
      try {
        return Uri.decodeComponent(part.substring(idx + 1).trim());
      } catch (_) {
        return null;
      }
    }
    return null;
  }

  /// True when the bearer token is valid.
  bool hasBearer(Request request) => matches(bearerOf(request));

  /// True when the session cookie is valid.
  bool hasCookie(Request request) => matches(cookieOf(request));

  /// API access: bearer, or cookie plus `X-Gantry-UI: 1`.
  bool allowsApi(Request request) =>
      hasBearer(request) || (hasCookie(request) && request.headers[uiHeader] == '1');

  /// UI access: bearer or cookie.
  bool allowsUi(Request request) => hasBearer(request) || hasCookie(request);

  /// The Set-Cookie value of the UI session.
  String sessionCookie() =>
      '$cookieName=${Uri.encodeComponent(_token)}; HttpOnly; SameSite=Strict; Path=/${secureCookie ? '; Secure' : ''}';
}
