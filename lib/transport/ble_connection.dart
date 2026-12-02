import 'dart:async';

import 'package:flutter/services.dart';

class BleConnectionFailed implements Exception {
  const BleConnectionFailed(this.cause, this.attempts);
  final PlatformException cause;
  final int attempts;

  @override
  String toString() =>
      'Bluetooth接続を$attempts回試しましたが、端末からエラー133が返りました。'
      '\n両端末のBluetoothをOFF→ONにして、QRを作り直して再接続してください。';
}

/// Retry Android's generic connection error only, before starting a session.
/// The plugin closes the failed native GATT in its disconnected callback.
Future<void> connectBleWithRetry({
  required Future<void> Function() connect,
  required Future<void> Function() disconnect,
  required void Function() checkActive,
  required void Function(int attempt, int maximum) onAttempt,
  Duration retryDelay = const Duration(seconds: 1),
}) async {
  const maximum = 3;
  for (var attempt = 1; attempt <= maximum; attempt++) {
    checkActive();
    onAttempt(attempt, maximum);
    try {
      await connect();
      checkActive();
      return;
    } on PlatformException catch (error) {
      if (!RegExp(
        r'Connect failed with status:\s*133\b',
      ).hasMatch(error.message ?? '')) {
        rethrow;
      }
      // A failed link may already have been removed by the plugin.
      try {
        await disconnect().timeout(const Duration(seconds: 3));
      } catch (_) {}
      checkActive();
      if (attempt == maximum) throw BleConnectionFailed(error, maximum);
      await Future<void>.delayed(retryDelay * attempt);
    }
  }
}
