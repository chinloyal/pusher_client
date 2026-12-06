@TestOn('vm')
library;

import 'dart:convert';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pusher_client/src/channels/dart_pusher_platform.dart';
import 'package:pusher_client/src/platform/pusher_platform.dart';
import 'package:pusher_client/src/linux/pusher_client_linux.dart';
import 'package:pusher_client/src/windows/pusher_client_windows.dart';

import 'rig.dart';

const _options = <String, Object?>{
  'host': 'pusher.test',
  'wsPort': 6001,
  'useTLS': false,
  'maxReconnectionAttempts': 6,
};

class PlatformRig {
  PlatformRig(this.async) {
    platform = DartPusherPlatform(connector: connector.call);
    platform.events.listen(events.add);
    platform.authorizeHandler = (instanceId, channel, socketId) async {
      authCalls.add([instanceId, channel, socketId]);
      return {'auth': 'app-key:sig'};
    };
  }

  final FakeAsync async;
  final connector = FakeConnector();
  late final DartPusherPlatform platform;
  final events = <Map<String, Object?>>[];
  final authCalls = <List<String>>[];

  void pump() => async.flushMicrotasks();

  Object? errorOf(Future<void> future) {
    Object? error;
    future.then<void>((_) {}, onError: (Object e) => error = e);
    pump();
    return error;
  }

  Future<void> init(String id, [Map<String, Object?> options = _options]) =>
      platform.init(id, 'app-key', options, false);

  /// Opens attempt [index] and completes its handshake.
  FakeSocket establish(int index, String socketId) {
    final attempt = connector.attempts[index];
    final socket = attempt.open();
    pump();
    socket.serverSend(establishedFrame(id: socketId));
    pump();
    return socket;
  }

  List<Map<String, Object?>> of(String instanceId) =>
      events.where((e) => e['instanceId'] == instanceId).toList();
}

void platformTest(String name, void Function(PlatformRig r) body) {
  test(name, () {
    fakeAsync((async) {
      final r = PlatformRig(async);
      body(r);
      r.platform.disposeAll();
    });
  });
}

void main() {
  group('DartPusherPlatform', () {
    platformTest('every call on an unknown instance is NO_INSTANCE', (r) {
      for (final call in <Future<void> Function()>[
        () => r.platform.connect('nope'),
        () => r.platform.disconnect('nope'),
        () => r.platform.subscribe('nope', 'c'),
        () => r.platform.unsubscribe('nope', 'c'),
        () => r.platform.trigger('nope', 'private-c', 'client-e', 'd'),
        () => r.platform.getSocketId('nope'),
      ]) {
        expect(r.errorOf(call()), platformError('NO_INSTANCE'));
      }
    });

    platformTest('dispose and disposeAll of unknown instances are no-ops', (r) {
      expect(r.errorOf(r.platform.dispose('nope')), isNull);
      expect(r.errorOf(r.platform.disposeAll()), isNull);
    });

    platformTest('init does not connect; connect does', (r) {
      r.init('a');
      r.pump();
      expect(r.connector.attempts, isEmpty);
      expect(r.events, isEmpty);
      r.platform.connect('a');
      r.pump();
      expect(r.connector.attempts, hasLength(1));
      expect(r.connector.attempts.single.url.host, 'pusher.test');
      expect(r.of('a').single['currentState'], 'CONNECTING');
    });

    platformTest('getSocketId, subscribe and trigger work through the platform',
        (r) {
      r.init('a');
      r.platform.connect('a');
      final socket = r.establish(0, '7.7');
      var id = '';
      r.platform.getSocketId('a').then((v) => id = v!);
      r.pump();
      expect(id, '7.7');
      r.platform.subscribe('a', 'private-x');
      r.pump();
      expect(r.authCalls, [
        ['a', 'private-x', '7.7']
      ]);
      socket.serverSend(succeededFrame('private-x'));
      r.pump();
      expect(r.errorOf(r.platform.trigger('a', 'private-x', 'client-e', 'd')),
          isNull);
      expect(socket.frames.last['event'], 'client-e');
      expect(r.errorOf(r.platform.trigger('a', 'private-x', 'no-prefix', 'd')),
          platformError('TRIGGER_ERROR'));
      expect(r.errorOf(r.platform.unsubscribe('a', 'private-x')), isNull);
      expect(socket.framesOf('pusher:unsubscribe'), hasLength(1));
    });

    platformTest('invalid arguments', (r) {
      expect(
        r.errorOf(r.platform.init('a', '', _options, false)),
        platformError('INVALID_ARGUMENTS'),
      );
      r.init('a');
      expect(r.errorOf(r.platform.subscribe('a', '')),
          platformError('INVALID_ARGUMENTS'));
    });

    platformTest('without an authorize handler the channel gets an error', (r) {
      r.platform.authorizeHandler = null;
      r.init('a');
      r.platform.connect('a');
      r.establish(0, '1.1');
      r.platform.subscribe('a', 'private-x');
      r.pump();
      final error = r.events
          .lastWhere((e) => e['eventName'] == 'pusher:subscription_error');
      expect(jsonDecode(error['data']! as String),
          containsPair('error', contains('No authorize handler')));
    });

    platformTest('instances are isolated', (r) {
      r.init('a');
      r.init('b');
      r.platform.connect('a');
      r.platform.connect('b');
      r.pump();
      final socketA = r.establish(0, 'A.1');
      final socketB = r.establish(1, 'B.1');
      r.platform.subscribe('a', 'shared');
      r.platform.subscribe('b', 'shared');
      r.platform.subscribe('b', 'private-only-b');
      r.pump();
      expect(socketA.framesOf('pusher:subscribe'), hasLength(1));
      expect(socketB.framesOf('pusher:subscribe'), hasLength(2));
      expect(r.authCalls.map((c) => c.first), ['b']);
      socketA.serverSend(succeededFrame('shared'));
      socketA.serverSend(channelFrame('shared', 'e', 'for-a'));
      socketB.serverSend(succeededFrame('shared'));
      r.pump();
      expect(r.of('a').where((e) => e['type'] == 'event').map((e) => e['data']),
          ['{}', 'for-a']);
      expect(r.of('b').where((e) => e['data'] == 'for-a'), isEmpty);
      expect(
          r
              .of('b')
              .where((e) => e['type'] == 'connectionStateChange')
              .last['socketId'],
          'B.1');

      r.platform.disconnect('a');
      r.pump();
      expect(socketA.closed, isTrue);
      expect(socketB.closed, isFalse);
      socketB.serverSend(channelFrame('shared', 'e', 'for-b'));
      r.pump();
      expect(r.of('b').last['data'], 'for-b');
      r.platform.getSocketId('b').then((id) => expect(id, 'B.1'));
      r.pump();
    });

    platformTest('init replaces an existing instance silently', (r) {
      r.init('a');
      r.platform.connect('a');
      final old = r.establish(0, 'old');
      final before = r.events.length;
      r.platform.subscribe('a', 'news');
      r.init('a');
      r.pump();
      expect(old.closed, isTrue);
      old.serverSend(channelFrame('news', 'e', 'zombie'));
      old.serverClose(1006);
      r.pump();
      expect(r.events, hasLength(before));
      expect(r.connector.attempts, hasLength(1),
          reason: 'replacement does not connect');
      var id = 'x';
      r.platform.getSocketId('a').then((v) => id = v ?? 'null');
      r.pump();
      expect(id, 'null');
      r.platform.connect('a');
      r.pump();
      expect(r.connector.attempts, hasLength(2));
      final fresh = r.establish(1, 'fresh');
      expect(fresh.sent, isEmpty, reason: 'old subscriptions are gone');
    });

    platformTest('dispose releases the instance and emits nothing more', (r) {
      r.init('a');
      r.platform.connect('a');
      final socket = r.establish(0, 'x');
      final before = r.events.length;
      r.platform.dispose('a');
      r.pump();
      expect(socket.closed, isTrue);
      socket.serverClose(1006);
      r.pump();
      expect(r.events, hasLength(before));
      expect(r.errorOf(r.platform.connect('a')), platformError('NO_INSTANCE'));
    });

    platformTest('disposeAll drops every instance', (r) {
      r.init('a');
      r.init('b');
      r.platform.connect('a');
      r.platform.connect('b');
      final a = r.establish(0, '1');
      final b = r.establish(1, '2');
      r.platform.disposeAll();
      r.pump();
      expect(a.closed && b.closed, isTrue);
      expect(r.errorOf(r.platform.connect('b')), platformError('NO_INSTANCE'));
    });
  });

  group('PusherClientWindows', () {
    test('registerWith installs the pure Dart platform', () {
      final previous = PusherPlatform.instance;
      addTearDown(() => PusherPlatform.instance = previous);
      PusherClientWindows.registerWith();
      expect(PusherPlatform.instance, isA<DartPusherPlatform>());
      expect(PusherPlatform.instance, isNot(same(previous)));
    });
  });

  group('PusherClientLinux', () {
    test('registerWith installs the pure Dart platform', () {
      final previous = PusherPlatform.instance;
      addTearDown(() => PusherPlatform.instance = previous);
      PusherClientLinux.registerWith();
      expect(PusherPlatform.instance, isA<DartPusherPlatform>());
      expect(PusherPlatform.instance, isNot(same(previous)));
    });
  });
}
