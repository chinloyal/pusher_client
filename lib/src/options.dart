import 'package:meta/meta.dart';

import 'auth.dart';

/// Configuration of a `PusherClient`.
class PusherOptions {
  /// Creates the options for a client.
  const PusherOptions({
    this.auth,
    this.authorizer,
    this.cluster,
    this.host,
    this.path,
    this.wsPort = 80,
    this.wssPort = 443,
    this.encrypted = true,
    this.activityTimeout = 120000,
    this.pongTimeout = 30000,
    this.maxReconnectionAttempts = 6,
    this.maxReconnectGapInSeconds = 30,
    this.reconnectOnResume = false,
  });

  /// Sets the authorization options used to authenticate private,
  /// private-encrypted and presence channels through an HTTP endpoint.
  ///
  /// Ignored when [authorizer] is set.
  final PusherAuth? auth;

  /// A custom authorizer. Takes precedence over [auth].
  final PusherAuthorizer? authorizer;

  /// A "cluster" represents the physical location of the servers that handle
  /// requests from your Channels app.
  ///
  /// For example, the Channels cluster `mt1` is in Northern Virginia in the
  /// United States. Ignored when [host] is set.
  final String? cluster;

  /// The host to which connections will be made, for self-hosted servers.
  ///
  /// Must be a bare hostname: no scheme, port or path. When set it wins over
  /// [cluster].
  final String? host;

  /// A path prefix inserted between the port and `/app/<key>`, for servers
  /// behind a reverse proxy: `/ws` connects to `wss://host:443/ws/app/<key>`.
  ///
  /// `null`, `''` and `'/'` mean no prefix. A missing leading `/` is added and
  /// trailing `/` removed (`ws/` becomes `/ws`). Only URL path characters are
  /// allowed (no `?`, `#`, `%`, spaces, `//` or `.`/`..` segments); otherwise
  /// the `PusherClient` constructor throws an [ArgumentError].
  final String? path;

  /// The port to which non TLS connections will be made.
  final int wsPort;

  /// The port to which TLS connections will be made.
  final int wssPort;

  /// Whether the connection to Pusher should use TLS.
  final bool encrypted;

  /// The number of milliseconds of inactivity at which a "ping" will be
  /// triggered to check the connection.
  final int activityTimeout;

  /// The number of milliseconds after a "ping" is sent that the client will
  /// wait to receive a "pong" response from the server before considering the
  /// connection broken and triggering a transition to the disconnected state.
  final int pongTimeout;

  /// Number of reconnect attempts when the websocket connection failed.
  final int maxReconnectionAttempts;

  /// The delay between two reconnection attempts extends exponentially
  /// (1, 2, 4, .. seconds). This sets the maximum gap between two attempts.
  final int maxReconnectGapInSeconds;

  /// Whether the client restores its connection promptly when the app returns
  /// to the foreground after being paused. Defaults to `false`.
  ///
  /// When the app goes to the background the OS may suspend it and silently
  /// kill the socket. With this option on, on return from the background (and
  /// only if the app last asked for a connection, not `disconnect()`):
  /// a `DISCONNECTED` client connects; a `CONNECTED` client that was in the
  /// background for at least 5 seconds disconnects and reconnects; other
  /// states are left alone.
  ///
  /// Events sent while the OS has the app suspended are NOT delivered later.
  /// This option only restores the connection promptly. Refetch any state you
  /// may have missed when `pusher:subscription_succeeded` fires again, and use
  /// push notifications for delivery to a locked or suspended device.
  ///
  /// Dart only: this value is not sent to the native side.
  final bool reconnectOnResume;

  /// The `options` map sent with the platform `init` call.
  @internal
  Map<String, Object?> toMap() => <String, Object?>{
        'cluster': cluster,
        'host': host,
        'path': normalizeWebsocketPath(path),
        'wsPort': wsPort,
        'wssPort': wssPort,
        'useTLS': encrypted,
        'activityTimeout': activityTimeout,
        'pongTimeout': pongTimeout,
        'maxReconnectionAttempts': maxReconnectionAttempts,
        'maxReconnectGapInSeconds': maxReconnectGapInSeconds,
        'hasAuthorizer': auth != null || authorizer != null,
      };
}

final RegExp _pathChars = RegExp(r"^[A-Za-z0-9\-._~!$&'()*+,;=:@/]+$");

/// Normalises [PusherOptions.path]: `null`, `''` and `'/'` give `null`;
/// otherwise a leading `/` is added and trailing `/` removed.
///
/// Throws an [ArgumentError] for characters that are not valid in a URL path
/// segment, empty segments (`//`) and `.` or `..` segments.
String? normalizeWebsocketPath(String? path) {
  if (path == null || path.isEmpty || path == '/') return null;
  if (!_pathChars.hasMatch(path)) {
    throw ArgumentError.value(
      path,
      'options.path',
      'Must only contain URL path characters (no "?", "#", "%", spaces or '
          'scheme)',
    );
  }
  var result = path.startsWith('/') ? path : '/$path';
  while (result.endsWith('/')) {
    result = result.substring(0, result.length - 1);
  }
  for (final segment in result.substring(1).split('/')) {
    if (segment.isEmpty || segment == '.' || segment == '..') {
      throw ArgumentError.value(
        path,
        'options.path',
        'Must not contain empty, "." or ".." segments',
      );
    }
  }
  return result;
}
