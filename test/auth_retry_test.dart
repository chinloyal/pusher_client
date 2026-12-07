import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pusher_client/pusher_client.dart';
import 'package:pusher_client/src/auth.dart';
import 'package:pusher_client/src/auth_retry.dart';
import 'package:pusher_client/src/pusher_client.dart' as impl;

import 'helpers/fake_platform.dart';
import 'helpers/fixed_random.dart';

PusherAuthorizationException _exc(int? status, {String channel = 'c'}) =>
    PusherAuthorizationException('x', status: status, channelName: channel);

/// The outcome of one `authorize` call made by the platform.
class _Outcome {
  Map<String, Object?>? value;
  PlatformException? error;
  bool get done => value != null || error != null;
  int? get status => (error?.details as Map?)?['status'] as int?;
}

class _Rig {
  _Rig(this.async, this.fake) {
    AuthorizationRetrier.now = async.getClock(DateTime(2026)).now;
    AuthorizationRetrier.random = const FixedRandom(0);
  }

  final FakeAsync async;
  final FakePlatform fake;
  late final impl.PusherClient client;
  final requests = <http.Request>[];
  final requestTimes = <Duration>[];

  void create(PusherOptions options) {
    client = impl.PusherClient('k', options, autoConnect: false);
    async.flushMicrotasks();
  }

  String get id =>
      fake.calls.firstWhere((c) => c.method == 'init').args[0] as String;

  _Outcome authorize(String channel) {
    final outcome = _Outcome();
    fake.handler!(id, channel, '1.1').then<void>(
      (v) => outcome.value = v,
      onError: (Object e) => outcome.error = e as PlatformException,
    );
    async.flushMicrotasks();
    return outcome;
  }

  void secs(num s) {
    async.elapse(Duration(milliseconds: (s * 1000).round()));
  }

  /// Serves [steps] one request at a time (the last repeats). An int is an
  /// HTTP status (200 gives a valid body), an [Exception] is thrown and a
  /// function is called with the request.
  void script(List<Object> steps) {
    var i = 0;
    HttpAuthorizer.httpClientFactory = () => MockClient((request) async {
          requests.add(request);
          requestTimes.add(async.elapsed);
          final step = steps[i < steps.length - 1 ? i++ : i];
          if (step is Exception) throw step;
          if (step is Future<http.Response> Function(http.Request)) {
            return step(request);
          }
          final status = step as int;
          return http.Response(
            status == 200 ? '{"auth":"k:sig"}' : 'body $status',
            status,
          );
        });
  }
}

void main() {
  late FakePlatform fake;

  setUp(() async {
    fake = await installFakePlatform();
  });

  tearDown(() async {
    await impl.PusherClient.resetForTesting();
    HttpAuthorizer.httpClientFactory = http.Client.new;
  });

  void rigTest(
    String name,
    void Function(_Rig r, FakeAsync async) body,
  ) {
    test(name, () {
      fakeAsync((async) {
        final rig = _Rig(async, fake);
        body(rig, async);
      });
    });
  }

  const http1 = PusherAuth('https://auth.example/auth');

  group('classification', () {
    AuthFailureKind viaHttp(Object e) =>
        classifyAuthFailure(e, fromHttpAuthorizer: true);
    AuthFailureKind custom(Object e) =>
        classifyAuthFailure(e, fromHttpAuthorizer: false);

    test('statuses', () {
      for (final s in [408, 429, 500, 502, 503, 504]) {
        expect(viaHttp(_exc(s)), AuthFailureKind.transient, reason: '$s');
        expect(custom(_exc(s)), AuthFailureKind.transient, reason: '$s');
      }
      for (final s in [401, 419]) {
        expect(viaHttp(_exc(s)), AuthFailureKind.refreshable, reason: '$s');
        expect(custom(_exc(s)), AuthFailureKind.refreshable, reason: '$s');
      }
      for (final s in [200, 400, 403, 404, 405, 422, 501, 505, 511]) {
        expect(viaHttp(_exc(s)), AuthFailureKind.finalFailure, reason: '$s');
        expect(custom(_exc(s)), AuthFailureKind.finalFailure, reason: '$s');
      }
    });

    test('no response is transient only for the HTTP authorizer', () {
      expect(viaHttp(_exc(null)), AuthFailureKind.transient);
      expect(custom(_exc(null)), AuthFailureKind.finalFailure);
    });

    test('network exceptions are transient, everything else is final', () {
      for (final e in <Object>[
        const SocketException('x'),
        http.ClientException('x'),
        TimeoutException('x'),
        const HandshakeException('x'),
      ]) {
        expect(viaHttp(e), AuthFailureKind.transient, reason: '$e');
        expect(custom(e), AuthFailureKind.transient, reason: '$e');
      }
      for (final e in <Object>[
        PlatformException(code: 'AUTH_ERROR'),
        const FormatException('x'),
        StateError('x'),
        const PusherException('x'),
      ]) {
        expect(viaHttp(e), AuthFailureKind.finalFailure, reason: '$e');
        expect(custom(e), AuthFailureKind.finalFailure, reason: '$e');
      }
    });
  });

  group('delay and budget arithmetic', () {
    test('retry delays are 1 s, 2 s, 4 s plus 0-20%', () {
      expect(authRetryDelay(0, 0), const Duration(seconds: 1));
      expect(authRetryDelay(1, 0), const Duration(seconds: 2));
      expect(authRetryDelay(2, 0), const Duration(seconds: 4));
      expect(authRetryDelay(0, 0.5), const Duration(milliseconds: 1100));
      expect(authRetryDelay(1, 0.999).inMilliseconds, lessThanOrEqualTo(2400));
      expect(authRetryDelay(1, 0.999).inMilliseconds, greaterThan(2390));
    });

    test('a retry needs delay + 1 s of budget', () {
      const delay = Duration(seconds: 2);
      expect(authRetryFitsBudget(const Duration(seconds: 3), delay), isTrue);
      expect(
        authRetryFitsBudget(const Duration(milliseconds: 2999), delay),
        isFalse,
      );
      expect(authRetryFitsBudget(Duration.zero, delay), isFalse);
    });

    test('request timeout is min(10 s, remaining)', () {
      expect(authAttemptTimeout(authBudget), const Duration(seconds: 10));
      expect(
        authAttemptTimeout(const Duration(seconds: 4)),
        const Duration(seconds: 4),
      );
      expect(authBudget, const Duration(seconds: 25));
    });
  });

  group('transient retries', () {
    rigTest('503, 503, 200: waits 1.1 s then 2.2 s with a fixed random',
        (r, async) {
      AuthorizationRetrier.random = const FixedRandom(0.5);
      r.create(const PusherOptions(auth: http1));
      r.script([503, 503, 200]);
      final o = r.authorize('private-a');
      r.secs(1.099);
      expect(r.requests, hasLength(1));
      r.secs(0.001);
      expect(r.requests, hasLength(2));
      r.secs(2.199);
      expect(r.requests, hasLength(2));
      expect(o.done, isFalse);
      r.secs(0.001);
      expect(r.requests, hasLength(3));
      expect(o.value, isNotNull);
      expect(o.value!['auth'], 'k:sig');
      expect(r.requestTimes, [
        Duration.zero,
        const Duration(milliseconds: 1100),
        const Duration(milliseconds: 3300),
      ]);
    });

    rigTest('gives up after 2 retries with the last error and status',
        (r, async) {
      r.create(const PusherOptions(auth: http1));
      r.script([503]);
      final o = r.authorize('private-a');
      r.secs(10);
      expect(r.requests, hasLength(3));
      expect(o.error!.code, 'AUTH_ERROR');
      expect(o.status, 503);
      expect(o.error!.message, contains('503'));
    });

    rigTest('network errors are retried', (r, async) {
      r.create(const PusherOptions(auth: http1));
      r.script([http.ClientException('offline'), 200]);
      final o = r.authorize('private-a');
      r.secs(1);
      expect(o.value, isNotNull);
      expect(r.requests, hasLength(2));
    });

    rigTest('authRetries 0 tries once', (r, async) {
      r.create(const PusherOptions(auth: http1, authRetries: 0));
      r.script([503, 200]);
      final o = r.authorize('private-a');
      expect(o.status, 503);
      r.secs(10);
      expect(r.requests, hasLength(1));
    });

    rigTest('authRetries 1 retries once', (r, async) {
      r.create(const PusherOptions(auth: http1, authRetries: 1));
      r.script([503]);
      final o = r.authorize('private-a');
      r.secs(10);
      expect(r.requests, hasLength(2));
      expect(o.status, 503);
    });

    rigTest('a retry that does not fit the 25 s budget is skipped', (r, async) {
      // Custom authorizer: 12 s and 10 s per attempt, no per-request timeout.
      var calls = 0;
      r.create(PusherOptions(authorizer: (c, s) async {
        calls++;
        await Future<void>.delayed(Duration(seconds: calls == 1 ? 12 : 10));
        throw _exc(503, channel: c);
      }));
      final o = r.authorize('private-a');
      r.secs(12);
      expect(calls, 1);
      r.secs(1);
      expect(calls, 2);
      // 23 s used: 2 s left, a 2 s delay needs 3 s.
      r.secs(10);
      expect(o.status, 503);
      r.secs(30);
      expect(calls, 2);
    });

    rigTest('every HTTP request is limited to min(10 s, remaining budget)',
        (r, async) {
      r.create(const PusherOptions(auth: http1));
      r.script([(_) => Completer<http.Response>().future]);
      final o = r.authorize('private-a');
      r.secs(9.999);
      expect(r.requests, hasLength(1));
      r.secs(0.001); // timeout at 10 s, retry at 11 s
      r.secs(1);
      expect(r.requests, hasLength(2));
      r.secs(10); // times out at 21 s, 4 s left: retry after 2 s
      r.secs(2);
      expect(r.requests, hasLength(3));
      expect(o.done, isFalse);
      // The last request only gets the 2 s that remain (23 s + 2 s = 25 s).
      r.secs(1.999);
      expect(o.done, isFalse);
      r.secs(0.001);
      expect(o.error!.code, 'AUTH_ERROR');
      expect(o.status, isNull);
      expect(o.error!.message, contains('TimeoutException'));
      expect(async.elapsed, const Duration(seconds: 25));
    });
  });

  group('refreshAuth', () {
    // Serves 401 until a "fresh" token is sent.
    void tokenServer(_Rig r) {
      r.script([
        (req) async => req.headers['Authorization'] == 'Bearer fresh'
            ? http.Response('{"auth":"k:sig"}', 200)
            : http.Response('expired', 401),
      ]);
    }

    PusherOptions withRefresh(
      Future<bool> Function(PusherAuthorizationException e) refresh, {
      List<PusherAuthorizationException>? seen,
    }) =>
        PusherOptions(
          auth: const PusherAuth(
            'https://auth.example/auth',
            headers: {'Authorization': 'Bearer old'},
          ),
          refreshAuth: (e) {
            seen?.add(e);
            return refresh(e);
          },
        );

    rigTest('401, refresh true with updateAuth, then success', (r, async) {
      tokenServer(r);
      var calls = 0;
      final seen = <PusherAuthorizationException>[];
      r.create(withRefresh((e) async {
        calls++;
        r.client.updateAuth(const PusherAuth(
          'https://auth.example/auth',
          headers: {'Authorization': 'Bearer fresh'},
        ));
        return true;
      }, seen: seen));
      final o = r.authorize('private-a');
      expect(o.value, isNotNull);
      expect(calls, 1);
      expect(r.requests.map((q) => q.headers['Authorization']),
          ['Bearer old', 'Bearer fresh']);
      expect(seen.single.status, 401);
      expect(seen.single.channelName, 'private-a');
    });

    rigTest('refresh true but 401 again is a final failure', (r, async) {
      r.create(withRefresh((e) async => true));
      r.script([401]);
      var o = r.authorize('private-a');
      expect(o.status, 401);
      expect(o.error!.code, 'AUTH_ERROR');
      expect(r.requests, hasLength(2));
      r.secs(10);
      expect(r.requests, hasLength(2));
      o = r.authorize('private-b');
      expect(r.requests, hasLength(4), reason: 'a new call may refresh again');
      expect(o.status, 401);
    });

    rigTest('419 is refreshed too', (r, async) {
      r.create(withRefresh((e) async => true));
      r.script([419, 200]);
      final o = r.authorize('private-a');
      expect(o.value, isNotNull);
      expect(r.requests, hasLength(2));
    });

    rigTest('refresh false fails with the 401', (r, async) {
      r.create(withRefresh((e) async => false));
      r.script([401, 200]);
      final o = r.authorize('private-a');
      expect(o.status, 401);
      expect(r.requests, hasLength(1));
    });

    rigTest('refresh that throws fails with the 401', (r, async) {
      r.create(withRefresh((e) async => throw StateError('no network')));
      r.script([401, 200]);
      final o = r.authorize('private-a');
      expect(o.status, 401);
      expect(o.error!.message, isNot(contains('no network')));
      expect(r.requests, hasLength(1));
    });

    rigTest('refresh that never answers fails when the budget is used up',
        (r, async) {
      r.create(withRefresh((e) => Completer<bool>().future));
      r.script([401]);
      final o = r.authorize('private-a');
      r.secs(24.999);
      expect(o.done, isFalse);
      r.secs(0.001);
      expect(o.status, 401);
      expect(r.requests, hasLength(1));
    });

    rigTest('the retry after a refresh may use transient retries', (r, async) {
      r.create(withRefresh((e) async => true));
      r.script([401, 503, 200]);
      final o = r.authorize('private-a');
      r.secs(1);
      expect(o.value, isNotNull);
      expect(r.requests, hasLength(3));
    });

    rigTest('401 without refreshAuth is final and not retried', (r, async) {
      r.create(const PusherOptions(auth: http1));
      r.script([401, 200]);
      final o = r.authorize('private-a');
      expect(o.status, 401);
      r.secs(10);
      expect(r.requests, hasLength(1));
    });

    rigTest('403 and 404 are not retried and do not refresh', (r, async) {
      var calls = 0;
      r.create(withRefresh((e) async {
        calls++;
        return true;
      }));
      for (final status in [403, 404]) {
        r.requests.clear();
        r.script([status, 200]);
        final o = r.authorize('private-a');
        r.secs(10);
        expect(o.status, status);
        expect(r.requests, hasLength(1), reason: '$status');
      }
      expect(calls, 0);
    });

    rigTest('single flight: three 401s at once call refreshAuth once',
        (r, async) {
      var token = 'old';
      var calls = 0;
      r.script([
        (req) async => req.headers['Authorization'] == 'Bearer $token'
            ? http.Response('{"auth":"k:sig"}', 200)
            : http.Response('expired', 401),
      ]);
      r.create(PusherOptions(
        auth: const PusherAuth(
          'https://auth.example/auth',
          headers: {'Authorization': 'Bearer stale'},
        ),
        refreshAuth: (e) async {
          calls++;
          await Future<void>.delayed(const Duration(milliseconds: 200));
          r.client.updateAuth(PusherAuth(
            'https://auth.example/auth',
            headers: {'Authorization': 'Bearer $token'},
          ));
          return true;
        },
      ));
      final outcomes = [
        for (final c in ['private-a', 'private-b', 'private-c']) r.authorize(c),
      ];
      expect(r.requests, hasLength(3));
      r.secs(0.2);
      expect(calls, 1);
      expect(outcomes.every((o) => o.value != null), isTrue);
      expect(r.requests, hasLength(6));

      // The token expires again later: a new failure gets a new call.
      token = 'newer';
      final late = r.authorize('private-d');
      r.secs(0.2);
      expect(calls, 2);
      expect(late.value, isNotNull);
    });

    rigTest('updateAuth inside refreshAuth is used by the retry', (r, async) {
      tokenServer(r);
      r.create(withRefresh((e) async {
        r.client.updateAuth(const PusherAuth(
          'https://other.example/auth',
          headers: {'Authorization': 'Bearer fresh'},
        ));
        return true;
      }));
      final o = r.authorize('private-a');
      expect(o.value, isNotNull);
      expect(r.requests.last.url.host, 'other.example');
    });
  });

  group('custom authorizer', () {
    rigTest('PusherAuthorizationException 503 is retried', (r, async) {
      var calls = 0;
      r.create(PusherOptions(authorizer: (c, s) async {
        if (++calls < 3) throw _exc(503, channel: c);
        return const PusherAuthorizationData(auth: 'a:b');
      }));
      final o = r.authorize('private-a');
      r.secs(3);
      expect(calls, 3);
      expect(o.value!['auth'], 'a:b');
    });

    rigTest('PusherAuthorizationException 401 calls refreshAuth', (r, async) {
      var calls = 0;
      var fresh = false;
      r.create(PusherOptions(
        authorizer: (c, s) async {
          calls++;
          if (!fresh) throw _exc(401, channel: c);
          return const PusherAuthorizationData(auth: 'a:b');
        },
        refreshAuth: (e) async => fresh = true,
      ));
      final o = r.authorize('private-a');
      expect(calls, 2);
      expect(o.value, isNotNull);
    });

    rigTest('a SocketException is retried', (r, async) {
      var calls = 0;
      r.create(PusherOptions(authorizer: (c, s) async {
        if (++calls < 2) throw const SocketException('down');
        return const PusherAuthorizationData(auth: 'a:b');
      }));
      final o = r.authorize('private-a');
      r.secs(1);
      expect(calls, 2);
      expect(o.value, isNotNull);
    });

    rigTest('a SocketException three times fails with its text', (r, async) {
      var calls = 0;
      r.create(PusherOptions(authorizer: (c, s) async {
        calls++;
        throw const SocketException('down');
      }));
      final o = r.authorize('private-a');
      r.secs(10);
      expect(calls, 3);
      expect(o.error!.code, 'AUTH_ERROR');
      expect(o.error!.message, contains('down'));
      expect(o.status, isNull);
    });

    final finals = <String, Object>{
      'StateError': StateError('boom'),
      'no status': _exc(null),
      '403': _exc(403),
      'PlatformException': PlatformException(code: 'AUTH_ERROR', message: 'm'),
    };
    for (final entry in finals.entries) {
      rigTest('${entry.key} is not retried', (r, async) {
        var calls = 0;
        r.create(PusherOptions(authorizer: (c, s) async {
          calls++;
          throw entry.value;
        }));
        final o = r.authorize('private-a');
        r.secs(10);
        expect(calls, 1);
        expect(o.error!.code, 'AUTH_ERROR');
      });
    }
  });

  group('staleness', () {
    rigTest('dispose during the wait stops quietly with no more requests',
        (r, async) {
      r.create(const PusherOptions(auth: http1));
      r.script([503, 200]);
      final o = r.authorize('private-a');
      r.secs(0.5);
      r.client.dispose();
      async.flushMicrotasks();
      r.secs(10);
      expect(r.requests, hasLength(1));
      expect(o.error!.code, 'AUTH_ERROR');
    });

    rigTest('unsubscribe during the wait stops with no more requests',
        (r, async) {
      r.create(const PusherOptions(auth: http1));
      r.client.subscribe('private-a');
      async.flushMicrotasks();
      r.script([503, 200]);
      final o = r.authorize('private-a');
      r.secs(0.5);
      r.client.unsubscribe('private-a');
      async.flushMicrotasks();
      r.secs(10);
      expect(r.requests, hasLength(1));
      expect(o.error, isNotNull);
    });

    rigTest('dispose during refreshAuth stops before the retry', (r, async) {
      final gate = Completer<bool>();
      r.create(PusherOptions(
        auth: http1,
        refreshAuth: (e) => gate.future,
      ));
      r.script([401, 200]);
      final o = r.authorize('private-a');
      r.client.dispose();
      async.flushMicrotasks();
      gate.complete(true);
      async.flushMicrotasks();
      expect(r.requests, hasLength(1));
      expect(o.error, isNotNull);
    });
  });

  group('logging and defaults', () {
    test('retry logs never contain tokens', () async {
      final logs = <String>[];
      final secret = PusherAuthorizationException(
        'Authorization request failed with status 401: Bearer secret-token',
        status: 401,
        channelName: 'private-a',
      );
      var calls = 0;
      AuthorizationRetrier.random = const FixedRandom(0);
      final retrier = AuthorizationRetrier(
        retries: 2,
        refreshAuth: (e) async => true,
        singleFlight: AuthRefreshSingleFlight(),
        fromHttpAuthorizer: true,
        isStale: () => false,
        log: logs.add,
      );
      await retrier.run((timeout) async {
        calls++;
        if (calls == 1) throw _exc(503);
        if (calls == 2) throw secret;
        return const PusherAuthorizationData(auth: 'a:b');
      });
      expect(logs, hasLength(2));
      expect(logs[0], contains('retrying in 1.0s'));
      expect(logs[1], contains('refreshing credentials'));
      expect(logs.join(), isNot(contains('secret-token')));
    });

    rigTest('no retry or refresh options: success and failure as before',
        (r, async) {
      r.create(const PusherOptions(auth: http1));
      r.script([200]);
      final ok = r.authorize('private-a');
      expect(ok.value, {
        'auth': 'k:sig',
        'channel_data': null,
        'shared_secret': null,
      });
      r.script([403]);
      final denied = r.authorize('private-a');
      expect(denied.error!.code, 'AUTH_ERROR');
      expect(denied.status, 403);
      expect(denied.error!.message, contains('403'));
      expect(denied.error!.message, contains('body 403'));
      expect(r.requests, hasLength(2));
    });

    test('the new options are Dart only', () {
      const defaults = PusherOptions();
      expect(defaults.authRetries, 2);
      expect(defaults.refreshAuth, isNull);
      final map = PusherOptions(
        authRetries: 5,
        refreshAuth: (e) async => true,
      ).toMap();
      expect(map.keys, isNot(contains('authRetries')));
      expect(map.keys, isNot(contains('refreshAuth')));
      expect(jsonEncode(map), isNotEmpty);
    });
  });
}
