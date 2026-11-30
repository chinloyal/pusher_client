import 'dart:convert';
import 'dart:typed_data';

import 'package:pinenacl/api.dart' show ByteList;
import 'package:pinenacl/x25519.dart' show SecretBox;

import 'protocol.dart';

/// Thrown when an encrypted event cannot be decrypted.
class DecryptionException implements Exception {
  /// Creates the exception; [reason] never contains key material.
  const DecryptionException(this.reason);

  /// Why decryption failed.
  final String reason;

  @override
  String toString() => 'DecryptionException: $reason';
}

/// Decodes the base64 `shared_secret` of a private-encrypted channel.
///
/// Throws a [FormatException] unless it is a base64 string of 32 bytes.
Uint8List parseSharedSecret(Object? sharedSecret) {
  if (sharedSecret is! String || sharedSecret.isEmpty) {
    throw const FormatException(
      'Encrypted channels require a shared_secret in the authorization',
    );
  }
  final Uint8List key;
  try {
    key = base64.decode(base64.normalize(sharedSecret));
  } catch (_) {
    throw const FormatException('shared_secret is not valid base64');
  }
  if (key.length != SecretBox.keyLength) {
    throw const FormatException('shared_secret must be 32 bytes');
  }
  return key;
}

/// Decrypts the `data` of an event on a private-encrypted channel
/// (`{"nonce":..,"ciphertext":..}`, both base64) with [key] using XSalsa20-
/// Poly1305. Returns the plaintext as a string.
String decryptEventData(Uint8List key, Object? data) {
  final payload = decodePayloadMap(data);
  final nonceText = payload?['nonce'];
  final cipherText = payload?['ciphertext'];
  if (nonceText is! String || cipherText is! String) {
    throw const DecryptionException('invalid encrypted payload');
  }
  final Uint8List nonce;
  final Uint8List cipher;
  try {
    nonce = base64.decode(base64.normalize(nonceText));
    cipher = base64.decode(base64.normalize(cipherText));
  } catch (_) {
    throw const DecryptionException('invalid base64 in encrypted payload');
  }
  if (nonce.length != 24) {
    throw const DecryptionException('invalid nonce length');
  }
  try {
    final plain = SecretBox(key).decrypt(ByteList(cipher), nonce: nonce);
    return utf8.decode(plain);
  } catch (_) {
    throw const DecryptionException('decryption failed');
  }
}
