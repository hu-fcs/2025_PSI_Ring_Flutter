import 'package:flutter/foundation.dart';

/// Local progress only. These notifications never enter the wire protocol.
class ExchangeProgress extends ChangeNotifier {
  String stage = '接続を準備しています';
  String detail = '';
  String transportInfo = '';
  int? completed;
  int? total;
  DateTime startedAt = DateTime.now();
  DateTime stageStartedAt = DateTime.now();
  DateTime? _lastTransferUpdate;
  bool _disposed = false;

  void reset() {
    startedAt = DateTime.now();
    transportInfo = '';
    setStage('接続を準備しています');
  }

  void setTransportInfo(String label) {
    if (_disposed || transportInfo == label) return;
    transportInfo = label;
    notifyListeners();
  }

  void setWaiting(String label) {
    if (_disposed) return;
    detail = label;
    completed = null;
    total = null;
    _lastTransferUpdate = null;
    notifyListeners();
  }

  void setStage(String label) {
    if (_disposed) return;
    stage = label;
    detail = '';
    completed = null;
    total = null;
    stageStartedAt = DateTime.now();
    _lastTransferUpdate = null;
    notifyListeners();
  }

  void setTransfer(String label, int done, int length) {
    if (_disposed) return;
    final now = DateTime.now();
    if (detail == label &&
        done != length &&
        _lastTransferUpdate != null &&
        now.difference(_lastTransferUpdate!).inMilliseconds < 100) {
      return;
    }
    detail = label;
    completed = done;
    total = length;
    _lastTransferUpdate = now;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

String exchangeOperationLabel(int method) => switch (method) {
  0 => '通信の終了を確認しています',
  1 => 'PSI の暗号化集合を交換しています',
  2 => 'PSI の共通集合を確認しています',
  3 => '相互認証のチャレンジを交換しています',
  4 => 'リング署名を交換・検証しています',
  5 => '友達登録の情報を交換しています',
  6 => '友達登録の保存結果を確認しています',
  7 => '通信速度と交換件数を確認しています',
  _ => '交換しています',
};
