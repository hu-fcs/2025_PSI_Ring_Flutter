import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluttersample_2025/transport/exchange_progress.dart';
import 'package:fluttersample_2025/widgets/exchange_progress_view.dart';

import 'ble_transport_test.dart' show TestWire;

void main() {
  test(
    'send progress counts acknowledged bytes once despite losses and duplicates',
    () async {
      final wire = TestWire(drop: true, duplicate: true);
      final received = wire.b.records.first;
      addTearDown(wire.close);
      final counts = <int>[];
      final bytes = Uint8List.fromList(List.generate(101, (index) => index));
      await wire.a.send(
        bytes,
        onProgress: (done, total) {
          expect(total, bytes.length);
          counts.add(done);
        },
      );
      expect(await received, bytes);
      expect(counts.first, 0);
      expect(counts.last, bytes.length);
      expect(counts, orderedEquals([...counts]..sort()));
      expect(counts.toSet().length, counts.length);
    },
  );

  testWidgets('progress dialog updates stages and bytes on a narrow display', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 568);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final progress = ExchangeProgress();
    addTearDown(progress.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: AlertDialog(
            title: const Text('交換の進捗'),
            content: SizedBox(
              width: 320,
              child: ExchangeProgressView(progress: progress),
            ),
          ),
        ),
      ),
    );
    progress.setStage('PSI の暗号化集合を交換しています');
    progress.setTransfer('送信確認済み', 13000, 26000);
    await tester.pump();
    expect(find.text('PSI の暗号化集合を交換しています'), findsOneWidget);
    expect(find.textContaining('13000 / 26000 バイト'), findsOneWidget);
    expect(
      tester
          .widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator))
          .value,
      0.5,
    );
    expect(find.byType(CircularProgressIndicator), findsNothing);
    progress.setStage('相手のリング署名を検証しています');
    await tester.pump();
    expect(find.text('相手のリング署名を検証しています'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 2));
    expect(tester.takeException(), isNull);
  });
}
