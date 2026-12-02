import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

/// Stop-and-wait delivery over Write-with-response / Notify. ACKs acknowledge
/// fragments only. Noise authenticates the complete records above this layer.
class ReliableBleLink {
  ReliableBleLink(
    this.write, {
    this.packetSize = 20,
    this.retryTimeout = const Duration(seconds: 3),
  });

  final Future<void> Function(Uint8List) write;
  // May be updated after MTU discovery. Each record snapshots its send size.
  int packetSize;
  static const maximumPacketSize = 512;
  final Duration retryTimeout;
  void Function(int completed, int total)? onReceiveProgress;
  final _records = StreamController<Uint8List>();
  Stream<Uint8List> get records => _records.stream;
  final _closed = Completer<void>();
  Future<void> get closed => _closed.future;
  Object? failure;
  bool get isClosed => _closed.isCompleted;
  int _sendSequence = 0;
  int _receiveSequence = 0;
  Completer<void>? _ack;
  Future<void> _sending = Future.value();
  Future<void> _receiving = Future.value();
  final _length = <int>[];
  final BytesBuilder _record = BytesBuilder(copy: false);
  int? _expectedLength;

  void receive(Uint8List packet) {
    if (isClosed) return;
    // ACKs must bypass the receive queue to avoid full-duplex deadlocks.
    if (packet.length == 5 && packet[0] == 2) {
      final sequence = ByteData.sublistView(packet).getUint32(1);
      if (sequence == _sendSequence && _ack != null && !_ack!.isCompleted) {
        _ack!.complete();
      }
      return;
    }
    _receiving = _receiving.then((_) => _receiveData(packet)).catchError((
      Object error,
    ) {
      close(error);
    });
  }

  Future<void> _receiveData(Uint8List packet) async {
    if (isClosed) return;
    if (packet.length < 6 ||
        packet.length > maximumPacketSize ||
        packet[0] != 1) {
      throw const FormatException('Invalid BLE fragment');
    }
    final sequence = ByteData.sublistView(packet).getUint32(1);
    final completed = <Uint8List>[];
    if (sequence == _receiveSequence) {
      for (final byte in packet.sublist(5)) {
        if (_expectedLength == null) {
          _length.add(byte);
          if (_length.length == 4) {
            _expectedLength = ByteData.sublistView(
              Uint8List.fromList(_length),
            ).getUint32(0);
            _length.clear();
            if (_expectedLength! < 1 || _expectedLength! > 65535) {
              throw const FormatException('Invalid BLE record length');
            }
          }
        } else {
          _record.addByte(byte);
          if (_record.length == _expectedLength) {
            completed.add(_record.takeBytes());
            _expectedLength = null;
          }
        }
      }
      _receiveSequence++;
      if (_expectedLength != null) {
        onReceiveProgress?.call(_record.length, _expectedLength!);
      }
    } else if (sequence != _receiveSequence - 1) {
      throw const FormatException('Missing or reordered BLE fragment');
    }
    final ack = Uint8List(5)..[0] = 2;
    ByteData.sublistView(ack).setUint32(1, sequence);
    await write(ack).timeout(retryTimeout);
    if (!isClosed) {
      for (final record in completed) {
        onReceiveProgress?.call(record.length, record.length);
        _records.add(record);
      }
    }
  }

  Future<void> send(
    Uint8List record, {
    void Function(int completed, int total)? onProgress,
  }) {
    final result = _sending.then((_) => _send(record, onProgress));
    _sending = result.catchError((Object error) {
      close(error);
    });
    return result;
  }

  Future<void> _send(
    Uint8List record,
    void Function(int, int)? onProgress,
  ) async {
    final packetSize = this.packetSize;
    if (isClosed) throw StateError('BLE connection closed: $failure');
    if (record.isEmpty ||
        record.length > 65535 ||
        packetSize < 6 ||
        packetSize > maximumPacketSize) {
      throw ArgumentError('Invalid BLE record');
    }
    final prefix =
        (ByteData(4)..setUint32(0, record.length)).buffer.asUint8List();
    final bytes = Uint8List.fromList([...prefix, ...record]);
    onProgress?.call(0, record.length);
    for (var offset = 0; offset < bytes.length; offset += packetSize - 5) {
      if (_sendSequence >= 0xffffffff) {
        throw StateError('BLE sequence exhausted');
      }
      final packet = Uint8List.fromList([
        1,
        0,
        0,
        0,
        0,
        ...bytes.sublist(offset, min(offset + packetSize - 5, bytes.length)),
      ]);
      ByteData.sublistView(packet).setUint32(1, _sendSequence);
      final ack = _ack = Completer<void>();
      // Keep close() errors observed even while the native write is pending.
      unawaited(ack.future.catchError((Object _) {}));
      var delivered = false;
      for (var attempt = 0; attempt < 4 && !delivered; attempt++) {
        if (isClosed) throw StateError('BLE connection closed: $failure');
        await write(packet).timeout(retryTimeout);
        try {
          await ack.future.timeout(retryTimeout);
          delivered = true;
        } on TimeoutException {
          if (attempt == 3) rethrow;
        }
      }
      _ack = null;
      _sendSequence++;
      onProgress?.call(
        (min(offset + packetSize - 5, bytes.length) - 4).clamp(
          0,
          record.length,
        ),
        record.length,
      );
    }
  }

  void close([Object? error]) {
    if (isClosed) return;
    failure = error;
    _closed.complete();
    if (_ack != null && !_ack!.isCompleted) {
      _ack!.completeError(error ?? StateError('BLE disconnected'));
    }
    _record.clear();
    _length.clear();
    unawaited(_records.close());
  }
}
