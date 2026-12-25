/// Errors of a Flutter app, sent to Argos (`/api/v1/ingest/errors`).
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

  static Uri? _endpointOf(String raw) {
    final parsed = Uri.tryParse(raw);
    if (parsed == null || parsed.host.isEmpty) return null;
    final secure =
        parsed.scheme == 'https' ||
        (parsed.scheme == 'http' && _localHosts.contains(parsed.host));
    return secure ? parsed.replace(path: '/api/v1/ingest/errors') : null;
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

  /// [level] is `warning`, `error` or `critical`.
  Future<void> captureError(
    Object error,
    StackTrace? stack, {
    String level = 'error',
  }) async {
    final endpoint = _endpoint;
    if (endpoint == null || !isActive) return;
    final now = _now();
    if (!_maySend(now)) return;
    try {
      final message = error.toString().trim();
      final user = userId;
      final response = await _client
          .post(
            endpoint,
            headers: {
              'content-type': 'application/json',
              'x-ingest-token': _token,
            },
            body: jsonEncode({
              'occurredAt': now.toUtc().toIso8601String(),
              'level': level,
              'message': message.isEmpty
                  ? 'Unknown error'
                  : _clean(message, 2000),
              'exceptionClass': error.runtimeType.toString(),
              if (stack != null) 'stack': _clean(stack.toString(), 8000),
              'environment': environment,
              if (release.isNotEmpty) 'release': release,
              if (user != null && !user.contains('@')) 'userId': user,
              if (_breadcrumbs.isNotEmpty) 'breadcrumbs': [..._breadcrumbs],
              'platform': 'flutter',
            }),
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
