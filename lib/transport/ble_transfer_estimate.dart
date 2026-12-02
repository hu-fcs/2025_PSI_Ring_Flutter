import 'dart:math';

/// Noise record overhead (8-byte message header, 16-byte tag, 4-byte length)
/// and the reliable link's 5-byte fragment header are included.
int blePacketCount(int messageBytes, int packetSize) {
  if (messageBytes < 0 || packetSize < 20 || packetSize > 512) {
    throw ArgumentError('Invalid transfer size');
  }
  const chunk = 60000;
  final full = messageBytes ~/ chunk;
  final tail = messageBytes % chunk;
  final capacity = packetSize - 5;
  final fullPackets = ((chunk + 28) / capacity).ceil();
  return full * fullPackets +
      (tail > 0 || messageBytes == 0 ? ((tail + 28) / capacity).ceil() : 0);
}

class BleTransferEstimate {
  const BleTransferEstimate({
    required this.localCount,
    required this.remoteCount,
    required this.sendPacketSize,
    required this.receivePacketSize,
    required this.duration,
  });

  final int localCount;
  final int remoteCount;
  final int sendPacketSize;
  final int receivePacketSize;
  final Duration duration;

  factory BleTransferEstimate.calculate({
    required int localCount,
    required int remoteCount,
    required int sendPacketSize,
    required int receivePacketSize,
    required Duration probeSendTime,
    required Duration probeReceiveTime,
    required int probeRequestBytes,
    required int probeResponseBytes,
    required bool friendRegistration,
    int nameBytes = 0,
  }) {
    if (localCount < 0 ||
        remoteCount < 0 ||
        nameBytes < 0 ||
        probeSendTime.inMicroseconds <= 0 ||
        probeReceiveTime.inMicroseconds <= 0) {
      throw ArgumentError('Invalid estimate inputs');
    }
    final signatureBytes = 32 * (min(localCount, remoteCount) + 1) + 5;
    final outgoing =
        friendRegistration
            ? [5 + 35 * localCount + nameBytes + 64, 5 + nameBytes + 16]
            : [
              5 + 35 * localCount,
              5 + 35 * remoteCount,
              5 + 34,
              5 + signatureBytes,
            ];
    final incoming =
        friendRegistration
            ? [8 + 35 * remoteCount + 1024 + 64, 8]
            : [
              8 + 35 * (localCount + remoteCount),
              8,
              8 + 34,
              8 + signatureBytes,
            ];
    final sendPackets = outgoing.fold<int>(
      0,
      (sum, bytes) => sum + blePacketCount(bytes, sendPacketSize),
    );
    final receivePackets = incoming.fold<int>(
      0,
      (sum, bytes) => sum + blePacketCount(bytes, receivePacketSize),
    );
    final sendMicros =
        probeSendTime.inMicroseconds /
        blePacketCount(probeRequestBytes, sendPacketSize);
    final receiveMicros =
        probeReceiveTime.inMicroseconds /
        blePacketCount(probeResponseBytes, receivePacketSize);
    return BleTransferEstimate(
      localCount: localCount,
      remoteCount: remoteCount,
      sendPacketSize: sendPacketSize,
      receivePacketSize: receivePacketSize,
      duration: Duration(
        seconds: max(
          1,
          ((sendPackets * sendMicros + receivePackets * receiveMicros) /
                  1000000)
              .ceil(),
        ),
      ),
    );
  }

  String get formattedDuration {
    final seconds = duration.inSeconds;
    if (seconds < 60) return '約$seconds秒';
    if (seconds < 3600) return '約${(seconds / 60).ceil()}分';
    return '約${seconds ~/ 3600}時間${((seconds % 3600) / 60).ceil()}分';
  }
}
