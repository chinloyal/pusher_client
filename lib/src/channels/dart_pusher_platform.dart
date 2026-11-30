import 'dart:async';

import 'package:flutter/services.dart';

import '../platform/pusher_platform.dart';
import 'dart_pusher_connection.dart';
import 'protocol.dart';
import 'socket.dart';

/// [PusherPlatform] implemented in pure Dart on `dart:io` WebSockets (used on
/// Windows). Works unchanged on any `dart:io` platform.
class DartPusherPlatform extends PusherPlatform {
  /// Creates the platform; [connector] can be replaced for tests.
  DartPusherPlatform({SocketConnector? connector}) : _connector = connector;

  final SocketConnector? _connector;
  final StreamController<Map<String, Object?>> _events =
      StreamController<Map<String, Object?>>.broadcast();
  final Map<String, DartPusherConnection> _instances = {};
  AuthorizeHandler? _authorizeHandler;

  @override
  Stream<Map<String, Object?>> get events => _events.stream;

  @override
  set authorizeHandler(AuthorizeHandler? handler) {
    _authorizeHandler = handler;
  }

  DartPusherConnection _get(String instanceId) {
    final instance = _instances[instanceId];
    if (instance == null) {
      throw PlatformException(
        code: 'NO_INSTANCE',
        message: 'No Pusher instance for id $instanceId',
      );
    }
    return instance;
  }

  @override
  Future<void> disposeAll() async {
    for (final instance in _instances.values.toList()) {
      instance.dispose();
    }
    _instances.clear();
  }

  @override
  Future<void> init(
    String instanceId,
    String appKey,
    Map<String, Object?> options,
    bool enableLogging,
  ) async {
    if (appKey.isEmpty) {
      throw PlatformException(
        code: 'INVALID_ARGUMENTS',
        message: 'appKey must not be empty',
      );
    }
    final DartPusherConnection connection;
    try {
      connection = DartPusherConnection(
        instanceId: instanceId,
        appKey: appKey,
        settings: ConnectionSettings.fromMap(options),
        enableLogging: enableLogging,
        connector: _connector,
        emit: _emit,
        authorize: (channelName, socketId) {
          final handler = _authorizeHandler;
          if (handler == null) {
            return Future<Map<String, Object?>>.error(PlatformException(
              code: 'AUTH_ERROR',
              message: 'No authorize handler registered',
            ));
          }
          return handler(instanceId, channelName, socketId);
        },
      );
    } catch (e) {
      throw PlatformException(code: 'INIT_ERROR', message: e.toString());
    }
    _instances.remove(instanceId)?.dispose();
    _instances[instanceId] = connection;
  }

  void _emit(Map<String, Object?> event) {
    if (!_events.isClosed) _events.add(event);
  }

  @override
  Future<void> connect(String instanceId) async => _get(instanceId).connect();

  @override
  Future<void> disconnect(String instanceId) async =>
      _get(instanceId).disconnect();

  @override
  Future<void> dispose(String instanceId) async {
    _instances.remove(instanceId)?.dispose();
  }

  @override
  Future<void> subscribe(String instanceId, String channelName) async {
    final instance = _get(instanceId);
    if (channelName.isEmpty) {
      throw PlatformException(
        code: 'INVALID_ARGUMENTS',
        message: 'channelName must not be empty',
      );
    }
    instance.subscribe(channelName);
  }

  @override
  Future<void> unsubscribe(String instanceId, String channelName) async =>
      _get(instanceId).unsubscribe(channelName);

  @override
  Future<void> trigger(
    String instanceId,
    String channelName,
    String eventName,
    String data,
  ) async =>
      _get(instanceId).trigger(channelName, eventName, data);

  @override
  Future<String?> getSocketId(String instanceId) async =>
      _get(instanceId).socketId;
}
