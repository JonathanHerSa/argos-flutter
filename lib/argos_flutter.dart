/// Errors, logs and HTTP performance of a Flutter app, sent to Argos (`/api/v1/ingest/*`).
library;

import 'dart:async';
import 'dart:collection';
import 'dart:convert';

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

  /// A line for the Argos logs. [level] is `debug`, `info`, `warn`, `error` or `fatal`; the system keeps from
  /// `warn` up unless told otherwise. Sent in batches.
  void log(
    String message, {
    String level = 'warn',
    Map<String, Object?>? attributes,
  }) {
    if (!isActive || !_logLevels.contains(level)) return;
    final user = userId;
    _logs.add({
      'level': level,
      'message': _clean(message, 2000),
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

  /// One request the app made: its duration for the performance of the route, a breadcrumb, and a log when it
  /// failed. Never the query, headers or bodies.
  void recordRequest(String method, Uri url, Duration duration, {int? status}) {
    if (!isActive || url.host == _endpoint?.host) return;
    final verb = method.toUpperCase();
    final route = _routeOf(url.path);
    final failed = status == null || status >= 500;
    addBreadcrumb('request', '$verb $route', status: status);
    if (failed) {
      log(
        status == null
            ? '$verb $route: sin respuesta'
            : '$verb $route: $status',
        attributes: {'ms': duration.inMilliseconds, 'host': url.host},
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

  /// Sends the pending logs and request timings. What Argos cannot take now is dropped.
  Future<void> flush() async {
    _flushTimer?.cancel();
    _flushTimer = null;
    final logs = [..._logs];
    _logs.clear();
    final routes = [..._routes.values];
    _routes.clear();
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
/// [hosts] limits what is measured to those hosts and their subdomains.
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
    final watch = Stopwatch()..start();
    int? status;
    try {
      final response = await _inner.send(request);
      status = response.statusCode;
      return response;
    } finally {
      final host = request.url.host;
      if (hosts.isEmpty ||
          hosts.any((known) => host == known || host.endsWith('.$known'))) {
        argos()?.recordRequest(
          request.method,
          request.url,
          watch.elapsed,
          status: status,
        );
      }
    }
  }

  @override
  void close() => _inner.close();
}
