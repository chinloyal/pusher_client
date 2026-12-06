import '../channels/dart_pusher_platform.dart';
import '../platform/pusher_platform.dart';

/// Linux plugin registration: there is no native code, the pure Dart
/// implementation (the same one Windows uses) is used.
///
/// Registered through `dartPluginClass` in pubspec.yaml. Never import this
/// file from `lib/pusher_client.dart` (it uses `dart:io`, which would break
/// the web build).
class PusherClientLinux {
  /// Installs the pure Dart platform.
  static void registerWith() {
    PusherPlatform.instance = DartPusherPlatform();
  }
}
