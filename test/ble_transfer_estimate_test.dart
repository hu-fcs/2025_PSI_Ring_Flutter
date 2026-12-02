import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluttersample_2025/transport/ble_transfer_estimate.dart';
import 'package:fluttersample_2025/transport/secure_ble_channel.dart';
import 'package:fluttersample_2025/widgets/ble_estimate_dialog.dart';

import 'ble_transport_test.dart' show TestWire;

BleTransferEstimate estimate(
  int size, {
  bool friend = false,
  int receiveLatency = 30,
}) => BleTransferEstimate.calculate(
  localCount: 1000,
  remoteCount: 1000,
  sendPacketSize: size,
  receivePacketSize: size,
  probeSendTime: Duration(milliseconds: blePacketCount(2053, size) * 30),
  probeReceiveTime: Duration(
    milliseconds: blePacketCount(2150, size) * receiveLatency,
  ),
  probeRequestBytes: 2053,
  probeResponseBytes: 2150,
  friendRegistration: friend,
);

void main() {
  test(
    'packet estimator matches real encrypted record framing at chunk boundaries',
    () async {
      final wire = TestWire(packetSize: 512);
      final a = SecureBleChannel(wire.a);
      final b = SecureBleChannel(wire.b);
      addTearDown(() async {
        await a.close();
        await b.close();
      });
      await Future.wait([
        a.handshake(
          initiator: true,
          psk: List.filled(32, 1),
          context: 'estimate',
        ),
        b.handshake(
          initiator: false,
          psk: List.filled(32, 1),
          context: 'estimate',
        ),
      ]);
      for (final length in [0, 60000, 60001, 120000]) {
        final received = b.receive();
        final before = wire.dataPackets;
        await a.send(Uint8List(length));
        expect((await received).length, length);
        expect(wire.dataPackets - before, blePacketCount(length, 512));
      }
    },
  );

  test(
    'estimate reflects negotiated MTU and independently measured return latency',
    () {
      expect(
        estimate(512).duration.inSeconds,
        lessThan(estimate(20).duration.inSeconds ~/ 10),
      );
      expect(
        estimate(512, receiveLatency: 60).duration,
        greaterThan(estimate(512).duration),
      );
      expect(
        estimate(512, friend: true).duration,
        lessThan(estimate(512).duration),
      );
      expect(estimate(20).formattedDuration, contains('分'));
    },
  );

  test('invalid packet sizes cannot produce misleading estimates', () {
    expect(() => blePacketCount(1000, 5), throwsArgumentError);
    expect(() => blePacketCount(-1, 512), throwsArgumentError);
  });

  for (final proceed in [false, true]) {
    testWidgets('estimated-time confirmation returns user decision $proceed', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(320, 568);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      bool? decision;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder:
                (context) => Scaffold(
                  body: TextButton(
                    onPressed: () async {
                      decision = await showDialog<bool>(
                        context: context,
                        builder:
                            (_) => BleEstimateDialog(
                              estimate: estimate(512),
                              friendRegistration: false,
                            ),
                      );
                    },
                    child: const Text('開始'),
                  ),
                ),
          ),
        ),
      );
      await tester.tap(find.text('開始'));
      await tester.pumpAndSettle();
      expect(find.textContaining('自分 1000件・相手 1000件'), findsOneWidget);
      expect(find.textContaining('想定通信時間'), findsOneWidget);
      expect(decision, isNull);
      await tester.tap(find.text(proceed ? '続行' : '中止'));
      await tester.pumpAndSettle();
      expect(decision, proceed);
      expect(tester.takeException(), isNull);
    });
  }
}
