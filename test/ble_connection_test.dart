import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluttersample_2025/transport/ble_connection.dart';

PlatformException connectionError(int status) => PlatformException(
  code: 'IllegalStateException',
  message:
      'java.lang.IllegalStateException: Connect failed with status: $status',
);

void main() {
  test('133 is cleaned up before retry and can recover', () async {
    final events = <String>[];
    var calls = 0;
    await connectBleWithRetry(
      connect: () async {
        events.add('connect');
        if (++calls == 1) throw connectionError(133);
      },
      disconnect: () async {
        events.add('disconnect');
      },
      checkActive: () {},
      onAttempt: (attempt, _) {
        events.add('attempt $attempt');
      },
      retryDelay: Duration.zero,
    );
    expect(events, [
      'attempt 1',
      'connect',
      'disconnect',
      'attempt 2',
      'connect',
    ]);
  });

  test(
    'persistent 133 stops after three attempts and preserves original error',
    () async {
      var calls = 0;
      final original = connectionError(133);
      await expectLater(
        connectBleWithRetry(
          connect: () async {
            calls++;
            throw original;
          },
          disconnect: () async {
            throw StateError('native GATT already closed');
          },
          checkActive: () {},
          onAttempt: (_, _) {},
          retryDelay: Duration.zero,
        ),
        throwsA(
          isA<BleConnectionFailed>()
              .having((error) => error.attempts, 'attempts', 3)
              .having((error) => error.cause, 'cause', same(original)),
        ),
      );
      expect(calls, 3);
    },
  );

  test('other errors propagate without retry', () async {
    var calls = 0;
    final original = connectionError(5);
    await expectLater(
      connectBleWithRetry(
        connect: () async {
          calls++;
          throw original;
        },
        disconnect: () async {
          fail('unrelated error should not be retried');
        },
        checkActive: () {},
        onAttempt: (_, _) {},
        retryDelay: Duration.zero,
      ),
      throwsA(same(original)),
    );
    expect(calls, 1);
  });

  test('cancellation during cleanup prevents the next attempt', () async {
    var cancelled = false;
    var calls = 0;
    await expectLater(
      connectBleWithRetry(
        connect: () async {
          calls++;
          throw connectionError(133);
        },
        disconnect: () async {
          cancelled = true;
        },
        checkActive: () {
          if (cancelled) throw StateError('cancelled');
        },
        onAttempt: (_, _) {},
        retryDelay: Duration.zero,
      ),
      throwsStateError,
    );
    expect(calls, 1);
  });
}
