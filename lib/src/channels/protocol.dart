import 'dart:convert';
import 'dart:math';

/// Pure helpers of the Pusher protocol (version 7) used by the pure Dart
/// implementation. No I/O, no timers.

/// The package version sent as `version=` (kept equal to pubspec.yaml; a test
/// checks it).
const String pusherClientVersion = '3.2.0';

/// Pusher protocol version.
const int pusherProtocolVersion = 7;

/// Connection settings parsed from the §4.1 `options` map.
class ConnectionSettings {
  /// Creates the settings.
  const ConnectionSettings({
    this.host,
    this.cluster,
    this.path,
    this.wsPort = 80,
    this.wssPort = 443,
    this.useTls = true,
    this.activityTimeoutMs = 120000,
    this.pongTimeoutMs = 30000,
    this.maxReconnectionAttempts = 6,
    this.maxReconnectGapInSeconds = 30,
  });

  /// Parses the `options` map; missing or mistyped values use the defaults.
  factory ConnectionSettings.fromMap(Map<String, Object?> options) {
    int intOf(String key, int fallback) {
      final value = options[key];
      return value is num ? value.toInt() : fallback;
    }

    String? stringOf(String key) {
      final value = options[key];
      return value is String && value.isNotEmpty ? value : null;
    }

    return ConnectionSettings(
      host: stringOf('host'),
      cluster: stringOf('cluster'),
      path: stringOf('path'),
      wsPort: intOf('wsPort', 80),
      wssPort: intOf('wssPort', 443),
      useTls: options['useTLS'] != false,
      activityTimeoutMs: intOf('activityTimeout', 120000),
      pongTimeoutMs: intOf('pongTimeout', 30000),
      maxReconnectionAttempts: intOf('maxReconnectionAttempts', 6),
      maxReconnectGapInSeconds: intOf('maxReconnectGapInSeconds', 30),
    );
  }

  /// Explicit host (wins over [cluster]).
  final String? host;

  /// Pusher cluster.
  final String? cluster;

  /// Normalised path prefix such as `/ws`, inserted before `app/<key>`.
  final String? path;

  /// Port used without TLS.
  final int wsPort;

  /// Port used with TLS.
  final int wssPort;

  /// Whether to use `wss`.
  final bool useTls;

  /// Client side idle limit in milliseconds.
  final int activityTimeoutMs;

  /// How long to wait for a pong after a ping, in milliseconds.
  final int pongTimeoutMs;

  /// Consecutive failures after which the connection gives up.
  final int maxReconnectionAttempts;

  /// Cap of the reconnect back-off, in seconds.
  final int maxReconnectGapInSeconds;
}

/// Builds the WebSocket URL: host rule of §4.1 (explicit host, else
/// `ws-<cluster>.pusher.com`, else `ws.pusherapp.com`).
Uri buildSocketUri(String appKey, ConnectionSettings settings) {
  final String host;
  if (settings.host != null) {
    host = settings.host!;
  } else if (settings.cluster != null) {
    host = 'ws-${settings.cluster}.pusher.com';
  } else {
    host = 'ws.pusherapp.com';
  }
  return Uri(
    scheme: settings.useTls ? 'wss' : 'ws',
    host: host,
    port: settings.useTls ? settings.wssPort : settings.wsPort,
    pathSegments: <String>[
      if (settings.path != null)
        ...settings.path!.split('/').where((s) => s.isNotEmpty),
      'app',
      appKey,
    ],
    queryParameters: <String, String>{
      'protocol': '$pusherProtocolVersion',
      'client': 'pusher_client-dart',
      'version': pusherClientVersion,
      'flash': 'false',
    },
  );
}

/// What to do after the socket closed with [code].
enum CloseAction {
  /// 4000-4099: do not reconnect.
  fatal,

  /// 4200-4299: reconnect immediately (first retry only).
  immediate,

  /// Anything else: reconnect with the normal back-off.
  backoff,
}

/// Maps a WebSocket close code to a [CloseAction] (Pusher protocol).
CloseAction closeAction(int? code) {
  if (code == null) return CloseAction.backoff;
  if (code >= 4000 && code <= 4099) return CloseAction.fatal;
  if (code >= 4200 && code <= 4299) return CloseAction.immediate;
  return CloseAction.backoff;
}

final Random _defaultRandom = Random();

/// The delay before retry number [failures] (1-based, consecutive): 1, 2,
/// 4... seconds capped at [maxGapSeconds], then plus 0-30% random jitter (so a
/// delay at a 30 s cap is 30-39 s). With [immediate] and the first retry the
/// delay is a random 0-1 s instead of zero. [random] is injectable for tests.
Duration reconnectDelay(
  int failures,
  int maxGapSeconds, {
  bool immediate = false,
  Random? random,
}) {
  final rng = random ?? _defaultRandom;
  if (immediate && failures <= 1) {
    return Duration(milliseconds: (rng.nextDouble() * 1000).round());
  }
  final cap = maxGapSeconds < 0 ? 0 : maxGapSeconds;
  final int seconds;
  if (failures > 30) {
    seconds = cap;
  } else {
    final doubled = 1 << (failures < 1 ? 0 : failures - 1);
    seconds = doubled < cap ? doubled : cap;
  }
  return Duration(
    milliseconds: (seconds * 1000 * (1 + 0.3 * rng.nextDouble())).round(),
  );
}

/// The idle limit in milliseconds: the smaller of the client's
/// [activityTimeoutMs] and the server's `activity_timeout` (seconds), if the
/// server sent a usable one.
int keepAliveLimitMs(int activityTimeoutMs, Object? serverSeconds) {
  if (serverSeconds is num && serverSeconds > 0) {
    final server = (serverSeconds * 1000).round();
    if (activityTimeoutMs <= 0 || server < activityTimeoutMs) return server;
  }
  return activityTimeoutMs;
}

/// One decoded protocol frame.
class PusherFrame {
  /// Creates a frame.
  const PusherFrame(this.event, this.channel, this.data, this.userId);

  /// The `event` name.
  final String event;

  /// The `channel`, if present.
  final String? channel;

  /// The raw `data` (a JSON string or any JSON value; null when missing).
  final Object? data;

  /// The top-level `user_id` (client events on presence channels).
  final Object? userId;
}

/// Parses a WebSocket message. Returns `null` for binary, malformed or
/// non-object frames and for frames without a string `event`.
PusherFrame? parseFrame(Object? raw) {
  if (raw is! String) return null;
  final Object? decoded;
  try {
    decoded = jsonDecode(raw);
  } catch (_) {
    return null;
  }
  if (decoded is! Map) return null;
  final event = decoded['event'];
  if (event is! String || event.isEmpty) return null;
  final channel = decoded['channel'];
  return PusherFrame(
    event,
    channel is String && channel.isNotEmpty ? channel : null,
    decoded['data'],
    decoded['user_id'],
  );
}

/// Pusher sends protocol payloads as JSON strings, other servers as JSON
/// values. Returns the decoded value (a string that is not JSON stays a
/// string).
Object? decodePayload(Object? data) {
  if (data is String) {
    try {
      return jsonDecode(data);
    } catch (_) {
      return data;
    }
  }
  return data;
}

/// Like [decodePayload] but returns only objects.
Map<String, Object?>? decodePayloadMap(Object? data) {
  final value = decodePayload(data);
  if (value is Map) {
    return value.map((k, v) => MapEntry(k.toString(), v));
  }
  return null;
}

/// The `data` of an event as delivered to Dart: strings as is, missing or null
/// as `null`, everything else JSON encoded.
String? normalizeEventData(Object? data) {
  if (data == null) return null;
  if (data is String) return data;
  try {
    return jsonEncode(data);
  } catch (_) {
    return null;
  }
}

/// A user id as a string (numeric ids become strings); `null` if absent.
String? userIdString(Object? id) {
  if (id == null) return null;
  if (id is String) return id.isEmpty ? null : id;
  if (id is num || id is bool) return id.toString();
  return null;
}

/// Converts a close code/int-ish value from a payload.
int? intOrNull(Object? value) {
  if (value is num) return value.toInt();
  if (value is String) return int.tryParse(value);
  return null;
}
