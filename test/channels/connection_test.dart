@TestOn('vm')
library;

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:pusher_client/src/channels/protocol.dart';

import '../helpers/fixed_random.dart';
import 'rig.dart';

const _retrySettings = ConnectionSettings(
  host: 'pusher.test',
  wsPort: 6001,
  useTls: false,
  maxReconnectionAttempts: 10,
);

void main() {
  group('connect and disconnect', () {
    rigTest('connect goes CONNECTING then CONNECTED with the socket id', (r) {
      expect(r.connection.state, 'DISCONNECTED');
      r.connection.connect();
      expect(r.states, ['CONNECTING']);
      expect(r.connector.attempts, hasLength(1));
      expect(r.attempt.url.host, 'pusher.test');
      expect(r.attempt.url.port, 6001);
      r.establishCurrent(id: '9.8');
      expect(r.states, ['CONNECTING', 'CONNECTED']);
      expect(r.stateEvents.last, {
        'instanceId': 'i1',
        'type': 'connectionStateChange',
        'currentState': 'CONNECTED',
        'previousState': 'CONNECTING',
        'socketId': '9.8',
      });
      expect(r.stateEvents.first['socketId'], isNull);
      expect(r.connection.socketId, '9.8');
    });

    rigTest('CONNECTED only after pusher:connection_established', (r) {
      r.connection.connect();
      r.attempt.open();
      r.pump();
      expect(r.connection.state, 'CONNECTING');
      expect(r.connection.socketId, isNull);
    });

    rigTest('repeated connect() emits no duplicate transitions', (r) {
      r.connection.connect();
      r.connection.connect();
      r.connection.connect();
      expect(r.states, ['CONNECTING']);
      expect(r.connector.attempts, hasLength(1));
      r.establishCurrent();
      r.connection.connect();
      expect(r.states, ['CONNECTING', 'CONNECTED']);
      expect(r.connector.attempts, hasLength(1));
    });

    rigTest('disconnect: DISCONNECTING then DISCONNECTED, socket closed', (r) {
      final socket = r.connectAndEstablish();
      r.connection.disconnect();
      expect(r.states,
          ['CONNECTING', 'CONNECTED', 'DISCONNECTING', 'DISCONNECTED']);
      expect(socket.closed, isTrue);
      expect(r.connection.socketId, isNull);
      expect(r.stateEvents.last['previousState'], 'DISCONNECTING');
      r.connection.disconnect();
      expect(r.stateEvents, hasLength(4),
          reason: 'second disconnect is a no-op');
    });

    rigTest('disconnect while connecting', (r) {
      r.connection.connect();
      r.connection.disconnect();
      expect(r.states, ['CONNECTING', 'DISCONNECTING', 'DISCONNECTED']);
    });

    rigTest('disconnect() before connect() emits nothing', (r) {
      r.connection.disconnect();
      expect(r.events, isEmpty);
    });

    rigTest('connect again after disconnect', (r) {
      r.connectAndEstablish();
      r.connection.disconnect();
      r.connection.connect();
      expect(r.connector.attempts, hasLength(2));
      r.establishCurrent(id: 'new.id');
      expect(r.connection.socketId, 'new.id');
      expect(r.states.last, 'CONNECTED');
    });

    rigTest('invalid connection_established fails the attempt', (r) {
      r.connection.connect();
      r.attempt.open();
      r.pump();
      r.socket.serverSend(jsonEncode({
        'event': 'pusher:connection_established',
        'data': '{"nope":1}',
      }));
      expect(r.errors, hasLength(1));
      expect(r.states.last, 'RECONNECTING');
      expect(r.socket.closed, isTrue);
    });

    rigTest('connection_established data may be an object', (r) {
      r.connection.connect();
      r.attempt.open();
      r.pump();
      r.socket.serverSend(jsonEncode({
        'event': 'pusher:connection_established',
        'data': {'socket_id': '1.1', 'activity_timeout': 30},
      }));
      expect(r.connection.socketId, '1.1');
    });
  });

  group('back-off', () {
    rigTest('jitter adds up to 30% to each delay', (r) {
      r.connection.connect();
      r.attempt.fail();
      r.pump();
      r.elapse(const Duration(milliseconds: 1149));
      expect(r.connector.attempts, hasLength(1));
      r.elapse(const Duration(milliseconds: 1));
      expect(r.connector.attempts, hasLength(2));
      r.attempt.fail();
      r.pump();
      r.elapse(const Duration(milliseconds: 2299));
      expect(r.connector.attempts, hasLength(2));
      r.elapse(const Duration(milliseconds: 1));
      expect(r.connector.attempts, hasLength(3));
    }, random: const FixedRandom(0.5));

    rigTest('a 4200 close waits a random 0-1 s for the first retry', (r) {
      r.connectAndEstablish();
      r.socket.serverClose(4200);
      r.elapse(const Duration(milliseconds: 599));
      expect(r.connector.attempts, hasLength(1));
      r.elapse(const Duration(milliseconds: 1));
      expect(r.connector.attempts, hasLength(2));
    }, random: const FixedRandom(0.6));

    rigTest('6 retries after 1, 2, 4, 8, 16, 30 s, then DISCONNECTED', (r) {
      r.connection.connect();
      final delays = [1, 2, 4, 8, 16, 30];
      r.attempt.fail();
      r.pump();
      expect(r.states, ['CONNECTING', 'RECONNECTING']);
      expect(r.errors, hasLength(1));
      for (var i = 0; i < delays.length; i++) {
        final before = r.connector.attempts.length;
        r.elapse(
            Duration(seconds: delays[i]) - const Duration(milliseconds: 1));
        expect(r.connector.attempts, hasLength(before),
            reason: 'no attempt before ${delays[i]} s');
        r.elapse(const Duration(milliseconds: 1));
        expect(r.connector.attempts, hasLength(before + 1));
        r.attempt.fail();
        r.pump();
      }
      expect(r.connector.attempts, hasLength(7));
      expect(r.states, ['CONNECTING', 'RECONNECTING', 'DISCONNECTED']);
      expect(r.errors, hasLength(7));
      r.secs(3600);
      expect(r.connector.attempts, hasLength(7), reason: 'gave up');
    });

    rigTest('delay is capped by maxReconnectGapInSeconds', (r) {
      r.connection.connect();
      final observed = <int>[];
      for (var i = 0; i < 6; i++) {
        r.attempt.fail();
        r.pump();
        final before = r.connector.attempts.length;
        var waited = 0;
        while (r.connector.attempts.length == before) {
          r.secs(1);
          waited++;
        }
        observed.add(waited);
      }
      expect(observed, [1, 2, 3, 3, 3, 3]);
    },
        settings: const ConnectionSettings(
          host: 'pusher.test',
          useTls: false,
          maxReconnectionAttempts: 20,
          maxReconnectGapInSeconds: 3,
        ));

    rigTest('the failure counter resets on CONNECTED', (r) {
      r.connection.connect();
      r.attempt.fail();
      r.pump();
      r.secs(1);
      r.attempt.fail();
      r.pump();
      r.secs(2);
      r.establishCurrent();
      expect(r.states.last, 'CONNECTED');
      r.socket.serverClose(1006);
      expect(r.states.last, 'RECONNECTING');
      final before = r.connector.attempts.length;
      r.secs(1);
      expect(r.connector.attempts, hasLength(before + 1),
          reason: 'back to a 1 s delay');
    }, settings: _retrySettings);

    rigTest('maxReconnectionAttempts 1 retries once, also after a loss', (r) {
      r.connectAndEstablish();
      r.socket.serverClose(1006);
      expect(r.states.last, 'RECONNECTING');
      r.secs(1);
      expect(r.connector.attempts, hasLength(2));
      r.attempt.fail();
      r.pump();
      expect(r.states.last, 'DISCONNECTED');
      expect(r.errors, hasLength(1));
      r.secs(100);
      expect(r.connector.attempts, hasLength(2));
    },
        settings: const ConnectionSettings(
          host: 'pusher.test',
          useTls: false,
          maxReconnectionAttempts: 1,
        ));

    rigTest('maxReconnectionAttempts 0 never retries', (r) {
      r.connectAndEstablish();
      r.socket.serverClose(1006);
      expect(r.states, ['CONNECTING', 'CONNECTED', 'DISCONNECTED']);
      r.secs(100);
      expect(r.connector.attempts, hasLength(1));
    },
        settings: const ConnectionSettings(
          host: 'pusher.test',
          useTls: false,
          maxReconnectionAttempts: 0,
        ));

    rigTest('a lost connection goes CONNECTED -> RECONNECTING -> CONNECTED',
        (r) {
      r.connectAndEstablish();
      r.socket.serverClose(1006);
      expect(r.states, ['CONNECTING', 'CONNECTED', 'RECONNECTING']);
      expect(r.errors, isEmpty, reason: 'only failed attempts are errors');
      r.secs(1);
      expect(r.connector.attempts, hasLength(2));
      r.establishCurrent(id: 'again');
      expect(r.states.last, 'CONNECTED');
      expect(r.states.where((s) => s == 'RECONNECTING'), hasLength(1));
      expect(r.connection.socketId, 'again');
    });

    rigTest('failed attempts stay in RECONNECTING until CONNECTED', (r) {
      r.connectAndEstablish();
      r.socket.serverClose(1006);
      r.secs(1);
      r.attempt.fail();
      r.pump();
      r.secs(2);
      r.establishCurrent();
      expect(r.states, [
        'CONNECTING',
        'CONNECTED',
        'RECONNECTING',
        'CONNECTED',
      ]);
      expect(r.errors, hasLength(1));
    }, settings: _retrySettings);

    rigTest('connect() during RECONNECTING retries immediately', (r) {
      r.connection.connect();
      r.attempt.fail();
      r.pump();
      expect(r.connector.attempts, hasLength(1));
      r.connection.connect();
      expect(r.connector.attempts, hasLength(2));
      expect(r.states, ['CONNECTING', 'RECONNECTING']);
      r.secs(10);
      expect(r.connector.attempts, hasLength(2),
          reason: 'the old retry timer was cancelled');
      r.establishCurrent();
      expect(r.states.last, 'CONNECTED');
    });

    rigTest('connect() during an in-flight retry attempt is a no-op', (r) {
      r.connection.connect();
      r.attempt.fail();
      r.pump();
      r.secs(1);
      expect(r.connector.attempts, hasLength(2));
      r.connection.connect();
      expect(r.connector.attempts, hasLength(2));
    });

    rigTest('disconnect() cancels a pending retry', (r) {
      r.connection.connect();
      r.attempt.fail();
      r.pump();
      r.connection.disconnect();
      expect(r.states.last, 'DISCONNECTED');
      r.secs(100);
      expect(r.connector.attempts, hasLength(1));
    });
  });

  group('close codes', () {
    rigTest('4000-4099: no retry, one error with the code', (r) {
      r.connectAndEstablish();
      r.socket.serverClose(4001, 'App key not found');
      expect(r.states.last, 'DISCONNECTED');
      expect(r.errors, hasLength(1));
      expect(r.errors.single['code'], '4001');
      expect(r.errors.single['message'], 'App key not found');
      r.secs(3600);
      expect(r.connector.attempts, hasLength(1));
    });

    rigTest('no duplicate error after pusher:error with the same code', (r) {
      r.connection.connect();
      r.attempt.open();
      r.pump();
      r.socket.serverSend(jsonEncode({
        'event': 'pusher:error',
        'data': '{"code":4001,"message":"Could not find app"}',
      }));
      expect(r.errors, hasLength(1));
      expect(r.errors.single['code'], '4001');
      expect(r.errors.single['message'], 'Could not find app');
      expect(r.states, ['CONNECTING'], reason: 'waits for the close');
      r.socket.serverClose(4001, 'Could not find app');
      expect(r.errors, hasLength(1));
      expect(r.states, ['CONNECTING', 'DISCONNECTED']);
      r.secs(3600);
      expect(r.connector.attempts, hasLength(1));
    });

    rigTest('a different close code still reports an error', (r) {
      r.connectAndEstablish();
      r.socket.serverSend(jsonEncode({
        'event': 'pusher:error',
        'data': {'code': 4009, 'message': 'x'},
      }));
      r.socket.serverClose(4001);
      expect(r.errors, hasLength(2));
    });

    rigTest('4100-4199: retry with normal back-off', (r) {
      r.connectAndEstablish();
      r.socket.serverSend(jsonEncode({
        'event': 'pusher:error',
        'data': '{"code":4100,"message":"Over capacity"}',
      }));
      r.socket.serverClose(4100);
      expect(r.errors, hasLength(1));
      expect(r.states.last, 'RECONNECTING');
      r.elapse(const Duration(milliseconds: 999));
      expect(r.connector.attempts, hasLength(1));
      r.elapse(const Duration(milliseconds: 1));
      expect(r.connector.attempts, hasLength(2));
    });

    rigTest('4200-4299: first retry without delay, then back-off', (r) {
      r.connectAndEstablish();
      r.socket.serverClose(4200);
      expect(r.states.last, 'RECONNECTING');
      expect(r.connector.attempts, hasLength(1));
      r.elapse(Duration.zero);
      expect(r.connector.attempts, hasLength(2));
      r.attempt.open();
      r.pump();
      r.socket.serverClose(4200);
      r.elapse(Duration.zero);
      expect(r.connector.attempts, hasLength(2), reason: 'second retry waits');
      r.secs(2);
      expect(r.connector.attempts, hasLength(3));
    });

    rigTest('close before the handshake is a failed attempt', (r) {
      r.connection.connect();
      r.attempt.open();
      r.pump();
      r.socket.serverClose(1006);
      expect(r.errors, hasLength(1));
      expect(r.errors.single['code'], '1006');
      expect(r.states, ['CONNECTING', 'RECONNECTING']);
    });

    rigTest('4000-4099 while connecting', (r) {
      r.connection.connect();
      r.attempt.open();
      r.pump();
      r.socket.serverClose(4004, 'Over quota');
      expect(r.states, ['CONNECTING', 'DISCONNECTED']);
      expect(r.errors.single['code'], '4004');
    });

    rigTest('4000-4099 while RECONNECTING stops the retries', (r) {
      r.connectAndEstablish();
      r.socket.serverClose(1006);
      r.secs(1);
      r.attempt.open();
      r.pump();
      r.socket.serverClose(4003);
      expect(r.states.last, 'DISCONNECTED');
      r.secs(3600);
      expect(r.connector.attempts, hasLength(2));
    });

    rigTest('a non fatal pusher:error only reports the error', (r) {
      r.connectAndEstablish();
      r.socket.serverSend(jsonEncode({
        'event': 'pusher:error',
        'data': {'message': 'Generic reconnect immediately', 'code': 4200},
      }));
      expect(r.errors.single['code'], '4200');
      expect(r.states.last, 'CONNECTED');
    });
  });

  group('connection timeout', () {
    rigTest('no handshake within 30 s fails the attempt', (r) {
      r.connection.connect();
      r.attempt.open();
      r.pump();
      r.elapse(const Duration(seconds: 30) - const Duration(milliseconds: 1));
      expect(r.errors, isEmpty);
      r.elapse(const Duration(milliseconds: 1));
      expect(r.errors, hasLength(1));
      expect(r.errors.single['exception'], 'TimeoutException');
      expect(r.states, ['CONNECTING', 'RECONNECTING']);
      expect(r.socket.closed, isTrue);
    });

    rigTest(
        'socket that never opens times out and is closed when it opens late',
        (r) {
      r.connection.connect();
      r.secs(30);
      expect(r.errors, hasLength(1));
      expect(r.states.last, 'RECONNECTING');
      final late = r.attempt.open();
      r.pump();
      expect(late.closed, isTrue);
      expect(late.sent, isEmpty);
      expect(r.errors, hasLength(1));
    });

    rigTest('the timer stops once CONNECTED', (r) {
      r.connectAndEstablish(activityTimeout: null);
      r.secs(31);
      expect(r.states.last, 'CONNECTED');
      expect(r.errors, isEmpty);
    });
  });

  group('keep-alive', () {
    rigTest('idle limit is min(client, server activity_timeout)', (r) {
      final socket = r.connectAndEstablish(activityTimeout: 30);
      r.elapse(const Duration(seconds: 30) - const Duration(milliseconds: 1));
      expect(socket.framesOf('pusher:ping'), isEmpty);
      r.elapse(const Duration(milliseconds: 1));
      expect(socket.framesOf('pusher:ping'), hasLength(1));
    });

    rigTest('client activityTimeout wins when smaller', (r) {
      final socket = r.connectAndEstablish(activityTimeout: 120);
      r.elapse(const Duration(seconds: 10));
      expect(socket.framesOf('pusher:ping'), hasLength(1));
    },
        settings: const ConnectionSettings(
          host: 'pusher.test',
          useTls: false,
          activityTimeoutMs: 10000,
        ));

    rigTest('any frame resets the idle timer', (r) {
      final socket = r.connectAndEstablish(activityTimeout: 30);
      r.secs(25);
      socket.serverSend(channelFrame('x', 'e', 'd'));
      r.secs(25);
      expect(socket.framesOf('pusher:ping'), isEmpty);
      socket.serverSend('not even json');
      r.secs(25);
      expect(socket.framesOf('pusher:ping'), isEmpty,
          reason: 'malformed frames count as activity');
      r.secs(5);
      expect(socket.framesOf('pusher:ping'), hasLength(1));
    });

    rigTest('pong in time keeps the connection and re-arms the timer', (r) {
      final socket = r.connectAndEstablish(activityTimeout: 30);
      r.secs(30);
      expect(socket.framesOf('pusher:ping'), hasLength(1));
      r.secs(29);
      socket.serverSend(jsonEncode({'event': 'pusher:pong', 'data': {}}));
      r.secs(29);
      expect(r.states.last, 'CONNECTED');
      expect(socket.framesOf('pusher:ping'), hasLength(1));
      r.secs(1);
      expect(socket.framesOf('pusher:ping'), hasLength(2));
    });

    rigTest('no frame within pongTimeout drops the socket and reconnects', (r) {
      final socket = r.connectAndEstablish(activityTimeout: 30);
      r.secs(30);
      r.elapse(const Duration(seconds: 30) - const Duration(milliseconds: 1));
      expect(r.states.last, 'CONNECTED');
      r.elapse(const Duration(milliseconds: 1));
      expect(socket.closed, isTrue);
      expect(r.states.last, 'RECONNECTING');
      expect(r.errors, isEmpty);
      r.secs(1);
      expect(r.connector.attempts, hasLength(2));
      r.establishCurrent();
      expect(r.states.last, 'CONNECTED');
    });

    rigTest('answers pusher:ping with pusher:pong', (r) {
      final socket = r.connectAndEstablish();
      socket.serverSend(jsonEncode({'event': 'pusher:ping', 'data': {}}));
      expect(socket.framesOf('pusher:pong'), hasLength(1));
      expect(
          socket.framesOf('pusher:pong').single['data'], <String, Object?>{});
    });

    rigTest('keep-alive stops after disconnect', (r) {
      final socket = r.connectAndEstablish(activityTimeout: 30);
      r.connection.disconnect();
      r.secs(600);
      expect(socket.framesOf('pusher:ping'), isEmpty);
    });

    rigTest('activityTimeout 0 disables the client side timer', (r) {
      final socket = r.connectAndEstablish(activityTimeout: null);
      r.secs(600);
      expect(socket.framesOf('pusher:ping'), isEmpty);
    },
        settings: const ConnectionSettings(
          host: 'pusher.test',
          useTls: false,
          activityTimeoutMs: 0,
        ));
  });

  group('generations', () {
    rigTest('disconnect during connect closes the late socket silently', (r) {
      r.connection.connect();
      r.connection.disconnect();
      final before = r.events.length;
      final late = r.attempt.open();
      r.pump();
      expect(late.closed, isTrue);
      late.serverSend(establishedFrame());
      late.serverClose(1006);
      r.secs(3600);
      expect(r.events, hasLength(before));
      expect(r.states, ['CONNECTING', 'DISCONNECTING', 'DISCONNECTED']);
      expect(r.connector.attempts, hasLength(1));
    });

    rigTest('late connector error after disconnect emits nothing', (r) {
      r.connection.connect();
      r.connection.disconnect();
      final before = r.events.length;
      r.attempt.fail();
      r.pump();
      r.secs(3600);
      expect(r.events, hasLength(before));
    });

    rigTest('dispose during connect closes the late socket, emits nothing',
        (r) {
      r.connection.connect();
      final before = r.events.length;
      r.connection.dispose();
      final late = r.attempt.open();
      r.pump();
      expect(late.closed, isTrue);
      r.secs(3600);
      expect(r.events, hasLength(before));
      expect(r.connector.attempts, hasLength(1));
    });

    rigTest('dispose while connected emits nothing and is final', (r) {
      final socket = r.connectAndEstablish();
      r.subscribeAndSucceed('news');
      final before = r.events.length;
      r.connection.dispose();
      expect(socket.closed, isTrue);
      socket.serverSend(channelFrame('news', 'e', 'late'));
      socket.serverClose(1006);
      r.connection.connect();
      r.connection.subscribe('other');
      r.secs(3600);
      expect(r.events, hasLength(before));
      expect(r.connector.attempts, hasLength(1));
      r.connection.dispose();
    });

    rigTest('callbacks of an old socket are ignored after a reconnect', (r) {
      final old = r.connectAndEstablish(id: 'old');
      r.connection.disconnect();
      r.connection.connect();
      r.establishCurrent(id: 'new');
      r.subscribeAndSucceed('x');
      final before = r.events.length;
      old.serverSend(channelFrame('x', 'e', 'zombie'));
      old.serverSend(jsonEncode({'event': 'pusher:ping', 'data': {}}));
      expect(old.framesOf('pusher:pong'), isEmpty);
      old.serverSend(establishedFrame(id: 'zombie'));
      old.serverClose(4001);
      expect(r.events, hasLength(before));
      expect(r.connection.socketId, 'new');
      expect(r.states.last, 'CONNECTED');
    });

    rigTest('a stale retry timer cannot start an attempt', (r) {
      r.connection.connect();
      r.attempt.fail();
      r.pump();
      r.connection.disconnect();
      r.connection.connect();
      r.secs(0);
      final attempts = r.connector.attempts.length;
      r.secs(1);
      expect(r.connector.attempts, hasLength(attempts),
          reason: 'only the fresh attempt exists');
    });

    rigTest('connector throwing synchronously fails the attempt', (r) {
      final events = <Map<String, Object?>>[];
      final c = DartPusherConnectionFactory.throwing(events);
      c.connect();
      r.pump();
      expect(events.where((e) => e['type'] == 'connectionError'), hasLength(1));
      expect(
        [
          for (final e in events)
            if (e['type'] == 'connectionStateChange') e['currentState']
        ],
        ['CONNECTING', 'DISCONNECTED'],
      );
      c.dispose();
    });
  });
}
