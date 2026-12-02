import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:grpc/grpc.dart';
import 'package:protobuf/protobuf.dart';

import '../grpc/exchange_qr.dart';
import '../grpc/grpc_server.dart';
import '../proto/generated/grpc.pb.dart';
import 'ble_gatt.dart';
import 'exchange_rpc.dart';
import 'secure_ble_channel.dart';
import 'exchange_progress.dart';
import 'ble_transfer_estimate.dart';

/// One request / response at a time. IDs and method selection are encrypted.
/// Fragment retries occur below RPC, so a lost ACK cannot repeat a DB write.
class BleExchangeRpc implements ExchangeRpc {
  BleExchangeRpc({this.progress});
  final ExchangeProgress? progress;
  final _gatt = BleGattClient();
  SecureBleChannel? _channel;
  int _requestId = 0;
  bool _busy = false;
  bool _closed = false;
  Future<void>? _closing;

  Future<void> connect(ExchangeQr qr) async {
    try {
      final link = await _gatt.connect(qr, progress: progress);
      progress?.setStage('相手の認証・暗号化の鍵交換をしています');
      final channel = _channel = SecureBleChannel(link, progress: progress);
      await channel
          .handshake(
            initiator: true,
            psk: qr.secretBytes,
            context: qr.sessionContext,
          )
          .timeout(const Duration(seconds: 45));
      progress?.setStage('暗号化セッションを確立しました');
    } catch (_) {
      await close();
      rethrow;
    }
  }

  Future<T> _call<T>(
    int method,
    GeneratedMessage request,
    T Function(List<int>) parse,
  ) => _callBytes(method, request.writeToBuffer(), parse);

  Future<T> _callBytes<T>(
    int method,
    List<int> payload,
    T Function(List<int>) parse, {
    void Function(Duration send, Duration receive, int responseBytes)? onTiming,
  }) async {
    if (_busy || _closed || _channel == null) {
      throw StateError('Bluetooth交換の状態が不正です');
    }
    _busy = true;
    try {
      progress?.setStage(exchangeOperationLabel(method));
      final id = ++_requestId;
      final header =
          ByteData(5)
            ..setUint32(0, id)
            ..setUint8(4, method);
      final timer = Stopwatch()..start();
      await _channel!.send(
        Uint8List.fromList([...header.buffer.asUint8List(), ...payload]),
      );
      final sendTime = timer.elapsed;
      timer.reset();
      progress?.setWaiting('相手の処理・応答を待っています');
      final response = await _channel!.receive();
      onTiming?.call(sendTime, timer.elapsed, response.length);
      if (response.length < 8 ||
          ByteData.sublistView(response).getUint32(0) != id) {
        throw const FormatException('Invalid Bluetooth response');
      }
      final status = ByteData.sublistView(response).getUint32(4);
      if (status != 0) {
        throw GrpcError.custom(status, utf8.decode(response.sublist(8)));
      }
      return parse(response.sublist(8));
    } catch (_) {
      // Abandon the session after an ambiguous result. Never retry an RPC that
      // may already have changed the peer's persistent state.
      _channel?.link.close(StateError('Bluetooth operation failed'));
      rethrow;
    } finally {
      _busy = false;
    }
  }

  Future<BleTransferEstimate> estimate({
    required int localCount,
    required bool friendRegistration,
    required Duration period,
    required int nameBytes,
  }) async {
    Duration sendTime = Duration.zero;
    Duration receiveTime = Duration.zero;
    var responseBytes = 0;
    final random = Random.secure();
    final probe = List.generate(2048, (_) => random.nextInt(256));
    final metadata = await _callBytes(
      7,
      probe,
      (bytes) => jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>,
      onTiming: (send, receive, bytes) {
        sendTime = send;
        receiveTime = receive;
        responseBytes = bytes;
      },
    );
    final count = metadata['keyCount'];
    final slot = metadata['slotMs'];
    final packetSize = metadata['packetSize'];
    if (count is! int ||
        count < 0 ||
        slot is! int ||
        slot <= 0 ||
        packetSize is! int ||
        packetSize < 20 ||
        packetSize > 512) {
      throw const FormatException('Invalid transfer estimate metadata');
    }
    progress?.setStage('想定時間を確認してください');
    return BleTransferEstimate.calculate(
      localCount: localCount,
      remoteCount:
          friendRegistration ? (period.inMilliseconds / slot).ceil() : count,
      sendPacketSize: _channel!.link.packetSize,
      receivePacketSize: packetSize,
      probeSendTime: sendTime,
      probeReceiveTime: receiveTime,
      probeRequestBytes: probe.length + 5,
      probeResponseBytes: responseBytes,
      friendRegistration: friendRegistration,
      nameBytes: nameBytes,
    );
  }

  Future<void> close({bool graceful = true}) => _closing ??= _close(graceful);

  Future<void> _close(bool graceful) async {
    if (_closed) return;
    if (graceful && !_busy && _channel != null && !_channel!.link.isClosed) {
      try {
        await _call(
          0,
          Empty(),
          Empty.fromBuffer,
        ).timeout(const Duration(seconds: 5));
      } catch (_) {}
    }
    _closed = true;
    await _channel?.close();
    await _gatt.close();
  }

  @override
  Future<KeyExchangeResp> exchangeKeys(KeyExchangeReq request) =>
      _call(1, request, KeyExchangeResp.fromBuffer);
  @override
  Future<PsiDone> finalizePsi(ClientFinalReq request) =>
      _call(2, request, PsiDone.fromBuffer);
  @override
  Future<ServerChallenge> exchangeChallenges(ClientChallenge request) =>
      _call(3, request, ServerChallenge.fromBuffer);
  @override
  Future<RingSignatureResp> exchangeRingSignatures(RingSignatureReq request) =>
      _call(4, request, RingSignatureResp.fromBuffer);
  @override
  Future<NicknameScheduleReqResp> exchangeNicknameSchedule(
    NicknameScheduleReqResp request,
  ) => _call(5, request, NicknameScheduleReqResp.fromBuffer);
  @override
  Future<NicknameScheduleAckResp> exchangeNicknameScheduleAck(
    NicknameScheduleAckReq request,
  ) => _call(6, request, NicknameScheduleAckResp.fromBuffer);
  @override
  Future<Empty> outOfBandAuth(OutOfBandAuthReq request) =>
      throw UnsupportedError('BLE uses QR-authenticated Noise');
}

class BleExchangeServer extends ChangeNotifier {
  BleExchangeServer(this.qr);
  final ExchangeQr qr;
  final progress = ExchangeProgress();
  bool get exchanging => _channel != null;
  final _gatt = BleGattServer();
  late final GrpcServiceImpl service;
  SecureBleChannel? _channel;
  Timer? _lifetime;
  bool isRunning = false;
  bool authenticated = false;
  String? reason;
  bool _stopped = false;
  bool _serviceCreated = false;
  Future<void>? _stopping;
  Future<GeneratedMessage>? _activeOperation;

  Future<void> start() async {
    try {
      service = GrpcServiceImpl(
        progress: progress,
        // BLE closes after the response is delivered and the close RPC arrives.
        shutdownOnCompletion: false,
        onShutdownRequested: ({String reason = ''}) {
          unawaited(stop(reason: reason));
        },
      );
      _serviceCreated = true;
      await service.ready;
      if (_stopped) throw StateError('待ち受けを中止しました');
      await _gatt.start(qr);
      if (_stopped) throw StateError('待ち受けを中止しました');
      isRunning = true;
      _lifetime = Timer(
        Duration(
          milliseconds: qr.expiresAtMs - DateTime.now().millisecondsSinceEpoch,
        ),
        () {
          unawaited(stop(reason: 'QRコードの有効期限が切れました'));
        },
      );
      unawaited(
        _serve().catchError((Object error) {
          return stop(reason: 'Bluetooth交換を終了しました：$error');
        }),
      );
    } catch (_) {
      await stop();
      rethrow;
    }
  }

  Future<void> _serve() async {
    final link = await _gatt.connection;
    progress.reset();
    progress.setStage('相手の認証・暗号化の鍵交換をしています');
    final channel = _channel = SecureBleChannel(link, progress: progress);
    notifyListeners();
    if (_stopped || qr.isExpired) throw StateError('QRコードの有効期限が切れています');
    await channel
        .handshake(
          initiator: false,
          psk: qr.secretBytes,
          context: qr.sessionContext,
        )
        .timeout(const Duration(seconds: 45));
    if (_stopped || qr.isExpired) throw StateError('待ち受けを終了しました');
    await service.authorizeBleSession();
    authenticated = true;
    await _gatt.stopAdvertising();
    _lifetime?.cancel();
    _lifetime = Timer(const Duration(minutes: 30), () {
      unawaited(stop(reason: '通信の制限時間に達しました'));
    });
    notifyListeners();
    progress.setStage('交換要求を待っています');
    var lastRequest = 0;
    var expectedMethod = qr.purpose == ExchangeQrPurpose.psi ? 1 : 5;
    while (!_stopped) {
      final request = await channel.receive();
      if (request.length < 5) {
        throw const FormatException('Invalid Bluetooth request');
      }
      final header = ByteData.sublistView(request);
      final id = header.getUint32(0);
      final method = request[4];
      if (id != lastRequest + 1) {
        throw const FormatException('Duplicate or reordered Bluetooth request');
      }
      lastRequest = id;
      if (method == 0) {
        progress.setStage(exchangeOperationLabel(method));
        if (request.length != 5) {
          throw const FormatException('Invalid close request');
        }
        await _respond(id, 0, const []);
        await stop();
        return;
      }
      if (method == 7 && id == 1) {
        if (request.length != 2053) {
          throw const FormatException('Invalid estimate probe');
        }
        progress.setStage('通信速度を測定しています');
        await _respond(
          id,
          0,
          utf8.encode(
            jsonEncode({
              'keyCount': service.exchangeKeyCount,
              'slotMs': service.nicknameSlotMs,
              'packetSize': link.packetSize,
              'probe': '0' * 2048,
            }),
          ),
        );
        progress.setStage('相手が想定時間を確認しています');
        continue;
      }
      if (method != expectedMethod) {
        throw const FormatException(
          'Unexpected operation for QR purpose or phase',
        );
      }
      try {
        progress.setStage(exchangeOperationLabel(method));
        progress.setWaiting('受信した情報を処理しています');
        final operation =
            _activeOperation = _dispatch(method, request.sublist(5));
        final result = await operation;
        _activeOperation = null;
        if (_stopped) return;
        // PSI phases 1..4 and friend registration phases 5..6 each run once.
        expectedMethod = (method == 4 || method == 6) ? -1 : method + 1;
        await _respond(id, 0, result.writeToBuffer());
        progress.setStage('相手側の処理・次の要求を待っています');
      } on GrpcError catch (error) {
        if (_stopped) return;
        await _respond(
          id,
          error.code,
          utf8.encode(error.message ?? 'Exchange failed'),
        );
        await stop(reason: 'Bluetooth交換に失敗しました');
        return;
      } catch (_) {
        if (_stopped) return;
        await _respond(id, StatusCode.internal, utf8.encode('Exchange failed'));
        rethrow;
      }
    }
  }

  Future<void> _respond(int id, int status, List<int> payload) {
    final header =
        ByteData(8)
          ..setUint32(0, id)
          ..setUint32(4, status);
    return _channel!.send(
      Uint8List.fromList([...header.buffer.asUint8List(), ...payload]),
    );
  }

  Future<GeneratedMessage> _dispatch(
    int method,
    List<int> payload,
  ) => switch (method) {
    1 => service.exchangeKeys(null, KeyExchangeReq.fromBuffer(payload)),
    2 => service.finalizePsi(null, ClientFinalReq.fromBuffer(payload)),
    3 => service.exchangeChallenges(null, ClientChallenge.fromBuffer(payload)),
    4 => service.exchangeRingSignatures(
      null,
      RingSignatureReq.fromBuffer(payload),
    ),
    5 => service.exchangeNicknameSchedule(
      null,
      NicknameScheduleReqResp.fromBuffer(payload),
    ),
    6 => service.exchangeNicknameScheduleAck(
      null,
      NicknameScheduleAckReq.fromBuffer(payload),
    ),
    _ => throw const FormatException('Unsupported Bluetooth operation'),
  };

  Future<void> stop({String? reason}) => _stopping ??= _stop(reason);

  Future<void> _stop(String? message) async {
    _stopped = true;
    isRunning = false;
    reason = message;
    _lifetime?.cancel();
    await _channel?.close();
    try {
      await _gatt.close();
    } finally {
      await _activeOperation?.then<void>((_) {}, onError: (Object _) {});
      if (_serviceCreated) await service.dispose();
      notifyListeners();
    }
  }
}
