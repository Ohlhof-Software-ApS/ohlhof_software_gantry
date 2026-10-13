import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

/// Every Codemagic REST API path, header and field name Gantry uses, in ONE
/// place. All of them come from memory, not from the docs: VERIFY against
/// current Codemagic docs before the first real build and adjust here only.
abstract final class CodemagicApi {
  /// VERIFY against current Codemagic docs: the API base URL.
  static const String defaultBaseUrl = 'https://api.codemagic.io';

  /// VERIFY against current Codemagic docs: the auth header carrying the API token.
  static const String authHeader = 'x-auth-token';

  /// VERIFY against current Codemagic docs: POST (trigger) and GET /{id} (status).
  static const String buildsPath = '/builds';

  /// VERIFY against current Codemagic docs: POST /builds/{id}/cancel.
  static const String cancelSuffix = '/cancel';

  /// VERIFY: trigger body field of the application id.
  static const String fieldAppId = 'appId';

  /// VERIFY: trigger body field of the workflow id.
  static const String fieldWorkflowId = 'workflowId';

  /// VERIFY: trigger body field of the branch to build.
  static const String fieldBranch = 'branch';

  /// VERIFY: trigger body field wrapping the environment.
  static const String fieldEnvironment = 'environment';

  /// VERIFY: environment field holding the variables map.
  static const String fieldVariables = 'variables';

  /// VERIFY: trigger response fields that may carry the build id (first hit wins).
  static const List<String> buildIdFields = ['buildId', '_id', 'id'];

  /// VERIFY: GET /builds/{id} wraps the build in this field (falls back to the root).
  static const String fieldBuild = 'build';

  /// VERIFY: build status field.
  static const String fieldStatus = 'status';

  /// VERIFY: artifact list fields of a build (Codemagic spells it 'artefacts').
  static const List<String> artifactListFields = ['artefacts', 'artifacts'];

  /// VERIFY: artifact name field.
  static const String fieldArtifactName = 'name';

  /// VERIFY: artifact download URL field.
  static const String fieldArtifactUrl = 'url';

  /// VERIFY: the terminal status of a build that ran to the end.
  static const Set<String> successStatuses = {'finished'};

  /// VERIFY: terminal statuses of a build that did not run to the end.
  static const Set<String> failureStatuses = {'failed', 'canceled', 'cancelled', 'timeout', 'skipped'};

  /// The trigger request body (VERIFY the shape against current Codemagic docs).
  static Map<String, Object?> triggerBody({
    required String appId,
    required String workflowId,
    required String branch,
    Map<String, String> variables = const {},
  }) => {
    fieldAppId: appId,
    fieldWorkflowId: workflowId,
    fieldBranch: branch,
    fieldEnvironment: {fieldVariables: variables},
  };
}

/// A Codemagic API call failed (transport, HTTP status or response shape).
class CodemagicApiException implements Exception {
  /// Creates the exception; [statusCode] is 0 without an HTTP status.
  const CodemagicApiException(this.statusCode, this.message, {this.body = ''});

  /// HTTP status (0 when none).
  final int statusCode;

  /// Human/AI-readable message (never contains the API token).
  final String message;

  /// Response body (truncated).
  final String body;

  @override
  String toString() =>
      'CodemagicApiException(${statusCode > 0 ? 'HTTP $statusCode' : 'no HTTP status'}): $message'
      '${body.isEmpty ? '' : ' - $body'}';
}

/// One artifact of a Codemagic build.
class CodemagicArtifact {
  /// Creates an artifact record.
  const CodemagicArtifact({required this.name, required this.url});

  /// The artifact file name.
  final String name;

  /// Its download URL.
  final String url;
}

/// The status of one Codemagic build.
class CodemagicBuild {
  /// Creates a build record.
  const CodemagicBuild({required this.id, required this.status, this.artifacts = const []});

  /// Parses a GET /builds/{id} response (the `build` object or the root).
  factory CodemagicBuild.fromJson(String buildId, Map<String, dynamic> json) {
    final raw = json[CodemagicApi.fieldBuild];
    final b = raw is Map ? Map<String, dynamic>.from(raw) : json;
    Object? list;
    for (final f in CodemagicApi.artifactListFields) {
      if (b[f] is List) {
        list = b[f];
        break;
      }
    }
    return CodemagicBuild(
      id: buildId,
      status: '${b[CodemagicApi.fieldStatus] ?? ''}'.trim().toLowerCase(),
      artifacts: [
        if (list is List)
          for (final a in list)
            if (a is Map && '${a[CodemagicApi.fieldArtifactUrl] ?? ''}'.trim().isNotEmpty)
              CodemagicArtifact(
                name: '${a[CodemagicApi.fieldArtifactName] ?? ''}'.trim(),
                url: '${a[CodemagicApi.fieldArtifactUrl]}'.trim(),
              ),
      ],
    );
  }

  /// The build id.
  final String id;

  /// Lower-case status text.
  final String status;

  /// The build's artifacts.
  final List<CodemagicArtifact> artifacts;

  /// True when the build ran to the end.
  bool get isSuccess => CodemagicApi.successStatuses.contains(status);

  /// True when the build ended without running to the end.
  bool get isFailure => CodemagicApi.failureStatuses.contains(status);

  /// True for any terminal status.
  bool get isTerminal => isSuccess || isFailure;
}

/// Thin client for the three Codemagic calls Gantry needs (trigger, status,
/// download) plus a best-effort cancel. Every endpoint: VERIFY against
/// current Codemagic docs (see [CodemagicApi]).
class CodemagicClient {
  /// Creates a client with the Codemagic API [_token].
  CodemagicClient({
    required http.Client httpClient,
    required this._token,
    String? baseUrl,
    this.timeout = const Duration(minutes: 2),
    this.downloadTimeout = const Duration(minutes: 10),
  }) : _http = httpClient,
       baseUrl = _trim(baseUrl ?? CodemagicApi.defaultBaseUrl);

  /// API base without trailing slash.
  final String baseUrl;

  /// Timeout of one API call.
  final Duration timeout;

  /// Timeout of one artifact download.
  final Duration downloadTimeout;

  final http.Client _http;
  final String _token;

  static String _trim(String raw) {
    var b = raw.trim();
    while (b.endsWith('/')) {
      b = b.substring(0, b.length - 1);
    }
    return b;
  }

  Map<String, String> get _headers => {
    CodemagicApi.authHeader: _token,
    'content-type': 'application/json',
    'accept': 'application/json',
  };

  Future<http.Response> _send(Future<http.Response> Function() call, String what, Duration limit) async {
    http.Response res;
    try {
      res = await call().timeout(limit);
    } on TimeoutException {
      throw CodemagicApiException(0, '$what: no answer within ${limit.inSeconds}s');
    } on SocketException catch (e) {
      throw CodemagicApiException(0, '$what: network error ${e.message}');
    } on http.ClientException catch (e) {
      throw CodemagicApiException(0, '$what: client error ${e.message}');
    }
    if (res.statusCode < 200 || res.statusCode >= 300) {
      final body = res.body.length > 600 ? '${res.body.substring(0, 600)}...' : res.body;
      throw CodemagicApiException(res.statusCode, '$what failed', body: body);
    }
    return res;
  }

  static Map<String, dynamic> _decode(http.Response res, String what) {
    try {
      final decoded = jsonDecode(res.body);
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
    } catch (_) {
      // Reported below.
    }
    throw CodemagicApiException(res.statusCode, '$what: response is not a JSON object');
  }

  /// Triggers [workflowId] of [appId] on [branch] with [variables] and returns
  /// the build id. VERIFY against current Codemagic docs: POST /builds.
  Future<String> triggerBuild({
    required String appId,
    required String workflowId,
    required String branch,
    Map<String, String> variables = const {},
  }) async {
    final body = CodemagicApi.triggerBody(
      appId: appId,
      workflowId: workflowId,
      branch: branch,
      variables: variables,
    );
    final res = await _send(
      () => _http.post(
        Uri.parse('$baseUrl${CodemagicApi.buildsPath}'),
        headers: _headers,
        body: jsonEncode(body),
      ),
      'trigger build',
      timeout,
    );
    final json = _decode(res, 'trigger build');
    for (final f in CodemagicApi.buildIdFields) {
      final v = json[f];
      if (v != null && '$v'.trim().isNotEmpty) return '$v'.trim();
    }
    throw CodemagicApiException(res.statusCode, 'trigger build: response carries no build id');
  }

  /// The status and artifacts of [buildId]. VERIFY against current Codemagic
  /// docs: GET /builds/{id}.
  Future<CodemagicBuild> getBuild(String buildId) async {
    final res = await _send(
      () => _http.get(Uri.parse('$baseUrl${CodemagicApi.buildsPath}/$buildId'), headers: _headers),
      'get build $buildId',
      timeout,
    );
    return CodemagicBuild.fromJson(buildId, _decode(res, 'get build $buildId'));
  }

  /// Best-effort cancel of [buildId]. VERIFY against current Codemagic docs:
  /// POST /builds/{id}/cancel.
  Future<void> cancelBuild(String buildId) async {
    await _send(
      () => _http.post(
        Uri.parse('$baseUrl${CodemagicApi.buildsPath}/$buildId${CodemagicApi.cancelSuffix}'),
        headers: _headers,
      ),
      'cancel build $buildId',
      timeout,
    );
  }

  /// Downloads [url] into [file]. The auth header is only sent to the API
  /// host. VERIFY against current Codemagic docs: artifact URLs and their auth.
  Future<void> download(String url, File file) async {
    final uri = Uri.parse(url);
    final apiHost = Uri.parse(baseUrl).host;
    final headers = uri.host == apiHost ? {CodemagicApi.authHeader: _token} : const <String, String>{};
    final res = await _send(
      () => _http.get(uri, headers: headers),
      'download ${uri.pathSegments.isEmpty ? url : uri.pathSegments.last}',
      downloadTimeout,
    );
    file.parent.createSync(recursive: true);
    file.writeAsBytesSync(res.bodyBytes, flush: true);
  }
}
