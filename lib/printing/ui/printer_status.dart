import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../ui/app_dialogs.dart';
import '../../ui/dropdown_field.dart';
import '../../ui/workstation_form_dialog.dart';
import '../../ui/workstation_selectable_text.dart';
import '../../workstation_time.dart';
import '../print_bridge.dart';

String _label(Object? status) => switch (status) {
  'ready' => '就绪',
  'offline' => '离线',
  'busy' => '忙碌',
  'fault' => '故障',
  'unavailable' => '状态读取失败',
  _ => '等待检测',
};

String _detail(Json reading) {
  final status = _label(reading['status']);
  final reason = reading['reason'];
  final checkedAt = reading['lastReadAt'];
  final time = checkedAt is int
      ? formatWallClock(
          shanghaiWallClock(DateTime.fromMillisecondsSinceEpoch(checkedAt)),
        ).substring(11, 16)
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
        ? '${readings.single['printer']} · ${_detail(readings.single)}'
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
                            '${reading['printer']}\n${_detail(reading)}',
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

Future<void> showPrinterNotReady(
  BuildContext context, {
  required PrintBridge bridge,
  required String printer,
  required String message,
}) => showDialog<void>(
  context: context,
  barrierDismissible: false,
  builder: (context) => _PrinterNotReadyDialog(
    bridge: bridge,
    printer: printer,
    message: message,
  ),
);

class _PrinterNotReadyDialog extends StatefulWidget {
  const _PrinterNotReadyDialog({
    required this.bridge,
    required this.printer,
    required this.message,
  });

  final PrintBridge bridge;
  final String printer;
  final String message;

  @override
  State<_PrinterNotReadyDialog> createState() => _PrinterNotReadyDialogState();
}

class _PrinterNotReadyDialogState extends State<_PrinterNotReadyDialog> {
  bool _checking = false;
  bool _loading = false;
  bool _switching = false;
  Json? _reading;
  List<Json>? _alternatives;
  Json? _choice;
  String? _switched;
  String? _error;

  bool get _busy => _checking || _loading || _switching;

  Future<void> _refresh() async {
    setState(() {
      _checking = true;
      _error = null;
    });
    try {
      final reading = await widget.bridge.refreshPrinterStatus(widget.printer);
      if (mounted) setState(() => _reading = reading);
    } catch (error) {
      if (mounted) setState(() => _error = appErrorMessage(error));
    } finally {
      if (mounted) setState(() => _checking = false);
    }
  }

  Future<void> _loadAlternatives() async {
    setState(() {
      _loading = true;
      _error = null;
      _alternatives = null;
      _choice = null;
    });
    try {
      final result = await widget.bridge.call('listReadyTrialPrinters', [
        widget.printer,
      ]) as List;
      if (mounted) setState(() => _alternatives = result.cast<Json>());
    } catch (error) {
      if (mounted) setState(() => _error = appErrorMessage(error));
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _switchPrinter() async {
    final name = _choice!['Name'] as String;
    setState(() {
      _switching = true;
      _error = null;
    });
    try {
      await widget.bridge.run('switchTrialPrinter', [widget.printer, name]);
      if (mounted) setState(() => _switched = name);
    } catch (error) {
      if (mounted) {
        setState(() {
          _alternatives = null;
          _choice = null;
          _error = appErrorMessage(error);
        });
      }
    } finally {
      if (mounted) setState(() => _switching = false);
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.bridge,
    builder: (context, _) {
      final connected = widget.bridge.connected;
      final reading = _reading;
      final ready = connected && reading?['status'] == 'ready';
      final canAct = connected && !_busy && !widget.bridge.busy;
      final switched = _switched;
      final alternatives = _alternatives;
      final choosing = alternatives?.isNotEmpty == true;
      final choice = _choice;
      final device = choice == null
          ? ''
          : [
                  choice['Description'],
                  choice['DriverName'],
                  choice['Location'],
                  choice['PortName'],
                ]
                .whereType<String>()
                .where((value) => value.trim().isNotEmpty)
                .toSet()
                .join(' · ');
      return PopScope(
        canPop: !_switching,
        child: WorkstationFormDialog(
          title: switched != null
              ? '已切换打印机'
              : ready
              ? '打印机已就绪'
              : '打印机未就绪',
          canClose: !_switching,
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              WorkstationSelectableText(
                !connected
                    ? '打印服务已断开，请检查工作台连接。'
                    : switched != null
                    ? '已将 $switched 设为手动及试印默认队列。关闭后请重新试印。'
                    : ready
                    ? '${widget.printer} 已就绪。关闭后可以重新试印。'
                    : reading == null
                    ? widget.message
                    : '${widget.printer}\n${_detail(reading)}',
              ),
              if (connected && switched == null && !ready) ...[
                const SizedBox(height: 12),
                if (_loading) const Text('正在检测其他打印队列…'),
                if (alternatives?.isEmpty == true)
                  const Text('暂未找到其他已就绪的照片打印队列。'),
                if (choosing) ...[
                  DropdownField<Json>(
                    label: '目标打印队列',
                    placeholder: '请选择已就绪的队列',
                    options: alternatives!,
                    labelFor: (queue) => queue['Name'] as String,
                    value: choice,
                    searchHint: '搜索打印机',
                    onChanged: canAct
                        ? (value) => setState(() => _choice = value)
                        : null,
                  ),
                  if (device.isNotEmpty) ...[
                    const SizedBox(height: 6),
                    WorkstationSelectableText(device),
                  ],
                ],
              ],
              if (_error case final error?) ...[
                const SizedBox(height: 8),
                Text(
                  error,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ],
            ],
          ),
          actions: [
            TextButton(
              onPressed: _switching ? null : () => Navigator.of(context).pop(),
              child: const Text('关闭'),
            ),
            if (switched == null && !ready) ...[
              TextButton(
                onPressed: canAct ? _refresh : null,
                child: Text(_checking ? '正在检测…' : '重新检测'),
              ),
              FilledButton(
                onPressed: !canAct
                    ? null
                    : !choosing
                    ? _loadAlternatives
                    : choice == null
                    ? null
                    : _switchPrinter,
                child: Text(
                  _switching
                      ? '正在切换…'
                      : choosing
                      ? '确认切换'
                      : '切换打印机',
                ),
              ),
            ],
          ],
        ),
      );
    },
  );
}
