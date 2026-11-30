import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pusher_client/pusher_client.dart';
import 'package:pusher_client/src/pusher_client.dart' as impl;

import 'helpers/fake_platform.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  late FakePlatform fake;
  var now = DateTime(2026, 1, 1);

  setUp(() async {
    fake = await installFakePlatform();
    now = DateTime(2026, 1, 1);
    impl.PusherClient.clock = () => now;
  });

  tearDown(() async {
    await impl.PusherClient.resetForTesting();
  });

  void state(String id, String current, [String previous = 'CONNECTING']) {
    fake.emit({
      'instanceId': id,
      'type': 'connectionStateChange',
      'currentState': current,
      'previousState': previous,
    });
  }

  Future<void> pump(WidgetTester t) async {
    await t.pump();
    await t.pump();
  }

  /// resumed -> inactive -> hidden -> paused
  void background() {
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
  }

  /// paused -> hidden -> inactive -> resumed
  void foreground() {
    binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  }

  Future<(impl.PusherClient, String)> make(
    WidgetTester t, {
    bool autoConnect = true,
    String? initial,
    bool reconnectOnResume = true,
  }) async {
    final client = impl.PusherClient(
      'key',
      PusherOptions(reconnectOnResume: reconnectOnResume),
      autoConnect: autoConnect,
    );
    await pump(t);
    final id =
        fake.calls.firstWhere((c) => c.method == 'init').args[0] as String;
    if (initial != null) {
      state(id, initial);
      await pump(t);
    }
    fake.calls.clear();
    return (client, id);
  }

  List<String> since() => fake.methods;

  group('option off', () {
    testWidgets('no observer, no calls', (t) async {
      final (client, id) = await make(t, reconnectOnResume: false);
      state(id, 'DISCONNECTED');
      await pump(t);
      background();
      foreground();
      await pump(t);
      expect(since(), isEmpty);
      expect(client.options.reconnectOnResume, isFalse);
    });

    test('not part of toMap', () {
      expect(
        const PusherOptions(reconnectOnResume: true).toMap(),
        isNot(contains('reconnectOnResume')),
      );
      expect(const PusherOptions().reconnectOnResume, isFalse);
    });
  });

  group('resume behaviour', () {
    testWidgets('DISCONNECTED => connect', (t) async {
      final (_, _) = await make(t, initial: 'DISCONNECTED');
      background();
      foreground();
      await pump(t);
      expect(since(), ['connect']);
    });

    testWidgets('CONNECTED for less than 5 s => nothing', (t) async {
      await make(t, initial: 'CONNECTED');
      background();
      now = now.add(const Duration(seconds: 4));
      foreground();
      await pump(t);
      expect(since(), isEmpty);
    });

    testWidgets('CONNECTED for 5 s or more => disconnect, wait, connect',
        (t) async {
      final (_, id) = await make(t, initial: 'CONNECTED');
      background();
      now = now.add(const Duration(seconds: 5));
      foreground();
      await pump(t);
      expect(since(), ['disconnect']);
      state(id, 'DISCONNECTED', 'CONNECTED');
      await pump(t);
      expect(since(), ['disconnect', 'connect']);
    });

    for (final s in ['CONNECTING', 'RECONNECTING']) {
      testWidgets('$s => left alone', (t) async {
        await make(t, initial: s);
        background();
        now = now.add(const Duration(minutes: 5));
        foreground();
        await pump(t);
        expect(since(), isEmpty);
      });
    }

    testWidgets('inactive/hidden without paused does nothing', (t) async {
      await make(t, initial: 'DISCONNECTED');
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await pump(t);
      expect(since(), isEmpty);
    });

    testWidgets('autoConnect false and never connected => nothing', (t) async {
      await make(t, autoConnect: false, initial: 'DISCONNECTED');
      background();
      foreground();
      await pump(t);
      expect(since(), isEmpty);
    });

    testWidgets('autoConnect false, then connect() => resume connects',
        (t) async {
      final (client, _) =
          await make(t, autoConnect: false, initial: 'DISCONNECTED');
      await client.connect();
      fake.calls.clear();
      background();
      foreground();
      await pump(t);
      expect(since(), ['connect']);
    });

    testWidgets('after app disconnect() => nothing', (t) async {
      final (client, _) = await make(t, initial: 'DISCONNECTED');
      await client.disconnect();
      fake.calls.clear();
      background();
      foreground();
      await pump(t);
      expect(since(), isEmpty);
    });

    testWidgets('wait times out after 5 s, then connects', (t) async {
      await make(t, initial: 'CONNECTED');
      background();
      now = now.add(const Duration(seconds: 30));
      foreground();
      await pump(t);
      expect(since(), ['disconnect']);
      await t.pump(const Duration(seconds: 4));
      expect(since(), ['disconnect']);
      await t.pump(const Duration(seconds: 2));
      await pump(t);
      expect(since(), ['disconnect', 'connect']);
    });

    testWidgets('DISCONNECTED arriving inside platform.disconnect', (t) async {
      final (_, id) = await make(t, initial: 'CONNECTED');
      fake.onCall = (m) {
        if (m == 'disconnect') state(id, 'DISCONNECTED', 'CONNECTED');
      };
      background();
      now = now.add(const Duration(seconds: 10));
      foreground();
      await pump(t);
      // No 5 s timeout needed: connect has already happened.
      expect(since(), ['disconnect', 'connect']);
    });

    testWidgets('app disconnect() during the wait wins', (t) async {
      final (client, id) = await make(t, initial: 'CONNECTED');
      background();
      now = now.add(const Duration(seconds: 10));
      foreground();
      await pump(t);
      await client.disconnect();
      state(id, 'DISCONNECTED', 'CONNECTED');
      await pump(t);
      await t.pump(const Duration(seconds: 6));
      expect(since(), ['disconnect', 'disconnect']);
    });

    // pusher-java ignores connect() unless it is DISCONNECTED, so an app
    // connect() during a cycle must not cancel the cycle's own connect().
    group('native ignores connect while disconnecting', () {
      late String native;

      void simulate() {
        native = 'CONNECTED';
        fake.onCall = (method) {
          if (method == 'disconnect' && native == 'CONNECTED') {
            native = 'DISCONNECTING';
          } else if (method == 'connect' && native == 'DISCONNECTED') {
            native = 'CONNECTING';
          }
        };
      }

      testWidgets('app connect() during the wait still reconnects', (t) async {
        final (client, id) = await make(t, initial: 'CONNECTED');
        simulate();
        background();
        now = now.add(const Duration(seconds: 10));
        foreground();
        await pump(t);
        await client.connect(); // ignored natively
        expect(native, 'DISCONNECTING');
        native = 'DISCONNECTED';
        state(id, 'DISCONNECTED', 'DISCONNECTING');
        await pump(t);
        expect(native, 'CONNECTING');
      });

      testWidgets('disconnect() then connect() during the wait reconnects',
          (t) async {
        final (client, id) = await make(t, initial: 'CONNECTED');
        simulate();
        background();
        now = now.add(const Duration(seconds: 10));
        foreground();
        await pump(t);
        await client.disconnect();
        await client.connect();
        native = 'DISCONNECTED';
        state(id, 'DISCONNECTED', 'DISCONNECTING');
        await pump(t);
        expect(native, 'CONNECTING');
      });

      for (final appDisconnects in [false, true]) {
        testWidgets(
            'DISCONNECTED after the timeout '
            '${appDisconnects ? 'stays offline after app disconnect()' : 'reconnects'}',
            (t) async {
          final (client, id) = await make(t, initial: 'CONNECTED');
          simulate();
          background();
          now = now.add(const Duration(seconds: 10));
          foreground();
          await pump(t);
          state(id, 'DISCONNECTING', 'CONNECTED');
          await t.pump(const Duration(seconds: 6));
          await pump(t);
          expect(native, 'DISCONNECTING'); // the fallback connect was ignored
          if (appDisconnects) await client.disconnect();
          native = 'DISCONNECTED';
          state(id, 'DISCONNECTED', 'DISCONNECTING');
          await pump(t);
          expect(native, appDisconnects ? 'DISCONNECTED' : 'CONNECTING');
        });
      }
    });

    testWidgets('no second connect once the app has reconnected', (t) async {
      final (_, id) = await make(t, initial: 'CONNECTED');
      background();
      now = now.add(const Duration(seconds: 10));
      foreground();
      await pump(t);
      state(id, 'DISCONNECTED', 'DISCONNECTING');
      state(id, 'CONNECTING', 'DISCONNECTED');
      await pump(t);
      expect(fake.methods, ['disconnect']);
    });

    testWidgets('app disconnect() queued behind a gated call wins', (t) async {
      final (client, id) = await make(t, initial: 'CONNECTED');
      fake.gates['disconnect'] = Completer<void>();
      background();
      now = now.add(const Duration(seconds: 10));
      foreground();
      await pump(t);
      // The cycle's native disconnect is in flight; app queues its own.
      final appDisconnect = client.disconnect();
      fake.gates['disconnect']!.complete();
      state(id, 'DISCONNECTED', 'CONNECTED');
      await appDisconnect;
      await pump(t);
      await t.pump(const Duration(seconds: 6));
      expect(since().where((m) => m == 'connect'), isEmpty);
    });

    testWidgets('dispose() during the wait wins', (t) async {
      final (client, _) = await make(t, initial: 'CONNECTED');
      background();
      now = now.add(const Duration(seconds: 10));
      foreground();
      await pump(t);
      await client.dispose();
      await pump(t);
      await t.pump(const Duration(seconds: 6));
      expect(since(), ['disconnect', 'dispose']);
    });

    testWidgets('repeated pause/resume during a cycle starts one cycle',
        (t) async {
      final (_, id) = await make(t, initial: 'CONNECTED');
      background();
      now = now.add(const Duration(seconds: 10));
      foreground();
      await pump(t);
      background();
      now = now.add(const Duration(seconds: 10));
      foreground();
      await pump(t);
      expect(since(), ['disconnect']);
      state(id, 'DISCONNECTED', 'CONNECTED');
      await pump(t);
      expect(since(), ['disconnect', 'connect']);
    });

    testWidgets('native disconnect throwing still reconnects, no error',
        (t) async {
      final (client, _) = await make(t, initial: 'CONNECTED');
      final errors = <ConnectionError>[];
      client.onConnectionError(errors.add);
      fake.failures['disconnect'] = PlatformException(code: 'X');
      background();
      now = now.add(const Duration(seconds: 10));
      foreground();
      await pump(t);
      expect(since(), ['disconnect', 'connect']);
      expect(errors, isEmpty);
    });

    testWidgets('subscriptions are kept: no native subscribe calls', (t) async {
      final (client, id) = await make(t, initial: 'CONNECTED');
      client.subscribe('a');
      await pump(t);
      fake.calls.clear();
      background();
      now = now.add(const Duration(seconds: 10));
      foreground();
      await pump(t);
      state(id, 'DISCONNECTED', 'CONNECTED');
      await pump(t);
      expect(since(), ['disconnect', 'connect']);
      expect(client.channel('a'), isNotNull);
    });

    testWidgets('two clients act independently', (t) async {
      final (_, id1) = await make(t, initial: 'CONNECTED');
      final client2 = impl.PusherClient(
        'key',
        const PusherOptions(reconnectOnResume: true),
      );
      await pump(t);
      final id2 = fake.calls
          .where((c) => c.method == 'init')
          .map((c) => c.args[0] as String)
          .single;
      state(id2, 'DISCONNECTED');
      await pump(t);
      fake.calls.clear();
      background();
      now = now.add(const Duration(seconds: 10));
      foreground();
      await pump(t);
      expect(
        fake.calls.map((c) => '${c.method}:${c.args[0] == id1 ? 1 : 2}'),
        unorderedEquals(['disconnect:1', 'connect:2']),
      );
      state(id1, 'DISCONNECTED', 'CONNECTED');
      await pump(t);
      expect(fake.calls.last.method, 'connect');
      expect(fake.calls.last.args[0], id1);
      await client2.dispose();
    });

    testWidgets('observer removed after dispose', (t) async {
      final (client, _) = await make(t, initial: 'DISCONNECTED');
      await client.dispose();
      fake.calls.clear();
      background();
      foreground();
      await pump(t);
      expect(since(), isEmpty);
    });
  });
}
