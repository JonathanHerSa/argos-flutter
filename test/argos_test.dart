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
    // The good ones are there only when sampled.
    final failed = [
      for (final span in spans.cast<Map<dynamic, dynamic>>())
        if (span['name'] != 'GET /facturas') span,
    ];
    expect(
      [for (final span in failed) span['name']],
      ['POST /falla', 'GET /caida'],
    );
    expect(failed.first['traceId'], hasLength(32));
    expect(
      (sent.first['records'] as List).first['traceId'],
      failed.first['traceId'],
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

  group('trace context', () {
    final pattern = RegExp(r'^00-([0-9a-f]{32})-([0-9a-f]{16})-(0[01])$');
    late Map<String, String?> seen;

    ArgosHttpClient app(Argos client, {Set<String> hosts = const {'a.test'}}) =>
        ArgosHttpClient(
          () => client,
          MockClient((request) async {
            seen[request.url.toString()] = request.headers['traceparent'];
            return http.Response('', request.url.path == '/falla' ? 503 : 200);
          }),
          hosts: hosts,
        );

    List<dynamic> spans() => [
      for (final body in sent)
        if (body.containsKey('resourceSpans'))
          ...body['resourceSpans'][0]['scopeSpans'][0]['spans'] as List,
    ];

    setUp(() => seen = {});

    test('joins header, span, log and error', () async {
      var time = DateTime.utc(2026);
      final client = argos(now: () => time);
      await app(client).get(Uri.parse('https://a.test/falla'));
      final [_, traceId!, spanId!, flags!] = pattern
          .firstMatch(seen.values.single!)!
          .groups([0, 1, 2, 3]);
      expect(
        flags,
        int.parse(traceId.substring(24), radix: 16) % 100 < 5 ? '01' : '00',
      );

      time = time.add(const Duration(seconds: 10));
      await client.captureError(StateError('x'), null);
      time = time.add(const Duration(seconds: 1));
      await client.captureError(StateError('y'), null);
      await client.flush();

      expect(sent[0]['traceId'], traceId);
      expect(sent[1], isNot(contains('traceId')));
      expect((spans().single as Map)['traceId'], traceId);
      expect((spans().single as Map)['spanId'], spanId);
      final record = sent.firstWhere(
        (body) => body.containsKey('records'),
      )['records'][0];
      expect(record['traceId'], traceId);
      expect(record['spanId'], spanId);
    });

    test('sends only the sampled ones of the good and fast', () async {
      final client = argos();
      final http = app(client);
      final sampled = <String>[];
      // Under the thirty traces kept between flushes.
      for (var index = 0; index < 200; index += 1) {
        final url = 'https://a.test/$index';
        await http.get(Uri.parse(url));
        final match = pattern.firstMatch(seen[url]!)!;
        if (match[3] == '01') sampled.add(match[1]!);
      }
      await client.flush();

      expect([for (final span in spans()) (span as Map)['traceId']], sampled);
    });

    test(
      'adds no header outside the hosts, without them or to Argos',
      () async {
        final client = argos();
        await app(client).get(Uri.parse('https://otro.test/x'));
        await app(client, hosts: {}).get(Uri.parse('https://a.test/x'));
        await app(
          client,
          hosts: {'argos.test'},
        ).post(Uri.parse('https://argos.test/api/v1/ingest/logs'));

        expect(seen.values, everyElement(isNull));
      },
    );

    test('keeps the header of the caller and joins its trace', () async {
      final client = argos();
      final given = '00-${'a' * 32}-${'b' * 16}-01';
      await app(
        client,
      ).get(Uri.parse('https://a.test/falla'), headers: {'Traceparent': given});
      await client.flush();

      expect(seen.values.single, given);
      final span = spans().single as Map;
      expect(span['traceId'], 'a' * 32);
      expect(span['parentSpanId'], 'b' * 16);
      expect(span['spanId'], isNot('b' * 16));
    });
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

  group('custom metrics', () {
    List<Map<String, dynamic>> points() => [
      for (final body in sent)
        ...(body['points'] as List<dynamic>).cast<Map<String, dynamic>>(),
    ];

    test('adds counts, keeps the last gauge and sends them once', () async {
      final client = argos()
        ..count('orders')
        ..count('orders', 4)
        ..gauge('queue.size', 9, {'queue': 'mail'})
        ..gauge('queue.size', 3, {'queue': 'mail'});
      await client.flush();
      await client.flush();

      expect(sent, hasLength(1));
      expect(
        [for (final p in points()) (p['name'], p['value'], p['kind'])],
        [('orders', 5, 'sum'), ('queue.size', 3, 'gauge')],
      );
      expect(points().first.containsKey('attributes'), isFalse);
      expect(points().last['attributes'], {'queue': 'mail'});
    });

    test('summarises timings as count, p50 and p95', () async {
      final client = argos();
      for (var ms = 1; ms <= 100; ms += 1) {
        client.timing('sync', ms);
      }
      await client.flush();

      expect(
        [for (final p in points()) (p['name'], p['value'], p['unit'])],
        [
          ('sync.count', 100, null),
          ('sync.p50', 50, 'ms'),
          ('sync.p95', 95, 'ms'),
        ],
      );
    });

    test('keeps only what Argos takes', () async {
      final client = argos()
        ..count('a', 1, {
          'y': true,
          'x': 'ana@example.com',
          'token': 'abc',
          'z': [1],
        })
        ..count('a', 1, {'token': 'abc', 'x': 'ana@example.com', 'y': true})
        ..count('1bad')
        ..count('con espacio')
        ..count('n' * 121)
        ..timing('n' * 115, 1)
        ..timing('t', -1)
        ..gauge('g', double.nan)
        ..gauge('g', double.infinity);
      await client.flush();

      expect(points(), hasLength(1));
      expect(points().single['value'], 2);
      expect(points().single['attributes'], {
        'token': '[hidden]',
        'x': '[EMAIL]',
        'y': true,
      });
    });

    test('bounds the series and splits large batches', () async {
      final wide = {
        for (var i = 0; i < 8; i += 1) 'k$i'.padRight(60, 'k'): 'á' * 120,
      };
      final client = argos();
      for (var i = 0; i < 150; i += 1) {
        client.timing('t$i', 1, wide);
      }
      await client.flush();

      expect(points(), hasLength(300));
      expect(sent.length, greaterThan(1));
      for (final body in sent) {
        expect(utf8.encode(jsonEncode(body)).length, lessThan(90000));
      }
    });

    test('does nothing when inert', () async {
      final client = argos(url: '')
        ..count('a')
        ..gauge('a', 1)
        ..timing('a', 1);
      await client.flush();
      expect(sent, isEmpty);
    });
  });
}
