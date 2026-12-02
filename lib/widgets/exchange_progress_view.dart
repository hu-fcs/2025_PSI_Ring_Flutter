import 'dart:async';

import 'package:flutter/material.dart';

import '../transport/exchange_progress.dart';

class ExchangeProgressView extends StatefulWidget {
  const ExchangeProgressView({super.key, required this.progress});
  final ExchangeProgress progress;

  @override
  State<ExchangeProgressView> createState() => _ExchangeProgressViewState();
}

class _ExchangeProgressViewState extends State<ExchangeProgressView> {
  late final Timer _timer;

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) => setState(() {}));
  }

  @override
  void dispose() {
    _timer.cancel();
    super.dispose();
  }

  String _elapsed(DateTime since) {
    final seconds = DateTime.now().difference(since).inSeconds;
    return '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.progress,
    builder: (context, _) {
      final progress = widget.progress;
      final total = progress.total;
      final done = progress.completed;
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            progress.stage,
            style: Theme.of(context).textTheme.titleMedium,
            semanticsLabel: '現在の段階 ${progress.stage}',
          ),
          const SizedBox(height: 12),
          if (total != null && total > 0 && done != null) ...[
            LinearProgressIndicator(value: (done / total).clamp(0, 1)),
            const SizedBox(height: 8),
            Text(
              '${progress.detail}  ${(100 * done / total).floor()}%\n$done / $total バイト',
            ),
          ] else if (progress.detail.isNotEmpty)
            Text(progress.detail),
          const SizedBox(height: 12),
          if (progress.transportInfo.isNotEmpty)
            Text(
              progress.transportInfo,
              style: Theme.of(context).textTheme.bodySmall,
            ),
          Text(
            'この段階 ${_elapsed(progress.stageStartedAt)}・全体 ${_elapsed(progress.startedAt)}',
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ],
      );
    },
  );
}
