@TestOn('vm')
library;

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'rig.dart';

const _channel = 'private-encrypted-x';

void _noCiphertext(Rig r) {
  for (final e in r.channelEvents()) {
    final data = e['data'];
    if (data is String && (e['eventName'] as String).startsWith('pusher:')) {
      continue;
    }
    expect(data, isNot(contains('ciphertext')),
        reason: 'undecrypted data must never be delivered: $e');
  }
}

void main() {
  group('private-encrypted channels', () {
    rigTest('decrypts events; the secret is never sent to the server', (r) {
      r.keys[_channel] = keyOf(1);
      final socket = r.connectAndEstablish();
      r.subscribeAndSucceed(_channel);
      socket.serverSend(channelFrame(
          _channel, 'secret', encryptedData(keyOf(1), '{"n":42}')));
      expect(r.lastEvent('secret')['data'], '{"n":42}');
      expect(r.authCalls, hasLength(1),
          reason: 'no re-auth when decrypting works');
      final secret = base64Encode(keyOf(1));
      for (final text in socket.sent) {
        expect(text, isNot(contains(secret)));
      }
      _noCiphertext(r);
    });

    rigTest('non-pusher events only; pusher: events are not decrypted', (r) {
      final socket = r.connectAndEstablish();
      r.subscribeAndSucceed(_channel);
      socket.serverSend(
          channelFrame(_channel, 'pusher:subscription_count', 'plain'));
      expect(r.lastEvent('pusher:subscription_count')['data'], 'plain');
    });

    rigTest('key rotation re-authorizes exactly once and delivers', (r) {
      r.keys[_channel] = keyOf(1);
      final socket = r.connectAndEstablish();
      r.subscribeAndSucceed(_channel);
      r.keys[_channel] = keyOf(2);
      socket.serverSend(
          channelFrame(_channel, 'e1', encryptedData(keyOf(2), 'one')));
      r.pump();
      expect(r.authCalls, hasLength(2));
      expect(r.lastEvent('e1')['data'], 'one');
      socket.serverSend(
          channelFrame(_channel, 'e2', encryptedData(keyOf(2), 'two')));
      expect(r.lastEvent('e2')['data'], 'two');
      expect(r.authCalls, hasLength(2), reason: 'the new key is kept');
      _noCiphertext(r);
    });

    rigTest('failure after the re-auth emits decryption_error', (r) {
      r.keys[_channel] = keyOf(1);
      final socket = r.connectAndEstablish();
      r.subscribeAndSucceed(_channel);
      socket.serverSend(
          channelFrame(_channel, 'bad', encryptedData(keyOf(3), 'x')));
      r.pump();
      expect(r.authCalls, hasLength(2));
      expect(r.eventNames(_channel), [
        'pusher:subscription_succeeded',
        'pusher:decryption_error',
      ]);
      final event = r.lastEvent('pusher:decryption_error');
      expect(jsonOf(event['data']),
          {'event': 'bad', 'reason': 'decryption failed'});
      expect(event['userId'], isNull);
      _noCiphertext(r);
    });

    rigTest('garbage payloads fail the same way', (r) {
      final socket = r.connectAndEstablish();
      r.subscribeAndSucceed(_channel);
      socket.serverSend(channelFrame(_channel, 'a', 'not json'));
      r.pump();
      socket.serverSend(channelFrame(
          _channel, 'b', jsonEncode({'nonce': 'AAAA', 'ciphertext': 'AAAA'})));
      r.pump();
      socket.serverSend(channelFrame(
          _channel, 'c', jsonEncode({'nonce': '%', 'ciphertext': '%'})));
      r.pump();
      socket.serverSend(channelFrame(_channel, 'd', null, omitData: true));
      r.pump();
      expect(
          r
              .channelEvents(_channel)
              .where((e) => e['eventName'] == 'pusher:decryption_error'),
          hasLength(4));
      _noCiphertext(r);
    });

    rigTest('a failing re-authorization emits decryption_error', (r) {
      final socket = r.connectAndEstablish();
      r.subscribeAndSucceed(_channel);
      r.autoAuth = false;
      socket.serverSend(
          channelFrame(_channel, 'e', encryptedData(keyOf(5), 'x')));
      r.authCalls.last.completer.completeError('auth down');
      r.pump();
      final reason = (jsonOf(r.lastEvent('pusher:decryption_error')['data'])
          as Map)['reason'] as String;
      expect(reason, contains('key refresh failed'));
      expect(reason, contains('auth down'));
      _noCiphertext(r);
    });

    rigTest('a re-authorization with a bad secret emits decryption_error', (r) {
      final socket = r.connectAndEstablish();
      r.subscribeAndSucceed(_channel);
      r.autoAuth = false;
      socket.serverSend(
          channelFrame(_channel, 'e', encryptedData(keyOf(5), 'x')));
      r.authCalls.last.completer
          .complete({'auth': 'k:s', 'shared_secret': 'AAAA'});
      r.pump();
      expect(r.eventNames(_channel).last, 'pusher:decryption_error');
    });

    rigTest('order is kept during re-auth; other channels keep flowing', (r) {
      r.keys[_channel] = keyOf(1);
      final socket = r.connectAndEstablish();
      r.subscribeAndSucceed(_channel);
      r.subscribeAndSucceed('public');
      r.autoAuth = false;
      socket.serverSend(
          channelFrame(_channel, 'e1', encryptedData(keyOf(2), 'one')));
      socket.serverSend(channelFrame(
          _channel, 'e2', encryptedData(keyOf(2), 'two', nonceSeed: 4)));
      socket.serverSend(channelFrame('public', 'p1', 'flows'));
      socket.serverSend(channelFrame(
          _channel, 'e3', encryptedData(keyOf(2), 'three', nonceSeed: 5)));
      expect(r.authCalls, hasLength(2), reason: 'one re-auth only');
      expect(r.eventNames(_channel), ['pusher:subscription_succeeded'],
          reason: 'held back');
      expect(r.lastEvent('p1', 'public')['data'], 'flows');
      r.authCalls.last.completer.complete(r.authFor(_channel, key: keyOf(2)));
      r.pump();
      expect(r.eventNames(_channel).skip(1), ['e1', 'e2', 'e3']);
      expect([for (final e in r.channelEvents(_channel).skip(1)) e['data']],
          ['one', 'two', 'three']);
      _noCiphertext(r);
    });

    rigTest('queued frames that still fail get decryption_error, in order',
        (r) {
      r.keys[_channel] = keyOf(1);
      final socket = r.connectAndEstablish();
      r.subscribeAndSucceed(_channel);
      r.autoAuth = false;
      socket.serverSend(
          channelFrame(_channel, 'ok', encryptedData(keyOf(2), 'fine')));
      socket.serverSend(
          channelFrame(_channel, 'junk', encryptedData(keyOf(9), 'nope')));
      r.authCalls.last.completer.complete(r.authFor(_channel, key: keyOf(2)));
      r.pump();
      expect(r.eventNames(_channel).skip(1), ['ok', 'pusher:decryption_error']);
      expect(r.authCalls, hasLength(2));
    });

    rigTest('unsubscribe during a re-auth drops everything', (r) {
      final socket = r.connectAndEstablish();
      r.subscribeAndSucceed(_channel);
      r.autoAuth = false;
      socket.serverSend(
          channelFrame(_channel, 'e', encryptedData(keyOf(2), 'x')));
      r.connection.unsubscribe(_channel);
      r.authCalls.last.completer.complete(r.authFor(_channel, key: keyOf(2)));
      r.pump();
      expect(r.eventNames(_channel), ['pusher:subscription_succeeded']);
    });

    rigTest('a reconnect during a re-auth drops it', (r) {
      final first = r.connectAndEstablish();
      r.subscribeAndSucceed(_channel);
      r.autoAuth = false;
      first.serverSend(
          channelFrame(_channel, 'e', encryptedData(keyOf(2), 'x')));
      first.serverClose(1006);
      r.secs(1);
      r.establishCurrent();
      r.authCalls[1].completer.complete(r.authFor(_channel, key: keyOf(2)));
      r.pump();
      expect(r.eventNames(_channel), ['pusher:subscription_succeeded']);
    });

    rigTest('the key is forgotten on unsubscribe and re-fetched on resubscribe',
        (r) {
      r.keys[_channel] = keyOf(1);
      final socket = r.connectAndEstablish();
      r.subscribeAndSucceed(_channel);
      r.connection.unsubscribe(_channel);
      r.keys[_channel] = keyOf(2);
      r.subscribeAndSucceed(_channel);
      expect(r.authCalls, hasLength(2));
      socket.serverSend(
          channelFrame(_channel, 'e', encryptedData(keyOf(2), 'new')));
      expect(r.lastEvent('e')['data'], 'new');
      expect(r.authCalls, hasLength(2), reason: 'decrypted with the new key');
    });

    rigTest('after a reconnect the key from the new authorization is used',
        (r) {
      r.keys[_channel] = keyOf(1);
      final first = r.connectAndEstablish();
      r.subscribeAndSucceed(_channel);
      first.serverClose(1006);
      r.keys[_channel] = keyOf(2);
      r.secs(1);
      final second = r.establishCurrent();
      r.pump();
      second.serverSend(succeededFrame(_channel));
      second.serverSend(
          channelFrame(_channel, 'e', encryptedData(keyOf(2), 'post')));
      expect(r.lastEvent('e')['data'], 'post');
      expect(r.authCalls, hasLength(2));
    });
  });
}
