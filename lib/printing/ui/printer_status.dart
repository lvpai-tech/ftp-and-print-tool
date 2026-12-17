import 'dart:async';
import 'dart:io';
import 'dart:math' show max;

import 'package:package_info_plus/package_info_plus.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../ui/app_dialogs.dart';
import '../../ui/design.dart';
import '../../ui/dropdown_field.dart';
import '../../ui/workstation_form_dialog.dart';
import '../../ui/workstation_selectable_text.dart';
import '../../workstation_time.dart';
import '../print_bridge.dart';

part 'printer_diagnostics.dart';
part 'printer_queues.dart';

String _label(Object? status) => switch (status) {
  'ready' => '就绪',
  'offline' => '离线',
  'busy' => '忙碌',
  'fault' => '故障',
  'unavailable' => '状态读取失败',
  _ => '等待检测',
};

String? _readTime(Json reading) {
  final checkedAt = reading['lastReadAt'];
  return checkedAt is int
      ? formatWallClock(
          shanghaiWallClock(DateTime.fromMillisecondsSinceEpoch(checkedAt)),
        ).substring(11, 16)
      : null;
}

String _detail(Json reading) {
  final status = _label(reading['status']);
  final reason = reading['reason'];
  final time = _readTime(reading);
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

class PrinterQueueButton extends StatelessWidget {
  const PrinterQueueButton({required this.bridge, super.key});

  final PrintBridge bridge;

  @override
  Widget build(BuildContext context) {
    final readings = bridge.printerStates.toList();
    if (!bridge.connected || readings.isEmpty) return const SizedBox.shrink();
    final issues = readings.where(_hasIssue).toList();
    final fault = issues.any(
      (r) => const {'offline', 'fault'}.contains(r['status']),
    );
    final (suffix, color) = switch (issues) {
      [final r] when fault => (_reason(r), WorkstationStyle.bad),
      [_] => ('状态未知', WorkstationStyle.warn),
      [_, _, ...] => (
        '${issues.length} 台异常',
        fault ? WorkstationStyle.bad : WorkstationStyle.warn,
      ),
      _
          when readings.any(
            (r) => !const {'ready', 'busy'}.contains(r['status']),
          ) =>
        ('等待检测', WorkstationStyle.warn),
      _ when bridge.printing => ('打印中', WorkstationStyle.brandText),
      _ when readings.any((r) => r['status'] == 'busy') => (
        '忙碌',
        WorkstationStyle.brandText,
      ),
      _ => ('', WorkstationStyle.ok),
    };
    return Tooltip(
      message: readings
          .map((r) => "${r['printer']} · ${_detail(r)}")
          .join('\n'),
      child: TextButton.icon(
        style: TextButton.styleFrom(
          foregroundColor: issues.isEmpty ? WorkstationStyle.ink : color,
          backgroundColor: color.withValues(alpha: .08),
          shape: WorkstationStyle.controlShape,
          minimumSize: const Size(0, 40),
        ),
        onPressed: () => showDialog<void>(
          context: context,
          builder: (_) => _PrinterQueues(
            bridge: bridge,
            profile: bridge.config['activeScenicProfileId'],
          ),
        ),
        icon: Icon(Icons.circle, size: 10, color: color),
        label: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 168),
          child: Text(
            suffix.isEmpty ? '打印队列' : '打印队列 · $suffix',
            style: issues.isEmpty ? null : TextStyle(color: color),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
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

class PrinterWarnings extends StatefulWidget {
  const PrinterWarnings({
    required this.bridge,
    required this.errors,
    super.key,
  });
  final PrintBridge bridge;
  final Map errors;

  @override
  State<PrinterWarnings> createState() => _PrinterWarningsState();
}

class _PrinterWarningsState extends State<PrinterWarnings> {
  final checking = <String>{};

  Future<void> _check(String printer) async {
    setState(() => checking.add(printer));
    try {
      final reading = await widget.bridge.refreshPrinterStatus(printer);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('$printer · ${_detail(reading)}')),
        );
      }
    } catch (error) {
      if (mounted) {
        await showAppMessage(context, message: appErrorMessage(error));
      }
    } finally {
      if (mounted) setState(() => checking.remove(printer));
    }
  }

  @override
  Widget build(BuildContext context) {
    final bridge = widget.bridge;
    final state = bridge.state;
    final unready = state['unreadyPrinters'] as List? ?? const [];
    final readings = bridge.printerStates.toList();
    return ConstrainedBox(
      constraints: const BoxConstraints(maxHeight: 112),
      child: SingleChildScrollView(
        primary: false,
        child: Column(
          children: [
            for (final r in readings)
              if (state['autoPrint'] == true &&
                  r['autoPrint'] != false &&
                  _hasIssue(r) &&
                  !widget.errors.containsKey(r['printer']))
                _row(
                  r['printer'] as String,
                  _reason(r),
                  true,
                  readings.length == 1,
                  state['autoPrint'] == true,
                ),
            for (final entry in widget.errors.entries)
              _row(
                entry.key as String,
                appErrorMessage(entry.value),
                unready.contains(entry.key),
                readings.length == 1 && readings.single['printer'] == entry.key,
                state['autoPrint'] == true,
              ),
          ],
        ),
      ),
    );
  }

  Widget _row(
    String printer,
    String reason,
    bool device,
    bool single,
    bool auto,
  ) {
    final message = device ? _hint(reason) : reason;
    final text = single && device ? message : '$printer · $message';
    final busy = checking.contains(printer);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      child: Row(
        children: [
          const Icon(
            Icons.info_outline,
            size: 18,
            color: WorkstationStyle.warn,
          ),
          const SizedBox(width: 8),
          Flexible(
            child: Tooltip(
              message: text,
              child: Text(
                text,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: WorkstationStyle.warn),
              ),
            ),
          ),
          if (device && widget.bridge.canSend)
            Tooltip(
              message: auto ? '设备就绪后将恢复自动派单' : '更新打印机状态',
              child: TextButton(
                onPressed: busy ? null : () => _check(printer),
                child: Text(busy ? '检测中…' : '重新检测'),
              ),
            ),
          if (device && widget.bridge.canSend)
            TextButton(
              onPressed: () =>
                  _showDiagnostics(context, widget.bridge, printer),
              child: const Text('故障详情'),
            ),
        ],
      ),
    );
  }
}

String _hint(String reason) {
  final faults = reason.split('、');
  if (faults.contains('离线')) return '请检查打印机电源和连接';
  if (faults.contains('卡纸')) return '请清除卡纸后重新检测';
  if (faults.contains('缺纸')) return '请补充纸张后重新检测';
  if (reason == '故障') return '打印机未就绪，请查看设备面板或系统打印队列';
  return '$reason，请检查打印机状态';
}
