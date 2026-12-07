# Pusher Channels Flutter Client

[![pub version](https://img.shields.io/pub/v/pusher_client.svg?logo=dart)](https://pub.dev/packages/pusher_client)
[![CI](https://github.com/chinloyal/pusher_client/actions/workflows/ci.yml/badge.svg)](https://github.com/chinloyal/pusher_client/actions/workflows/ci.yml)
[![GitHub license](https://img.shields.io/badge/license-MIT-lightgrey.svg)](https://raw.githubusercontent.com/chinloyal/pusher_client/master/LICENSE)
![Languages](https://img.shields.io/badge/languages-dart%20%7C%20kotlin%20%7C%20swift-blueviolet.svg)
[![Twitter](https://img.shields.io/badge/twitter-@chinloyal-blue.svg?style=flat&logo=twitter)](https://twitter.com/chinloyal)

A Pusher Channels client plugin for Flutter targeting Android, iOS, macOS, Windows, Linux and web. It wraps
[pusher-websocket-java](https://github.com/pusher/pusher-websocket-java) 2.4.5,
[pusher-websocket-swift](https://github.com/pusher/pusher-websocket-swift) 10.1.x and, on the web,
[pusher-js](https://github.com/pusher/pusher-js) 8.4.0. On Windows, where there is no official Pusher library, it
uses a pure Dart implementation of the Pusher protocol.

For tutorials and more in-depth information about Pusher Channels, visit the [official docs](https://pusher.com/docs/channels).

This client works with the official Pusher Channels service and with Pusher-protocol compatible self-hosted
servers such as [soketi](https://soketi.app), [Laravel Reverb](https://reverb.laravel.com) and
[laravel-websockets](https://github.com/beyondcode/laravel-websockets).

> Upgrading from 2.x? Read [MIGRATION.md](MIGRATION.md).

## Supported Platforms & Deployment Targets

| Platform | Minimum |
|---|---|
| Android | API 21 |
| iOS | 13.0 |
| macOS | 10.15 |
| Windows | Windows 10 or newer (Flutter's own minimum) |
| Linux | Any distribution supported by Flutter's Linux desktop (GTK 3) |
| Web | any browser supported by pusher-js 8 |

Requires Dart `^3.6.0` and Flutter `>=3.27.0`. Apps need Flutter's Linux desktop prerequisites (GTK 3, clang, CMake, Ninja, pkg-config) like any Linux Flutter app.

Libraries used on each platform:

| Platform | Library |
|---|---|
| Android | pusher-websocket-java 2.4.5 |
| iOS, macOS | pusher-websocket-swift 10.1.x |
| Web | pusher-js 8.4.0 |
| Windows, Linux | Pure Dart implementation of the Pusher protocol; no native library or extra setup |

## Table of Contents

- [Installation](#installation)
- [Platform setup](#platform-setup)
- [API overview](#api-overview)
- [The PusherClient constructor](#the-pusherclient-constructor)
- [PusherOptions](#pusheroptions)
- [Connecting, disconnecting and disposing](#connecting-disconnecting-and-disposing)
- [Authorization](#authorization)
- [Subscribing to channels](#subscribing-to-channels)
- [Binding to events](#binding-to-events)
- [Triggering client events](#triggering-client-events)
- [Connection state and errors](#connection-state-and-errors)
- [Socket ID](#socket-id)
- [Self-hosted servers](#self-hosted-servers)
- [Laravel (Reverb, Sanctum)](doc/laravel.md)
  - [Private or self-signed certificates](#private-or-self-signed-certificates)
- [Background and lock screen](#background-and-lock-screen)
- [Logging](#logging)
- [Errors from a missing plugin (`MISSING_PLUGIN`)](#errors-from-a-missing-plugin-missing_plugin)
- [Platform limitations](#platform-limitations)
- [Troubleshooting](#troubleshooting)
- [Migrating from 2.x](#migrating-from-2x)

## Installation

```yaml
dependencies:
  pusher_client: ^3.2.0
```

```dart
import 'package:pusher_client/pusher_client.dart';
```

## Platform setup

### iOS

iOS 13.0 or newer is required, which is already the Flutter default, so no Podfile edit is needed.
Both CocoaPods and Swift Package Manager are supported.

App Transport Security only matters if you connect with plain `ws://` / `http://` to a host that is not
`localhost`. In that case add an exception to `ios/Runner/Info.plist`, preferably for your domain only:

```xml
<key>NSAppTransportSecurity</key>
<dict>
    <key>NSExceptionDomains</key>
    <dict>
        <key>example.com</key>
        <dict>
            <key>NSExceptionAllowsInsecureHTTPLoads</key>
            <true/>
            <key>NSIncludesSubdomains</key>
            <true/>
        </dict>
    </dict>
</dict>
```

(`NSAllowsArbitraryLoads` also works but is not recommended for production apps.)

### macOS

macOS 10.15 or newer is required. Sandboxed macOS apps need the outgoing network entitlement in both
`macos/Runner/DebugProfile.entitlements` and `macos/Runner/Release.entitlements`:

```xml
<key>com.apple.security.network.client</key>
<true/>
```

### Android

Android API 21 or newer. Make sure `android/app/src/main/AndroidManifest.xml` declares the internet permission
(Flutter adds it to debug builds only):

```xml
<uses-permission android:name="android.permission.INTERNET"/>
```

No ProGuard / R8 rules are needed: the plugin ships its own consumer rules.

### Linux

Nothing to set up beyond [Flutter's Linux desktop prerequisites](https://docs.flutter.dev/platform-integration/linux/building) (GTK 3 development files, clang, CMake, Ninja, pkg-config), which any Linux Flutter app needs. Linux uses the same pure Dart implementation as Windows (see below), so there is no native library to install. New in 3.2.0: CI builds the example app on Linux and runs the same integration suite as on the other platforms.

### Windows

Nothing to set up. The Windows implementation is pure Dart on top of `dart:io`, so there is no native library to
install and no C++ code. It supports every channel type, including private-encrypted channels, and honours
`maxReconnectionAttempts` and `maxReconnectGapInSeconds`.

Because it uses `dart:io` networking, `HttpOverrides` and `SecurityContext` (for example a custom trusted CA, see
[Private or self-signed certificates](#private-or-self-signed-certificates)) apply to its websocket as well as to
the authorization request.

### Web

pusher-js is loaded automatically from the Pusher CDN (`https://js.pusher.com/8.4.0/`) the first time a client is
created. If you prefer to load it yourself (for example to self-host it or to pin another 8.x version), add it to
`web/index.html` **before** the Flutter bootstrap script; the plugin skips loading when `window.Pusher` already exists:

```html
<script src="https://js.pusher.com/8.4.0/pusher-with-encryption.min.js"></script>
```

Use the `pusher-with-encryption` build if you want to use private-encrypted channels.

If your site sets a Content-Security-Policy, allow `https://js.pusher.com` in `script-src` (not needed if you
self-host the script) and the websocket endpoint in `connect-src`, for example
`wss://ws-mt1.pusher.com wss://sockjs-mt1.pusher.com https://sockjs-mt1.pusher.com`, or your own server's host.

## API overview

```dart
final pusher = PusherClient(
  'YOUR_APP_KEY',
  PusherOptions(
    cluster: 'mt1',
    auth: PusherAuth(
      'https://example.com/broadcasting/auth',
      headers: {'Authorization': 'Bearer $token'},
    ),
  ),
  autoConnect: false,
);

// connect at a later time than at instantiation.
await pusher.connect();

pusher.onConnectionStateChange((state) {
  print('previous: ${state.previousState}, current: ${state.currentState}');
});

pusher.onConnectionError((error) {
  print('error: ${error.message}');
});

// Subscribe to a private channel
final channel = pusher.subscribe('private-orders');

// Listen for "order-status-updated" events on the "private-orders" channel
channel.bind('order-status-updated', (PusherEvent event) {
  print(event.data);
});

// Unsubscribe from the channel
await pusher.unsubscribe('private-orders');

// Disconnect (subscriptions are kept, connect() resumes them)
await pusher.disconnect();

// Release the native resources when you are done with the client
await pusher.dispose();
```

## The PusherClient constructor

The constructor takes your app key (from the *App Keys* section of the Channels dashboard) and a
`PusherOptions`:

```dart
final pusher = PusherClient('YOUR_APP_KEY', const PusherOptions(cluster: 'mt1'));
```

There is **no singleton**: every `PusherClient` is an independent connection with its own native instance. Keep a
reference to it (for example in a service or a provider) and call `dispose()` when you no longer need it. You can
create several clients, for example to talk to two different apps or clusters at once:

```dart
final eu = PusherClient('KEY_A', const PusherOptions(cluster: 'eu'));
final us = PusherClient('KEY_B', const PusherOptions(cluster: 'us2'));
```

Optional named parameters:

```dart
final pusher = PusherClient(
  'YOUR_APP_KEY',
  options,
  enableLogging: true, // default false
  autoConnect: false,  // default true; call connect() yourself
);
```

The constructor never fails asynchronously: if a native call fails during initialisation or connect it is reported
through `onConnectionError` / `connectionErrors`. It throws an `ArgumentError` synchronously when
`PusherOptions.host` is not a bare hostname (see below).

## PusherOptions

| Option | Type | Default | Description |
|---|---|---|---|
| `auth` | `PusherAuth?` | `null` | Built-in HTTP authorizer used for private, private-encrypted and presence channels. Ignored when `authorizer` is set. |
| `authorizer` | `PusherAuthorizer?` | `null` | Custom authorization callback. Takes precedence over `auth`. |
| `cluster` | `String?` | `null` | The Channels cluster, e.g. `mt1`, `eu`, `us2`. Ignored when `host` is set. |
| `host` | `String?` | `null` | Host for self-hosted servers. Must be a **bare hostname**: no `https://`, no port, no path (`example.com`, not `https://example.com:6001`). Wins over `cluster`. |
| `path` | `String?` | `null` | Path prefix for servers behind a reverse proxy: `/ws` connects to `wss://host:443/ws/app/<key>`. `null`, `''` and `'/'` mean no prefix; a leading `/` is added and trailing `/` removed. Only URL path characters are allowed (no `?`, `#`, `%`, spaces or `//`), otherwise the `PusherClient` constructor throws an `ArgumentError`. |
| `wsPort` | `int` | `80` | Port used for non-TLS connections (when `encrypted: false`). |
| `wssPort` | `int` | `443` | Port used for TLS connections (when `encrypted: true`). |
| `encrypted` | `bool` | `true` | Use TLS. |
| `activityTimeout` | `int` | `120000` | Milliseconds of inactivity before a ping is sent. |
| `pongTimeout` | `int` | `30000` | Milliseconds to wait for the pong before the connection is considered broken. |
| `maxReconnectionAttempts` | `int` | `6` | Number of reconnect attempts after the socket failed. Ignored on web. |
| `maxReconnectGapInSeconds` | `int` | `30` | Maximum delay between two reconnect attempts (the delay doubles from 1 second). Ignored on web. On Windows and Linux each delay also gets 0-30% random jitter (and a 4200-4299 close waits a random 0-1 s); the other platforms use their library's own reconnect timing. |
| `authRetries` | `int` | `2` | Extra attempts for a channel authorization that failed with a transient error. `0` turns retries off. See [Retries and token refresh](#retries-and-token-refresh). |
| `refreshAuth` | `Future<bool> Function(PusherAuthorizationException)?` | `null` | Called when authorization fails with 401 or 419, to refresh credentials. Return `true` to retry once. See [Retries and token refresh](#retries-and-token-refresh). |
| `reconnectOnResume` | `bool` | `false` | When the app returns to the foreground after being paused, restore the connection promptly. Does not deliver events that were sent while the app was suspended. See [Background and lock screen](#background-and-lock-screen). |

Host resolution: if `host` is set the client connects to `host` on `wssPort` (when `encrypted`) or `wsPort`;
otherwise if `cluster` is set it connects to `ws-<cluster>.pusher.com`; otherwise the library default is used. If
you use `host`, do not rely on `cluster` for anything.

## Connecting, disconnecting and disposing

- `connect()` opens the connection. It is called for you unless you pass `autoConnect: false`.
- `disconnect()` closes the connection but keeps your subscriptions and bindings; `connect()` resumes them.
- `dispose()` disconnects and releases the native instance. A disposed client must not be used any more: calling
  its methods throws a `StateError`.

## Authorization

Private, private-encrypted and presence channels need an authorization signature from your server. All
authorization is performed in Dart (the same way on every platform), either by the built-in HTTP authorizer
(`PusherAuth`) or by your own `authorizer` callback.

### `PusherAuth`

```dart
final options = PusherOptions(
  cluster: 'mt1',
  auth: PusherAuth(
    // Use the full URL, including the scheme.
    'https://example.com/broadcasting/auth',
    headers: {'Authorization': 'Bearer $token'},
    params: {'tenant': 'acme'}, // extra body fields sent with socket_id / channel_name
  ),
);
```

The plugin sends `POST <endpoint>` with `socket_id` and `channel_name` (plus your `params`). The body is
`application/x-www-form-urlencoded`, which is what Pusher's server libraries expect, unless you set a
`Content-Type` header containing `application/json`, in which case the body is JSON:

```dart
PusherAuth(
  'https://example.com/broadcasting/auth',
  headers: {'Content-Type': 'application/json', 'Accept': 'application/json'},
);
```

The endpoint must answer with a 2xx and a JSON object containing `auth` (and `channel_data` for presence channels,
`shared_secret` for private-encrypted channels).

### Refreshing tokens: `updateAuth`

When your bearer token changes (login, refresh) call `updateAuth`. It applies to every authorization from then on:

```dart
pusher.updateAuth(PusherAuth(
  'https://example.com/broadcasting/auth',
  headers: {'Authorization': 'Bearer $newToken'},
));
```

It has no effect if you configured an `authorizer`.

### Retries and token refresh

A failed authorization used to leave the channel dead until you subscribed again. Now the client retries inside one
authorization request:

- **Transient failures** (no response: network error or timeout; or HTTP 408, 429, 500, 502, 503, 504) are retried
  up to `authRetries` times (default 2), after about 1 s and then about 2 s (each plus up to 20% random).
- **401 and 419** (expired token, session or CSRF token) call `refreshAuth` once, if you set it. Refresh your
  credentials in it and return `true` to retry, or `false` to give up. If several channels fail at once (for
  example after a reconnect), `refreshAuth` is called once and they share the result. A 401 after a refresh is final.
- **Everything else is not retried**, in particular **403** (your server said no), 404 and a bad response body.
  The channel receives `pusher:subscription_error` right away, with the same `status` as before.
- The whole authorization, retries included, is cut off after **25 seconds** (the platforms give up after 30), and
  each HTTP request is limited to 10 s. A retry that would not fit is skipped.

```dart
late final PusherClient pusher;
pusher = PusherClient(
  'app-key',
  PusherOptions(
    host: 'example.com',
    auth: PusherAuth(
      'https://example.com/broadcasting/auth',
      headers: {'Authorization': 'Bearer $token'},
    ),
    refreshAuth: (error) async {
      final newToken = await myApi.refreshToken(); // your own code; null if the user is logged out
      if (newToken == null) return false;
      pusher.updateAuth(PusherAuth(
        'https://example.com/broadcasting/auth',
        headers: {'Authorization': 'Bearer $newToken'},
      ));
      return true;
    },
  ),
);
```

With a custom `authorizer`, throw a `PusherAuthorizationException` with a `status` to get the same handling
(`SocketException`, `TimeoutException` and similar are treated as transient). Both options are Dart only and work
on every platform.

### Custom `authorizer`

For full control (your own API client, token refresh logic, Laravel Sanctum cookies, signing locally in tests...)
provide a `PusherAuthorizer`. It is called with the channel name and the socket id and returns a
`PusherAuthorizationData`; throw to fail the subscription.

```dart
final options = PusherOptions(
  cluster: 'mt1',
  authorizer: (String channelName, String socketId) async {
    final response = await myApi.post('/broadcasting/auth', data: {
      'socket_id': socketId,
      'channel_name': channelName,
    }); // e.g. a Dio / http client that already holds your Sanctum token
    return PusherAuthorizationData.fromJson(
      response.data as Map<String, dynamic>, // keys: auth, channel_data, shared_secret
    );
  },
);
```

### Authorization failures

If authorization fails (non-2xx response, unreachable server, invalid JSON, your authorizer throws, or neither
`auth` nor `authorizer` is configured) the channel receives a `pusher:subscription_error` event. Its `data` is a
JSON string such as `{"type":"AuthError","error":"<message>","status":403}`:

```dart
final channel = pusher.subscribe('private-orders');
channel.bind('pusher:subscription_error', (event) {
  print('could not subscribe: ${event.data}');
});
```

To retry (for example after refreshing the token with `updateAuth`), call `pusher.subscribe(name)` again. A
channel whose subscription failed is subscribed again; a healthy channel is returned as-is.

## Subscribing to channels

`subscribe` returns immediately with a `Channel` (a `PresenceChannel` for `presence-` names). Subscribing to a name
that is already subscribed returns the same object. `channel.isSubscribed` becomes `true` once the server confirms
the subscription (`pusher:subscription_succeeded`). Use `pusher.channel(name)` to look a channel up and
`pusher.channels` for all of them.

### Public channels

```dart
final channel = pusher.subscribe('my-channel');
channel.bind('my-event', (event) => print(event.data));
```

### Private channels

Need `auth` or `authorizer`.

```dart
final channel = pusher.subscribe('private-orders');
```

### Private encrypted channels

Need `auth` or `authorizer` (the response must carry `shared_secret`). Event data is decrypted for you.

```dart
final channel = pusher.subscribe('private-encrypted-orders');
```

### Presence channels

Need `auth` or `authorizer`; the authorization response must include `channel_data`.

```dart
final presence = pusher.subscribe('presence-room') as PresenceChannel;

presence.bind('pusher:subscription_succeeded', (_) {
  print('members: ${presence.memberCount}, me: ${presence.me}');
  presence.members.forEach((userId, userInfo) => print('$userId -> $userInfo'));
});
presence.bind('pusher:member_added', (event) => print('joined: ${event.userId}'));
presence.bind('pusher:member_removed', (event) => print('left: ${event.userId}'));
```

- `members` is an unmodifiable `Map<String, dynamic>` of user id to user info.
- `memberCount` is the number of members.
- `me` is the current user's id, taken from the authorization `channel_data` (or `null` if not known yet).

`channel.subscriptionCount` holds the latest `pusher:subscription_count` value, if the feature is enabled for your
Channels app.

## Binding to events

```dart
channel.bind('order-status-updated', (PusherEvent event) {
  print(event.channelName); // String?
  print(event.eventName);   // String?
  print(event.data);        // String? - the raw payload, usually JSON
  print(event.userId);      // String? - set on presence member events
});
```

Decode `data` yourself: `jsonDecode(event.data!)`.

- `bind` registers **one** callback per event name per channel; binding the same event name again replaces the
  previous callback.
- `bindGlobal(callback)` is called for **every** event on the channel (including `pusher:` events). It also keeps
  a single callback; call `unbindGlobal()` to remove it.
- `unbind(eventName)` removes the callback of that event.

```dart
channel.bindGlobal((event) => print('${event.eventName}: ${event.data}'));
channel.unbindGlobal();
await channel.unbind('order-status-updated');
```

Bindings can be added before the channel is subscribed, and survive reconnects.

Laravel note: events broadcast by class use the namespaced class name as the event name unless you override
`broadcastAs()`. With `broadcastAs()` returning `order.shipped`, bind `order.shipped` (not `.order.shipped`).

## Triggering client events

```dart
await channel.trigger('typing', {'user': 'ann'}); // sent as "client-typing"
```

Rules:

- Only on `private-` and `presence-` channels. Public and `private-encrypted-` channels cannot trigger client
  events.
- Only after the channel is subscribed (`channel.isSubscribed`, or after `pusher:subscription_succeeded`).
- Client events must be enabled for your Channels app (and on self-hosted servers).
- The event name gets a `client-` prefix if it does not have one.
- A `String` is sent as-is; any other value (`Map`, `List`, number...) is JSON-encoded.
- Breaking any of these rules throws a `PusherException` with `code == 'TRIGGER_ERROR'`.

Client events on **public channels are not possible**. That is a rule of Pusher's protocol (the server rejects them),
not a limitation of this plugin. If you need to send an event from the app to everyone on a public channel:

- use a `private-` or `presence-` channel instead and send a client event on it, or
- have the app call **your own server**, which triggers the public event through the Pusher server API (for example
  with your backend's Pusher / Laravel broadcasting library).

Never put your Pusher app secret in the app: anyone could extract it and publish to any channel.

## Connection state and errors

```dart
pusher.onConnectionStateChange((state) {
  print('${state.previousState} -> ${state.currentState}');
});
pusher.onConnectionError((error) {
  print('${error.code}: ${error.message}');
});
```

Or with streams (broadcast streams, any number of listeners):

```dart
final sub = pusher.connectionStateChanges.listen((s) => print(s.currentState));
pusher.connectionErrors.listen((e) => print(e.message));
```

State strings are upper-case on every platform: `CONNECTING`, `CONNECTED`, `DISCONNECTING`, `DISCONNECTED`,
`RECONNECTING`. `pusher.connectionState` returns the current one (`DISCONNECTED` before connecting).

`onConnectionStateChange` / `onConnectionError` keep one callback each (setting a new one replaces the old);
use the streams if you need several listeners. `ConnectionError` has `message`, `code` (for example `"4001"`) and
`exception`. Failed native calls are also reported here.

## Socket ID

```dart
final socketId = pusher.socketId; // or pusher.getSocketId(); null unless connected
```

Send it to your server (for example in the `X-Socket-ID` header) to exclude the sender from a broadcast.

## Self-hosted servers

> **Using Laravel?** See the [Laravel guide](doc/laravel.md): Reverb and Sanctum setup, channel and event names,
> presence, whispers, and a checklist for 403s and missing events, tested against Laravel 12 with Reverb.

Point the client at your server with `host` (bare hostname), the port, and `encrypted`. Do not set `cluster`.

```dart
// soketi / Laravel Reverb / laravel-websockets without TLS
final pusher = PusherClient(
  'app-key',
  PusherOptions(
    host: 'example.com',
    wsPort: 6001,
    encrypted: false,
    auth: PusherAuth('http://example.com/broadcasting/auth',
        headers: {'Authorization': 'Bearer $token'}),
  ),
);
```

With TLS, use `encrypted: true` (the default) and `wssPort`, e.g. `PusherOptions(host: 'ws.example.com', wssPort: 443)`.
Laravel Reverb listens on port 8080 by default; soketi and laravel-websockets on 6001.

If a reverse proxy serves the websocket under a path prefix, set `path` (not part of `host`):

```dart
// wss://example.com/ws/app/app-key
PusherOptions(host: 'example.com', path: '/ws')
```

When you run the server on your development machine and the app on the **Android emulator**, the host machine is
reachable as `10.0.2.2` (use `host: '10.0.2.2'`); on the iOS simulator and on macOS use `localhost`. On a real
device use your machine's LAN IP or a real domain.

For self-signed or private-CA certificates see [Private or self-signed certificates](#private-or-self-signed-certificates)
below. In development you can also use plain `ws://`.

Plain `http://` auth endpoints on Android: Android 9+ blocks cleartext HTTP by default, which also applies to the
plugin's Dart-side authorization request. For local development allow it, e.g. in
`android/app/src/debug/AndroidManifest.xml`:

```xml
<application android:usesCleartextTraffic="true" />
```

Servers that omit `data` from subscription confirmations: the Pusher protocol always sends
`"data"` with `pusher_internal:subscription_succeeded`, but some compatible servers (for example soketi 1.x and
laravel-websockets) leave it out for public and private channels.

- iOS / macOS: handled by the plugin. (pusher-websocket-swift would otherwise never report
  `pusher:subscription_succeeded`, which is why such setups "worked on Android but not on iOS" in 2.x.)
- Android: public, private and presence channels work. **Private-encrypted** channels crash inside
  pusher-websocket-java when such a server confirms the subscription (an upstream library bug), so use encrypted
  channels only with servers that include `data` (such as Pusher Channels).

### Private or self-signed certificates

If your TLS server uses a certificate that is not signed by a publicly trusted CA, the connection is rejected by
default. On Android the websocket fails with `CertPathValidatorException: Trust anchor for certification path not
found`.

First check the basics:

- The server must send its **full certificate chain**. A missing intermediate certificate is a common cause of this
  error, even on public servers.
- The certificate must cover the host name or IP address you connect to (its `subjectAltName`).

If the chain is complete and you use a private CA, **two separate settings are needed on Android**, because the
websocket and the authorization request use different trust stores.

**1. The websocket (Android).** Put your CA certificate (PEM) in `android/app/src/main/res/raw/my_ca.pem`, create
`android/app/src/main/res/xml/network_security_config.xml`:

```xml
<?xml version="1.0" encoding="utf-8"?>
<network-security-config>
    <domain-config>
        <domain includeSubdomains="true">ws.example.com</domain>
        <trust-anchors>
            <certificates src="system"/>
            <certificates src="@raw/my_ca"/>
        </trust-anchors>
    </domain-config>
</network-security-config>
```

and reference it from the `<application>` tag in `android/app/src/main/AndroidManifest.xml`:

```xml
<application android:networkSecurityConfig="@xml/network_security_config" ...>
```

Once a `networkSecurityConfig` is present it controls the cleartext settings too on modern Android. If you also need
plain `ws://` / `http://` to some hosts, set `cleartextTrafficPermitted` in that file.

**2. The authorization request and your own `dart:io` calls.** `PusherAuth` makes its request with `dart:io`, which
does not use the Android network security config. Add the CA to Dart's default security context before you create the
client. Declare the CA as an asset in `pubspec.yaml`:

```yaml
flutter:
  assets:
    - assets/my_ca.pem
```

```dart
import 'dart:io';

import 'package:flutter/services.dart' show rootBundle;
import 'package:pusher_client/pusher_client.dart';

Future<PusherClient> createClient() async {
  final pem = await rootBundle.load('assets/my_ca.pem');
  SecurityContext.defaultContext.setTrustedCertificatesBytes(
    pem.buffer.asUint8List(pem.offsetInBytes, pem.lengthInBytes),
  );

  return PusherClient(
    'app-key',
    PusherOptions(
      host: 'ws.example.com',
      wssPort: 443,
      auth: PusherAuth('https://ws.example.com/broadcasting/auth'),
    ),
  );
}
```

These two settings were verified on an Android 15 emulator with pusher_client 3.0.1, a private CA and a TLS soketi
server: without them the websocket failed with the error above, the network security config fixed the websocket, and
adding the CA to `SecurityContext` fixed the Dart authorization request (the network security config did not change
that request's result). `HttpOverrides` does not affect the Android websocket.

**Windows.** The websocket uses `dart:io` too, so step 2 alone should be enough. This follows from the
implementation; it has not been tested.

**Linux.** Same as Windows: the websocket uses `dart:io`, so step 2 alone should be enough (untested).

**iOS and macOS** use the system trust store: the CA must be installed on the device or Mac and trusted there.

Do not use `badCertificateCallback` that always returns `true` in production: it turns TLS verification off, so
anyone on the network can impersonate your server.

## Background and lock screen

Channels is a websocket service. iOS suspends apps shortly after the device is locked or the app is backgrounded, and
the socket is closed or silently dies. Events sent to your channels while the app is suspended **cannot be
delivered over the websocket and are not replayed** when the app returns. For events that must reach a locked or
backgrounded device, use push notifications (FCM / APNs).

What you can do is get the connection back quickly when the user returns. Set `reconnectOnResume: true`: when the app
comes back to the foreground, a disconnected client connects again, and a connected client that was in the
background for at least 5 seconds reconnects (the OS may have killed the socket without telling the app). If you
called `disconnect()` yourself the client stays disconnected. Other states are left alone.

Subscriptions are renewed on reconnect, so refetch whatever you may have missed when `pusher:subscription_succeeded`
fires again:

```dart
final pusher = PusherClient(
  'YOUR_APP_KEY',
  const PusherOptions(cluster: 'mt1', reconnectOnResume: true),
);

final channel = pusher.subscribe('orders');
channel.bind('pusher:subscription_succeeded', (PusherEvent event) {
  // Fires on the first subscribe and after every reconnect.
  refetchOrders();
});
channel.bind('order-updated', (PusherEvent event) {
  print(event.data);
});

Future<void> refetchOrders() async {
  // Load the current state from your API.
}
```

## Errors from a missing plugin (`MISSING_PLUGIN`)

If the native side of the plugin is not part of the running app, the failure is reported as a `PusherException` /
`ConnectionError` with the code `MISSING_PLUGIN` instead of a raw `MissingPluginException`. During connect and other
background work it arrives through `onConnectionError`; `disconnect()`, `unsubscribe()` and `trigger()` throw a
`PusherException` with that code.

The fix is to **stop the app completely and rebuild it** (`flutter run` again; `flutter clean` if it persists). Hot
reload and hot restart do not load newly added native code. If it still happens after a rebuild, check that the
platform you run on is one the plugin supports (Android, iOS, macOS, Windows, Linux, web).

## Logging

`enableLogging` is `false` by default. Pass `enableLogging: true` to log plugin and native activity (visible in
`flutter run` output, logcat and the browser console). On Windows and Linux (and any platform using the Dart implementation)
logs go through `dart:developer`, so they show up in `flutter run` output and DevTools.

## Platform limitations

- **Web ignores `maxReconnectionAttempts` and `maxReconnectGapInSeconds`**; pusher-js manages reconnection itself.
- **`pusher:decryption_error` is not emitted on web.**
- **No delivery in the background.** Channels is a websocket service: when the OS suspends or kills your app
  (backgrounded on iOS, device locked, app terminated) the socket is closed and events are not delivered or
  replayed later. Use push notifications (FCM / APNs) for those, and `reconnectOnResume: true` to restore the
  connection promptly when the user returns. See [Background and lock screen](#background-and-lock-screen).
- Client events can only be sent on private and presence channels (a Pusher protocol rule, not a plugin limitation).

## Troubleshooting

- **`MISSING_PLUGIN` error / `MissingPluginException(No implementation found for method init ...)`** - the native
  side of the plugin was not part of the running app, for example because you added the plugin and only hot
  reloaded or restarted. Stop the app completely and rebuild (`flutter run` again; if it persists, `flutter clean`).
  See [Errors from a missing plugin](#errors-from-a-missing-plugin-missing_plugin).
- **"App key ... not in this cluster. Did you forget to specify the cluster?" (error code 4001)** - the client is
  talking to Pusher Channels cloud with the wrong cluster, or to a self-hosted server it did not intend to. Set the
  correct `cluster`, or set `host` (and `wsPort`/`wssPort`/`encrypted`) for self-hosted servers.
- **Failing to connect to `localhost` / `::1` port 80** - neither `host` nor `cluster` was set.
- **`ArgumentError` for `options.host`** - pass only the hostname (`example.com`), not a URL. Put a path prefix in `path` and the port in `wsPort`/`wssPort`.
- **Private/presence subscription fails** - bind `pusher:subscription_error` and read `event.data`; it contains the
  server's status and message. Check the auth URL is complete (with `https://`), that it returns JSON with `auth`,
  and that your bearer token is current (`updateAuth`).
- **Events are not received** - the event name must match exactly what the server sends. With Laravel, set
  `broadcastAs()` or bind the full namespaced class name.
- **Android: `CertPathValidatorException: Trust anchor for certification path not found`** - the server presents a
  certificate Android does not trust. Make sure it sends the full chain (including intermediates); for a private CA
  follow [Private or self-signed certificates](#private-or-self-signed-certificates). Dart's `HttpOverrides` does not
  affect the Android websocket.
- **Android release build crashes** - make sure you are on 3.x; the consumer ProGuard rules are included.
- **Events stop or are missed when the app is in the background or the device is locked** - see
  [Background and lock screen](#background-and-lock-screen) (`reconnectOnResume`, push notifications).
- **Client events on a public channel fail** - not possible in Pusher's protocol; see
  [Triggering client events](#triggering-client-events).

## Migrating from 2.x

3.0.0 has breaking changes (no singleton, logging off by default, authorization done in Dart, new minimum
platform versions...). See [MIGRATION.md](MIGRATION.md).
