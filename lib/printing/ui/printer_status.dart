import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../ui/app_dialogs.dart';
import '../print_bridge.dart';

String _label(Object? status) => switch (status) {
  'ready' => '就绪',
  'offline' => '离线',
  'busy' => '忙碌',
  'fault' => '故障',
  'unavailable' => '状态读取失败',
  _ => '等待检测',
};

String _detail(BuildContext context, Json reading) {
  final status = _label(reading['status']);
  final reason = reading['reason'];
  final checkedAt = reading['lastReadAt'];
  final time = checkedAt is int
      ? MaterialLocalizations.of(context).formatTimeOfDay(
          TimeOfDay.fromDateTime(
            DateTime.fromMillisecondsSinceEpoch(checkedAt),
          ),
        )
      : null;
  return [
    if (reading['location'] case final String location when location.isNotEmpty)
      location,
    if (reason is String && reason.isNotEmpty && reason != status)
      '$status（$reason）'
    else
      status,
    if (time != null) '上次读数 $time',
  ].join(' · ');
}

class PrinterStatusStrip extends StatelessWidget {
  const PrinterStatusStrip({required this.bridge, super.key});

  final PrintBridge bridge;

  @override
  Widget build(BuildContext context) {
    final readings = bridge.printerStates.toList();
    if (!bridge.connected || readings.isEmpty) return const SizedBox.shrink();
    final counts = <String, int>{};
    for (final reading in readings) {
      counts.update(
        _label(reading['status']),
        (count) => count + 1,
        ifAbsent: () => 1,
      );
    }
    final summary = readings.length == 1
        ? '${readings.single['printer']} · ${_detail(context, readings.single)}'
        : counts.entries
              .map((entry) => '${entry.value} 台${entry.key}')
              .join(' · ');
    return Align(
      alignment: Alignment.centerLeft,
      child: TextButton.icon(
        onPressed: () => showDialog<void>(
          context: context,
          builder: (context) => ListenableBuilder(
            listenable: bridge,
            builder: (context, _) => AlertDialog(
              title: const Text('打印机状态'),
              content: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (!bridge.connected) const Text('打印服务已断开'),
                    if (bridge.connected)
                      for (final reading in bridge.printerStates)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 12),
                          child: Text(
                            '${reading['printer']}\n${_detail(context, reading)}',
                          ),
                        ),
                  ],
                ),
              ),
              actions: [
                if (bridge.connected)
                  TextButton(
                    onPressed: () async {
                      try {
                        final text = await bridge.call(
                          'readPrinterDiagnostics',
                        ) as String;
                        await Clipboard.setData(ClipboardData(text: text));
                        if (context.mounted) {
                          await showAppMessage(context, message: '打印机诊断已复制');
                        }
                      } catch (e) {
                        if (context.mounted) {
                          await showAppMessage(
                            context,
                            message: '复制打印机诊断失败。请重新打开打印机状态后重试。',
                          );
                        }
                      }
                    },
                    child: const Text('复制诊断'),
                  ),
                TextButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: const Text('关闭'),
                ),
              ],
            ),
          ),
        ),
        icon: const Icon(Icons.print_outlined, size: 18),
        label: Text(summary, maxLines: 1, overflow: TextOverflow.ellipsis),
      ),
    );
  }
}

Future<void> showPrinterOffline(
  BuildContext context, {
  required PrintBridge bridge,
  required String printer,
  required String message,
}) => showDialog<void>(
  context: context,
  builder: (context) =>
      _PrinterOfflineDialog(bridge: bridge, printer: printer, message: message),
);

class _PrinterOfflineDialog extends StatefulWidget {
  const _PrinterOfflineDialog({
    required this.bridge,
    required this.printer,
    required this.message,
  });

  final PrintBridge bridge;
  final String printer;
  final String message;

  @override
  State<_PrinterOfflineDialog> createState() => _PrinterOfflineDialogState();
}

class _PrinterOfflineDialogState extends State<_PrinterOfflineDialog> {
  bool _checking = false;
  String? _error;

  Future<void> _refresh() async {
    setState(() {
      _checking = true;
      _error = null;
    });
    try {
      await widget.bridge.refreshPrinterStatus(widget.printer);
    } catch (error) {
      if (mounted) setState(() => _error = appErrorMessage(error));
    } finally {
      if (mounted) setState(() => _checking = false);
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.bridge,
    builder: (context, _) {
      final connected = widget.bridge.connected;
      final reading = widget.bridge.printerStates
          .where((entry) => entry['printer'] == widget.printer)
          .firstOrNull;
      final ready = connected && reading?['status'] == 'ready';
      return AlertDialog(
        title: Text(ready ? '打印机已就绪' : '打印机未就绪'),
        content: SelectableText(
          _error ??
              (!connected
                  ? '打印服务已断开，请检查工作台连接。'
                  : ready
                  ? '${widget.printer} 已就绪。关闭后可以重新试印。'
                  : reading == null
                  ? widget.message
                  : '${widget.printer}\n${_detail(context, reading)}\n请检查打印机电源和连接。'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('关闭'),
          ),
          if (!ready)
            FilledButton(
              onPressed: connected && !_checking ? _refresh : null,
              child: Text(_checking ? '正在检测…' : '重新检测'),
            ),
        ],
      );
    },
  );
}
