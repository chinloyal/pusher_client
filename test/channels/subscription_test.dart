@TestOn('vm')
library;

import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'rig.dart';

Map<String, Object?> _data(Map<String, Object?> frame) =>
    (frame['data']! as Map).cast<String, Object?>();

void main() {
  group('public channels', () {
    rigTest('subscribe while connected sends pusher:subscribe', (r) {
      final socket = r.connectAndEstablish();
      r.connection.subscribe('news');
      expect(socket.framesOf('pusher:subscribe'), [
        {
          'event': 'pusher:subscribe',
          'data': {'channel': 'news'},
        }
      ]);
      expect(r.authCalls, isEmpty);
    });

    rigTest('subscribe before CONNECTED sends once connected', (r) {
      r.connection.subscribe('news');
      r.connection.connect();
      r.attempt.open();
      r.pump();
      r.socket.serverSend(establishedFrame());
      r.pump();
      expect(r.socket.framesOf('pusher:subscribe'), hasLength(1));
    });

    rigTest('subscribe is idempotent while pending or subscribed', (r) {
      final socket = r.connectAndEstablish();
      r.connection.subscribe('news');
      r.connection.subscribe('news');
      expect(socket.framesOf('pusher:subscribe'), hasLength(1));
      socket.serverSend(succeededFrame('news'));
      r.connection.subscribe('news');
      expect(socket.framesOf('pusher:subscribe'), hasLength(1));
    });

    rigTest('succeeded emits one event with data {} (data variants)', (r) {
      final socket = r.connectAndEstablish();
      for (final (i, data) in <Object?>['{}', null, {}, 'junk'].indexed) {
        final name = 'news-$i';
        r.connection.subscribe(name);
        socket.serverSend(data == null
            ? channelFrame(name, 'pusher_internal:subscription_succeeded', null,
                omitData: true)
            : succeededFrame(name, data));
        expect(r.eventNames(name), ['pusher:subscription_succeeded']);
        expect(r.channelEvents(name).single['data'], '{}');
      }
    });

    rigTest('a duplicate subscription_succeeded is ignored', (r) {
      final socket = r.connectAndEstablish();
      r.connection.subscribe('news');
      socket.serverSend(succeededFrame('news'));
      socket.serverSend(succeededFrame('news'));
      expect(r.eventNames('news'), ['pusher:subscription_succeeded']);
    });

    rigTest('unsubscribe sends pusher:unsubscribe and stops events', (r) {
      final socket = r.connectAndEstablish();
      r.subscribeAndSucceed('news');
      r.connection.unsubscribe('news');
      expect(socket.framesOf('pusher:unsubscribe').single['data'],
          {'channel': 'news'});
      socket.serverSend(channelFrame('news', 'e', 'late'));
      expect(r.eventNames('news'), ['pusher:subscription_succeeded']);
      r.connection.unsubscribe('news');
      expect(socket.framesOf('pusher:unsubscribe'), hasLength(1));
    });

    rigTest('unsubscribe without a sent subscribe sends nothing', (r) {
      r.connection.subscribe('news');
      r.connection.unsubscribe('news');
      r.connection.connect();
      r.attempt.open();
      r.pump();
      r.socket.serverSend(establishedFrame());
      r.pump();
      expect(
          r.socket.frames
              .where((f) => f['event'].toString().contains('subscribe')),
          isEmpty);
    });

    rigTest('all channels are resubscribed after a reconnect', (r) {
      final first = r.connectAndEstablish();
      r.subscribeAndSucceed('a');
      r.subscribeAndSucceed('private-b');
      r.connection.subscribe('failing');
      first.serverSend(channelFrame(
        'failing',
        'pusher:subscription_error',
        '{"type":"AuthError","error":"nope","status":403}',
      ));
      first.serverClose(1006);
      r.secs(1);
      final second = r.establishCurrent();
      final subscribed = [
        for (final f in second.framesOf('pusher:subscribe')) _data(f)['channel']
      ];
      expect(subscribed, unorderedEquals(['a', 'private-b', 'failing']));
      second.serverSend(succeededFrame('a'));
      expect(
          r.eventNames('a'),
          [
            'pusher:subscription_succeeded',
            'pusher:subscription_succeeded',
          ],
          reason: 'one per successful subscription incl. resubscribe');
    });

    rigTest('subscriptions survive disconnect() and connect()', (r) {
      r.connectAndEstablish();
      r.subscribeAndSucceed('a');
      r.connection.disconnect();
      r.connection.connect();
      final socket = r.establishCurrent();
      expect(socket.framesOf('pusher:subscribe'), hasLength(1));
    });
  });

  group('events', () {
    rigTest('data as string, object, array, number, bool, null, missing', (r) {
      final socket = r.connectAndEstablish();
      r.subscribeAndSucceed('news');
      void send(String name, Object? data, {bool omit = false}) =>
          socket.serverSend(channelFrame('news', name, data, omitData: omit));
      send('str', 'plain text');
      send('json-str', '{"a":1}');
      send('obj', {
        'a': 1,
        'b': [1, 2]
      });
      send('arr', [1, 'x']);
      send('num', 42);
      send('float', 1.5);
      send('bool', true);
      send('null', null);
      send('missing', null, omit: true);
      String? dataOf(String n) => r.lastEvent(n, 'news')['data'] as String?;
      expect(dataOf('str'), 'plain text');
      expect(dataOf('json-str'), '{"a":1}');
      expect(jsonDecode(dataOf('obj')!), {
        'a': 1,
        'b': [1, 2]
      });
      expect(jsonDecode(dataOf('arr')!), [1, 'x']);
      expect(dataOf('num'), '42');
      expect(dataOf('float'), '1.5');
      expect(dataOf('bool'), 'true');
      expect(dataOf('null'), isNull);
      expect(dataOf('missing'), isNull);
      expect(r.lastEvent('str')['instanceId'], 'i1');
      expect(r.lastEvent('str')['channelName'], 'news');
      expect(r.lastEvent('str')['userId'], isNull);
    });

    rigTest('client event user_id (string or numeric) becomes a string', (r) {
      final socket = r.connectAndEstablish();
      r.subscribeAndSucceed('presence-room');
      socket.serverSend(
          channelFrame('presence-room', 'client-a', '{}', userId: 'u2'));
      socket.serverSend(
          channelFrame('presence-room', 'client-b', '{}', userId: 7));
      expect(r.lastEvent('client-a')['userId'], 'u2');
      expect(r.lastEvent('client-b')['userId'], '7');
    });

    rigTest(
        'unknown channels, unknown internals, malformed and binary frames '
        'are dropped', (r) {
      final socket = r.connectAndEstablish();
      r.subscribeAndSucceed('news');
      final before = r.events.length;
      socket.serverSend(channelFrame('other', 'e', 'x'));
      socket.serverSend(channelFrame('news', 'pusher_internal:whatever', '{}'));
      socket.serverSend('not json');
      socket.serverSend('[1,2]');
      socket.serverSend('{"event":123}');
      socket.serverSend('{"data":"x"}');
      socket.serverSend(<int>[1, 2, 3]);
      socket.serverSend(null);
      socket.serverSend(jsonEncode({'event': 'e', 'data': 'no channel'}));
      expect(r.events, hasLength(before));
      expect(r.states.last, 'CONNECTED');
      socket.serverSend(channelFrame('news', 'ok', 'still works'));
      expect(r.lastEvent('ok')['data'], 'still works');
    });

    rigTest('frames before the handshake are ignored', (r) {
      r.connection.connect();
      r.attempt.open();
      r.pump();
      r.socket.serverSend(channelFrame('news', 'e', 'x'));
      expect(r.channelEvents(), isEmpty);
    });

    rigTest('subscription_count', (r) {
      final socket = r.connectAndEstablish();
      r.subscribeAndSucceed('news');
      socket.serverSend(channelFrame('news',
          'pusher_internal:subscription_count', '{"subscription_count":5}'));
      socket.serverSend(channelFrame('news',
          'pusher_internal:subscription_count', {'subscription_count': 6}));
      socket.serverSend(
          channelFrame('news', 'pusher_internal:subscription_count', '{}'));
      final counts = [
        for (final e in r.channelEvents('news'))
          if (e['eventName'] == 'pusher:subscription_count') e['data']
      ];
      expect(counts, ['{"subscription_count":5}', '{"subscription_count":6}']);
    });

    rigTest('server subscription_error is forwarded and retried by subscribe()',
        (r) {
      final socket = r.connectAndEstablish();
      r.connection.subscribe('news');
      socket.serverSend(channelFrame(
        'news',
        'pusher:subscription_error',
        '{"type":"LimitReached","error":"Over limit","status":4009}',
      ));
      expect(jsonOf(r.lastEvent('pusher:subscription_error')['data']),
          {'type': 'LimitReached', 'error': 'Over limit', 'status': 4009});
      expect(socket.framesOf('pusher:subscribe'), hasLength(1));
      r.connection.subscribe('news');
      expect(socket.framesOf('pusher:subscribe'), hasLength(2));
      socket.serverSend(succeededFrame('news'));
      expect(r.eventNames('news').last, 'pusher:subscription_succeeded');
    });
  });

  group('presence', () {
    rigTest('subscription_succeeded presence payload (string)', (r) {
      r.connectAndEstablish();
      r.subscribeAndSucceed(
        'presence-room',
        jsonEncode({
          'presence': {
            'count': 2,
            'ids': ['1', '2'],
            'hash': {
              '1': {'name': 'A'},
              '2': null,
            },
          },
        }),
      );
      expect(jsonOf(r.lastEvent('pusher:subscription_succeeded')['data']), {
        'presence': {
          'count': 2,
          'ids': ['1', '2'],
          'hash': {
            '1': {'name': 'A'},
            '2': null,
          },
        },
      });
    });

    rigTest('presence payload as an object with numeric ids', (r) {
      r.connectAndEstablish();
      r.subscribeAndSucceed('presence-room', {
        'presence': {
          'count': 2,
          'ids': [1, 2],
          'hash': {
            '1': {'n': 1},
          },
        },
      });
      final presence =
          (jsonOf(r.lastEvent('pusher:subscription_succeeded')['data'])
              as Map)['presence'] as Map;
      expect(presence['ids'], ['1', '2']);
      expect(presence['hash'], {
        '1': {'n': 1},
        '2': null,
      });
      expect(presence['count'], 2);
    });

    rigTest('presence payload missing or without a count', (r) {
      final socket = r.connectAndEstablish();
      r.subscribeAndSucceed('presence-a');
      expect(jsonOf(r.lastEvent('pusher:subscription_succeeded')['data']), {
        'presence': {'count': 0, 'ids': [], 'hash': {}},
      });
      r.connection.subscribe('presence-b');
      r.pump();
      socket.serverSend(succeededFrame('presence-b', {
        'presence': {
          'hash': {'x': 1}
        },
      }));
      final p = (jsonOf(r.lastEvent(
              'pusher:subscription_succeeded', 'presence-b')['data'])
          as Map)['presence'] as Map;
      expect(p['count'], 1);
      expect(p['ids'], ['x']);
    });

    rigTest('presence subscribe sends channel_data', (r) {
      final socket = r.connectAndEstablish();
      r.connection.subscribe('presence-room');
      r.pump();
      final data = _data(socket.framesOf('pusher:subscribe').single);
      expect(data['channel'], 'presence-room');
      expect(data['auth'], 'app-key:sig-presence-room');
      expect(jsonDecode(data['channel_data']! as String)['user_id'], 'u1');
    });

    rigTest('member_added / member_removed incl. numeric ids', (r) {
      final socket = r.connectAndEstablish();
      r.subscribeAndSucceed('presence-room');
      socket.serverSend(channelFrame(
          'presence-room',
          'pusher_internal:member_added',
          '{"user_id":"u2","user_info":{"name":"B"}}'));
      socket.serverSend(channelFrame('presence-room',
          'pusher_internal:member_added', {'user_id': 5, 'user_info': null}));
      socket.serverSend(channelFrame(
          'presence-room', 'pusher_internal:member_added', {'user_id': 6}));
      socket.serverSend(channelFrame('presence-room',
          'pusher_internal:member_removed', '{"user_id":"u2"}'));
      socket.serverSend(channelFrame(
          'presence-room', 'pusher_internal:member_removed', {'user_id': 5}));
      final added = r
          .channelEvents('presence-room')
          .where((e) => e['eventName'] == 'pusher:member_added')
          .toList();
      expect(added.map((e) => e['userId']), ['u2', '5', '6']);
      expect(jsonOf(added[0]['data']), {
        'user_id': 'u2',
        'user_info': {'name': 'B'},
      });
      expect(jsonOf(added[1]['data']), {'user_id': '5', 'user_info': null});
      expect(jsonOf(added[2]['data']), {'user_id': '6', 'user_info': null});
      final removed = r
          .channelEvents('presence-room')
          .where((e) => e['eventName'] == 'pusher:member_removed')
          .toList();
      expect(removed.map((e) => e['userId']), ['u2', '5']);
      expect(jsonOf(removed[1]['data']), {'user_id': '5'});
    });

    rigTest('member events without a user_id or on other channels are dropped',
        (r) {
      final socket = r.connectAndEstablish();
      r.subscribeAndSucceed('presence-room');
      r.subscribeAndSucceed('private-x');
      final before = r.events.length;
      socket.serverSend(channelFrame(
          'presence-room', 'pusher_internal:member_added', '{"user_info":1}'));
      socket.serverSend(channelFrame(
          'presence-room', 'pusher_internal:member_removed', 'garbage'));
      socket.serverSend(channelFrame(
          'private-x', 'pusher_internal:member_added', '{"user_id":"a"}'));
      expect(r.events, hasLength(before));
    });
  });

  group('authorization', () {
    rigTest('private channel: authorize(channel, socketId) then subscribe',
        (r) {
      final socket = r.connectAndEstablish(id: '55.66');
      r.connection.subscribe('private-a');
      r.pump();
      expect(r.authCalls, hasLength(1));
      expect(r.authCalls.single.channel, 'private-a');
      expect(r.authCalls.single.socketId, '55.66');
      final data = _data(socket.framesOf('pusher:subscribe').single);
      expect(data, {'channel': 'private-a', 'auth': 'app-key:sig-private-a'});
    });

    rigTest('duplicate subscribe while authorizing authorizes once', (r) {
      r.autoAuth = false;
      final socket = r.connectAndEstablish();
      r.connection.subscribe('private-a');
      r.connection.subscribe('private-a');
      expect(r.authCalls, hasLength(1));
      r.authCalls.single.completer.complete(r.authFor('private-a'));
      r.pump();
      expect(socket.framesOf('pusher:subscribe'), hasLength(1));
    }, autoAuth: false);

    rigTest('auth reply after a reconnect is discarded', (r) {
      final first = r.connectAndEstablish(id: 'one');
      r.connection.subscribe('private-a');
      expect(r.authCalls, hasLength(1));
      first.serverClose(1006);
      r.secs(1);
      final second = r.establishCurrent(id: 'two');
      expect(r.authCalls, hasLength(2));
      expect(r.authCalls[1].socketId, 'two');
      r.authCalls[0].completer.complete(r.authFor('private-a'));
      r.pump();
      expect(first.framesOf('pusher:subscribe'), isEmpty);
      expect(second.framesOf('pusher:subscribe'), isEmpty,
          reason: 'the stale (socket one) signature is never used');
      r.authCalls[1].completer.complete(r.authFor('private-a'));
      r.pump();
      expect(second.framesOf('pusher:subscribe'), hasLength(1));
    }, autoAuth: false);

    rigTest('auth reply after unsubscribe is discarded', (r) {
      final socket = r.connectAndEstablish();
      r.connection.subscribe('private-a');
      r.connection.unsubscribe('private-a');
      r.authCalls.single.completer.complete(r.authFor('private-a'));
      r.pump();
      expect(socket.sent.where((s) => s.contains('subscribe')), isEmpty);
      expect(r.channelEvents(), isEmpty);
    }, autoAuth: false);

    rigTest('auth reply after unsubscribe + resubscribe is discarded', (r) {
      final socket = r.connectAndEstablish();
      r.connection.subscribe('private-a');
      r.connection.unsubscribe('private-a');
      r.connection.subscribe('private-a');
      expect(r.authCalls, hasLength(2));
      r.authCalls[0].completer.complete(r.authFor('private-a'));
      r.pump();
      expect(socket.framesOf('pusher:subscribe'), isEmpty,
          reason: 'the first (abandoned) reply must not subscribe');
      r.authCalls[1].completer.complete(r.authFor('private-a'));
      r.pump();
      expect(socket.framesOf('pusher:subscribe'), hasLength(1));
    }, autoAuth: false);

    rigTest('auth reply after disconnect is discarded', (r) {
      final socket = r.connectAndEstablish();
      r.connection.subscribe('private-a');
      r.connection.disconnect();
      r.authCalls.single.completer.complete(r.authFor('private-a'));
      r.pump();
      expect(socket.sent, isEmpty);
    }, autoAuth: false);

    rigTest('auth failure: subscription_error with the status, no subscribe',
        (r) {
      r.autoAuth = false;
      final socket = r.connectAndEstablish();
      r.connection.subscribe('private-a');
      r.authCalls.single.completer.completeError(PlatformException(
        code: 'AUTH_ERROR',
        message: 'Forbidden',
        details: {'status': 403},
      ));
      r.pump();
      expect(jsonOf(r.lastEvent('pusher:subscription_error')['data']),
          {'type': 'AuthError', 'error': 'Forbidden', 'status': 403});
      expect(socket.framesOf('pusher:subscribe'), isEmpty);
      expect(r.states.last, 'CONNECTED');
    }, autoAuth: false);

    rigTest('failed channel is retried by subscribe()', (r) {
      r.autoAuth = false;
      final socket = r.connectAndEstablish();
      r.connection.subscribe('private-a');
      r.authCalls[0].completer.completeError(StateError('boom'));
      r.pump();
      expect(r.eventNames('private-a'), ['pusher:subscription_error']);
      expect(
          (jsonOf(r.lastEvent('pusher:subscription_error')['data'])
              as Map)['status'],
          isNull);
      r.connection.subscribe('private-a');
      expect(r.authCalls, hasLength(2));
      r.authCalls[1].completer.complete(r.authFor('private-a'));
      r.pump();
      expect(socket.framesOf('pusher:subscribe'), hasLength(1));
      socket.serverSend(succeededFrame('private-a'));
      expect(r.eventNames('private-a').last, 'pusher:subscription_succeeded');
    }, autoAuth: false);

    rigTest('failed channel is retried after a reconnect', (r) {
      r.autoAuth = false;
      final first = r.connectAndEstablish();
      r.connection.subscribe('private-a');
      r.authCalls[0].completer.completeError('denied');
      r.pump();
      first.serverClose(1006);
      r.secs(1);
      final second = r.establishCurrent();
      expect(r.authCalls, hasLength(2));
      r.authCalls[1].completer.complete(r.authFor('private-a'));
      r.pump();
      expect(second.framesOf('pusher:subscribe'), hasLength(1));
    }, autoAuth: false);

    rigTest('auth timeout after 30 s', (r) {
      r.connectAndEstablish();
      r.connection.subscribe('private-a');
      r.elapse(const Duration(seconds: 30) - const Duration(milliseconds: 1));
      expect(r.channelEvents(), isEmpty);
      r.elapse(const Duration(milliseconds: 1));
      final error =
          jsonOf(r.lastEvent('pusher:subscription_error')['data']) as Map;
      expect(error['error'], contains('timed out'));
      expect(error['status'], isNull);
      // A late reply is ignored.
      r.authCalls.single.completer.complete(r.authFor('private-a'));
      r.pump();
      expect(r.socket.framesOf('pusher:subscribe'), isEmpty);
    }, autoAuth: false);

    rigTest('authorizer throwing synchronously fails the subscription', (r) {
      r.throwInAuthorizer = true;
      final socket = r.connectAndEstablish();
      r.connection.subscribe('private-a');
      r.pump();
      expect(
          (jsonOf(r.lastEvent('pusher:subscription_error')['data'])
              as Map)['error'],
          contains('sync boom'));
      expect(socket.framesOf('pusher:subscribe'), isEmpty);
    });

    rigTest('missing channel_data on a presence channel', (r) {
      r.autoAuth = false;
      final socket = r.connectAndEstablish();
      r.connection.subscribe('presence-room');
      r.authCalls.single.completer.complete({'auth': 'k:s'});
      r.pump();
      expect(
          (jsonOf(r.lastEvent('pusher:subscription_error')['data'])
              as Map)['error'],
          contains('channel_data'));
      expect(socket.framesOf('pusher:subscribe'), isEmpty);
    }, autoAuth: false);

    rigTest('missing auth in the response', (r) {
      r.autoAuth = false;
      final socket = r.connectAndEstablish();
      r.connection.subscribe('private-a');
      r.authCalls.single.completer.complete({'channel_data': '{}'});
      r.pump();
      expect(r.eventNames('private-a'), ['pusher:subscription_error']);
      expect(socket.framesOf('pusher:subscribe'), isEmpty);
    }, autoAuth: false);

    rigTest('bad shared_secret on an encrypted channel', (r) {
      r.autoAuth = false;
      final socket = r.connectAndEstablish();
      for (final (i, secret) in <Object?>[null, '', '%%%', 'AAAA'].indexed) {
        final name = 'private-encrypted-$i';
        r.connection.subscribe(name);
        r.authCalls.last.completer.complete({
          'auth': 'k:s',
          if (secret != null) 'shared_secret': secret,
        });
        r.pump();
        expect(r.eventNames(name), ['pusher:subscription_error'],
            reason: 'secret: $secret');
      }
      expect(socket.framesOf('pusher:subscribe'), isEmpty);
    }, autoAuth: false);

    rigTest('channel_data is not sent for private channels', (r) {
      r.autoAuth = false;
      final socket = r.connectAndEstablish();
      r.connection.subscribe('private-a');
      r.authCalls.single.completer
          .complete({'auth': 'k:s', 'channel_data': '{"user_id":"x"}'});
      r.pump();
      expect(_data(socket.framesOf('pusher:subscribe').single),
          {'channel': 'private-a', 'auth': 'k:s'});
    }, autoAuth: false);
  });

  group('trigger', () {
    rigTest('sends the client event with a string data', (r) {
      final socket = r.connectAndEstablish();
      r.subscribeAndSucceed('private-a');
      r.connection.trigger('private-a', 'client-x', '{"a":1}');
      expect(socket.frames.last, {
        'event': 'client-x',
        'channel': 'private-a',
        'data': '{"a":1}',
      });
      r.subscribeAndSucceed('presence-p');
      r.connection.trigger('presence-p', 'client-y', 'plain');
      expect(socket.frames.last['data'], 'plain');
    });

    rigTest('rejects everything else with TRIGGER_ERROR', (r) {
      void expectError(void Function() f) =>
          expect(f, throwsA(platformError('TRIGGER_ERROR')));
      expectError(() => r.connection.trigger('private-a', 'client-x', 'd'));
      final socket = r.connectAndEstablish();
      r.subscribeAndSucceed('public');
      r.subscribeAndSucceed('private-encrypted-e');
      expectError(() => r.connection.trigger('public', 'client-x', 'd'));
      expectError(
          () => r.connection.trigger('private-encrypted-e', 'client-x', 'd'));
      expectError(() => r.connection.trigger('private-nope', 'client-x', 'd'));
      r.subscribeAndSucceed('private-a');
      expectError(() => r.connection.trigger('private-a', 'no-prefix', 'd'));
      final sentBefore = socket.sent.length;
      r.connection.unsubscribe('private-a');
      expectError(() => r.connection.trigger('private-a', 'client-x', 'd'));
      r.connection.disconnect();
      expectError(() => r.connection.trigger('private-b', 'client-x', 'd'));
      expect(socket.sent.length, sentBefore + 1,
          reason: 'only the unsubscribe');
    });

    rigTest('pending subscription cannot trigger', (r) {
      r.autoAuth = false;
      r.connectAndEstablish();
      r.connection.subscribe('private-a');
      expect(() => r.connection.trigger('private-a', 'client-x', 'd'),
          throwsA(platformError('TRIGGER_ERROR')));
    }, autoAuth: false);
  });
}
