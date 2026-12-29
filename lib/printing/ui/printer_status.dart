import 'dart:async';
import 'dart:io';
import 'dart:math' show max;

import 'package:package_info_plus/package_info_plus.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../ui/anchored_dropdown.dart';
import '../../ui/app_dialogs.dart';
import '../../ui/design.dart';
import '../../ui/dropdown_field.dart';
import '../../ui/workstation_form_dialog.dart';
import '../../ui/workstation_selectable_text.dart';
import '../../workstation_time.dart';
import '../print_bridge.dart';
import '../native/cups.dart' show PrintCups;

part 'auto_print_control.dart';
part 'printer_diagnostics.dart';
part 'printer_queues.dart';

bool _communication(Json? reading) =>
    reading?['reasonCode'] == PrintCups.communicationCode;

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

// 只决定先提示哪一项，送打检查仍使用全部系统标志。
String _primaryReason(String reason) {
  if (!reason.contains('、')) return reason;
  final flags = reason.split('、');
  for (final label in const [
    '卡纸',
    '盖板打开',
    '出纸托盘已满',
    '缺纸',
    '等待手动进纸',
    '纸张异常',
    '缺墨',
    '已暂停',
    '内存不足',
    '离线',
    '拒收作业',
    '需要人工处理',
    '不可用',
    '故障',
  ]) {
    if (flags.contains(label)) return label;
  }
  return reason;
}

String _queueReason(Json reading) {
  final reason = _primaryReason(_reason(reading));
  if (reading['windowsStatus'] is int) {
    if (reason == '离线' && reading['workOffline'] == true) return '脱机模式';
    if (reason == '故障') return '系统报错';
  }
  return reason;
}

String _detail(Json reading) {
  final status = _label(reading['status']);
  final reason = reading['reason'];
  final time = _readTime(reading);
  return [
    if (reading['location'] case final String location when location.isNotEmpty)
      location,
    if (const {'offline', 'fault'}.contains(reading['status']))
      _queueReason(reading)
    else if (reason is String && reason.isNotEmpty && reason != status)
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
    if (!bridge.connected || (readings.isEmpty && !bridge.showPrinting)) {
      return const SizedBox.shrink();
    }
    final issues = readings.where(_hasIssue).toList();
    final warning = readings.any(_communication);
    final fault = issues.any(
      (r) => const {'offline', 'fault'}.contains(r['status']),
    );
    final (suffix, color) = switch (issues) {
      [final r] when fault => (
        _queueReason(r),
        _communication(r) ? WorkstationStyle.warn : WorkstationStyle.bad,
      ),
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
      _ when bridge.showPrinting => ('打印中', WorkstationStyle.brandText),
      _ when readings.any((r) => r['status'] == 'busy') => (
        '忙碌',
        WorkstationStyle.brandText,
      ),
      _ when warning => ('通信警告', WorkstationStyle.warn),
      _ => ('', WorkstationStyle.ok),
    };
    final printing = suffix == '打印中';
    return Tooltip(
      message: [
        if (printing) '正在打印，请勿关闭设备',
        for (final r in readings) "${r['printer']} · ${_detail(r)}",
      ].join('\n'),
      child: TextButton.icon(
        style: TextButton.styleFrom(
          foregroundColor: issues.isEmpty && !warning
              ? WorkstationStyle.ink
              : color,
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
        icon: SizedBox.square(
          dimension: 16,
          child: Stack(
            alignment: Alignment.center,
            children: [
              if (printing && !MediaQuery.disableAnimationsOf(context))
                Positioned.fill(
                  child: CircularProgressIndicator(
                    color: color,
                    strokeWidth: 2,
                  ),
                )
              else
                Icon(Icons.circle, size: 10, color: color),
              if (!printing &&
                  (bridge.pollingForJobs ||
                      bridge.state['quietListing'] == true))
                Positioned.fill(child: _QueueRefreshIndicator(color: color)),
            ],
          ),
        ),
        label: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 168),
          child: Text(
            suffix.isEmpty ? '打印队列' : '打印队列 · $suffix',
            style: issues.isEmpty && !warning ? null : TextStyle(color: color),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ),
    );
  }
}

// 短请求在指示器出现前就已完成，避免状态点每隔几秒闪一下。
class _QueueRefreshIndicator extends StatefulWidget {
  const _QueueRefreshIndicator({required this.color});
  final Color color;

  @override
  State<_QueueRefreshIndicator> createState() => _QueueRefreshIndicatorState();
}

class _QueueRefreshIndicatorState extends State<_QueueRefreshIndicator> {
  late final Timer delay;
  bool visible = false;

  @override
  void initState() {
    super.initState();
    delay = Timer(const Duration(milliseconds: 350), () {
      setState(() => visible = true);
    });
  }

  @override
  void dispose() {
    delay.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => visible
      ? CircularProgressIndicator(
          semanticsLabel: '正在刷新打印队列',
          color: widget.color,
          strokeWidth: 1.5,
          value: MediaQuery.disableAnimationsOf(context) ? .75 : null,
        )
      : const SizedBox.shrink();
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

String _hint(String reported) {
  final reason = _primaryReason(reported);
  if (reason == '通信异常') return '请检查打印机面板、网络和系统队列，工作台会自动复查';
  if (reason == '离线') return '请检查打印机电源和连接';
  if (reason == '卡纸') return '请清除卡纸后重新检测';
  if (reason == '缺纸') return '请补充纸张后重新检测';
  if (reason == '故障') return '打印机未就绪，请查看设备面板或系统打印队列';
  return '$reason，请检查打印机状态';
}
