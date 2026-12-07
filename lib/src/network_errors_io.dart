import 'dart:io' show HandshakeException, SocketException;

/// `dart:io` platforms: socket and TLS handshake failures.
bool isIoNetworkError(Object error) =>
    error is SocketException || error is HandshakeException;
