@TestOn('mac-os || linux')
library;

import 'dart:convert';
import 'dart:io';

import 'package:ohlhof_software_gantry/src/server/api_router.dart';
import 'package:ohlhof_software_gantry/src/server/auth.dart';
import 'package:ohlhof_software_gantry/src/server/run_queue.dart';
import 'package:ohlhof_software_gantry/src/server/server_start.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

const String _marker = '<!-- gantry-ui-index -->';
const String _appJs = "console.log('app')";
const String _secret = 'TOP-SECRET-OUTSIDE-UI';

void main() {
  late Directory tmp;
  late String home;
  late String uiPath;
  late String secretPath;
  final token = 't' * 48;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('gantry_serve_ui_');
    home = '${tmp.path}/home';
    Directory('$home/runs').createSync(recursive: true);
    uiPath = '${tmp.path}/ui';
    Directory('$uiPath/assets').createSync(recursive: true);
    File('$uiPath/index.html').writeAsStringSync('<!doctype html><html>$_marker</html>');
    File('$uiPath/assets/app.js').writeAsStringSync(_appJs);
    secretPath = '${tmp.path}/secret.txt';
    File(secretPath).writeAsStringSync(_secret);
  });

  tearDown(() {
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  GantryApi build({String? ui}) =>
      GantryApi(queue: RunQueue(home: home), auth: ServerAuth(token), configRoot: tmp.path, uiDir: ui);

  Future<Response> send(GantryApi api, String method, String path, {bool bearer = false}) async =>
      await api.handler(
        Request(
          method,
          Uri.parse('http://localhost$path'),
          headers: {if (bearer) 'authorization': 'Bearer $token'},
        ),
      );

  test('a static file is served with its content type', () async {
    final res = await send(build(ui: uiPath), 'GET', '/assets/app.js');
    expect(res.statusCode, 200);
    expect(await res.readAsString(), _appJs);
    expect(res.headers['content-type'], contains('javascript'));
  });

  test('an unknown client route and / return index.html', () async {
    final api = build(ui: uiPath);
    final route = await send(api, 'GET', '/some/client/route');
    expect(route.statusCode, 200);
    expect(await route.readAsString(), contains(_marker));
    expect(route.headers['content-type'], contains('text/html'));
    final root = await send(api, 'GET', '/');
    expect(root.statusCode, 200);
    expect(await root.readAsString(), contains(_marker));
  });

  test('GET /runs is not shadowed: 401 without auth, JSON with bearer', () async {
    final api = build(ui: uiPath);
    final denied = await send(api, 'GET', '/runs');
    expect(denied.statusCode, 401);
    expect(await denied.readAsString(), isNot(contains(_marker)));
    final ok = await send(api, 'GET', '/runs', bearer: true);
    expect(ok.statusCode, 200);
    final body = jsonDecode(await ok.readAsString());
    expect(body, isA<Map>());
    expect((body as Map)['runs'], isA<List>());
  });

  test('GET /runs/unknown keeps its 404', () async {
    final res = await send(build(ui: uiPath), 'GET', '/runs/unknown', bearer: true);
    expect(res.statusCode, 404);
    expect(await res.readAsString(), isNot(contains(_marker)));
  });

  test('traversal attempts are refused with 404 and never leak files', () async {
    final api = build(ui: uiPath);
    for (final path in ['/assets/..%2f..%2fsecret.txt', '/..%2fsecret.txt', '/assets/..%5c..%5csecret.txt']) {
      final res = await send(api, 'GET', path);
      final body = await res.readAsString();
      expect(res.statusCode, 404, reason: path);
      expect(body, isNot(contains(_secret)), reason: path);
      expect(body, isNot(contains(_marker)), reason: path);
    }
    for (final path in ['/assets/%2e%2e/%2e%2e/secret.txt', '/%2e%2e/secret.txt']) {
      final res = await send(api, 'GET', path);
      expect(await res.readAsString(), isNot(contains(_secret)), reason: path);
    }
  });

  test('a symlink inside the UI dir pointing outside is refused', () async {
    Link('$uiPath/leak.txt').createSync(secretPath);
    final res = await send(build(ui: uiPath), 'GET', '/leak.txt');
    final body = await res.readAsString();
    expect(res.statusCode, 404);
    expect(body, isNot(contains(_secret)));
    expect(body, isNot(contains(_marker)));
  });

  test('POST on an unknown path is not answered with index.html', () async {
    final res = await send(build(ui: uiPath), 'POST', '/no/such/route', bearer: true);
    expect(res.statusCode, isNot(200));
    expect(await res.readAsString(), isNot(contains(_marker)));
  });

  test('without uiDir nothing is served from disk', () async {
    final api = build();
    for (final path in ['/', '/assets/app.js']) {
      final res = await send(api, 'GET', path);
      final body = await res.readAsString();
      expect(res.statusCode, isNot(200), reason: path);
      expect(body, isNot(contains(_marker)), reason: path);
      expect(body, isNot(contains(_appJs)), reason: path);
    }
  });

  test('uiDirFromEnvironment trims and treats blank as unset', () {
    expect(uiDirFromEnvironment({}), isNull);
    expect(uiDirFromEnvironment({'GANTRY_UI_DIR': '  '}), isNull);
    expect(uiDirFromEnvironment({'GANTRY_UI_DIR': ' /x '}), '/x');
  });
}
