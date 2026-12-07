# Using pusher_client with Laravel

This guide connects a Flutter app to a Laravel backend that broadcasts with
[Laravel Reverb](https://laravel.com/docs/12.x/reverb) (or Pusher Channels),
authorizes private and presence channels with Laravel Sanctum tokens, and
receives events in Dart.

Most failures people hit (403s, silent channels, events that never arrive) come
from four things: the wrong auth route, a missing `Accept: application/json`
header, the wrong channel prefix, and the wrong event name. Each is covered below
with the exact error you will see.

## What was tested

Every step marked "tested" was run against a real app, not written from memory.

| Component | Version |
|---|---|
| PHP | 8.4.13 |
| Laravel | 12.75.0 (`composer create-project "laravel/laravel:^12.0"`) |
| Laravel Reverb | 1.14.0 |
| Laravel Sanctum | 4.5.0 |
| Database | SQLite |
| Flutter | 3.44.0, `flutter test integration_test -d macos` |
| pusher_client | 3.2.0 on macOS (native PusherSwift, and the pure Dart implementation where noted) |

Not tested: Laravel 11, Laravel 13, Pusher Channels cloud, TLS/wss, Android and iOS
devices, Sanctum cookie (SPA) auth. Anything in those areas below is labelled
"from the docs" and was not run.

Note: running `composer create-project laravel/laravel` today installs Laravel 13.
The commands below were run on 12.x; pin `^12.0` if you want the same result.

## Server setup

### 1. Install Sanctum and broadcasting (tested)

```bash
composer create-project "laravel/laravel:^12.0" app
cd app

php artisan install:api                   # Sanctum, personal_access_tokens migration
php artisan install:broadcasting --reverb # Reverb, config/broadcasting.php, config/reverb.php, routes/channels.php
```

`install:broadcasting --reverb` creates `config/broadcasting.php`, `config/reverb.php`
and `routes/channels.php`, installs `laravel/reverb`, and writes the `REVERB_*`
values and `BROADCAST_CONNECTION=reverb` to `.env`. It also tries to install Node
packages for Echo; on a machine without a terminal that last step fails with
`TTY mode requires /dev/tty to be read/writable`, which does not matter for a
Flutter client (everything else was already installed). Use SQLite or any database
you like, then `php artisan migrate`.

Add the `HasApiTokens` trait to `app/Models/User.php`:

```php
use Laravel\Sanctum\HasApiTokens;

class User extends Authenticatable
{
    use HasApiTokens, HasFactory, Notifiable;
}
```

### 2. `.env` values the Flutter app needs (tested)

```ini
BROADCAST_CONNECTION=reverb

REVERB_APP_ID=926103
REVERB_APP_KEY=teo972908eofn1m4dwgo      # the key you give to PusherClient
REVERB_APP_SECRET=aqwjgsuorc4f7sdkrzl3   # never put this in the app
REVERB_HOST="localhost"
REVERB_PORT=8080
REVERB_SCHEME=http
```

`REVERB_APP_KEY` is the first argument of `PusherClient`. The secret stays on the
server. `REVERB_HOST`, `REVERB_PORT` and `REVERB_SCHEME` tell Laravel where to send
broadcasts, and, when your Reverb server is reachable at that address, are also what
the app connects to. The Reverb process itself listens on `REVERB_SERVER_HOST` /
`REVERB_SERVER_PORT` (default `0.0.0.0:8080`); those are a different pair. See
[Production](#production).

### 3. Register the broadcasting auth route with Sanctum (tested)

After `install:broadcasting`, `bootstrap/app.php` registers
`channels: __DIR__.'/../routes/channels.php'` inside `withRouting(...)`. Remove that
line and call `withBroadcasting` instead, so the auth endpoint is
`/api/broadcasting/auth` and is protected by `auth:sanctum`:

```php
return Application::configure(basePath: dirname(__DIR__))
    ->withRouting(
        web: __DIR__.'/../routes/web.php',
        api: __DIR__.'/../routes/api.php',
        commands: __DIR__.'/../routes/console.php',
        health: '/up',
    )
    ->withBroadcasting(
        __DIR__.'/../routes/channels.php',
        ['prefix' => 'api', 'middleware' => ['api', 'auth:sanctum']],
    )
    // ->withMiddleware(...) / ->withExceptions(...)
    ->create();
```

`php artisan route:list --path=broadcasting` then shows
`GET|POST|HEAD api/broadcasting/auth`. With the default registration the route
is `/broadcasting/auth` and uses the `web` middleware group (session cookies), which a
bearer token does not satisfy. That default is from the generated file and the
Sanctum docs; the failure itself was not run.

Laravel 11: not tested, and the 12.x docs do not list any differences for these steps.
Check that your 11.x app has the `install:broadcasting` command and `withBroadcasting`
(`php artisan list install`); if not, update Laravel 11 to its latest minor first.

### 4. Authorize channels in `routes/channels.php` (tested)

```php
<?php

use App\Models\User;
use Illuminate\Support\Facades\Broadcast;

// Subscribed from Flutter as "private-orders.1".
Broadcast::channel('orders.{id}', function (User $user, int $id) {
    // Replace with your real rule, e.g. $user->orders()->whereKey($id)->exists()
    return $user->id === $id || $id === 1;
});

// Subscribed from Flutter as "presence-chat.1".
Broadcast::channel('chat.{room}', function (User $user, string $room) {
    // Returning an array authorizes the user; it becomes the member's user_info.
    return ['id' => $user->id, 'name' => $user->name];
});
```

Do not write the `private-` or `presence-` prefix here. Laravel adds it when it sends
the event and strips it when it checks the callback.

### 5. An event (tested)

```php
<?php

namespace App\Events;

use Illuminate\Broadcasting\InteractsWithSockets;
use Illuminate\Broadcasting\PrivateChannel;
use Illuminate\Contracts\Broadcasting\ShouldBroadcastNow;
use Illuminate\Foundation\Events\Dispatchable;

class OrderUpdated implements ShouldBroadcastNow
{
    use Dispatchable, InteractsWithSockets;

    public function __construct(public int $orderId, public string $status) {}

    public function broadcastOn(): array
    {
        return [new PrivateChannel('orders.'.$this->orderId)];
    }

    public function broadcastAs(): string
    {
        return 'order.updated';
    }

    public function broadcastWith(): array
    {
        return ['id' => $this->orderId, 'status' => $this->status];
    }
}
```

`ShouldBroadcastNow` sends the event immediately. With `ShouldBroadcast` the event is
queued, so a queue worker (`php artisan queue:work`) must be running or nothing is
sent; "events never arrive" is often just a missing worker. Fire it with
`event(new OrderUpdated(1, 'shipped'));` (tinker, a controller, a job).

### 6. Create a token and run the servers (tested)

```php
$token = $user->createToken('flutter')->plainTextToken;   // "1|qaLXBK..."
```

Return that string from your login endpoint (the Sanctum docs have a
`/sanctum/token` example for mobile apps). The app sends it as `Bearer <token>`.

```bash
php artisan reverb:start            # 0.0.0.0:8080; add --debug to see every frame
php artisan serve                   # http://127.0.0.1:8000
```

If 8080 or 8000 is taken, use `--port=` on both commands (and set `REVERB_PORT`
and the auth URL to match).

## Flutter setup

All the Dart below compiles against this repository (checked with `flutter analyze`).

```dart
import 'package:pusher_client/pusher_client.dart';

// From .env: REVERB_APP_KEY, REVERB_HOST, REVERB_PORT.
const reverbAppKey = 'teo972908eofn1m4dwgo';
const reverbHost = 'localhost'; // bare host name, no scheme, port or path
const reverbPort = 8080;
const apiBase = 'http://localhost:8000';

/// Authorization for Laravel's /api/broadcasting/auth with a Sanctum token.
PusherAuth laravelAuth(String token) => PusherAuth(
      '$apiBase/api/broadcasting/auth',
      headers: {
        'Authorization': 'Bearer $token',
        'Accept': 'application/json',
      },
    );

PusherOptions reverbOptions(String token) => PusherOptions(
      host: reverbHost,
      wsPort: reverbPort,
      wssPort: reverbPort,
      encrypted: false, // true (the default) when Reverb is served over TLS
      auth: laravelAuth(token),
    );

PusherClient createPusher(String token) =>
    PusherClient(reverbAppKey, reverbOptions(token), autoConnect: false);
```

```dart
final pusher = createPusher(token);
await pusher.connect();
```

Why each piece is there (tested):

* `host` / `wsPort` / `encrypted: false` connect to `ws://localhost:8080`. Do not set
  `cluster`; it is only for Pusher Channels cloud.
* `Authorization: Bearer ...` is what `auth:sanctum` reads.
* `Accept: application/json` makes Laravel answer auth failures with JSON (401 or 403)
  instead of trying to redirect to a login page. Without it a bad token gives a 500.
  See [the checklist](#403--not-receiving-events-checklist).
* The auth body is sent form-encoded (`socket_id=...&channel_name=...`), which
  Laravel accepts. You may add `'Content-Type': 'application/json'` to send JSON
  instead; Laravel accepted that too.
* The auth URL needs the scheme (`http://` / `https://`).

### After login, and when the token changes

Create the client after you have a token, or call `updateAuth` when it changes. It
applies to every authorization request from then on.

```dart
void onTokenChanged(PusherClient pusher, String newToken) {
  pusher.updateAuth(laravelAuth(newToken));
}
```

A channel whose authorization failed is not retried by itself. After `updateAuth`,
call `pusher.subscribe(sameName)` again (tested, see (f) below). On logout call
`await pusher.dispose()` and create a new client for the next user, so the old user's
subscriptions and token are gone.

### Cookie / SPA authentication (from the docs, not tested)

`PusherAuth` only sends the headers you give it. Sanctum's cookie mode needs a cookie
jar, a CSRF token and an `Origin` or `Referer` header, which is the job of your own
HTTP client. Use an `authorizer` that posts to `/api/broadcasting/auth` through that
client and returns the JSON:

```dart
import 'package:pusher_client/pusher_client.dart';

PusherOptions cookieOptions(
  Future<Map<String, dynamic>> Function(String path, Map<String, String> body)
      postJson,
) =>
    PusherOptions(
      host: 'localhost',
      wsPort: 8080,
      encrypted: false,
      authorizer: (String channelName, String socketId) async {
        final json = await postJson('/api/broadcasting/auth', {
          'socket_id': socketId,
          'channel_name': channelName,
        });
        return PusherAuthorizationData.fromJson(json);
      },
    );
```

For a native app a Sanctum bearer token is simpler.

### Pusher Channels cloud instead of Reverb (from the docs, not tested)

Set `BROADCAST_CONNECTION=pusher` and the `PUSHER_APP_*` values in `.env`
(`php artisan install:broadcasting --pusher`). The route and the `withBroadcasting`
setup do not change. In Dart, use `cluster` and drop `host`, the ports and
`encrypted`:

```dart
import 'package:pusher_client/pusher_client.dart';

PusherClient createCloudPusher(String token) => PusherClient(
      'YOUR_PUSHER_APP_KEY',
      PusherOptions(
        cluster: 'mt1',
        auth: PusherAuth(
          'https://api.example.com/api/broadcasting/auth',
          headers: {
            'Authorization': 'Bearer $token',
            'Accept': 'application/json',
          },
        ),
      ),
    );
```

## Listening

### Channel names

| Laravel | Flutter |
|---|---|
| `new Channel('news')` | `subscribe('news')` |
| `new PrivateChannel('orders.1')` | `subscribe('private-orders.1')` |
| `new PresenceChannel('chat.1')` | `subscribe('presence-chat.1')` |
| `Broadcast::channel('orders.{id}', ...)` | no prefix in `channels.php` |

The prefix is mandatory in Flutter. If you subscribe to `orders.1` instead of
`private-orders.1`, Reverb treats it as a public channel: the subscription succeeds,
no authorization is requested for it, and the events sent to `private-orders.1` never
arrive. There is no error. (Tested: `isSubscribed` was `true`, only
`pusher:subscription_succeeded` was received, and a fired `order.updated` was not
delivered.) Likewise `subscribe('chat.1')` returns a plain `Channel`, not a
`PresenceChannel`.

### Private channel and event names (tested)

```dart
import 'dart:convert';

import 'package:pusher_client/pusher_client.dart';

void listenToOrders(PusherClient pusher) {
  final orders = pusher.subscribe('private-orders.1');

  // Laravel: broadcastAs() returns 'order.updated'. Bind that, with no leading dot.
  orders.bind('order.updated', (PusherEvent event) {
    final data = jsonDecode(event.data!) as Map<String, dynamic>;
    print('order ${data['id']} is now ${data['status']}');
  });

  // No broadcastAs(): the name is the fully qualified class name.
  orders.bind(r'App\Events\OrderShipped', (PusherEvent event) {
    print('shipped: ${event.data}');
  });

  orders.bind('pusher:subscription_error', (PusherEvent event) {
    print('subscription failed: ${event.data}');
  });
}
```

What was received (tested, Reverb 1.14.0):

* With `broadcastAs()` returning `order.updated` and `broadcastWith()` returning
  `['id' => 1, 'status' => 'shipped']`: `eventName == 'order.updated'`,
  `channelName == 'private-orders.1'`, `data == '{"id":1,"status":"shipped"}'`.
* A second event without `broadcastAs()` and without `broadcastWith()`:
  `eventName == r'App\Events\OrderShipped'` (single backslashes, so use a raw string
  in Dart), `data == '{"orderId":1,"carrier":"DHL"}'`. Without `broadcastWith()` Laravel
  sends the event's public properties.
* `event.data` is always a `String?`; decode it with `jsonDecode`.

Laravel Echo needs a leading dot for custom names (`.listen('.order.updated')`). That
dot is an Echo convention only. pusher_client binds the raw event name, so there is
no dot.

Use `bindGlobal` when in doubt. It prints every event name that actually arrives:

```dart
import 'package:pusher_client/pusher_client.dart';

void debugChannel(Channel channel) {
  channel.bindGlobal((PusherEvent e) => print('${e.eventName}: ${e.data}'));
}
```

### Presence channels and members (tested)

```dart
import 'package:pusher_client/pusher_client.dart';

void joinChat(PusherClient pusher) {
  final chat = pusher.subscribe('presence-chat.1') as PresenceChannel;

  chat.bind('pusher:subscription_succeeded', (_) {
    print('me: ${chat.me}, members: ${chat.memberCount}');
    chat.members.forEach((id, info) => print('$id -> $info'));
  });
  chat.bind('pusher:member_added', (e) => print('joined: ${e.userId}'));
  chat.bind('pusher:member_removed', (e) => print('left: ${e.userId}'));
}
```

With the `chat.{room}` callback above, user Ann (id 1) subscribing first saw
`members == {1: {id: 1, name: Ann}}`, `memberCount == 1` and `me == '1'`. When Bob
(id 2) joined, Bob saw `{1: {id: 1, name: Ann}, 2: {id: 2, name: Bob}}` and
`me == '2'`, and Ann received `pusher:member_added` with `userId == '2'` and
`data == '{"user_id":"2","user_info":{"id":2,"name":"Bob"}}'`.
Member ids are strings in Dart. `user_info` is whatever array your callback returned.

## Whispers

Laravel Echo's `whisper` is a Pusher client event. In Dart it is `channel.trigger`,
and the receiver binds the event name with a `client-` prefix:

```dart
import 'package:pusher_client/pusher_client.dart';

Future<void> typingDemo(PusherClient pusher) async {
  final chat = pusher.subscribe('presence-chat.1') as PresenceChannel;

  // Receiving (Echo: listenForWhisper('typing', ...)).
  chat.bind('client-typing', (PusherEvent e) {
    print('${e.userId} is typing: ${e.data}');
  });

  // Sending (Echo: whisper('typing', {...})). Wait until subscribed.
  await Future<void>.delayed(const Duration(seconds: 1));
  if (chat.isSubscribed) {
    await chat.trigger('typing', {'name': 'Ann'});
  }
}
```

Tested behaviour:

* Client events are on by default in Reverb: `accept_client_events_from` is `members`
  in `config/reverb.php` (env `REVERB_APP_ACCEPT_CLIENT_EVENTS_FROM`). Ann whispering
  on `presence-chat.1` reached Bob as `client-typing` with
  `data == '{"name":"Ann"}'` and `userId == '1'`.
* The sender must be a member of the channel, and the channel must be private or
  presence. Public and `private-encrypted-` channels cannot send client events.
* Reverb requires the data to be a JSON object or array. A `String` or a number is
  rejected on the server and nothing reaches the other client. `trigger` itself does not
  throw; the rejection arrives through `onConnectionError` as code `4200`,
  "Invalid message format" (tested with 3.2.0 on macOS, with both the native and the pure
  Dart implementation). Reverb's log shows `The data field must be an array`. Always send
  a `Map` or `List`. An empty map arrives
  as `[]` (PHP turns the empty object into an empty array).
* Calling `trigger` before the channel is subscribed throws
  `PusherException(TRIGGER_ERROR: Cannot trigger a client event before private-chat.99 is subscribed.)`.
* `private-chat.1` also matched the `chat.{room}` callback and subscribed. I did not get
  a clean whisper test on a private channel (my attempt used a `String`, which Reverb
  rejects, see above), so whispers on private channels are untested.
* Disabled: with `REVERB_APP_ACCEPT_CLIENT_EVENTS_FROM=none` (Reverb restarted), `trigger`
  completes without throwing and Bob receives nothing. Reverb answers with a
  `pusher:error`, which arrives through `onConnectionError` as code `4301`, "The app does
  not have client messaging enabled." (tested with 3.2.0 on macOS, native and pure Dart).
  Before 3.2.0 this error was lost on iOS and macOS, because Reverb sends the error's
  `data` as a JSON string. Accepted values are `all`, `members`, `none`.

## Production

### TLS (wss) behind a reverse proxy (from the docs, not tested)

Reverb normally runs on a private port and your web server proxies it. Laravel's
Reverb docs show the proxy and the variables:

```ini
# Reverb process:
REVERB_SERVER_HOST=0.0.0.0
REVERB_SERVER_PORT=8080

# What clients (and Laravel's broadcast calls) use:
REVERB_HOST=ws.example.com
REVERB_PORT=443
REVERB_SCHEME=https
```

The proxy must pass WebSocket upgrades (`Upgrade` / `Connection: Upgrade`, HTTP/1.1)
and serve both `/app` (sockets) and `/apps` (Laravel's broadcast API). Then in Dart:

```dart
import 'package:pusher_client/pusher_client.dart';

PusherOptions productionOptions(String token) => PusherOptions(
      host: 'ws.example.com',
      wssPort: 443,
      encrypted: true,
      auth: PusherAuth(
        'https://api.example.com/api/broadcasting/auth',
        headers: {
          'Authorization': 'Bearer $token',
          'Accept': 'application/json',
        },
      ),
    );
```

`allowed_origins` in `config/reverb.php` (default `['*']`, as generated) is checked
against the `Origin` header. Browsers send one; check how your native targets behave
before tightening it, because a rejected origin looks like a failed connection. For
self-signed certificates see the README section "Private or self-signed certificates".

### Local development hosts

| Where the app runs | `host` for Reverb | Auth URL host |
|---|---|---|
| macOS desktop, iOS simulator | `localhost` | `localhost` (macOS tested) |
| Android emulator | `10.0.2.2` | `10.0.2.2` |
| Physical device | your computer's LAN IP | your computer's LAN IP |

`php artisan serve` listens on `127.0.0.1` only. For a physical device use
`php artisan serve --host=0.0.0.0`. Reverb already binds `0.0.0.0`.

Android 9+ blocks cleartext HTTP by default. That also blocks the plugin's
`http://` auth request, so for local development add
`<application android:usesCleartextTraffic="true" />` to
`android/app/src/debug/AndroidManifest.xml` (debug builds only). Not tested here.

## Reverb behind a reverse proxy on a sub-path

If your proxy serves Reverb under a prefix such as `https://example.com/ws`, tell
Reverb about the prefix. Reverb has its own setting for this: `servers.reverb.path` in
`config/reverb.php`, env `REVERB_SERVER_PATH`. Tested: with `REVERB_SERVER_PATH=ws`,
Reverb answered a WebSocket upgrade at `/ws/app/<key>` with `101 Switching Protocols`
and `/app/<key>` with `404 Not found.`; the REST API moved to `/ws/apps/...`
(`401` instead of `404`, i.e. it exists and wants a signature). I did not test Laravel's
own broadcast calls against a path.

pusher_client 3.2.0 adds `PusherOptions(path: '/your-prefix')`, which inserts the
prefix before `/app/<key>`, so the client connects to `/your-prefix/app/<key>`.
Tested against Reverb 1.14 with `REVERB_SERVER_PATH=ws` on macOS (native and pure Dart):
with `path: '/ws'` the client connected and subscribed to a private channel with Sanctum
auth; without `path` the connection was refused (HTTP 404) and ended `DISCONNECTED`.

```dart
// Requires pusher_client 3.2.0 or later.
PusherOptions(
  host: 'example.com',
  wssPort: 443,
  encrypted: true,
  path: '/ws',
);
```

Use the same prefix on both sides. If the proxy strips the prefix before forwarding,
leave `REVERB_SERVER_PATH` empty and set only the client's `path`; if it forwards the
prefix unchanged, set both.

## 403 / not receiving events checklist

Bind `pusher:subscription_error` and print `event.data`; the real status and body are
in it. Everything below was observed.

1. **`status` 401, `Unauthenticated.`** The token is wrong, expired, revoked or missing.

   ```
   {"error":"Authorization request failed with status 401: {\"message\":\"Unauthenticated.\"}","status":401,"type":"AuthError"}
   ```

   A bad bearer token is a 401, not a 403. Fix: log in again, `updateAuth` with the
   new token, then `pusher.subscribe(sameName)` again. Tested: that sequence
   subscribed successfully and the next event arrived.
   To refresh the token automatically, set `PusherOptions.refreshAuth`: it runs on a 401 or 419, calls `updateAuth`, and the authorization is retried once.

2. **`status` 403.** Authentication worked but your `Broadcast::channel` callback
   returned `false`/`null` (wrong user, wrong id) or the channel has no callback.

   ```
   {"error":"Authorization request failed with status 403: {...\"exception\": \"Symfony\\Component\\HttpKernel\\Exception\\AccessDeniedHttpException\"...","status":403,"type":"AuthError"}
   ```

   With `APP_DEBUG=true` the body contains a long stack trace; with debug off it is a
   short JSON message. Check the callback and the id in the channel name.

3. **`status` 500 and an HTML page in the error text** (starts with `<!DOCTYPE html>`).
   You forgot `Accept: application/json`. On an auth failure Laravel then tries to
   redirect to a `login` route, which an API app does not have: the Laravel log says
   `Route [login] not defined.` Tested with a bad token and no Accept header. Fix: add
   `'Accept': 'application/json'`. (A valid token without the header still worked in
   my run; the header only changes how failures look. Send it always.)

4. **404 on the auth URL** (not run, from reading the generated files). You did not call `withBroadcasting` (the route is then
   `/broadcasting/auth`, not `/api/broadcasting/auth`), or the URL has no `/api`
   prefix. Run `php artisan route:list --path=broadcasting`.

5. **No error, subscribed, but no events.** Work through these in order:
   * Channel prefix. `orders.1` is a public channel; use `private-orders.1`
     (see [Listening](#listening)).
   * Event name. Use `channel.bindGlobal` and print `eventName`. Without
     `broadcastAs()` it is `App\Events\OrderShipped`; with it, exactly that string,
     with no leading dot.
   * Queue. If the event implements `ShouldBroadcast` (not `...Now`), run
     `php artisan queue:work`.
   * `BROADCAST_CONNECTION` is `reverb` (not `log` or `null`), and Laravel can reach
     the Reverb host/port in `.env`. Run `php artisan reverb:start --debug` to watch
     frames arrive.
   * The channel name in `broadcastOn()` matches: `new PrivateChannel('orders.1')` is
     `private-orders.1`.
   * `toOthers()` (from the Laravel docs, not tested): `broadcast(...)->toOthers()` skips
     the connection whose id the HTTP request sent in an `X-Socket-ID` header. If your
     app sends that header (`pusher.socketId` holds the id), it will not get its own
     events back.

6. **Connection never reaches `CONNECTED`.** Check `host` is a bare host name, the port
   is Reverb's listening port (default 8080), and `encrypted` matches `ws` or `wss`. The
   key must be `REVERB_APP_KEY` (not tested with a wrong key). Use
   `pusher.onConnectionError` to read the error.

7. **Whisper does nothing.** Listen to `onConnectionError`: code `4200` means the payload
   was not a `Map` or `List`, and `4301` means client events are disabled
   (`accept_client_events_from`). Also make sure you are a subscribed member of a private
   or presence channel. See [Whispers](#whispers).
