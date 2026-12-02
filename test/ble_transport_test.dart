import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluttersample_2025/grpc/exchange_qr.dart';
import 'package:fluttersample_2025/transport/noise_session.dart';
import 'package:fluttersample_2025/transport/reliable_ble_link.dart';
import 'package:fluttersample_2025/transport/secure_ble_channel.dart';

List<int> hex(String text) => List.generate(
  text.length ~/ 2,
  (i) => int.parse(text.substring(i * 2, i * 2 + 2), radix: 16),
);

class TestWire {
  TestWire({
    bool drop = false,
    bool duplicate = false,
    int packetSize = 20,
    int? responsePacketSize,
  }) {
    var lostData = false;
    var lostAck = false;
    var duplicated = false;
    a = ReliableBleLink(
      (packet) async {
        if (packet[0] == 1) dataPackets++;
        if (drop && packet[0] == 1 && !lostData) {
          lostData = true;
          return;
        }
        b.receive(Uint8List.fromList(packet));
        if (duplicate && packet[0] == 1 && !duplicated) {
          duplicated = true;
          b.receive(Uint8List.fromList(packet));
        }
      },
      packetSize: packetSize,
      retryTimeout: const Duration(milliseconds: 15),
    );
    b = ReliableBleLink(
      (packet) async {
        if (drop && packet[0] == 2 && !lostAck) {
          lostAck = true;
          return;
        }
        a.receive(Uint8List.fromList(packet));
      },
      packetSize: responsePacketSize ?? packetSize,
      retryTimeout: const Duration(milliseconds: 15),
    );
  }
  int dataPackets = 0;
  late final ReliableBleLink a;
  late final ReliableBleLink b;
  void close() {
    a.close();
    b.close();
  }
}

void main() {
  test('packet size changes are applied between records', () async {
    late ReliableBleLink sender;
    late ReliableBleLink receiver;
    final lengths = <int>[];
    sender = ReliableBleLink((packet) async {
      if (packet[0] == 1) {
        lengths.add(packet.length);
        sender.packetSize = 20;
      }
      receiver.receive(packet);
    }, packetSize: 244);
    receiver = ReliableBleLink((packet) async {
      sender.receive(packet);
    });
    final messages = <Uint8List>[];
    final receivedBoth = Completer<void>();
    final subscription = receiver.records.listen((message) {
      messages.add(message);
      if (messages.length == 2) receivedBoth.complete();
    });
    addTearDown(() async {
      sender.close();
      receiver.close();
      await subscription.cancel();
    });
    await sender.send(Uint8List(1000));
    expect(lengths, [244, 244, 244, 244, 53]);
    lengths.clear();
    await sender.send(Uint8List(1000));
    expect(lengths.every((size) => size <= 20), isTrue);
    await receivedBoth.future;
    expect(messages.map((message) => message.length), [1000, 1000]);
  });
  test(
    'larger MTU reduces confirmed packet count for 1000 33-byte keys',
    () async {
      final payload = Uint8List(33000);
      final counts = <int>[];
      for (final size in [20, 244, 512]) {
        final wire = TestWire(packetSize: size);
        final received = wire.b.records.first;
        await wire.a.send(payload);
        expect(await received, payload);
        counts.add(wire.dataPackets);
        wire.close();
      }
      expect(counts, [2201, 139, 66]);
    },
  );

  for (final sizes in [(244, 244), (512, 512), (512, 20), (20, 512)]) {
    test(
      'MTU ${sizes.$1}/${sizes.$2} supports loss, duplicates and bidirectional encrypted transfer',
      () async {
        final wire = TestWire(
          drop: true,
          duplicate: true,
          packetSize: sizes.$1,
          responsePacketSize: sizes.$2,
        );
        final a = SecureBleChannel(wire.a);
        final b = SecureBleChannel(wire.b);
        addTearDown(() async {
          await a.close();
          await b.close();
        });
        await Future.wait([
          a.handshake(initiator: true, psk: List.filled(32, 3), context: 'mtu'),
          b.handshake(
            initiator: false,
            psk: List.filled(32, 3),
            context: 'mtu',
          ),
        ]);
        final payload = Uint8List.fromList(
          List.generate(130000, (i) => i % 251),
        );
        final forward = b.receive();
        await a.send(payload);
        expect(await forward, payload);
        final backward = a.receive();
        await b.send(payload);
        expect(await backward, payload);
      },
    );
  }
  for (final purpose in ExchangeQrPurpose.values) {
    test('Bluetooth QR round trip for ${purpose.name}', () {
      final qr = ExchangeQr.newBluetooth(purpose);
      final parsed = ExchangeQr.parse(qr.encode());
      expect(parsed.transport, ExchangeTransport.bluetooth);
      expect(parsed.purpose, purpose);
      expect(parsed.sessionId, qr.sessionId);
      expect(parsed.secretBytes, qr.secretBytes);
      expect(parsed.secretBytes.length, 32);
      expect(parsed.isExpired, isFalse);
      expect(parsed.sessionContext, qr.sessionContext);
      expect(ExchangeQr.newBluetooth(purpose).sessionId, isNot(qr.sessionId));
    });
  }

  test('Bluetooth QR rejects invalid keys, IDs and purpose', () {
    final qr = ExchangeQr.newBluetooth(ExchangeQrPurpose.psi);
    for (final raw in [
      qr.encode().replaceFirst(':ble:', ':other:'),
      qr.encode().replaceFirst(':psi:', ':unknown:'),
      qr.encode().replaceFirst(qr.secret, '123'),
      qr.encode().replaceFirst(qr.sessionId, 'not-a-uuid'),
      qr.encode().replaceFirst(qr.expiresAtMs.toString(), '-1'),
    ]) {
      expect(() => ExchangeQr.parse(raw), throwsFormatException);
    }
  });

  test(
    'Noise matches independent Cacophony handshake and transport vectors',
    () async {
      // Public-domain upstream fixture from haskell-cryptography/cacophony,
      // vectors/cacophony.txt, Noise_NNpsk0_25519_AESGCM_SHA256.
      final vector =
          jsonDecode(File('test/fixtures/noise_nnpsk0.json').readAsStringSync())
              as Map<String, dynamic>;
      final initiator = await NoiseSession.create(
        initiator: true,
        psk: hex(vector['init_psks'][0]),
        prologue: hex(vector['init_prologue']),
        ephemeral: await X25519().newKeyPairFromSeed(
          hex(vector['init_ephemeral']),
        ),
      );
      final responder = await NoiseSession.create(
        initiator: false,
        psk: hex(vector['resp_psks'][0]),
        prologue: hex(vector['resp_prologue']),
        ephemeral: await X25519().newKeyPairFromSeed(
          hex(vector['resp_ephemeral']),
        ),
      );
      final messages = vector['messages'] as List;
      final first = await initiator.writeHandshake(hex(messages[0]['payload']));
      expect(first, hex(messages[0]['ciphertext']));
      expect(await responder.readHandshake(first), hex(messages[0]['payload']));
      final second = await responder.writeHandshake(
        hex(messages[1]['payload']),
      );
      expect(second, hex(messages[1]['ciphertext']));
      expect(
        await initiator.readHandshake(second),
        hex(messages[1]['payload']),
      );
      for (var i = 2; i < messages.length; i++) {
        final sender = i.isEven ? initiator : responder;
        final receiver = i.isEven ? responder : initiator;
        final ciphertext = await sender.encrypt(hex(messages[i]['payload']));
        expect(ciphertext, hex(messages[i]['ciphertext']));
        expect(await receiver.decrypt(ciphertext), hex(messages[i]['payload']));
      }
    },
  );

  test('wrong QR secret and changed purpose cannot authenticate', () async {
    final first = await NoiseSession.create(
      initiator: true,
      psk: List.filled(32, 1),
      prologue: utf8.encode('psi'),
    );
    final hello = await first.writeHandshake();
    for (final changedSecret in [true, false]) {
      final peer = await NoiseSession.create(
        initiator: false,
        psk: List.filled(32, changedSecret ? 2 : 1),
        prologue: utf8.encode(changedSecret ? 'psi' : 'friend'),
      );
      await expectLater(
        peer.readHandshake(hello),
        throwsA(isA<SecretBoxAuthenticationError>()),
      );
    }
  });

  for (final drop in [false, true]) {
    test(
      'encrypted multi-record transfer with lost fragments/ACKs=$drop',
      () async {
        final wire = TestWire(drop: drop, duplicate: true);
        addTearDown(wire.close);
        final a = SecureBleChannel(wire.a);
        final b = SecureBleChannel(wire.b);
        addTearDown(() async {
          await a.close();
          await b.close();
        });
        await Future.wait([
          a.handshake(
            initiator: true,
            psk: List.filled(32, 3),
            context: 'session',
          ),
          b.handshake(
            initiator: false,
            psk: List.filled(32, 3),
            context: 'session',
          ),
        ]);
        final bytes = Uint8List.fromList(List.generate(130000, (i) => i % 251));
        final received = b.receive();
        await a.send(bytes);
        expect(await received, bytes);
        final response = a.receive();
        await b.send(Uint8List.fromList([4, 5, 6]));
        expect(await response, [4, 5, 6]);
        final empty = b.receive();
        await a.send(Uint8List(0));
        expect(await empty, isEmpty);
      },
    );
  }

  test('lost all ACKs fails within the retry limit', () async {
    late ReliableBleLink a;
    late ReliableBleLink b;
    a = ReliableBleLink((packet) async {
      b.receive(packet);
    }, retryTimeout: const Duration(milliseconds: 5));
    b = ReliableBleLink(
      (packet) async {},
      retryTimeout: const Duration(milliseconds: 5),
    );
    final delivered = <Uint8List>[];
    final subscription = b.records.listen(delivered.add);
    addTearDown(() async {
      a.close();
      b.close();
      await subscription.cancel();
    });
    await expectLater(
      a.send(Uint8List.fromList([1, 2, 3])),
      throwsA(isA<TimeoutException>()),
    );
    expect(delivered.length, 1);
    expect(a.isClosed, isTrue);
  });

  test('out of order and oversized records close the link', () async {
    for (final packet in [
      Uint8List.fromList([1, 0, 0, 0, 5, 1]),
      Uint8List.fromList([1, 0, 0, 0, 0, 0, 1, 0, 0]),
    ]) {
      final link = ReliableBleLink((_) async {});
      link.receive(packet);
      await link.closed.timeout(const Duration(seconds: 1));
      expect(link.failure, isA<FormatException>());
    }
  });

  test(
    'tampering and replay are rejected by transport authentication',
    () async {
      Future<(NoiseSession, NoiseSession)> pair() async {
        final a = await NoiseSession.create(
          initiator: true,
          psk: List.filled(32, 1),
          prologue: [],
        );
        final b = await NoiseSession.create(
          initiator: false,
          psk: List.filled(32, 1),
          prologue: [],
        );
        await b.readHandshake(await a.writeHandshake());
        await a.readHandshake(await b.writeHandshake());
        return (a, b);
      }

      final (a, b) = await pair();
      final ciphertext = await a.encrypt([1, 2, 3]);
      final changed = Uint8List.fromList(ciphertext)..[0] ^= 1;
      await expectLater(
        b.decrypt(changed),
        throwsA(isA<SecretBoxAuthenticationError>()),
      );
      expect(await b.decrypt(ciphertext), [1, 2, 3]);
      await expectLater(
        b.decrypt(ciphertext),
        throwsA(isA<SecretBoxAuthenticationError>()),
      );
    },
  );
}
