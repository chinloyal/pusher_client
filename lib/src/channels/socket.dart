import 'dart:io';

/// The minimal WebSocket surface the Pusher connection needs, so tests can
/// replace it. Implementations must call [listen]'s callbacks at most once
/// per event and [onClosed] exactly once.
abstract class PusherSocket {
  /// Starts delivering frames. Frames received before the call must be
  /// buffered and delivered to [onMessage] afterwards. A text frame is a
  /// `String`; anything else (binary) is passed through unchanged.
  void listen({
    required void Function(Object? message) onMessage,
    required void Function(int? closeCode, String? closeReason) onClosed,
  });

  /// Sends a text frame.
  void send(String data);

  /// Starts the close handshake. Never waits for it.
  void close([int? code, String? reason]);
}

/// Opens a socket to [url]; completes when the WebSocket is open.
typedef SocketConnector = Future<PusherSocket> Function(Uri url);

/// The default connector: `dart:io` [WebSocket] over a **new** [HttpClient]
/// per attempt (so `HttpOverrides` and proxy settings apply). The client is
/// closed when the attempt fails or the socket ends.
Future<PusherSocket> connectWebSocket(Uri url) async {
  final client = HttpClient();
  try {
    final ws = await WebSocket.connect(url.toString(), customClient: client);
    return _IoSocket(ws, client);
  } catch (_) {
    client.close(force: true);
    rethrow;
  }
}

class _IoSocket implements PusherSocket {
  _IoSocket(this._ws, this._client) {
    _ws.listen(
      _onData,
      onError: (Object _) => _finish(null, null),
      onDone: () => _finish(_ws.closeCode, _ws.closeReason),
      cancelOnError: true,
    );
  }

  final WebSocket _ws;
  final HttpClient _client;
  void Function(Object? message)? _onMessage;
  void Function(int? closeCode, String? closeReason)? _onClosed;
  final List<Object?> _buffer = [];
  bool _finished = false;
  bool _closedDelivered = false;
  int? _code;
  String? _reason;

  @override
  void listen({
    required void Function(Object? message) onMessage,
    required void Function(int? closeCode, String? closeReason) onClosed,
  }) {
    _onMessage = onMessage;
    _onClosed = onClosed;
    final pending = List<Object?>.of(_buffer);
    _buffer.clear();
    pending.forEach(onMessage);
    _deliverClosed();
  }

  void _onData(Object? data) {
    final handler = _onMessage;
    if (handler == null) {
      _buffer.add(data);
    } else {
      handler(data);
    }
  }

  void _finish(int? code, String? reason) {
    if (_finished) return;
    _finished = true;
    _code = code;
    _reason = reason;
    _client.close(force: true);
    _deliverClosed();
  }

  void _deliverClosed() {
    final handler = _onClosed;
    if (!_finished || handler == null || _closedDelivered) return;
    _closedDelivered = true;
    handler(_code, _reason);
  }

  @override
  void send(String data) => _ws.add(data);

  @override
  void close([int? code, String? reason]) {
    try {
      _ws.close(code, reason).then<void>((_) {}, onError: (Object _) {});
    } catch (_) {}
    // The owner no longer cares about this socket: never call back. The
    // HttpClient is released when the close handshake ends (dart:io destroys
    // the socket itself if the peer does not answer).
    _closedDelivered = true;
    _onMessage = (_) {};
  }
}
