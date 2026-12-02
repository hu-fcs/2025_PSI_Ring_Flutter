// lib/pages/scanner_page.dart
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:grpc/grpc.dart' as grpc;
import 'package:mobile_scanner/mobile_scanner.dart';

import '../grpc/grpc_client.dart';
import '../grpc/exchange_qr.dart';
import '../transport/ble_exchange.dart';
import '../transport/exchange_progress.dart';
import '../transport/ble_connection.dart';
import '../widgets/exchange_progress_view.dart';
import '../widgets/ble_estimate_dialog.dart';
import '../key_management.dart';
import '../log/firebase_service.dart';

/// QR コードから接続先(IP/Port)を取得し，gRPC で PSI を実行する画面。
///
/// QR を読み取れない場合に備えて，手入力による接続も提供する。
class ScannerPage extends StatefulWidget {
  const ScannerPage({
    super.key,
    this.purpose = ExchangeQrPurpose.psi,
    this.ownerName = '',
    this.period = const Duration(days: 1),
  });

  final ExchangeQrPurpose purpose;
  final String ownerName;
  final Duration period;

  @override
  State<ScannerPage> createState() => _ScannerPageState();
}

class _ScannerPageState extends State<ScannerPage> {
  final _progress = ExchangeProgress();
  late final _client = GrpcClient(progress: _progress);
  BleExchangeRpc? _bleRpc;

  bool isConnecting = false;
  bool _isProcessingScan = false;
  bool _isManualInputMode = false;

  final MobileScannerController _scannerController = MobileScannerController();

  // start/stop の連続呼び出しを避けるための排他
  bool _cameraLock = false;

  final TextEditingController ipController = TextEditingController();
  final TextEditingController portController = TextEditingController(
    text: '50051',
  );
  final TextEditingController nonceController = TextEditingController();

  Future<void> safeStopCamera() async {
    if (_cameraLock) return;
    _cameraLock = true;
    try {
      await _scannerController.stop();
    } catch (_) {}
    _cameraLock = false;
  }

  Future<void> safeStartCamera() async {
    if (_cameraLock) return;
    _cameraLock = true;
    try {
      await _scannerController.start();
    } catch (_) {}
    _cameraLock = false;
  }

  @override
  void dispose() {
    _progress.dispose();
    _bleRpc?.close(graceful: false);
    _client.disconnect();
    _scannerController.dispose();
    ipController.dispose();
    portController.dispose();
    nonceController.dispose();
    super.dispose();
  }

  Future<void> _confirmAndConnect(
    String ip,
    int port,
    int nonce, {
    ExchangeQr? bluetoothQr,
  }) async {
    if (isConnecting) return;
    isConnecting = true;
    await safeStopCamera();

    if (!mounted) return;
    final destination =
        bluetoothQr == null ? '$ip:$port' : 'QRを表示した端末（Bluetooth）';
    final ok = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder:
          (_) => AlertDialog(
            title: Text(
              widget.purpose == ExchangeQrPurpose.friend ? '友達登録の確認' : '顔見知り確認',
            ),
            content: Text(
              widget.purpose == ExchangeQrPurpose.friend
                  ? '$destination と友達登録しますか？\n共有期間：${widget.period.inDays}日'
                  : '$destination に接続しますか？',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('キャンセル'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('接続'),
              ),
            ],
          ),
    );

    if (ok != true) {
      isConnecting = false;
      // キャンセルした時
      _isProcessingScan = false;
      await safeStartCamera();
      return;
    }

    if (!mounted) return;
    _progress.reset();
    showDialog(
      context: context,
      barrierDismissible: false,
      barrierColor: Colors.black.withValues(alpha: 0.2),
      builder:
          (_) => AlertDialog(
            title: const Text('交換の進捗'),
            content: SizedBox(
              width: 320,
              child: ExchangeProgressView(progress: _progress),
            ),
          ),
    );

    var phase = 'grpc_connect';
    try {
      if (bluetoothQr == null) {
        await _client.connect(ip, port, nonce);
      } else {
        phase = 'ble_connect';
        final rpc = _bleRpc = BleExchangeRpc(progress: _progress);
        await rpc.connect(bluetoothQr);
        if (!mounted) {
          await rpc.close(graceful: false);
          return;
        }
        final kms = KeyManagementService();
        final localCount =
            widget.purpose == ExchangeQrPurpose.friend
                ? (widget.period.inMilliseconds / kms.slot.inMilliseconds)
                    .ceil()
                : (await kms.getAllGeneratedPublicKeys()).length +
                    (await kms.getAllCollectedPublicKeys()).length;
        final estimate = await rpc.estimate(
          localCount: localCount,
          friendRegistration: widget.purpose == ExchangeQrPurpose.friend,
          period: widget.period,
          nameBytes: utf8.encode(widget.ownerName).length,
        );
        if (!mounted) return;
        final proceed = await showDialog<bool>(
          context: context,
          barrierDismissible: false,
          builder:
              (context) => BleEstimateDialog(
                estimate: estimate,
                friendRegistration: widget.purpose == ExchangeQrPurpose.friend,
              ),
        );
        if (proceed != true) {
          await rpc.close();
          if (mounted) {
            Navigator.of(context, rootNavigator: true).pop();
            _isProcessingScan = false;
            await safeStartCamera();
          }
          return;
        }
        if (!mounted) return;
        await _client.connectTransport(rpc, () => rpc.close());
      }
      final Object result;
      if (widget.purpose == ExchangeQrPurpose.friend) {
        phase = 'nickname_schedule_exchange';
        await _client.exchangeNicknameSchedule(
          ownerName: widget.ownerName,
          period: widget.period,
          slot: KeyManagementService().slot,
        );
        await _logFriendRegistration('success');
        result = true;
      } else {
        result = await _client.executePsi();
      }
      if (mounted) {
        Navigator.of(context, rootNavigator: true).pop();
        Navigator.pop(context, result);
      }
    } on grpc.GrpcError catch (e) {
      await _logFriendRegistration('failure', reason: '${phase}_failed');
      var text = '${bluetoothQr == null ? 'gRPC' : 'Bluetooth'}交換に失敗しました：\n$e';
      if (bluetoothQr == null && e.code == grpc.StatusCode.unavailable) {
        text = 'IPアドレスとポート番号を確認してください：\n$e';
      } else if (e.code == grpc.StatusCode.unauthenticated) {
        text = '確認コードが正しくありません';
      }
      if (mounted) {
        Navigator.of(context, rootNavigator: true).pop();
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(text)));
      }
      _isProcessingScan = false;
      await safeStartCamera();
    } catch (e, stack) {
      await _logFriendRegistration('failure', reason: '${phase}_failed');
      debugPrint('Exchange failed at ${_progress.stage}: $e');
      if (e is BleConnectionFailed) {
        debugPrint('Original BLE error: ${e.cause}');
      }
      debugPrintStack(stackTrace: stack);
      if (mounted) {
        Navigator.of(context, rootNavigator: true).pop();
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              bluetoothQr != null
                  ? '段階：${_progress.stage}\n${e is PlatformException
                      ? 'Bluetooth交換に失敗しました（${e.code}）。QR表示側の待ち受けを確認して再接続してください。'
                      : e is StateError
                      ? e.message
                      : e.toString()}'
                  : widget.purpose == ExchangeQrPurpose.friend
                  ? '共有に失敗: $e'
                  : '接続に失敗しました: \n$e',
            ),
          ),
        );
      }
      _isProcessingScan = false;
      await safeStartCamera();
    } finally {
      await _client.disconnect();
      await _bleRpc?.close();
      _bleRpc = null;
      isConnecting = false;
    }
  }

  Future<void> _logFriendRegistration(String status, {String? reason}) async {
    if (widget.purpose != ExchangeQrPurpose.friend) return;
    await FirebaseService.logEvent(
      name: 'friend_register',
      parameters: {
        'status': status,
        if (reason != null) 'reason': reason,
        'period_days': widget.period.inDays,
      },
    );
  }

  Future<void> _onDetect(BarcodeCapture capture) async {
    if (isConnecting || _isProcessingScan) return;

    for (final barcode in capture.barcodes) {
      final raw = barcode.rawValue;
      if (raw == null) continue;

      _isProcessingScan = true;
      try {
        await safeStopCamera();
        final qr = ExchangeQr.parse(raw);
        if (qr.purpose != widget.purpose) {
          if (mounted) {
            ScaffoldMessenger.of(
              context,
            ).showSnackBar(const SnackBar(content: Text('用途が異なるQRコードです')));
          }
          throw const FormatException('QR purpose mismatch');
        }
        await _confirmAndConnect(
          qr.host,
          qr.port,
          qr.nonce,
          bluetoothQr: qr.transport == ExchangeTransport.bluetooth ? qr : null,
        );
      } catch (_) {
        _isProcessingScan = false;
        await safeStartCamera();
      }
      break;
    }
  }

  @override
  Widget build(BuildContext context) {
    final topInset = MediaQuery.of(context).padding.top;
    final size = MediaQuery.of(context).size;

    final overlay = const SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      statusBarIconBrightness: Brightness.light, // Android
      statusBarBrightness: Brightness.dark, // iOS
    );

    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: overlay,
      child: Scaffold(
        backgroundColor: Colors.black,
        body: Stack(
          fit: StackFit.expand,
          children: [
            if (!_isManualInputMode)
              Positioned.fill(
                child: Padding(
                  padding: EdgeInsets.only(top: topInset),
                  child: MobileScanner(
                    controller: _scannerController,
                    onDetect: _onDetect,
                    fit: BoxFit.cover,
                  ),
                ),
              ),

            Positioned(
              left: 0,
              right: 0,
              top: 0,
              child: Container(
                height: topInset + 96,
                decoration: const BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [Colors.black87, Colors.transparent],
                  ),
                ),
                child: Padding(
                  padding: EdgeInsets.only(top: topInset),
                  child: Stack(
                    alignment: Alignment.center,
                    children: [
                      Text(
                        'スキャン',
                        style: Theme.of(
                          context,
                        ).textTheme.titleLarge?.copyWith(color: Colors.white),
                      ),
                      Positioned(
                        left: 6,
                        child: IconButton(
                          icon: const Icon(Icons.close, color: Colors.white),
                          onPressed: () => Navigator.pop(context),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),

            if (!_isManualInputMode)
              Positioned(
                top: size.height * 0.25,
                left: 0,
                right: 0,
                child: Center(
                  child: Icon(
                    Icons.qr_code_scanner,
                    size: 200,
                    color: Colors.white.withValues(alpha: 0.25),
                  ),
                ),
              ),

            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              child: SafeArea(
                top: false,
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Container(
                    padding: const EdgeInsets.all(16),
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.6),
                      borderRadius: BorderRadius.circular(16),
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          'QRコードをカメラにかざしてください',
                          textAlign: TextAlign.center,
                          style: Theme.of(
                            context,
                          ).textTheme.labelLarge?.copyWith(color: Colors.white),
                        ),
                        const SizedBox(height: 12),
                        SizedBox(
                          width: double.infinity,
                          child: OutlinedButton.icon(
                            onPressed: () async {
                              setState(() => _isManualInputMode = true);
                              await safeStopCamera();
                            },
                            icon: const Icon(Icons.keyboard),
                            label: const Text('手入力で接続'),
                            style: OutlinedButton.styleFrom(
                              foregroundColor: Colors.white,
                              side: BorderSide(
                                color: Colors.white.withValues(alpha: 0.65),
                              ),
                              padding: const EdgeInsets.symmetric(
                                vertical: 12,
                                horizontal: 14,
                              ),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(12),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),

            if (_isManualInputMode) _manualBottomSheet(),
          ],
        ),
      ),
    );
  }

  Widget _manualBottomSheet() {
    return Align(
      alignment: Alignment.bottomCenter,
      child: SafeArea(
        top: false,
        child: Container(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
          decoration: const BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Text(
                    '手入力で接続',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  const Spacer(),
                  IconButton(
                    tooltip: '閉じる',
                    icon: const Icon(Icons.close),
                    onPressed: () async {
                      setState(() => _isManualInputMode = false);
                      _isProcessingScan = false;
                      await safeStartCamera();
                    },
                  ),
                ],
              ),
              const SizedBox(height: 12),
              TextField(
                controller: ipController,
                decoration: const InputDecoration(
                  labelText: 'IPアドレス',
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: portController,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(
                  labelText: 'ポート番号',
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
              ),
              const SizedBox(height: 16),
              TextField(
                controller: nonceController,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(
                  labelText: '確認コード',
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
              ),
              const SizedBox(height: 16),
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  onPressed:
                      () => _confirmAndConnect(
                        ipController.text.trim(),
                        int.tryParse(portController.text) ?? 50051,
                        int.tryParse(nonceController.text) ?? 0,
                      ),
                  icon: const Icon(Icons.link),
                  label: const Text('接続'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
