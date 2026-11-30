// Runs the default connector (dart:io WebSocket) against an in-process
// WebSocket server on an ephemeral loopback port. No POSIX-only code.
@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pusher_client/src/channels/dart_pusher_platform.dart';

class _Server {
  _Server._(this.http);

  final HttpServer http;
  final List<WebSocket> sockets = [];
  final List<Uri> requests = [];
  final List<Map<String, Object?>> received = [];

  int get port => http.port;

  static Future<_Server> start() async {
    final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final server = _Server._(http);
    http.listen(server._handle);
    return server;
  }

  Future<void> _handle(HttpRequest request) async {
    requests.add(request.uri);
    final ws = await WebSocketTransformer.upgrade(request);
    sockets.add(ws);
    ws.add(jsonEncode({
      'event': 'pusher:connection_established',
      'data': jsonEncode(
          {'socket_id': '1.${sockets.length}', 'activity_timeout': 120}),
    }));
    ws.listen((message) {
      final frame =
          (jsonDecode(message as String) as Map).cast<String, Object?>();
      received.add(frame);
      if (frame['event'] == 'pusher:subscribe') {
        final channel = (frame['data']! as Map)['channel'];
        ws.add(jsonEncode({
          'event': 'pusher_internal:subscription_succeeded',
          'channel': channel,
        }));
        ws.add(jsonEncode({
          'event': 'greeting',
          'channel': channel,
          'data': {'hello': 'world'},
        }));
      }
    }, onError: (Object _) {}, onDone: () {});
  }

  Future<void> close() => http.close(force: true);
}

class _Collector {
  _Collector(DartPusherPlatform platform) {
    platform.events.listen(events.add);
  }

  final events = <Map<String, Object?>>[];

  List<String> get states => [
        for (final e in events)
          if (e['type'] == 'connectionStateChange') e['currentState']! as String
      ];

  Future<void> until(bool Function() condition, String what) async {
    final deadline = DateTime.now().add(const Duration(seconds: 15));
    while (!condition()) {
      if (DateTime.now().isAfter(deadline)) {
        fail('Timed out waiting for $what; events: $events');
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  int count(String eventName) =>
      events.where((e) => e['eventName'] == eventName).length;
}

Map<String, Object?> _options(int port, {int maxAttempts = 6}) => {
      'host': '127.0.0.1',
      'wsPort': port,
      'wssPort': port,
      'useTLS': false,
      'maxReconnectionAttempts': maxAttempts,
    };

void main() {
  late _Server server;
  late DartPusherPlatform platform;
  late _Collector collector;

  setUp(() async {
    server = await _Server.start();
    platform = DartPusherPlatform();
    collector = _Collector(platform);
    platform.authorizeHandler =
        (instanceId, channel, socketId) async => {'auth': 'app-key:signature'};
    addTearDown(() async {
      await platform.disposeAll();
      await server.close();
    });
  });

  test('connect, subscribe and receive an event over a real WebSocket',
      () async {
    await platform.init('i', 'my key', _options(server.port), false);
    await platform.subscribe('i', 'news');
    await platform.connect('i');
    await collector.until(
        () => collector.states.contains('CONNECTED'), 'CONNECTED');
    final connected =
        collector.events.firstWhere((e) => e['currentState'] == 'CONNECTED');
    expect(connected['socketId'], '1.1');
    expect(await platform.getSocketId('i'), '1.1');
    expect(server.requests.single.path, '/app/my%20key');
    expect(
        server.requests.single.queryParameters, containsPair('protocol', '7'));
    expect(server.requests.single.queryParameters,
        containsPair('client', 'pusher_client-dart'));
    await collector.until(() => collector.count('greeting') == 1, 'greeting');
    final greeting =
        collector.events.firstWhere((e) => e['eventName'] == 'greeting');
    expect(jsonDecode(greeting['data']! as String), {'hello': 'world'});
    expect(collector.count('pusher:subscription_succeeded'), 1);
    expect(server.received.first['event'], 'pusher:subscribe');
  });

  test('private channel authorizes and client events reach the server',
      () async {
    await platform.init('i', 'k', _options(server.port), false);
    await platform.connect('i');
    await collector.until(
        () => collector.states.contains('CONNECTED'), 'CONNECTED');
    await platform.subscribe('i', 'private-chat');
    await collector.until(
        () => collector.count('pusher:subscription_succeeded') == 1,
        'subscription_succeeded');
    final subscribe =
        server.received.firstWhere((f) => f['event'] == 'pusher:subscribe');
    expect((subscribe['data']! as Map)['auth'], 'app-key:signature');
    await platform.trigger('i', 'private-chat', 'client-hi', '{"a":1}');
    await collector.until(
        () => server.received.any((f) => f['event'] == 'client-hi'),
        'client event at the server');
    final sent = server.received.firstWhere((f) => f['event'] == 'client-hi');
    expect(sent['data'], '{"a":1}');
    expect(sent['channel'], 'private-chat');
  });

  test('server drop then reconnect resubscribes', () async {
    await platform.init('i', 'k', _options(server.port), false);
    await platform.subscribe('i', 'news');
    await platform.connect('i');
    await collector.until(
        () => collector.count('pusher:subscription_succeeded') == 1,
        'first subscription');
    await server.sockets.first.close(1001);
    await collector.until(
        () => collector.states.contains('RECONNECTING'), 'RECONNECTING');
    await collector.until(
        () => collector.count('pusher:subscription_succeeded') == 2,
        'resubscription on the new connection');
    expect(collector.states, [
      'CONNECTING',
      'CONNECTED',
      'RECONNECTING',
      'CONNECTED',
    ]);
    expect(server.sockets, hasLength(2));
    expect(await platform.getSocketId('i'), '1.2');
  });

  test('disconnect closes the socket and stays disconnected', () async {
    await platform.init('i', 'k', _options(server.port), false);
    await platform.connect('i');
    await collector.until(
        () => collector.states.contains('CONNECTED'), 'CONNECTED');
    await platform.disconnect('i');
    final socket = server.sockets.single;
    await collector.until(() => socket.closeCode != null, 'server close');
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(collector.states.last, 'DISCONNECTED');
    expect(server.sockets, hasLength(1));
  });

  test('connection refused reports an error and gives up', () async {
    final probe = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final freePort = probe.port;
    await probe.close(force: true);
    await platform.init('i', 'k', _options(freePort, maxAttempts: 0), false);
    await platform.connect('i');
    await collector.until(
        () => collector.states.contains('DISCONNECTED'), 'DISCONNECTED');
    final errors =
        collector.events.where((e) => e['type'] == 'connectionError').toList();
    expect(errors, hasLength(1));
    expect(errors.single['message'], isNotEmpty);
    expect(collector.states, ['CONNECTING', 'DISCONNECTED']);
  });

  test('a close with code 4001 ends the connection without a retry', () async {
    await platform.init('i', 'k', _options(server.port), false);
    await platform.connect('i');
    await collector.until(
        () => collector.states.contains('CONNECTED'), 'CONNECTED');
    await server.sockets.single.close(4001, 'App key not found');
    await collector.until(
        () => collector.states.last == 'DISCONNECTED', 'DISCONNECTED');
    final errors =
        collector.events.where((e) => e['type'] == 'connectionError').toList();
    expect(errors.single['code'], '4001');
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    expect(server.sockets, hasLength(1));
  });
}
