import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

enum ExchangeQrPurpose { psi, friend }

enum ExchangeTransport { grpc, bluetooth }

class ExchangeQr {
  const ExchangeQr({
    required this.purpose,
    required this.host,
    required this.port,
    required this.nonce,
  }) : transport = ExchangeTransport.grpc,
       sessionId = '',
       secret = '',
       expiresAtMs = 0;

  const ExchangeQr.bluetooth({
    required this.purpose,
    required this.sessionId,
    required this.secret,
    required this.expiresAtMs,
  }) : transport = ExchangeTransport.bluetooth,
       host = '',
       port = 0,
       nonce = 0;

  factory ExchangeQr.newBluetooth(ExchangeQrPurpose purpose) {
    final random = Random.secure();
    final id = List.generate(16, (_) => random.nextInt(256));
    id[6] = (id[6] & 15) | 64;
    id[8] = (id[8] & 63) | 128;
    final hex = id.map((v) => v.toRadixString(16).padLeft(2, '0')).join();
    return ExchangeQr.bluetooth(
      purpose: purpose,
      sessionId:
          '${hex.substring(0, 8)}-${hex.substring(8, 12)}-${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}',
      secret: base64Url
          .encode(List.generate(32, (_) => random.nextInt(256)))
          .replaceAll('=', ''),
      expiresAtMs:
          DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch,
    );
  }

  final ExchangeQrPurpose purpose;
  final String host;
  final int port;
  final int nonce;
  final ExchangeTransport transport;
  final String sessionId;
  final String secret;
  final int expiresAtMs;

  bool get isExpired => DateTime.now().millisecondsSinceEpoch >= expiresAtMs;
  Uint8List get secretBytes => base64Url.decode(base64Url.normalize(secret));
  String get sessionContext =>
      'FCS:2:ble:${purpose.name}:$sessionId:$expiresAtMs';

  String encode() =>
      transport == ExchangeTransport.bluetooth
          ? 'FCS:2:ble:${purpose.name}:$sessionId:$secret:$expiresAtMs'
          : 'FCS:1:${purpose.name}:$host:$port:$nonce';

  factory ExchangeQr.parse(String raw) {
    if (raw.length > 512) throw const FormatException('QR is too long');
    final parts = raw.split(':');
    if (parts.length == 7 &&
        parts[0] == 'FCS' &&
        parts[1] == '2' &&
        parts[2] == 'ble') {
      final purpose =
          ExchangeQrPurpose.values.where((p) => p.name == parts[3]).firstOrNull;
      final expires = int.tryParse(parts[6]);
      if (purpose == null ||
          !RegExp(
            r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
          ).hasMatch(parts[4]) ||
          !RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(parts[5]) ||
          expires == null ||
          expires <= 0) {
        throw const FormatException('Invalid Bluetooth QR');
      }
      final result = ExchangeQr.bluetooth(
        purpose: purpose,
        sessionId: parts[4],
        secret: parts[5],
        expiresAtMs: expires,
      );
      if (result.secretBytes.length != 32 ||
          base64Url.encode(result.secretBytes).replaceAll('=', '') !=
              result.secret)
        throw const FormatException('Invalid Bluetooth key');
      return result;
    }
    final legacy = parts.length == 4 && parts.first == 'FCS';
    if (!legacy &&
        (parts.length != 6 || parts.first != 'FCS' || parts[1] != '1')) {
      throw const FormatException('Unsupported QR format');
    }
    final purpose =
        legacy
            ? ExchangeQrPurpose.psi
            : ExchangeQrPurpose.values
                .where((p) => p.name == parts[2])
                .firstOrNull;
    final offset = legacy ? 1 : 3;
    final host = parts[offset].trim();
    final port = int.tryParse(parts[offset + 1]);
    final nonce = int.tryParse(parts[offset + 2]);
    if (purpose == null ||
        host.isEmpty ||
        port == null ||
        port < 1 ||
        port > 65535 ||
        nonce == null ||
        nonce < 100 ||
        nonce > 999) {
      throw const FormatException('Invalid QR connection');
    }
    return ExchangeQr(purpose: purpose, host: host, port: port, nonce: nonce);
  }
}
