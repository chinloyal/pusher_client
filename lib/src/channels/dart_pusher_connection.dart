import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:math';

import 'package:flutter/services.dart';

import '../web/web_conversions.dart';
import 'encryption.dart';
import 'protocol.dart';
import 'socket.dart';

/// Authorizes a channel for the connection's current socket id.
typedef ChannelAuthorizer = Future<Map<String, Object?>> Function(
  String channelName,
  String socketId,
);

/// Per channel state. A new object is created for every `subscribe` after an
/// `unsubscribe`, so object identity tells whether an asynchronous result
/// still belongs to the wanted subscription.
class _Channel {
  _Channel(this.name)
      : needsAuth = name.startsWith('private-') || name.startsWith('presence-'),
        isPresence = name.startsWith('presence-'),
        isEncrypted = name.startsWith('private-encrypted-');

  final String name;
  final bool needsAuth;
  final bool isPresence;
  final bool isEncrypted;

  /// The last attempt ended in a subscription error.
  bool failed = false;

  /// An authorization is in flight.
  bool authPending = false;

  /// `pusher:subscribe` was sent on the current socket.
  bool sent = false;

  /// `subscription_succeeded` arrived on the current socket.
  bool subscribed = false;

  /// A key refresh is in flight; frames wait in [queue].
  bool reauthing = false;
  final List<PusherFrame> queue = [];
  Uint8List? key;

  /// Forgets everything that belongs to a socket.
  void resetConnection() {
    authPending = false;
    sent = false;
    subscribed = false;
    reauthing = false;
    queue.clear();
    key = null;
  }
}

/// One Pusher connection (protocol 7) over a [PusherSocket].
///
/// Every socket callback, timer and `await` continuation checks the
/// generation counter ([_gen]) and does nothing when stale.
class DartPusherConnection {
  /// Creates a disconnected connection.
  DartPusherConnection({
    required this.instanceId,
    required this.appKey,
    required this.settings,
    required void Function(Map<String, Object?> event) emit,
    required ChannelAuthorizer authorize,
    SocketConnector? connector,
    Random? random,
    this.enableLogging = false,
    this.connectionTimeout = const Duration(seconds: 30),
    this.authTimeout = const Duration(seconds: 30),
  })  : _emit = emit,
        _authorize = authorize,
        _connector = connector ?? connectWebSocket,
        _random = random;

  /// The id events are tagged with.
  final String instanceId;

  /// The application key.
  final String appKey;

  /// Parsed options.
  final ConnectionSettings settings;

  /// Whether to log (never secrets or event data).
  final bool enableLogging;

  /// Limit for socket open + handshake.
  final Duration connectionTimeout;

  /// Limit for a channel authorization.
  final Duration authTimeout;

  final void Function(Map<String, Object?> event) _emit;
  final ChannelAuthorizer _authorize;
  final SocketConnector _connector;
  final Random? _random;

  String _state = 'DISCONNECTED';
  String? _socketId;
  int _gen = 0;
  bool _disposed = false;
  bool _established = false;
  PusherSocket? _socket;
  int _retries = 0;
  int? _lastErrorCode;
  int _idleLimitMs = 0;
  Timer? _connectTimer;
  Timer? _retryTimer;
  Timer? _idleTimer;
  Timer? _pongTimer;
  final Map<String, _Channel> _channels = {};

  /// The current connection state (§4.3).
  String get state => _state;

  /// The socket id while connected.
  String? get socketId => _socketId;

  // ---- public API -----------------------------------------------------------

  /// Connects from `DISCONNECTED`; retries now from `RECONNECTING`; otherwise
  /// does nothing.
  void connect() {
    if (_disposed) return;
    if (_state == 'DISCONNECTED') {
      _retries = 0;
      _setState('CONNECTING');
      _openSocket();
    } else if (_state == 'RECONNECTING' && _retryTimer != null) {
      _openSocket();
    }
  }

  /// Disconnects immediately, keeping the subscriptions.
  void disconnect() {
    if (_disposed) return;
    _cancelRetry();
    _retries = 0;
    if (_state == 'DISCONNECTED') {
      _teardownSocket();
      return;
    }
    _setState('DISCONNECTING');
    _teardownSocket();
    _setState('DISCONNECTED');
  }

  /// Releases everything; nothing is emitted afterwards.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _cancelRetry();
    _teardownSocket();
    _channels.clear();
    _state = 'DISCONNECTED';
  }

  /// Subscribes (idempotent while pending or subscribed; retries a failed
  /// channel).
  void subscribe(String channelName) {
    if (_disposed) return;
    final existing = _channels[channelName];
    if (existing != null) {
      if (existing.failed && _isConnected) _startSubscribe(existing);
      return;
    }
    final channel = _channels[channelName] = _Channel(channelName);
    if (_isConnected) _startSubscribe(channel);
  }

  /// Unsubscribes (idempotent).
  void unsubscribe(String channelName) {
    if (_disposed) return;
    final channel = _channels.remove(channelName);
    if (channel == null) return;
    final wasSent = channel.sent;
    channel.resetConnection();
    channel.failed = false;
    if (wasSent && _isConnected) {
      _sendFrame(<String, Object?>{
        'event': 'pusher:unsubscribe',
        'data': <String, Object?>{'channel': channelName},
      });
    }
  }

  /// Sends a client event. Throws [PlatformException] (`TRIGGER_ERROR`).
  void trigger(String channelName, String eventName, String data) {
    PlatformException error(String message) =>
        PlatformException(code: 'TRIGGER_ERROR', message: message);
    if (_disposed) throw error('The instance is disposed');
    if (!canTriggerOn(channelName)) {
      throw error('Client events can only be triggered on private and '
          'presence channels: $channelName');
    }
    if (!eventName.startsWith('client-')) {
      throw error('Client event names must start with "client-": $eventName');
    }
    if (!_isConnected) throw error('Not connected');
    final channel = _channels[channelName];
    if (channel == null || !channel.subscribed) {
      throw error('Not subscribed to $channelName');
    }
    try {
      _socket!.send(jsonEncode(<String, Object?>{
        'event': eventName,
        'channel': channelName,
        'data': data,
      }));
    } catch (e) {
      throw error('Could not send the event: $e');
    }
  }

  // ---- state ----------------------------------------------------------------

  bool get _isConnected =>
      _state == 'CONNECTED' && _established && _socket != null;

  void _setState(String next) {
    if (_disposed || next == _state) return;
    final previous = _state;
    _state = next;
    _log('state $previous -> $next');
    _emit(<String, Object?>{
      'instanceId': instanceId,
      'type': 'connectionStateChange',
      'currentState': next,
      'previousState': previous,
      'socketId': next == 'CONNECTED' ? _socketId : null,
    });
  }

  void _emitError(String message, {int? code, String? exception}) {
    if (_disposed) return;
    _log('connection error: $message');
    _emit(buildConnectionErrorEvent(
      instanceId,
      message: message,
      code: code,
      exception: exception,
    ));
  }

  void _emitChannelEvent(
    String channel,
    String event,
    String? data, {
    String? userId,
  }) {
    if (_disposed) return;
    _emit(buildChannelEvent(instanceId, channel, event, data, userId: userId));
  }

  void _log(String message) {
    if (!enableLogging) return;
    developer.log(message, name: 'pusher_client.$instanceId');
  }

  // ---- socket lifecycle -----------------------------------------------------

  void _cancelRetry() {
    _retryTimer?.cancel();
    _retryTimer = null;
  }

  /// Invalidates everything that belongs to the current socket: bumps the
  /// generation, cancels its timers, closes it (without waiting) and forgets
  /// per-connection channel state.
  void _teardownSocket() {
    _gen++;
    _connectTimer?.cancel();
    _connectTimer = null;
    _idleTimer?.cancel();
    _idleTimer = null;
    _pongTimer?.cancel();
    _pongTimer = null;
    final socket = _socket;
    _socket = null;
    if (socket != null) _closeQuietly(socket);
    _established = false;
    _socketId = null;
    for (final channel in _channels.values) {
      channel.resetConnection();
    }
  }

  void _closeQuietly(PusherSocket socket, [int? code]) {
    try {
      socket.close(code);
    } catch (_) {}
  }

  void _openSocket() {
    _cancelRetry();
    _teardownSocket();
    final gen = _gen;
    _lastErrorCode = null;
    _log('opening socket');
    _connectTimer = Timer(connectionTimeout, () {
      if (gen != _gen) return;
      _connectionLost(
        message: 'Connection timed out after '
            '${connectionTimeout.inSeconds} seconds',
        exception: 'TimeoutException',
        established: false,
      );
    });
    final Future<PusherSocket> attempt = Future<PusherSocket>.sync(
      () => _connector(buildSocketUri(appKey, settings)),
    );
    attempt.then<void>((socket) {
      if (gen != _gen || _disposed) {
        // Late socket of an abandoned attempt.
        _closeQuietly(socket);
        return;
      }
      try {
        _socket = socket;
        socket.listen(
          onMessage: (message) {
            if (gen != _gen) return;
            _onMessage(message);
          },
          onClosed: (code, reason) {
            if (gen != _gen) return;
            _onClosed(code, reason);
          },
        );
      } catch (e) {
        if (gen != _gen) return;
        _connectionLost(
          message: 'Could not use the socket: $e',
          exception: e.runtimeType.toString(),
          established: false,
        );
      }
    }, onError: (Object error, StackTrace _) {
      if (gen != _gen) return;
      _connectionLost(
        message: error.toString(),
        exception: error.runtimeType.toString(),
        established: false,
      );
    });
  }

  void _onClosed(int? code, String? reason) {
    final established = _established;
    _log('socket closed (code $code)');
    _connectionLost(
      code: code,
      message: reason != null && reason.isNotEmpty
          ? reason
          : 'The connection closed'
              '${code == null ? '' : ' with code $code'}',
      exception: 'WebSocketClosed',
      established: established,
    );
  }

  /// A failed attempt or a lost connection: tears the socket down and decides
  /// between retrying and giving up.
  void _connectionLost({
    int? code,
    required String message,
    String? exception,
    required bool established,
  }) {
    _teardownSocket();
    final action = closeAction(code);
    final duplicate = code != null && code == _lastErrorCode;
    if (action == CloseAction.fatal) {
      if (!duplicate) _emitError(message, code: code, exception: exception);
      _cancelRetry();
      _retries = 0;
      _setState('DISCONNECTED');
      return;
    }
    if (!established && !duplicate) {
      _emitError(message, code: code, exception: exception);
    }
    if (_retries >= settings.maxReconnectionAttempts) {
      _cancelRetry();
      _retries = 0;
      _setState('DISCONNECTED');
      return;
    }
    _retries++;
    _setState('RECONNECTING');
    final delay = reconnectDelay(
      _retries,
      settings.maxReconnectGapInSeconds,
      immediate: action == CloseAction.immediate,
      random: _random,
    );
    final gen = _gen;
    _log('retry $_retries in ${delay.inMilliseconds} ms');
    _cancelRetry();
    _retryTimer = Timer(delay, () {
      if (gen != _gen || _disposed || _state != 'RECONNECTING') return;
      _retryTimer = null;
      _openSocket();
    });
  }

  // ---- keep-alive -----------------------------------------------------------

  void _resetIdle() {
    if (!_established) return;
    _idleTimer?.cancel();
    _idleTimer = null;
    _pongTimer?.cancel();
    _pongTimer = null;
    if (_idleLimitMs <= 0) return;
    final gen = _gen;
    _idleTimer = Timer(Duration(milliseconds: _idleLimitMs), () {
      if (gen != _gen) return;
      _sendFrame(<String, Object?>{
        'event': 'pusher:ping',
        'data': <String, Object?>{},
      });
      _pongTimer = Timer(Duration(milliseconds: settings.pongTimeoutMs), () {
        if (gen != _gen) return;
        _connectionLost(
          message: 'No pong received within '
              '${settings.pongTimeoutMs} ms',
          exception: 'PongTimeout',
          established: true,
        );
      });
    });
  }

  // ---- incoming frames ------------------------------------------------------

  void _sendFrame(Map<String, Object?> frame) {
    try {
      _socket?.send(jsonEncode(frame));
    } catch (e) {
      _log('send failed: ${e.runtimeType}');
    }
  }

  void _onMessage(Object? raw) {
    _resetIdle();
    final frame = parseFrame(raw);
    if (frame == null) return;
    switch (frame.event) {
      case 'pusher:connection_established':
        _onEstablished(frame);
      case 'pusher:ping':
        _sendFrame(<String, Object?>{
          'event': 'pusher:pong',
          'data': <String, Object?>{},
        });
      case 'pusher:pong':
        break;
      case 'pusher:error':
        _onPusherError(frame);
      default:
        if (!_established || frame.channel == null) return;
        final channel = _channels[frame.channel];
        if (channel == null) return;
        if (channel.reauthing) {
          channel.queue.add(frame);
        } else {
          _processFrame(channel, frame);
        }
    }
  }

  void _onEstablished(PusherFrame frame) {
    if (_established) return;
    final payload = decodePayloadMap(frame.data);
    final id = payload?['socket_id'];
    if (id is! String || id.isEmpty) {
      _connectionLost(
        message: 'Invalid pusher:connection_established payload',
        exception: 'ProtocolError',
        established: false,
      );
      return;
    }
    _connectTimer?.cancel();
    _connectTimer = null;
    _established = true;
    _retries = 0;
    _socketId = id;
    _idleLimitMs = keepAliveLimitMs(
        settings.activityTimeoutMs, payload?['activity_timeout']);
    _setState('CONNECTED');
    _resetIdle();
    for (final channel in _channels.values.toList()) {
      _startSubscribe(channel);
    }
  }

  void _onPusherError(PusherFrame frame) {
    final payload = decodePayloadMap(frame.data);
    final code = intOrNull(payload?['code']);
    final message = payload?['message'];
    _lastErrorCode = code;
    _emitError(
      message is String ? message : 'Pusher error',
      code: code,
    );
  }

  // ---- subscriptions --------------------------------------------------------

  bool _isCurrent(int gen, _Channel channel) =>
      !_disposed &&
      gen == _gen &&
      _state == 'CONNECTED' &&
      identical(_channels[channel.name], channel);

  void _startSubscribe(_Channel channel) {
    if (!_isConnected) return;
    channel
      ..failed = false
      ..sent = false
      ..subscribed = false
      ..queue.clear()
      ..reauthing = false;
    if (!channel.needsAuth) {
      _sendSubscribe(channel, const <String, Object?>{});
      return;
    }
    final gen = _gen;
    channel.authPending = true;
    _requestAuthorization(channel).then<void>((auth) {
      if (!_isCurrent(gen, channel)) return;
      channel.authPending = false;
      _onAuthorized(channel, auth);
    }, onError: (Object error, StackTrace _) {
      if (!_isCurrent(gen, channel)) return;
      channel.authPending = false;
      final failure = _describeAuthFailure(error);
      _subscriptionFailed(channel, failure.$1, failure.$2);
    });
  }

  Future<Map<String, Object?>> _requestAuthorization(_Channel channel) {
    final socketId = _socketId!;
    return Future<Map<String, Object?>>.sync(
      () => _authorize(channel.name, socketId),
    ).timeout(authTimeout, onTimeout: () {
      throw TimeoutException(
        'Authorization timed out after ${authTimeout.inSeconds} seconds',
      );
    });
  }

  (String, int?) _describeAuthFailure(Object error) {
    if (error is PlatformException) {
      return (
        error.message ?? error.code,
        authStatusFromDetails(error.details),
      );
    }
    if (error is TimeoutException) {
      return (error.message ?? 'Authorization timed out', null);
    }
    return (error.toString(), null);
  }

  void _onAuthorized(_Channel channel, Map<String, Object?> auth) {
    final signature = auth['auth'];
    if (signature is! String || signature.isEmpty) {
      _subscriptionFailed(
        channel,
        'The authorization response has no "auth"',
        null,
      );
      return;
    }
    final channelData = auth['channel_data'];
    if (channel.isPresence && (channelData is! String || channelData.isEmpty)) {
      _subscriptionFailed(
        channel,
        'Presence channels require channel_data in the authorization',
        null,
      );
      return;
    }
    if (channel.isEncrypted) {
      try {
        channel.key = parseSharedSecret(auth['shared_secret']);
      } on FormatException catch (e) {
        _subscriptionFailed(channel, e.message, null);
        return;
      }
    }
    _sendSubscribe(channel, <String, Object?>{
      'auth': signature,
      if (channel.isPresence) 'channel_data': channelData,
    });
  }

  void _sendSubscribe(_Channel channel, Map<String, Object?> extra) {
    channel.sent = true;
    _sendFrame(<String, Object?>{
      'event': 'pusher:subscribe',
      'data': <String, Object?>{'channel': channel.name, ...extra},
    });
  }

  void _subscriptionFailed(_Channel channel, String message, int? status) {
    channel
      ..failed = true
      ..sent = false
      ..subscribed = false
      ..key = null;
    _emitChannelEvent(
      channel.name,
      'pusher:subscription_error',
      normalizeSubscriptionError(<String, Object?>{
        'type': 'AuthError',
        'error': message,
        'status': status,
      }),
    );
  }

  // ---- channel frames -------------------------------------------------------

  void _processFrame(
    _Channel channel,
    PusherFrame frame, {
    bool reauthOnFailure = true,
  }) {
    if (!channel.sent) return;
    final name = channel.name;
    switch (frame.event) {
      case 'pusher_internal:subscription_succeeded':
        if (channel.subscribed) return;
        channel
          ..subscribed = true
          ..failed = false;
        _emitChannelEvent(
          name,
          'pusher:subscription_succeeded',
          channel.isPresence ? _presenceData(frame.data) : '{}',
        );
      case 'pusher:subscription_error':
        final payload = decodePayload(frame.data);
        channel
          ..failed = true
          ..sent = false
          ..subscribed = false
          ..key = null;
        _emitChannelEvent(
          name,
          'pusher:subscription_error',
          normalizeSubscriptionError(payload),
        );
      case 'pusher_internal:member_added':
        if (!channel.isPresence) return;
        final payload = decodePayloadMap(frame.data);
        final id = userIdString(payload?['user_id']);
        if (id == null) return;
        _emitChannelEvent(
          name,
          'pusher:member_added',
          memberAddedData(id, payload?['user_info']),
          userId: id,
        );
      case 'pusher_internal:member_removed':
        if (!channel.isPresence) return;
        final payload = decodePayloadMap(frame.data);
        final id = userIdString(payload?['user_id']);
        if (id == null) return;
        _emitChannelEvent(
          name,
          'pusher:member_removed',
          memberRemovedData(id),
          userId: id,
        );
      case 'pusher_internal:subscription_count':
        final payload = decodePayloadMap(frame.data);
        final count = intOrNull(payload?['subscription_count']);
        if (count == null) return;
        _emitChannelEvent(
          name,
          'pusher:subscription_count',
          subscriptionCountData(count),
        );
      default:
        if (frame.event.startsWith('pusher_internal:')) return;
        if (channel.isEncrypted && !frame.event.startsWith('pusher:')) {
          _deliverEncrypted(channel, frame, reauthOnFailure);
          return;
        }
        _emitChannelEvent(
          name,
          frame.event,
          normalizeEventData(frame.data),
          userId: userIdString(frame.userId),
        );
    }
  }

  String _presenceData(Object? data) {
    final presence = decodePayloadMap(data)?['presence'];
    final hash = <String, Object?>{};
    var count = 0;
    if (presence is Map) {
      final rawHash = presence['hash'];
      if (rawHash is Map) {
        rawHash.forEach((key, value) => hash[key.toString()] = value);
      }
      final ids = presence['ids'];
      if (ids is List) {
        for (final id in ids) {
          final text = userIdString(id);
          if (text != null) hash.putIfAbsent(text, () => null);
        }
      }
      count = intOrNull(presence['count']) ?? hash.length;
    }
    return presenceSubscriptionData(hash, count: count);
  }

  // ---- encrypted channels ---------------------------------------------------

  void _deliverEncrypted(
    _Channel channel,
    PusherFrame frame,
    bool reauthOnFailure,
  ) {
    final key = channel.key;
    if (key != null) {
      try {
        _emitChannelEvent(
          channel.name,
          frame.event,
          decryptEventData(key, frame.data),
          userId: userIdString(frame.userId),
        );
        return;
      } on DecryptionException catch (e) {
        if (!reauthOnFailure) {
          _decryptionFailed(channel, frame.event, e.reason);
          return;
        }
      }
    } else if (!reauthOnFailure) {
      _decryptionFailed(channel, frame.event, 'no shared secret');
      return;
    }
    _startReauthorization(channel, frame);
  }

  void _decryptionFailed(_Channel channel, String event, String reason) {
    _emitChannelEvent(
      channel.name,
      'pusher:decryption_error',
      jsonEncode(<String, Object?>{'event': event, 'reason': reason}),
    );
  }

  /// Asks for a new shared secret (key rotation), once, then retries the
  /// frames that piled up in the meantime in their original order.
  void _startReauthorization(_Channel channel, PusherFrame frame) {
    channel
      ..reauthing = true
      ..queue.add(frame);
    final gen = _gen;
    _requestAuthorization(channel).then<void>((auth) {
      if (!_isCurrent(gen, channel)) return;
      try {
        channel.key = parseSharedSecret(auth['shared_secret']);
      } on FormatException catch (e) {
        _finishReauthorization(channel, 'key refresh failed: ${e.message}');
        return;
      }
      _finishReauthorization(channel, null);
    }, onError: (Object error, StackTrace _) {
      if (!_isCurrent(gen, channel)) return;
      _finishReauthorization(
        channel,
        'key refresh failed: ${_describeAuthFailure(error).$1}',
      );
    });
  }

  void _finishReauthorization(_Channel channel, String? failure) {
    channel.reauthing = false;
    final frames = List<PusherFrame>.of(channel.queue);
    channel.queue.clear();
    for (final frame in frames) {
      if (failure != null &&
          channel.isEncrypted &&
          !frame.event.startsWith('pusher:') &&
          !frame.event.startsWith('pusher_internal:')) {
        _decryptionFailed(channel, frame.event, failure);
      } else {
        _processFrame(channel, frame, reauthOnFailure: false);
      }
    }
  }
}
