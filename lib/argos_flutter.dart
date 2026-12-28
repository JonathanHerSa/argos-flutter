/// Errors, logs, HTTP performance, traces and custom metrics of a Flutter app, sent to Argos (`/api/v1/ingest/*`).
library;

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:http/http.dart' as http;

const _localHosts = {'localhost', '127.0.0.1', '::1'};
const _maxPerMinute = 20;
const _failuresToRest = 5;
const _rest = Duration(seconds: 60);
const _maxBreadcrumbs = 30;
const _maxPendingLogs = 100;
const _maxRoutes = 100;
const _maxSamples = 200;
const _flushEvery = Duration(seconds: 60);
const _maxPendingTraces = 30;

/// The limits of `/ingest/metrics`: a batch outside them is refused as a whole.
final _metricName = RegExp(r'^[A-Za-z][\w.\-/]{0,119}$');
const _maxSeries = 100;
const _maxPoints = 500;
const _maxLabels = 8;
const _maxLabelKey = 60;
const _maxLabelValue = 120;
const _maxBatchBytes = 80000;
final _secretKey = RegExp(
  r'passw|contrase|token|secret|authorization|cookie|api[_-]?key|signature|firma|llave',
  caseSensitive: false,
);

enum _MetricType { count, gauge, timing }

/// A request this slow, or one that failed, leaves a trace; of the rest, [_sampled] ones do.
const _slowRequest = Duration(seconds: 1);

/// An error this soon after a failed request is taken to be part of its trace.
const _failureLinksFor = Duration(seconds: 10);

final _traceparent = RegExp(r'^00-([0-9a-f]{32})-([0-9a-f]{16})-[0-9a-f]{2}$');

/// 5 %, decided by the trace id alone.
bool _sampled(String traceId) =>
    int.parse(traceId.substring(24), radix: 16) % 100 < 5;

/// The ids of one request's span; [parentSpanId] only when the caller brought its own `traceparent`.
typedef _Context = ({String traceId, String spanId, String? parentSpanId});

/// A line of `debugPrint` worth keeping: it says something did not work.
final _failureLine = RegExp(
  r'error|exception|fail|fall[óo]|no se pudo|timeout',
  caseSensitive: false,
);
final _query = RegExp(r'(https?://[^\s?#]+)[?#]\S*');

/// What Argos takes in `/ingest/logs`.
const _logLevels = {'debug', 'info', 'warn', 'error', 'fatal'};

final _secrets = <(RegExp, String)>[
  (RegExp(r'eyJ[\w-]+\.[\w-]+\.[\w-]+'), '[JWT]'),
  (RegExp(r'Bearer\s+[\w.\-]+', caseSensitive: false), 'Bearer [TOKEN]'),
  (
    RegExp(
      r'(password|passwd|pwd|token|secret|api_?key|authorization)\s*[:=]\s*[^\s,;]+',
      caseSensitive: false,
    ),
    '[SECRET]',
  ),
  (RegExp(r'[\w.%+-]+@[\w.-]+\.[a-zA-Z]{2,}'), '[EMAIL]'),
  (RegExp(r'\b\d{13,19}\b'), '[CARD]'),
];

String _clean(String value, int max) {
  var result = value;
  for (final (pattern, label) in _secrets) {
    result = result.replaceAll(pattern, label);
  }
  return result.length > max ? result.substring(0, max) : result;
}

/// Inert unless there is a token and an HTTPS (or localhost) address. It never
/// throws: reporting must not disturb the app.
class Argos {
  Argos({
    String url = const String.fromEnvironment('ARGOS_URL'),
    String token = const String.fromEnvironment('ARGOS_INGEST_TOKEN'),
    this.environment = kReleaseMode ? 'production' : 'development',
    this.release = const String.fromEnvironment('ARGOS_RELEASE'),
    http.Client? client,
    DateTime Function()? now,
  }) : _token = token.trim(),
       _endpoint = _endpointOf(url.trim()),
       _client = client ?? http.Client(),
       _now = now ?? DateTime.now;

  final String environment;
  final String release;

  /// Internal id of the person signed in; never an e-mail.
  String? userId;

  final String _token;
  final Uri? _endpoint;
  final http.Client _client;
  final DateTime Function() _now;
  final _breadcrumbs = Queue<Map<String, Object>>();

  DateTime? _windowStart;
  var _sentInWindow = 0;
  var _failures = 0;
  DateTime? _restingUntil;

  bool get isActive => _endpoint != null && _token.isNotEmpty;

  final _logs = Queue<Map<String, Object>>();
  final _routes = <String, _Route>{};
  final _metrics = <String, _Series>{};
  final _traces = Queue<Map<String, Object>>();
  final _random = Random();
  DebugPrintCallback? _debugPrint;
  ({String traceId, DateTime at})? _lastFailure;
  Timer? _flushTimer;
  AppLifecycleListener? _lifecycle;

  static Uri? _endpointOf(String raw) {
    final parsed = Uri.tryParse(raw);
    if (parsed == null || parsed.host.isEmpty) return null;
    final secure =
        parsed.scheme == 'https' ||
        (parsed.scheme == 'http' && _localHosts.contains(parsed.host));
    return secure ? parsed.replace(path: '/api/v1/ingest/') : null;
  }

  /// Reports what the framework and the platform do not catch, keeping the
  /// handlers already installed.
  void install() {
    if (!isActive) return;
    final framework = FlutterError.onError;
    FlutterError.onError = (details) {
      framework?.call(details);
      unawaited(captureError(details.exception, details.stack));
    };
    final platform = PlatformDispatcher.instance.onError;
    PlatformDispatcher.instance.onError = (error, stack) {
      unawaited(captureError(error, stack, level: 'critical'));
      return platform?.call(error, stack) ?? false;
    };
  }

  /// What happened before an error: `navigation`, `request`, `action` or `log`.
  void addBreadcrumb(String type, String message, {int? status}) {
    _breadcrumbs.add({
      'type': type,
      'message': _clean(message.split('?').first, 200),
      'status': ?status,
      'at': _now().toUtc().toIso8601String(),
    });
    if (_breadcrumbs.length > _maxBreadcrumbs) _breadcrumbs.removeFirst();
  }

  /// Also keeps, as `warn` logs, the `debugPrint` lines that say something failed. What is printed does not change.
  void captureDebugPrint() {
    if (!isActive || _debugPrint != null) return;
    final original = _debugPrint = debugPrint;
    String? last;
    debugPrint = (message, {wrapWidth}) {
      original(message, wrapWidth: wrapWidth);
      // Framework dumps (indented, boxed or stack lines) belong to errors already reported.
      if (message == null || message == last) return;
      if (message.startsWith(RegExp(r'[\s═╡#]'))) return;
      if (!_failureLine.hasMatch(message)) return;
      last = message;
      log(message);
    };
  }

  /// A line for the Argos logs. [level] is `debug`, `info`, `warn`, `error` or `fatal`; the system keeps from
  /// `warn` up unless told otherwise. Sent in batches.
  void log(
    String message, {
    String level = 'warn',
    Map<String, Object?>? attributes,
    String? traceId,
    String? spanId,
  }) {
    if (!isActive || !_logLevels.contains(level)) return;
    final user = userId;
    _logs.add({
      'level': level,
      'message': _clean(
        message.replaceAllMapped(_query, (match) => match[1]!),
        2000,
      ),
      'traceId': ?traceId,
      'spanId': ?spanId,
      'at': _now().toUtc().toIso8601String(),
      'attributes': ?attributes == null
          ? null
          : {
              for (final entry in attributes.entries)
                entry.key: _clean('${entry.value}', 500),
            },
      if (user != null && !user.contains('@')) 'userId': user,
    });
    if (_logs.length > _maxPendingLogs) _logs.removeFirst();
    _scheduleFlush();
  }

  /// Adds [value] to a counter. Sent with the next batch; [attributes] are labels with few possible values.
  void count(String name, [num value = 1, Map<String, Object?>? attributes]) =>
      _metric(_MetricType.count, name, value, attributes);

  /// A reading; the last one before the batch leaves wins.
  void gauge(String name, num value, [Map<String, Object?>? attributes]) =>
      _metric(_MetricType.gauge, name, value, attributes);

  /// A duration, sent as `<name>.count`, `<name>.p50` and `<name>.p95` of this phone since the last batch.
  void timing(
    String name,
    num milliseconds, [
    Map<String, Object?>? attributes,
  ]) {
    if (milliseconds >= 0) {
      _metric(_MetricType.timing, name, milliseconds, attributes);
    }
  }

  void _metric(
    _MetricType type,
    String name,
    num value,
    Map<String, Object?>? attributes,
  ) {
    try {
      if (!isActive || !value.isFinite) return;
      final full = type == _MetricType.timing ? '$name.count' : name;
      if (!_metricName.hasMatch(full)) return;
      final labels = _labelsOf(attributes);
      final key = jsonEncode([type.name, name, labels]);
      var series = _metrics[key];
      if (series == null) {
        if (_metrics.length >= _maxSeries) return;
        series = _metrics[key] = _Series(type, name, labels);
      }
      series.add(value, _random);
      _scheduleFlush();
    } catch (_) {
      // Reporting never disturbs the app.
    }
  }

  /// The same labels always in the same order, so they name the same series.
  static Map<String, Object> _labelsOf(Map<String, Object?>? attributes) {
    final labels = <String, Object>{};
    if (attributes == null) return labels;
    for (final key in attributes.keys.toList()..sort()) {
      if (labels.length >= _maxLabels) break;
      final value = attributes[key];
      if (value is! String && value is! bool && value is! num) continue;
      if (value is num && !value.isFinite) continue;
      labels[key.length > _maxLabelKey
          ? key.substring(0, _maxLabelKey)
          : key] = _secretKey.hasMatch(key)
          ? '[hidden]'
          : value is String
          ? _clean(value, _maxLabelValue)
          : value!;
    }
    return labels;
  }

  /// One request the app made: its duration for the performance of the route, a breadcrumb, and a log when it
  /// failed. Never the query, headers or bodies.
  void recordRequest(
    String method,
    Uri url,
    Duration duration, {
    int? status,
  }) => _record(method, url, duration, status, _newContext());

  void _record(
    String method,
    Uri url,
    Duration duration,
    int? status,
    _Context context,
  ) {
    if (!isActive || url.host == _endpoint?.host) return;
    final verb = method.toUpperCase();
    final route = _routeOf(url.path);
    final failed = status == null || status >= 500;
    addBreadcrumb('request', '$verb $route', status: status);
    if (failed || duration >= _slowRequest || _sampled(context.traceId)) {
      _trace(context, verb, route, url.host, duration, status);
    }
    if (failed) {
      _lastFailure = (traceId: context.traceId, at: _now());
      log(
        status == null
            ? '$verb $route: sin respuesta'
            : '$verb $route: $status',
        attributes: {'ms': duration.inMilliseconds, 'host': url.host},
        traceId: context.traceId,
        spanId: context.spanId,
      );
    }
    final now = _now().toUtc();
    final hour = DateTime.utc(now.year, now.month, now.day, now.hour);
    final key = '${hour.toIso8601String()} $verb $route';
    var bucket = _routes[key];
    if (bucket == null) {
      if (_routes.length >= _maxRoutes) return;
      bucket = _routes[key] = _Route(verb, route, hour);
    }
    bucket.add(duration.inMilliseconds, failed: failed);
    _scheduleFlush();
  }

  String _hex(int length) => [
    for (var i = 0; i < length; i += 1) _random.nextInt(16).toRadixString(16),
  ].join();

  _Context _newContext() =>
      (traceId: _hex(32), spanId: _hex(16), parentSpanId: null);

  /// Adds the W3C `traceparent`, so the server's spans hang from the one this phone sends. One set by the caller
  /// stays: its trace is joined, as a child of its span.
  _Context _propagate(Map<String, String> headers) {
    final context = _newContext();
    final given = headers['traceparent'];
    if (given == null) {
      final flags = _sampled(context.traceId) ? '01' : '00';
      headers['traceparent'] = '00-${context.traceId}-${context.spanId}-$flags';
      return context;
    }
    final match = _traceparent.firstMatch(given);
    if (match == null) return context;
    return (traceId: match[1]!, spanId: context.spanId, parentSpanId: match[2]);
  }

  /// The request as an OpenTelemetry trace of one step.
  void _trace(
    _Context context,
    String method,
    String route,
    String host,
    Duration duration,
    int? status,
  ) {
    final end = _now().toUtc().microsecondsSinceEpoch;
    Map<String, Object> text(String key, String value) => {
      'key': key,
      'value': {'stringValue': value},
    };
    _traces.add({
      'traceId': context.traceId,
      'spanId': context.spanId,
      'parentSpanId': ?context.parentSpanId,
      'name': '$method $route',
      'kind': 3,
      'startTimeUnixNano': '${end - duration.inMicroseconds}000',
      'endTimeUnixNano': '${end}000',
      'status': {'code': status == null || status >= 500 ? 2 : 1},
      'attributes': [
        text('http.request.method', method),
        text('url.path', route),
        text('server.address', host),
        if (status != null) text('http.response.status_code', '$status'),
      ],
    });
    if (_traces.length > _maxPendingTraces) _traces.removeFirst();
  }

  static String _routeOf(String path) {
    final segments = path
        .split('/')
        .map(
          (part) => part.length > 40 || part.contains('@') ? ':token' : part,
        );
    final route = _clean(segments.join('/'), 200);
    return route.isEmpty ? '/' : route;
  }

  void _scheduleFlush() {
    _flushTimer ??= Timer(_flushEvery, () => unawaited(flush()));
    if (_lifecycle != null) return;
    try {
      // What is pending leaves before the system suspends the app.
      _lifecycle = AppLifecycleListener(onPause: () => unawaited(flush()));
    } catch (_) {
      // No Flutter binding (yet): the timer still sends.
    }
  }

  /// Sends the pending logs, request timings, traces and metrics. What Argos cannot take now is dropped.
  Future<void> flush() async {
    _flushTimer?.cancel();
    _flushTimer = null;
    final logs = [..._logs];
    _logs.clear();
    final routes = [..._routes.values];
    _routes.clear();
    final spans = [..._traces];
    _traces.clear();
    final series = [..._metrics.values];
    _metrics.clear();
    if (spans.isNotEmpty) {
      await _post('otlp/v1/traces', {
        'resourceSpans': [
          {
            'scopeSpans': [
              {'spans': spans},
            ],
          },
        ],
      }, _now());
    }
    if (logs.isNotEmpty) {
      await _post('logs', {
        'records': logs,
        'environment': environment,
        if (release.isNotEmpty) 'release': release,
      }, _now());
    }
    if (routes.isNotEmpty) {
      // `add`: every phone reports its own requests and Argos sums them.
      await _post('performance', {
        'mode': 'add',
        'items': [for (final route in routes) route.toJson()],
      }, _now());
    }
    for (final points in _batchesOf(series)) {
      await _post('metrics', {'points': points}, _now());
    }
  }

  /// Points of the metrics, in batches Argos accepts.
  List<List<Map<String, Object>>> _batchesOf(List<_Series> series) {
    final at = _now().toUtc().toIso8601String();
    final batches = <List<Map<String, Object>>>[];
    var bytes = 0;
    for (final point in series.expand((one) => one.points(at))) {
      final size = utf8.encode(jsonEncode(point)).length + 1;
      if (batches.isEmpty ||
          batches.last.length >= _maxPoints ||
          bytes + size > _maxBatchBytes) {
        batches.add([]);
        bytes = 0;
      }
      batches.last.add(point);
      bytes += size;
    }
    return batches;
  }

  /// [level] is `warning`, `error` or `critical`.
  Future<void> captureError(
    Object error,
    StackTrace? stack, {
    String level = 'error',
  }) async {
    if (!isActive) return;
    final now = _now();
    if (!_maySend(now)) return;
    final message = error.toString().trim();
    final user = userId;
    final failure = _lastFailure;
    await _post('errors', {
      'occurredAt': now.toUtc().toIso8601String(),
      'level': level,
      'message': message.isEmpty ? 'Unknown error' : _clean(message, 2000),
      'exceptionClass': error.runtimeType.toString(),
      if (stack != null) 'stack': _clean(stack.toString(), 8000),
      'environment': environment,
      if (release.isNotEmpty) 'release': release,
      if (user != null && !user.contains('@')) 'userId': user,
      if (_breadcrumbs.isNotEmpty) 'breadcrumbs': [..._breadcrumbs],
      'platform': 'flutter',
      if (failure != null && now.difference(failure.at) <= _failureLinksFor)
        'traceId': failure.traceId,
    }, now);
  }

  Future<void> _post(
    String path,
    Map<String, Object?> body,
    DateTime now,
  ) async {
    final endpoint = _endpoint;
    final resting = _restingUntil;
    if (endpoint == null || (resting != null && now.isBefore(resting))) return;
    try {
      final response = await _client
          .post(
            endpoint.resolve(path),
            headers: {
              'content-type': 'application/json',
              'x-ingest-token': _token,
            },
            body: jsonEncode(body),
          )
          .timeout(const Duration(seconds: 2));
      if (response.statusCode == 401 ||
          response.statusCode == 429 ||
          response.statusCode >= 500) {
        _failed(now);
      } else {
        _failures = 0;
      }
    } catch (_) {
      _failed(now);
    }
  }

  bool _maySend(DateTime now) {
    final resting = _restingUntil;
    if (resting != null && now.isBefore(resting)) return false;
    final start = _windowStart;
    if (start == null || now.difference(start) >= const Duration(minutes: 1)) {
      _windowStart = now;
      _sentInWindow = 0;
    }
    if (_sentInWindow >= _maxPerMinute) return false;
    _sentInWindow += 1;
    return true;
  }

  void _failed(DateTime now) {
    _failures += 1;
    if (_failures >= _failuresToRest) {
      _restingUntil = now.add(_rest);
      _failures = 0;
    }
  }
}

/// Records the named screens visited. Only route names: never their arguments.
class ArgosNavigatorObserver extends NavigatorObserver {
  ArgosNavigatorObserver(this.argos);

  final Argos argos;

  void _record(Route<dynamic>? route) {
    final name = route?.settings.name;
    if (name != null) argos.addBreadcrumb('navigation', name);
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      _record(route);

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      _record(previousRoute);

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) =>
      _record(newRoute);
}

class _Series {
  _Series(this.type, this.name, this.labels);

  final _MetricType type;
  final String name;
  final Map<String, Object> labels;
  final _samples = <num>[];
  num _value = 0;
  var _count = 0;

  void add(num value, Random random) {
    switch (type) {
      case _MetricType.count:
        _value += value;
      case _MetricType.gauge:
        _value = value;
      case _MetricType.timing:
        _count += 1;
        if (_samples.length < _maxSamples) {
          _samples.add(value);
        } else {
          // Reservoir: every call of the window has the same chance of being in the sample.
          final at = random.nextInt(_count);
          if (at < _maxSamples) _samples[at] = value;
        }
    }
  }

  Iterable<Map<String, Object>> points(String at) {
    Map<String, Object> point(
      String name,
      num value,
      String kind, [
      String? unit,
    ]) => {
      'name': name,
      'value': value,
      'kind': kind,
      'unit': ?unit,
      'at': at,
      if (labels.isNotEmpty) 'attributes': labels,
    };
    if (type != _MetricType.timing) {
      // A sum can overflow, and JSON has no infinity.
      if (!_value.isFinite) return const [];
      return [point(name, _value, type == _MetricType.count ? 'sum' : 'gauge')];
    }
    final sorted = [..._samples]..sort();
    num percentile(int percent) =>
        sorted[((sorted.length * percent / 100).ceil() - 1).clamp(
          0,
          sorted.length - 1,
        )];
    return [
      point('$name.count', _count, 'sum'),
      point('$name.p50', percentile(50), 'gauge', 'ms'),
      point('$name.p95', percentile(95), 'gauge', 'ms'),
    ];
  }
}

class _Route {
  _Route(this.method, this.route, this.hour);

  final String method;
  final String route;
  final DateTime hour;
  final _samples = <int>[];
  var _count = 0;
  var _errors = 0;
  var _max = 0;

  void add(int ms, {required bool failed}) {
    _count += 1;
    if (failed) _errors += 1;
    if (ms > _max) _max = ms;
    if (_samples.length < _maxSamples) _samples.add(ms);
  }

  Map<String, Object> toJson() {
    final sorted = [..._samples]..sort();
    int at(int percent) =>
        sorted[((sorted.length * percent / 100).ceil() - 1).clamp(
          0,
          sorted.length - 1,
        )];
    return {
      'method': method,
      'route': route,
      'hourBucket': hour.toIso8601String(),
      'count': _count,
      'errorCount': _errors,
      'p50Ms': at(50),
      'p95Ms': at(95),
      'p99Ms': at(99),
      'maxMs': _max,
      'sampleCount': _samples.length,
    };
  }
}

/// Runs [body] so that every `http.Client()` and top-level `http.get/post` inside it is measured by the [Argos]
/// that [argos] returns at the moment of each request; with none yet, nothing is recorded. Wrap the whole `main`.
/// [hosts] limits what is measured to those hosts and their subdomains; only those get a `traceparent` header,
/// so with none listed no request does.
R runWithArgos<R>(
  Argos? Function() argos,
  R Function() body, {
  Set<String> hosts = const {},
}) => http.runWithClient(
  body,
  // The factory runs outside this zone, so `Client()` here is the platform's own.
  () => ArgosHttpClient(argos, http.Client(), hosts: hosts),
);

/// Measures what goes through it. See [runWithArgos].
class ArgosHttpClient extends http.BaseClient {
  ArgosHttpClient(this.argos, this._inner, {this.hosts = const {}});

  final Argos? Function() argos;
  final Set<String> hosts;
  final http.Client _inner;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final host = request.url.host;
    final measured =
        hosts.isEmpty ||
        hosts.any((known) => host == known || host.endsWith('.$known'));
    final reporter = measured && hosts.isNotEmpty ? argos() : null;
    // Never on what goes to Argos itself.
    final context =
        reporter != null &&
            reporter.isActive &&
            host != reporter._endpoint?.host
        ? reporter._propagate(request.headers)
        : null;
    final watch = Stopwatch()..start();
    int? status;
    try {
      final response = await _inner.send(request);
      status = response.statusCode;
      return response;
    } finally {
      final target = measured ? argos() : null;
      target?._record(
        request.method,
        request.url,
        watch.elapsed,
        status,
        context ?? target._newContext(),
      );
    }
  }

  @override
  void close() => _inner.close();
}
