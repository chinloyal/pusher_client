// Test helpers: a fake socket + connector and a rig around one
// DartPusherConnection driven by package:fake_async.
import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pinenacl/x25519.dart' show SecretBox;
import 'package:pusher_client/src/channels/dart_pusher_connection.dart';
import 'package:pusher_client/src/channels/protocol.dart';
import 'package:pusher_client/src/channels/socket.dart';

import '../helpers/fixed_random.dart';

class FakeSocket implements PusherSocket {
  final List<String> sent = [];
  bool closed = false;
  int? closeCode;
  void Function(Object? message)? _onMessage;
  void Function(int? code, String? reason)? _onClosed;
  final List<Object?> _buffer = [];

  @override
  void listen({
    required void Function(Object? message) onMessage,
    required void Function(int? closeCode, String? closeReason) onClosed,
  }) {
    _onMessage = onMessage;
    _onClosed = onClosed;
    _buffer.forEach(onMessage);
    _buffer.clear();
  }

  @override
  void send(String data) => sent.add(data);

  @override
  void close([int? code, String? reason]) {
    closed = true;
    closeCode = code;
  }

  /// The server sends [message].
  void serverSend(Object? message) {
    final handler = _onMessage;
    if (handler == null) {
      _buffer.add(message);
    } else {
      handler(message);
    }
  }

  /// The server closes the socket.
  void serverClose([int? code, String? reason]) =>
      _onClosed?.call(code, reason);

  List<Map<String, Object?>> get frames => [
        for (final text in sent)
          (jsonDecode(text) as Map).cast<String, Object?>()
      ];

  List<Map<String, Object?>> framesOf(String event) =>
      frames.where((f) => f['event'] == event).toList();
}

class FakeAttempt {
  FakeAttempt(this.url);
  final Uri url;
  final Completer<PusherSocket> completer = Completer<PusherSocket>();
  FakeSocket? socket;

  FakeSocket open() {
    final s = socket = FakeSocket();
    completer.complete(s);
    return s;
  }

  void fail([Object error = 'connection refused']) =>
      completer.completeError(error);
}

class FakeConnector {
  final List<FakeAttempt> attempts = [];

  Future<PusherSocket> call(Uri url) {
    final attempt = FakeAttempt(url);
    attempts.add(attempt);
    return attempt.completer.future;
  }
}

String establishedFrame(
        {String id = '123.456', Object? activityTimeout = 120}) =>
    jsonEncode({
      'event': 'pusher:connection_established',
      'data': jsonEncode({
        'socket_id': id,
        if (activityTimeout != null) 'activity_timeout': activityTimeout,
      }),
    });

/// A channel frame. [data] is sent as given (use [jsonEncode] for Pusher's
/// string-encoded payloads); pass [omitData] to leave the key out.
String channelFrame(
  String channel,
  String event,
  Object? data, {
  bool omitData = false,
  Object? userId,
}) =>
    jsonEncode({
      'event': event,
      'channel': channel,
      if (!omitData) 'data': data,
      if (userId != null) 'user_id': userId,
    });

String succeededFrame(String channel, [Object? data = '{}']) =>
    channelFrame(channel, 'pusher_internal:subscription_succeeded', data);

Uint8List keyOf(int seed) => Uint8List.fromList(List<int>.filled(32, seed));

String encryptedData(Uint8List key, String plaintext, {int nonceSeed = 9}) {
  final boxed = SecretBox(key).encrypt(
    Uint8List.fromList(utf8.encode(plaintext)),
    nonce: Uint8List.fromList(List<int>.filled(24, nonceSeed)),
  );
  return jsonEncode({
    'nonce': base64Encode(boxed.nonce),
    'ciphertext': base64Encode(boxed.cipherText),
  });
}

class AuthCall {
  AuthCall(this.channel, this.socketId);
  final String channel;
  final String socketId;
  final Completer<Map<String, Object?>> completer =
      Completer<Map<String, Object?>>();
}

/// One connection under test.
class Rig {
  Rig(
    this.async, {
    ConnectionSettings settings = const ConnectionSettings(
      host: 'pusher.test',
      wsPort: 6001,
      useTls: false,
    ),
    this.autoAuth = true,
    Random random = const FixedRandom(0),
    Duration connectionTimeout = const Duration(seconds: 30),
    Duration authTimeout = const Duration(seconds: 30),
  }) {
    connection = DartPusherConnection(
      instanceId: 'i1',
      appKey: 'app-key',
      settings: settings,
      connector: connector.call,
      random: random,
      emit: events.add,
      connectionTimeout: connectionTimeout,
      authTimeout: authTimeout,
      authorize: (channel, socketId) {
        if (throwInAuthorizer) throw StateError('sync boom');
        final call = AuthCall(channel, socketId);
        authCalls.add(call);
        if (autoAuth) call.completer.complete(authFor(channel));
        return call.completer.future;
      },
    );
  }

  final FakeAsync async;
  final connector = FakeConnector();
  final events = <Map<String, Object?>>[];
  final authCalls = <AuthCall>[];
  final keys = <String, Uint8List>{};
  bool autoAuth;
  bool throwInAuthorizer = false;
  late final DartPusherConnection connection;

  Map<String, Object?> authFor(String channel, {Uint8List? key}) => {
        'auth': 'app-key:sig-$channel',
        if (channel.startsWith('presence-'))
          'channel_data': jsonEncode({
            'user_id': 'u1',
            'user_info': {'n': 1},
          }),
        if (channel.startsWith('private-encrypted-'))
          'shared_secret': base64Encode(key ?? keys[channel] ?? keyOf(7)),
      };

  void pump() => async.flushMicrotasks();
  void elapse(Duration d) => async.elapse(d);
  void secs(int s) => async.elapse(Duration(seconds: s));

  FakeAttempt get attempt => connector.attempts.last;
  FakeSocket get socket => attempt.socket!;

  List<String> get states => [
        for (final e in events)
          if (e['type'] == 'connectionStateChange') e['currentState']! as String
      ];
  List<Map<String, Object?>> get errors =>
      events.where((e) => e['type'] == 'connectionError').toList();
  List<Map<String, Object?>> get stateEvents =>
      events.where((e) => e['type'] == 'connectionStateChange').toList();
  List<Map<String, Object?>> channelEvents([String? channel]) => events
      .where((e) =>
          e['type'] == 'event' &&
          (channel == null || e['channelName'] == channel))
      .toList();
  List<String> eventNames([String? channel]) =>
      [for (final e in channelEvents(channel)) e['eventName']! as String];
  Map<String, Object?> lastEvent(String name, [String? channel]) =>
      channelEvents(channel).lastWhere((e) => e['eventName'] == name);

  /// connect() + socket opens + handshake.
  FakeSocket connectAndEstablish({
    String id = '123.456',
    Object? activityTimeout = 120,
  }) {
    connection.connect();
    return establishCurrent(id: id, activityTimeout: activityTimeout);
  }

  /// Opens the latest attempt's socket and completes the handshake.
  FakeSocket establishCurrent({
    String id = '123.456',
    Object? activityTimeout = 120,
  }) {
    attempt.open();
    pump();
    socket
        .serverSend(establishedFrame(id: id, activityTimeout: activityTimeout));
    pump();
    return socket;
  }

  /// Subscribes and completes the subscription (server answers succeeded).
  void subscribeAndSucceed(String channel, [Object? data = '{}']) {
    connection.subscribe(channel);
    pump();
    socket.serverSend(succeededFrame(channel, data));
    pump();
  }
}

/// Runs [body] inside fakeAsync with a [Rig].
void rigTest(
  String name,
  void Function(Rig rig) body, {
  ConnectionSettings settings = const ConnectionSettings(
    host: 'pusher.test',
    wsPort: 6001,
    useTls: false,
  ),
  bool autoAuth = true,
  Random random = const FixedRandom(0),
}) {
  test(name, () {
    fakeAsync((async) {
      final rig = Rig(
        async,
        settings: settings,
        autoAuth: autoAuth,
        random: random,
      );
      body(rig);
      rig.connection.dispose();
    });
  });
}

Matcher platformError(String code) =>
    isA<PlatformException>().having((e) => e.code, 'code', code);

Object? jsonOf(Object? text) => jsonDecode(text! as String);

/// A connection whose connector throws synchronously.
class DartPusherConnectionFactory {
  static DartPusherConnection throwing(List<Map<String, Object?>> events) =>
      DartPusherConnection(
        instanceId: 'i1',
        appKey: 'k',
        settings: const ConnectionSettings(maxReconnectionAttempts: 0),
        emit: events.add,
        authorize: (c, s) => Future.error('unused'),
        connector: (url) => throw StateError('boom'),
      );
}
