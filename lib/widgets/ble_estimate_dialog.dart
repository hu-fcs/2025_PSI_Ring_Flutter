import 'package:flutter/material.dart';

import '../transport/ble_transfer_estimate.dart';

class BleEstimateDialog extends StatelessWidget {
  const BleEstimateDialog({
    super.key,
    required this.estimate,
    required this.friendRegistration,
  });
  final BleTransferEstimate estimate;
  final bool friendRegistration;

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Bluetooth交換を続けますか？'),
    scrollable: true,
    content: Text(
      '想定通信時間 ${estimate.formattedDuration}\n\n'
      '自分 ${estimate.localCount}件・相手 ${estimate.remoteCount}件\n'
      '送信 ${estimate.sendPacketSize}バイト／受信 ${estimate.receivePacketSize}バイト単位\n\n'
      '試験転送の実測から算出した目安です。'
      '${friendRegistration ? '' : 'PSIは署名交換が必要な場合を含みます。'}'
      '計算・保存の時間や再送によって長くなることがあります。',
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context, false),
        child: const Text('中止'),
      ),
      FilledButton(
        onPressed: () => Navigator.pop(context, true),
        child: const Text('続行'),
      ),
    ],
  );
}
