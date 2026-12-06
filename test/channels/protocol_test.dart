@TestOn('vm')
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pusher_client/src/channels/encryption.dart';
import 'package:pusher_client/src/channels/protocol.dart';

void main() {
  group('buildSocketUri', () {
    test('explicit host without TLS uses wsPort', () {
      final uri = buildSocketUri(
        'k',
        const ConnectionSettings(
          host: 'h.example',
          wsPort: 6001,
          wssPort: 6002,
          useTls: false,
        ),
      );
      expect(uri.scheme, 'ws');
      expect(uri.host, 'h.example');
      expect(uri.port, 6001);
      expect(uri.path, '/app/k');
      expect(uri.query,
          'protocol=7&client=pusher_client-dart&version=$pusherClientVersion&flash=false');
    });

    test('explicit host with TLS uses wssPort', () {
      final uri = buildSocketUri(
        'k',
        const ConnectionSettings(host: 'h.example', wsPort: 1, wssPort: 6002),
      );
      expect(uri.scheme, 'wss');
      expect(uri.port, 6002);
    });

    test('cluster', () {
      final uri = buildSocketUri('k', const ConnectionSettings(cluster: 'eu'));
      expect(uri.scheme, 'wss');
      expect(uri.host, 'ws-eu.pusher.com');
      expect(uri.port, 443);
    });

    test('default host', () {
      final uri = buildSocketUri('k', const ConnectionSettings(useTls: false));
      expect(uri.host, 'ws.pusherapp.com');
      expect(uri.scheme, 'ws');
      expect(uri.port, 80);
    });

    test('host wins over cluster', () {
      final uri = buildSocketUri(
        'k',
        const ConnectionSettings(host: 'mine.example', cluster: 'eu'),
      );
      expect(uri.host, 'mine.example');
    });

    test('path prefix goes between the port and app/<key>', () {
      final tls = buildSocketUri(
        'k',
        const ConnectionSettings(host: 'h.example', path: '/a/b'),
      );
      expect(tls.toString(), startsWith('wss://h.example:443/a/b/app/k?'));
      final plain = buildSocketUri(
        'k',
        const ConnectionSettings(
            host: 'h.example', wsPort: 6001, useTls: false, path: '/ws'),
      );
      expect(plain.toString(), startsWith('ws://h.example:6001/ws/app/k?'));
      expect(plain.query, contains('protocol=7'));
    });

    test('no path, and fromMap reads it', () {
      expect(
        buildSocketUri('k', const ConnectionSettings(host: 'h', path: null))
            .path,
        '/app/k',
      );
      expect(
        buildSocketUri(
            'k', ConnectionSettings.fromMap({'host': 'h', 'path': ''})).path,
        '/app/k',
      );
      expect(
        buildSocketUri(
            'k', ConnectionSettings.fromMap({'host': 'h', 'path': '/x'})).path,
        '/x/app/k',
      );
    });

    test('key is percent-encoded', () {
      final uri = buildSocketUri('a b/c?d', const ConnectionSettings());
      expect(uri.toString(), contains('/app/a%20b%2Fc%3Fd?'));
    });

    test('pusherClientVersion equals pubspec.yaml', () {
      final pubspec = File('pubspec.yaml').readAsStringSync();
      final version =
          RegExp(r'^version:\s*(\S+)', multiLine: true).firstMatch(pubspec)![1];
      expect(pusherClientVersion, version);
    });

    test('settings parse the options map', () {
      final s = ConnectionSettings.fromMap({
        'host': 'h',
        'cluster': null,
        'wsPort': 1,
        'wssPort': 2,
        'useTLS': false,
        'activityTimeout': 3,
        'pongTimeout': 4,
        'maxReconnectionAttempts': 5,
        'maxReconnectGapInSeconds': 6,
      });
      expect([
        s.host,
        s.cluster,
        s.wsPort,
        s.wssPort,
        s.useTls,
        s.activityTimeoutMs,
        s.pongTimeoutMs,
        s.maxReconnectionAttempts,
        s.maxReconnectGapInSeconds,
      ], [
        'h',
        null,
        1,
        2,
        false,
        3,
        4,
        5,
        6
      ]);
      final d = ConnectionSettings.fromMap({'wsPort': 'x', 'host': ''});
      expect(d.host, isNull);
      expect(d.wsPort, 80);
      expect(d.useTls, isTrue);
    });
  });

  test('closeAction', () {
    expect(closeAction(null), CloseAction.backoff);
    expect(closeAction(1006), CloseAction.backoff);
    expect(closeAction(3999), CloseAction.backoff);
    expect(closeAction(4000), CloseAction.fatal);
    expect(closeAction(4099), CloseAction.fatal);
    expect(closeAction(4100), CloseAction.backoff);
    expect(closeAction(4199), CloseAction.backoff);
    expect(closeAction(4200), CloseAction.immediate);
    expect(closeAction(4299), CloseAction.immediate);
    expect(closeAction(4300), CloseAction.backoff);
  });

  test('reconnectDelay doubles, caps, and honours immediate', () {
    expect([for (var i = 1; i <= 7; i++) reconnectDelay(i, 30).inSeconds],
        [1, 2, 4, 8, 16, 30, 30]);
    expect(reconnectDelay(5, 3).inSeconds, 3);
    expect(reconnectDelay(100, 30).inSeconds, 30);
    expect(reconnectDelay(0, 30).inSeconds, 1);
    expect(reconnectDelay(1, 30, immediate: true), Duration.zero);
    expect(reconnectDelay(2, 30, immediate: true).inSeconds, 2);
    expect(reconnectDelay(3, -5).inSeconds, 0);
  });

  test('keepAliveLimitMs is the smaller of client and server', () {
    expect(keepAliveLimitMs(120000, 30), 30000);
    expect(keepAliveLimitMs(10000, 30), 10000);
    expect(keepAliveLimitMs(10000, null), 10000);
    expect(keepAliveLimitMs(10000, 'x'), 10000);
    expect(keepAliveLimitMs(10000, 0), 10000);
    expect(keepAliveLimitMs(0, 30), 30000);
  });

  group('parseFrame', () {
    test('valid', () {
      final f =
          parseFrame('{"event":"e","channel":"c","data":{"a":1},"user_id":7}')!;
      expect([
        f.event,
        f.channel,
        f.data,
        f.userId
      ], [
        'e',
        'c',
        {'a': 1},
        7
      ]);
    });
    test('missing channel and data', () {
      final f = parseFrame('{"event":"e"}')!;
      expect(f.channel, isNull);
      expect(f.data, isNull);
    });
    test('rejects bad input', () {
      expect(parseFrame(null), isNull);
      expect(parseFrame(<int>[1, 2, 3]), isNull);
      expect(parseFrame('nope'), isNull);
      expect(parseFrame('[]'), isNull);
      expect(parseFrame('"s"'), isNull);
      expect(parseFrame('{"event":5}'), isNull);
      expect(parseFrame('{"event":""}'), isNull);
      expect(parseFrame('{}'), isNull);
    });
  });

  test('decodePayload / decodePayloadMap', () {
    expect(decodePayload('{"a":1}'), {'a': 1});
    expect(decodePayload('plain'), 'plain');
    expect(decodePayload({'a': 1}), {'a': 1});
    expect(decodePayload(null), isNull);
    expect(decodePayloadMap('[1]'), isNull);
    expect(decodePayloadMap({1: 2}), {'1': 2});
  });

  test('normalizeEventData', () {
    expect(normalizeEventData('s'), 's');
    expect(normalizeEventData(null), isNull);
    expect(normalizeEventData({'a': 1}), '{"a":1}');
    expect(normalizeEventData([1, 'x']), '[1,"x"]');
    expect(normalizeEventData(42), '42');
    expect(normalizeEventData(true), 'true');
    expect(normalizeEventData(1.5), '1.5');
  });

  test('userIdString and intOrNull', () {
    expect(userIdString(5), '5');
    expect(userIdString('a'), 'a');
    expect(userIdString(''), isNull);
    expect(userIdString(null), isNull);
    expect(userIdString({}), isNull);
    expect(intOrNull(4001), 4001);
    expect(intOrNull('4001'), 4001);
    expect(intOrNull('x'), isNull);
    expect(intOrNull(null), isNull);
  });

  group('parseSharedSecret', () {
    test('accepts 32 bytes base64', () {
      expect(parseSharedSecret('${'A' * 43}='), hasLength(32));
    });
    test('rejects bad input', () {
      expect(() => parseSharedSecret(null), throwsFormatException);
      expect(() => parseSharedSecret(''), throwsFormatException);
      expect(() => parseSharedSecret('!!!'), throwsFormatException);
      expect(() => parseSharedSecret('AAAA'), throwsFormatException);
    });
  });
}
