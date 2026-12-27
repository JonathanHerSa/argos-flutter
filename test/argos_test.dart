import 'dart:async';
import 'dart:convert';

import 'package:argos_flutter/argos_flutter.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  late List<Map<String, dynamic>> sent;
  var status = 202;

  Argos argos({String url = 'https://argos.test', DateTime Function()? now}) =>
      Argos(
        url: url,
        token: 't',
        release: '1.2.0+3',
        now: now,
        client: MockClient((request) async {
          sent.add(jsonDecode(request.body) as Map<String, dynamic>);
          return http.Response('', status);
        }),
      );

  setUp(() {
    sent = [];
    status = 202;
  });

  test('does nothing over plain http or without address', () async {
    for (final url in ['', 'http://argos.test']) {
      final client = argos(url: url);
      expect(client.isActive, isFalse);
      await client.captureError(StateError('x'), StackTrace.current);
    }
    expect(sent, isEmpty);
  });

  test('sends the error with what happened before, without secrets', () async {
    final client = argos()
      ..userId = '42'
      ..addBreadcrumb('navigation', '/facturas/7?token=abc')
      ..addBreadcrumb('request', 'POST /api/pagos', status: 500);

    await client.captureError(
      StateError('falló para ana@example.com'),
      StackTrace.current,
    );

    final body = sent.single;
    expect(body['platform'], 'flutter');
    expect(body['exceptionClass'], 'StateError');
    expect(body['release'], '1.2.0+3');
    expect(body['userId'], '42');
    expect(jsonEncode(body), isNot(contains('ana@')));
    final crumbs = body['breadcrumbs'] as List<dynamic>;
    expect(crumbs, hasLength(2));
    expect((crumbs.first as Map)['message'], '/facturas/7');
    expect((crumbs.last as Map)['status'], 500);
  });

  test('keeps the last thirty breadcrumbs', () async {
    final client = argos();
    for (var index = 0; index < 40; index += 1) {
      client.addBreadcrumb('action', 'paso $index');
    }
    await client.captureError(StateError('x'), null);

    final crumbs = sent.single['breadcrumbs'] as List<dynamic>;
    expect(crumbs, hasLength(30));
    expect((crumbs.first as Map)['message'], 'paso 10');
  });

  test('sends at most twenty a minute and rests after five failures', () async {
    var time = DateTime.utc(2026);
    final busy = argos(now: () => time);
    for (var index = 0; index < 25; index += 1) {
      await busy.captureError(StateError('x'), null);
    }
    expect(sent, hasLength(20));

    sent = [];
    status = 500;
    final failing = argos(now: () => time);
    for (var index = 0; index < 8; index += 1) {
      await failing.captureError(StateError('x'), null);
    }
    expect(sent, hasLength(5));
    time = time.add(const Duration(minutes: 2));
    await failing.captureError(StateError('x'), null);
    expect(sent, hasLength(6));
  });

  test(
    'install reports framework errors and keeps the previous handler',
    () async {
      final previous = FlutterError.onError;
      var seen = 0;
      FlutterError.onError = (_) => seen += 1;
      addTearDown(() => FlutterError.onError = previous);

      argos().install();
      FlutterError.onError!(FlutterErrorDetails(exception: StateError('ui')));
      await Future<void>.delayed(Duration.zero);

      expect(seen, 1);
      expect(sent.single['message'], contains('ui'));
    },
  );

  testWidgets('the navigator observer records the screens visited', (
    tester,
  ) async {
    final client = argos();
    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: Navigator(
          key: navigator,
          observers: [ArgosNavigatorObserver(client)],
          onGenerateRoute: (settings) => PageRouteBuilder<void>(
            settings: settings,
            pageBuilder: (_, _, _) => const SizedBox(),
          ),
        ),
      ),
    );
    unawaited(navigator.currentState!.pushNamed('/facturas'));
    await tester.pumpAndSettle();
    navigator.currentState!.pop();
    await tester.pumpAndSettle();
    await tester.runAsync(() => client.captureError(StateError('x'), null));

    final crumbs = sent.single['breadcrumbs'] as List<dynamic>;
    expect(
      [for (final crumb in crumbs) (crumb as Map)['message']],
      ['/', '/facturas', '/'],
    );
  });

  test('sends logs and request timings in batches, to be summed', () async {
    final paths = <String>[];
    final client = Argos(
      url: 'https://argos.test',
      token: 't',
      now: () => DateTime.utc(2026, 1, 1, 10, 30),
      client: MockClient((request) async {
        paths.add(request.url.path);
        sent.add(jsonDecode(request.body) as Map<String, dynamic>);
        return http.Response('', 202);
      }),
    );
    final app = ArgosHttpClient(
      () => client,
      MockClient((request) async {
        if (request.url.path.endsWith('/caida')) {
          throw http.ClientException('sin red');
        }
        return http.Response('', request.url.path == '/falla' ? 503 : 200);
      }),
      hosts: {'coorsa.test'},
    );

    await app.get(Uri.parse('https://api.coorsa.test/facturas?correo=a@b.co'));
    await app.get(Uri.parse('https://api.coorsa.test/facturas'));
    await app.post(Uri.parse('https://coorsa.test/falla'));
    await expectLater(
      app.get(Uri.parse('https://coorsa.test/caida')),
      throwsA(isA<http.ClientException>()),
    );
    await app.get(Uri.parse('https://terceros.test/x'));
    client.log('cuidado con ana@example.com', attributes: {'id': 7});
    client.log('nada', level: 'no-existe');
    await client.flush();
    await client.flush();

    expect(paths, [
      '/api/v1/ingest/otlp/v1/traces',
      '/api/v1/ingest/logs',
      '/api/v1/ingest/performance',
    ]);
    final traces = sent.removeAt(0);
    final spans =
        traces['resourceSpans'][0]['scopeSpans'][0]['spans'] as List<dynamic>;
    expect(
      [for (final span in spans) (span as Map)['name']],
      ['POST /falla', 'GET /caida'],
    );
    expect((spans.first as Map)['traceId'], hasLength(32));
    expect(
      (sent.first['records'] as List).first['traceId'],
      (spans.first as Map)['traceId'],
    );
    final records = sent.first['records'] as List<dynamic>;
    expect(
      [for (final record in records) (record as Map)['message']],
      ['POST /falla: 503', 'GET /caida: sin respuesta', 'cuidado con [EMAIL]'],
    );
    expect(sent.last['mode'], 'add');
    final items = sent.last['items'] as List<dynamic>;
    expect(
      [for (final item in items) (item as Map)['route']],
      ['/facturas', '/falla', '/caida'],
    );
    expect((items.first as Map)['count'], 2);
    expect((items.first as Map)['hourBucket'], '2026-01-01T10:00:00.000Z');
    expect((items[1] as Map)['errorCount'], 1);
    expect(jsonEncode(sent), isNot(contains('correo')));
  });

  test('keeps the printed lines that say something failed', () async {
    final previous = debugPrint;
    var printed = 0;
    debugPrint = (message, {wrapWidth}) => printed += 1;
    addTearDown(() => debugPrint = previous);

    final client = argos()..captureDebugPrint();
    debugPrint('todo bien');
    debugPrint('No se pudo cargar https://api.test/x?token=abc');
    debugPrint('#0 error en la pila');
    await client.flush();

    expect(printed, 3);
    final records = sent.single['records'] as List<dynamic>;
    expect(
      (records.single as Map)['message'],
      'No se pudo cargar https://api.test/x',
    );
  });

  test('runWithArgos measures the top-level functions too', () async {
    final client = argos();
    await runWithArgos(() => client, () async {
      expect(http.Client(), isA<ArgosHttpClient>());
    });
  });
}
