import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'noise_session.dart';
import 'reliable_ble_link.dart';
import 'exchange_progress.dart';

/// Encrypted bounded messages over Noise records. A single operation may be in
/// flight per direction. Fragment metadata is inside the authenticated payload.
class SecureBleChannel {
  SecureBleChannel(this.link, {this.progress})
    : _input = StreamIterator(link.records) {
    link.onReceiveProgress =
        (done, total) => progress?.setTransfer('受信中（現在のブロック）', done, total);
  }
  final ExchangeProgress? progress;
  final ReliableBleLink link;
  final StreamIterator<Uint8List> _input;
  late NoiseSession _noise;
  static const maxMessageSize = 16 * 1024 * 1024;
  static const operationTimeout = Duration(minutes: 10);
  Future<void> _sendQueue = Future.value();
  bool _ready = false;

  Future<Uint8List> _next(Duration timeout) async {
    if (!await _input.moveNext().timeout(timeout)) {
      throw StateError('Bluetooth接続が切断されました');
    }
    return _input.current;
  }

  Future<void> handshake({
    required bool initiator,
    required List<int> psk,
    required String context,
  }) async {
    _noise = await NoiseSession.create(
      initiator: initiator,
      psk: psk,
      prologue: utf8.encode(context),
    );
    const timeout = Duration(seconds: 30);
    if (initiator) {
      await link.send(await _noise.writeHandshake());
      if ((await _noise.readHandshake(await _next(timeout))).isNotEmpty) {
        throw const FormatException('Unexpected handshake payload');
      }
      await link.send(await _noise.encrypt(utf8.encode('client-ready')));
      if (utf8.decode(await _noise.decrypt(await _next(timeout))) !=
          'server-ready') {
        throw const FormatException('Invalid server confirmation');
      }
    } else {
      if ((await _noise.readHandshake(await _next(timeout))).isNotEmpty) {
        throw const FormatException('Unexpected handshake payload');
      }
      await link.send(await _noise.writeHandshake());
      if (utf8.decode(await _noise.decrypt(await _next(timeout))) !=
          'client-ready') {
        throw const FormatException('Invalid client confirmation');
      }
      await link.send(await _noise.encrypt(utf8.encode('server-ready')));
    }
    _ready = true;
  }

  Future<void> send(Uint8List message) {
    final result = _sendQueue.then((_) => _send(message));
    _sendQueue = result.catchError((Object error) {
      link.close(error);
    });
    return result;
  }

  Future<void> _send(Uint8List message) async {
    if (!_ready || message.length > maxMessageSize) {
      throw StateError('Invalid secure message');
    }
    const chunkSize = 60000;
    progress?.setTransportInfo('1回の送信 最大${link.packetSize}バイト');
    progress?.setTransfer('送信確認済み', 0, message.length);
    for (var offset = 0; offset <= message.length; offset += chunkSize) {
      final end = min(offset + chunkSize, message.length);
      final header =
          ByteData(8)
            ..setUint32(0, message.length)
            ..setUint32(4, offset);
      final encrypted = await _noise.encrypt([
        ...header.buffer.asUint8List(),
        ...message.sublist(offset, end),
      ]);
      await link.send(
        encrypted,
        onProgress:
            (done, total) => progress?.setTransfer(
              '送信確認済み',
              offset + (end - offset) * done ~/ total,
              message.length,
            ),
      );
      if (end == message.length) break;
    }
  }

  Future<Uint8List> receive() async {
    if (!_ready) throw StateError('Secure channel is not ready');
    final output = BytesBuilder(copy: false);
    int? total;
    do {
      final record = await _noise.decrypt(await _next(operationTimeout));
      if (record.length < 8) {
        throw const FormatException('Invalid secure fragment');
      }
      final header = ByteData.sublistView(record);
      final length = header.getUint32(0);
      total ??= length;
      if (total > maxMessageSize ||
          length != total ||
          header.getUint32(4) != output.length ||
          output.length + record.length - 8 > total ||
          (record.length == 8 && total != 0)) {
        throw const FormatException('Missing or invalid secure fragment');
      }
      output.add(record.sublist(8));
      progress?.setTransfer('受信・検証済み', output.length, total);
    } while (output.length < total);
    return output.takeBytes();
  }

  Future<void> close() async {
    link.close();
    await _input.cancel();
  }
}
