import 'dart:async';
import 'dart:io';

import 'package:bluetooth_low_energy/bluetooth_low_energy.dart' as ble;
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';

import '../ble/nickname.dart';
import '../grpc/exchange_qr.dart';
import 'reliable_ble_link.dart';
import 'exchange_progress.dart';
import 'ble_connection.dart';

final exchangeCharacteristicUuid = ble.UUID.fromString(
  '177804a2-5666-4bf0-bb70-53ae11c85ac0',
);

/// The plugin managers are process-wide singletons. Pause nickname exchange
/// while using them and restore precisely the roles that were running.
class BleExchangeLease {
  static bool _busy = false;
  bool _advertising = false;
  bool _scanning = false;
  bool _released = false;

  static Future<BleExchangeLease> acquire() async {
    if (!Platform.isAndroid) {
      throw UnsupportedError('Bluetooth交換は現在Android端末に対応しています');
    }
    if (_busy) throw StateError('別のBluetooth交換を終了してください');
    _busy = true;
    final lease = BleExchangeLease();
    try {
      final sdk = await const MethodChannel(
        'app.bleExchange',
      ).invokeMethod<int>('sdkVersion');
      final permissions =
          sdk != null && sdk >= 31
              ? [
                Permission.bluetoothScan,
                Permission.bluetoothConnect,
                Permission.bluetoothAdvertise,
              ]
              : [Permission.locationWhenInUse];
      final statuses = await permissions.request();
      if (statuses.values.any((status) => !status.isGranted)) {
        throw StateError('Bluetoothの権限を許可してください');
      }
      final nickname = BleNickname();
      lease._advertising = nickname.advertiser.isAdvertising;
      lease._scanning = nickname.scanner.isScanning;
      if (lease._advertising) await nickname.advertiser.stop();
      if (lease._scanning) await nickname.scanner.stopScan();
      // Construct both managers after permissions have been granted.
      final central = ble.CentralManager();
      final peripheral = ble.PeripheralManager();
      final deadline = DateTime.now().add(const Duration(seconds: 10));
      while (central.state != ble.BluetoothLowEnergyState.poweredOn ||
          peripheral.state != ble.BluetoothLowEnergyState.poweredOn) {
        if (DateTime.now().isAfter(deadline)) {
          throw StateError('BluetoothをONにしてください');
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      return lease;
    } catch (_) {
      await lease.release();
      rethrow;
    }
  }

  Future<void> release() async {
    if (_released) return;
    _released = true;
    try {
      if (ble.CentralManager().state != ble.BluetoothLowEnergyState.poweredOn ||
          ble.PeripheralManager().state !=
              ble.BluetoothLowEnergyState.poweredOn) {
        return;
      }
      final nickname = BleNickname();
      if (_advertising) await nickname.advertiser.start();
      if (_scanning) await nickname.scanner.startScan();
    } catch (_) {
      // Exchange resources are already closed. The user can restart proximity
      // recording from its switch if restoring a role fails.
    } finally {
      _busy = false;
    }
  }
}

/// Native GATT operations are serialized, including fragment ACK writes.
class _GattWriter {
  Future<void> _queue = Future.value();
  Future<void> write(Future<void> Function() operation) {
    final result = _queue.then(
      (_) => operation().timeout(const Duration(seconds: 5)),
    );
    _queue = result.catchError((Object _) {});
    return result;
  }
}

class BleGattClient {
  Future<ReliableBleLink>? _connecting;
  Future<void>? _closing;
  BleExchangeLease? _lease;
  final _subscriptions = <StreamSubscription<dynamic>>[];
  ble.Peripheral? _remote;
  ReliableBleLink? _link;
  bool _closed = false;
  bool _discovering = false;
  final _writer = _GattWriter();

  Future<ReliableBleLink> connect(
    ExchangeQr qr, {
    ExchangeProgress? progress,
  }) async {
    try {
      return await (_connecting = _connect(qr, progress));
    } catch (_) {
      await close();
      rethrow;
    }
  }

  Future<ReliableBleLink> _connect(
    ExchangeQr qr,
    ExchangeProgress? progress,
  ) async {
    _checkOpen();
    if (qr.isExpired) throw StateError('QRコードの有効期限が切れています');
    progress?.setStage('Bluetooth の権限・準備を確認しています');
    _lease = await BleExchangeLease.acquire();
    if (_closed) {
      throw StateError('接続を中止しました');
    }
    final manager = ble.CentralManager();
    final serviceUuid = ble.UUID.fromString(qr.sessionId);
    final found = Completer<ble.Peripheral>();
    _subscriptions.add(
      manager.discovered.listen((event) {
        if (event.advertisement.serviceUUIDs.contains(serviceUuid) &&
            !found.isCompleted) {
          found.complete(event.peripheral);
        }
      }),
    );
    _subscriptions.add(
      manager.connectionStateChanged.listen((event) {
        if (event.peripheral.uuid == _remote?.uuid &&
            event.state == ble.ConnectionState.disconnected) {
          _link?.close(StateError('Bluetooth接続が切断されました'));
        }
      }),
    );
    _subscriptions.add(
      manager.stateChanged.listen((event) {
        if (event.state != ble.BluetoothLowEnergyState.poweredOn) {
          _link?.close(StateError('BluetoothがOFFになりました'));
        }
      }),
    );
    _discovering = true;
    progress?.setStage('QR の端末を探索しています');
    await manager
        .startDiscovery(serviceUUIDs: [serviceUuid])
        .timeout(const Duration(seconds: 10));
    _remote = await found.future.timeout(const Duration(seconds: 20));
    await manager.stopDiscovery();
    _discovering = false;
    _checkOpen();
    // Give Android time to finish stopping its scan before connectGatt.
    await Future<void>.delayed(const Duration(milliseconds: 300));
    await connectBleWithRetry(
      connect:
          () => manager.connect(_remote!).timeout(const Duration(seconds: 20)),
      disconnect: () => manager.disconnect(_remote!),
      checkActive: () {
        _checkOpen();
        if (qr.isExpired) throw StateError('QRコードの有効期限が切れています');
        if (manager.state != ble.BluetoothLowEnergyState.poweredOn) {
          throw StateError('BluetoothをONにしてください');
        }
      },
      onAttempt:
          (attempt, maximum) => progress?.setStage(
            attempt == 1
                ? 'Bluetooth に接続しています'
                : 'Bluetooth の接続を再試行しています（$attempt/$maximum）',
          ),
    );
    _checkOpen();
    progress?.setStage('Bluetooth の転送サイズを調整しています');
    try {
      await manager
          .requestMTU(_remote!, mtu: 517)
          .timeout(const Duration(seconds: 10));
    } on TimeoutException {
      // The MTU event may arrive later. Query the size known to the plugin.
    } on PlatformException {
      // Devices that refuse a larger MTU can still exchange 20-byte packets.
    }
    _checkOpen();
    final writeLength = await manager.getMaximumWriteLength(
      _remote!,
      type: ble.GATTCharacteristicWriteType.withResponse,
    );
    progress?.setStage('通信サービスを確認しています');
    final services = await manager
        .discoverGATT(_remote!)
        .timeout(const Duration(seconds: 20));
    _checkOpen();
    final characteristic = services
        .singleWhere((s) => s.uuid == serviceUuid)
        .characteristics
        .singleWhere((c) => c.uuid == exchangeCharacteristicUuid);
    if (!characteristic.properties.contains(
          ble.GATTCharacteristicProperty.write,
        ) ||
        !characteristic.properties.contains(
          ble.GATTCharacteristicProperty.notify,
        )) {
      throw StateError('Bluetooth交換に対応していない端末です');
    }
    final link =
        _link = ReliableBleLink(
          (value) => _writer.write(
            () => manager.writeCharacteristic(
              _remote!,
              characteristic,
              value: value,
              type: ble.GATTCharacteristicWriteType.withResponse,
            ),
          ),
          packetSize: writeLength.clamp(20, ReliableBleLink.maximumPacketSize),
        );
    _subscriptions.add(
      manager.characteristicNotified.listen((event) {
        if (event.peripheral.uuid == _remote?.uuid &&
            event.characteristic.uuid == exchangeCharacteristicUuid) {
          link.receive(event.value);
        }
      }),
    );
    progress?.setStage('通知の受信を準備しています');
    await manager
        .setCharacteristicNotifyState(_remote!, characteristic, state: true)
        .timeout(const Duration(seconds: 10));
    _checkOpen();
    return link;
  }

  void _checkOpen() {
    if (_closed) throw StateError('接続を中止しました');
  }

  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    if (_closed) return;
    _closed = true;
    _link?.close();
    await _connecting?.then<void>((_) {}, onError: (Object _) {});
    final manager = ble.CentralManager();
    for (final subscription in _subscriptions) {
      await subscription.cancel();
    }
    if (_discovering) {
      try {
        await manager.stopDiscovery().timeout(const Duration(seconds: 5));
      } catch (_) {}
    }
    if (_remote != null) {
      try {
        await manager.disconnect(_remote!).timeout(const Duration(seconds: 5));
      } catch (_) {}
    }
    await _lease?.release();
  }
}

class BleGattServer {
  BleGattServer() {
    unawaited(_connection.future.then<void>((_) {}, onError: (Object _) {}));
  }
  BleExchangeLease? _lease;
  Future<void>? _starting;
  Future<void>? _closing;
  ble.GATTService? _service;
  ble.Central? _remote;
  ReliableBleLink? _link;
  final _subscriptions = <StreamSubscription<dynamic>>[];
  final _writer = _GattWriter();
  bool _closed = false;
  bool _advertising = false;
  final _connection = Completer<ReliableBleLink>();
  Future<ReliableBleLink> get connection => _connection.future;

  Future<void> start(ExchangeQr qr) async {
    try {
      await (_starting = _start(qr));
    } catch (_) {
      await close();
      rethrow;
    }
  }

  Future<void> _start(ExchangeQr qr) async {
    if (_closed) throw StateError('待ち受けを中止しました');
    _lease = await BleExchangeLease.acquire();
    if (_closed) {
      throw StateError('待ち受けを中止しました');
    }
    final manager = ble.PeripheralManager();
    final characteristic = ble.GATTCharacteristic.mutable(
      uuid: exchangeCharacteristicUuid,
      properties: [
        ble.GATTCharacteristicProperty.write,
        ble.GATTCharacteristicProperty.notify,
      ],
      permissions: [ble.GATTCharacteristicPermission.write],
      descriptors: [],
    );
    _service = ble.GATTService(
      uuid: ble.UUID.fromString(qr.sessionId),
      isPrimary: true,
      includedServices: [],
      characteristics: [characteristic],
    );
    _subscriptions.add(
      manager.characteristicNotifyStateChanged.listen((event) {
        if (event.characteristic.uuid != exchangeCharacteristicUuid ||
            _closed) {
          return;
        }
        if (!event.state) {
          if (event.central.uuid == _remote?.uuid) {
            _link?.close(StateError('相手が通知を終了しました'));
          }
          return;
        }
        if (_remote != null) return;
        _remote = event.central;
        final link =
            _link = ReliableBleLink(
              (Uint8List value) => _writer.write(
                () => manager.notifyCharacteristic(
                  event.central,
                  characteristic,
                  value: value,
                ),
              ),
            );
        _connection.complete(link);
        unawaited(
          manager
              .getMaximumNotifyLength(event.central)
              .then((length) {
                if (!link.isClosed) {
                  link.packetSize = length.clamp(
                    20,
                    ReliableBleLink.maximumPacketSize,
                  );
                }
              })
              .catchError((Object _) {
                // Retain the initial 20-byte size if the platform cannot report it.
              }),
        );
      }),
    );
    _subscriptions.add(
      manager.characteristicWriteRequested.listen((event) {
        if (event.characteristic.uuid != exchangeCharacteristicUuid) return;
        unawaited(
          _respond(event).catchError((Object error) {
            _link?.close(error);
          }),
        );
      }),
    );
    _subscriptions.add(
      manager.connectionStateChanged.listen((event) {
        if (event.central.uuid == _remote?.uuid &&
            event.state == ble.ConnectionState.disconnected) {
          _link?.close(StateError('Bluetooth接続が切断されました'));
        }
      }),
    );
    _subscriptions.add(
      manager.stateChanged.listen((event) {
        if (event.state != ble.BluetoothLowEnergyState.poweredOn) {
          final error = StateError('BluetoothがOFFになりました');
          _link?.close(error);
          if (!_connection.isCompleted) _connection.completeError(error);
        }
      }),
    );
    await manager.addService(_service!).timeout(const Duration(seconds: 10));
    if (_closed) throw StateError('待ち受けを中止しました');
    await manager
        .startAdvertising(ble.Advertisement(serviceUUIDs: [_service!.uuid]))
        .timeout(const Duration(seconds: 10));
    _advertising = true;
    if (_closed) throw StateError('待ち受けを中止しました');
  }

  Future<void> _respond(
    ble.GATTCharacteristicWriteRequestedEventArgs event,
  ) async {
    final manager = ble.PeripheralManager();
    final request = event.request;
    if (_closed ||
        _link == null ||
        event.central.uuid != _remote?.uuid ||
        request.offset != 0 ||
        request.value.length < 5 ||
        request.value.length > ReliableBleLink.maximumPacketSize) {
      await manager.respondWriteRequestWithError(
        request,
        error: ble.GATTError.writeNotPermitted,
      );
      return;
    }
    await manager.respondWriteRequest(request);
    _link!.receive(request.value);
  }

  Future<void> stopAdvertising() async {
    if (!_advertising) return;
    _advertising = false;
    await ble.PeripheralManager().stopAdvertising().timeout(
      const Duration(seconds: 5),
    );
  }

  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    if (_closed) return;
    _closed = true;
    _link?.close();
    await _starting?.then<void>((_) {}, onError: (Object _) {});
    if (!_connection.isCompleted) {
      _connection.completeError(StateError('待ち受けを終了しました'));
    }
    final manager = ble.PeripheralManager();
    for (final subscription in _subscriptions) {
      await subscription.cancel();
    }
    try {
      await stopAdvertising();
    } catch (_) {}
    if (_remote != null) {
      try {
        await manager.disconnect(_remote!).timeout(const Duration(seconds: 5));
      } catch (_) {}
    }
    if (_service != null) {
      try {
        await manager
            .removeService(_service!)
            .timeout(const Duration(seconds: 5));
      } catch (_) {}
    }
    await _lease?.release();
  }
}
