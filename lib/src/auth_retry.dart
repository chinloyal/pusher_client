import 'dart:async';
import 'dart:math';

import 'package:http/http.dart' as http;

import 'auth.dart';
import 'network_errors.dart';

/// How a failed authorization is handled.
enum AuthFailureKind {
  /// Retry after a back-off delay (no response, 408, 429, 500, 502, 503, 504).
  transient,

  /// Call `refreshAuth` once, then retry (401, 419).
  refreshable,

  /// Fail now.
  finalFailure,
}

/// HTTP statuses that are retried with a back-off delay.
const Set<int> transientAuthStatuses = <int>{408, 429, 500, 502, 503, 504};

/// HTTP statuses that trigger `refreshAuth`.
const Set<int> refreshableAuthStatuses = <int>{401, 419};

/// The whole authorization (all attempts) must answer within this limit; the
/// platforms wait 30 s for the answer.
const Duration authBudget = Duration(seconds: 25);

/// Upper bound of one HTTP authorization request.
const Duration authRequestTimeout = Duration(seconds: 10);

/// Classifies [error] thrown by an authorizer.
///
/// [fromHttpAuthorizer] is `true` for the built-in HTTP authorizer, which
/// reports "no response" as a [PusherAuthorizationException] without a status.
/// For a custom authorizer such an exception is final; only a transient status
/// or one of the network exceptions counts as transient.
AuthFailureKind classifyAuthFailure(
  Object error, {
  required bool fromHttpAuthorizer,
}) {
  if (error is PusherAuthorizationException) {
    final status = error.status;
    if (status == null) {
      return fromHttpAuthorizer
          ? AuthFailureKind.transient
          : AuthFailureKind.finalFailure;
    }
    if (transientAuthStatuses.contains(status)) {
      return AuthFailureKind.transient;
    }
    if (refreshableAuthStatuses.contains(status)) {
      return AuthFailureKind.refreshable;
    }
    return AuthFailureKind.finalFailure;
  }
  if (isIoNetworkError(error) ||
      error is http.ClientException ||
      error is TimeoutException) {
    return AuthFailureKind.transient;
  }
  return AuthFailureKind.finalFailure;
}

/// The wait before transient retry number [retryIndex] (0-based): 1 s, 2 s,
/// 4 s... plus 0-20% of it, scaled by [random01] in `[0, 1)`.
Duration authRetryDelay(int retryIndex, double random01) {
  final baseMs = 1000 * (1 << (retryIndex < 0 ? 0 : min(retryIndex, 5)));
  return Duration(milliseconds: (baseMs * (1 + 0.2 * random01)).round());
}

/// Whether waiting [delay] and trying again fits in the [remaining] budget:
/// at least one second must be left after the delay.
bool authRetryFitsBudget(Duration remaining, Duration delay) =>
    remaining >= delay + const Duration(seconds: 1);

/// The timeout of one HTTP request: [authRequestTimeout] or the [remaining]
/// budget, whichever is smaller.
Duration authAttemptTimeout(Duration remaining) =>
    remaining < authRequestTimeout ? remaining : authRequestTimeout;

/// Runs one `refreshAuth` call at a time per client; callers that arrive while
/// it runs share its result.
class AuthRefreshSingleFlight {
  Future<bool>? _inflight;

  /// Calls [refresh] unless a call is in flight. Resolves to `false` when
  /// [refresh] returns `false`, throws, or does not finish within [timeout].
  Future<bool> call(
    Future<bool> Function(PusherAuthorizationException error) refresh,
    PusherAuthorizationException error,
    Duration timeout,
  ) {
    var future = _inflight;
    if (future == null) {
      future = _run(refresh, error, timeout);
      _inflight = future;
      final started = future;
      // Registered first, so the slot is free before any waiter continues.
      unawaited(started.whenComplete(() {
        if (identical(_inflight, started)) _inflight = null;
      }));
    }
    return future.timeout(timeout, onTimeout: () => false);
  }

  Future<bool> _run(
    Future<bool> Function(PusherAuthorizationException error) refresh,
    PusherAuthorizationException error,
    Duration timeout,
  ) async {
    try {
      return await refresh(error).timeout(timeout);
    } catch (_) {
      return false;
    }
  }
}

/// One authorization with automatic retries and credential refresh.
class AuthorizationRetrier {
  /// Creates the retrier for one `authorize` call.
  AuthorizationRetrier({
    required this.retries,
    required this.refreshAuth,
    required this.singleFlight,
    required this.fromHttpAuthorizer,
    required this.isStale,
    required this.log,
  });

  /// The clock for the budget. Only for tests.
  static DateTime Function() now = DateTime.now;

  /// The random source for the delay jitter. Only for tests.
  static Random random = Random();

  /// Extra attempts for transient failures.
  final int retries;

  /// `PusherOptions.refreshAuth`.
  final Future<bool> Function(PusherAuthorizationException error)? refreshAuth;

  /// Shared by every authorization of one client.
  final AuthRefreshSingleFlight singleFlight;

  /// Whether the attempts use the built-in HTTP authorizer.
  final bool fromHttpAuthorizer;

  /// Whether the client was disposed or the channel unsubscribed.
  final bool Function() isStale;

  /// Logs a message (never headers, tokens or signatures).
  final void Function(String message) log;

  /// Calls [attempt] (given the timeout of one request) until it succeeds or
  /// the failure is final. Rethrows the last error.
  Future<PusherAuthorizationData> run(
    Future<PusherAuthorizationData> Function(Duration timeout) attempt,
  ) async {
    final start = now();
    Duration remaining() => authBudget - now().difference(start);
    var transientRetries = 0;
    var refreshed = false;
    while (true) {
      try {
        return await attempt(authAttemptTimeout(remaining()));
      } catch (error) {
        final left = remaining();
        final kind = classifyAuthFailure(
          error,
          fromHttpAuthorizer: fromHttpAuthorizer,
        );
        if (kind == AuthFailureKind.transient && transientRetries < retries) {
          final delay = authRetryDelay(transientRetries, random.nextDouble());
          if (!authRetryFitsBudget(left, delay)) rethrow;
          log('Authorization failed (${_describe(error)}), retrying in '
              '${delay.inMilliseconds / 1000}s');
          await Future<void>.delayed(delay);
          if (isStale()) throw authError('Authorization cancelled');
          transientRetries++;
          continue;
        }
        final refresh = refreshAuth;
        if (kind == AuthFailureKind.refreshable &&
            refresh != null &&
            !refreshed &&
            error is PusherAuthorizationException &&
            left > Duration.zero) {
          refreshed = true;
          log('Authorization failed (${_describe(error)}), refreshing '
              'credentials');
          final ok = await singleFlight.call(refresh, error, left);
          if (isStale()) throw authError('Authorization cancelled');
          if (!ok || remaining() <= Duration.zero) rethrow;
          continue;
        }
        rethrow;
      }
    }
  }

  static String _describe(Object error) =>
      error is PusherAuthorizationException && error.status != null
          ? 'status ${error.status}'
          : error.runtimeType.toString();
}
