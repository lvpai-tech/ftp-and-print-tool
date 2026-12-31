part of 'printer_status.dart';

class AutoPrintControl extends StatelessWidget {
  const AutoPrintControl({
    super.key,
    required this.bridge,
    required this.onChange,
  });

  final PrintBridge bridge;
  final void Function(bool enabled, String? printer) onChange;

  @override
  Widget build(BuildContext context) {
    final devices = bridge.printerStates.toList();
    final eligible = devices.where((r) => r['autoPrint'] == true).length;
    final count = devices.where((r) => bridge.autoEnabled(r['printer'])).length;
    final singles = bridge.state['singleOnlyPrinter'] != null;
    final compact = MediaQuery.sizeOf(context).width < 480;
    final available = bridge.configured && bridge.canSend;
    return AnchoredDropdown(
      enabled: available,
      menuWidth: 460,
      preferredHeight: 550,
      triggerBuilder: (context, focus, open, toggle) => OutlinedButton(
        focusNode: focus,
        onPressed: available ? toggle : null,
        style: OutlinedButton.styleFrom(
          foregroundColor: open || count > 0 || singles
              ? WorkstationStyle.brandText
              : WorkstationStyle.ink,
          backgroundColor: open ? WorkstationStyle.accentSoft : null,
          padding: EdgeInsets.symmetric(horizontal: compact ? 6 : 10),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: 6,
          children: [
            if (singles && count == 0)
              const Text('仅接单张')
            else ...[
              const Text('自动打印'),
              Text('$count/$eligible'),
            ],
            if (!compact)
              Icon(open ? Icons.expand_less : Icons.expand_more, size: 18),
          ],
        ),
      ),
      menuBuilder: (context, close) => LayoutBuilder(
        builder: (context, box) {
          final heading = Row(
            children: [
              const Text('自动打印', style: WorkText.card),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  singles ? '普通单 $count / $eligible 台' : '已开启 $count / $eligible 台',
                  style: WorkText.detail,
                ),
              ),
              IconButton(
                tooltip: '收起自动打印',
                onPressed: close,
                icon: const Icon(Icons.close, size: 18),
              ),
            ],
          );
          final actions = Row(
            spacing: 10,
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: count > 0
                      ? () => onChange(false, null)
                      : null,
                  icon: const Icon(Icons.pause, size: 17),
                  label: const Text('全部暂停'),
                ),
              ),
              Expanded(
                child: FilledButton.tonalIcon(
                  onPressed: count + (singles ? 1 : 0) < eligible &&
                          bridge.canStartAutoPrint
                      ? () => onChange(true, null)
                      : null,
                  icon: const Icon(Icons.play_arrow, size: 17),
                  label: const Text('全部开始'),
                ),
              ),
            ],
          );
          final rows = ListView(
            primary: false,
            shrinkWrap: true,
            padding: EdgeInsets.zero,
            children: [
              for (final device in devices) _device(device, box.maxWidth),
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 12),
                child: Text(
                  eligible == 0
                      ? '请在打印设置中启用参与自动派单的打印机。'
                      : singles
                      ? '商户单张仍会打印。恢复普通单请到商户端「设备」。'
                      : '暂停只影响普通订单，商户单张仍会打印。已送印的照片仍可能出纸。',
                  style: WorkText.detail.copyWith(
                    color: WorkstationStyle.muted,
                  ),
                ),
              ),
            ],
          );
          return Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            child: box.maxHeight < 220
                ? SingleChildScrollView(
                    child: Column(children: [heading, actions, rows]),
                  )
                : Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      heading,
                      Flexible(child: rows),
                      actions,
                    ],
                  ),
          );
        },
      ),
    );
  }

  Widget _device(Json reading, double width) {
    final name = reading['printer'] as String;
    final eligible = reading['autoPrint'] == true;
    final singleOnly = bridge.state['singleOnlyPrinter'] == name;
    final enabled = bridge.autoEnabled(name) || singleOnly;
    final state = bridge.state;
    final active = (state['printerJobs'] as Map?)?[name] as Json?;
    final recovery = (state['recoveryJobs'] as List? ?? const [])
        .whereType<Json>()
        .where(
          (job) =>
              job['printer'] == name &&
              (job['autoPaused'] == true || job['autoRecovering'] == true),
        )
        .firstOrNull;
    final job = active ?? recovery;
    final fault = _hasIssue(reading);
    final label = !eligible
        ? '未参与派单'
        : !enabled
        ? '已暂停'
        : fault
        ? _queueReason(reading)
        : active != null
        ? '打印中'
        : singleOnly
        ? '仅接单张'
        : recovery?['autoRecovering'] == true
        ? '准备续打'
        : reading['status'] == 'ready'
        ? '等待接单'
        : reading['status'] == 'busy'
        ? '忙碌'
        : '等待检测';
    final color = fault
        ? WorkstationStyle.bad
        : enabled
        ? WorkstationStyle.ok
        : WorkstationStyle.muted;
    final total = job?['totalSheets'] as int?;
    final done = job?['completedSheets'] as int? ?? 0;
    final details = [
      if (job != null) '#${job['id']}',
      if (total != null) '$done / $total 张',
      if (!enabled && fault) _queueReason(reading),
      if (job == null && (reading['location'] as String? ?? '').isNotEmpty)
        reading['location'],
    ].join(' · ');
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 13),
      decoration: const BoxDecoration(
        border: Border(top: BorderSide(color: WorkstationStyle.line)),
      ),
      child: Row(
        spacing: 10,
        children: [
          if (width >= 410)
            const Icon(Icons.print_outlined, color: WorkstationStyle.muted),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 4,
              children: [
                Tooltip(
                  message: name,
                  child: Text(
                    name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: WorkText.action,
                  ),
                ),
                if (details.isNotEmpty)
                  Text(
                    details,
                    style: WorkText.detail,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                if (total != null && total > 0)
                  LinearProgressIndicator(
                    value: (done / total).clamp(0, 1),
                    minHeight: 4,
                    color: enabled
                        ? WorkstationStyle.accent
                        : WorkstationStyle.muted,
                    backgroundColor: WorkstationStyle.line,
                  ),
              ],
            ),
          ),
          Tooltip(
            message: label,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 88),
              child: Text(
                label,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: WorkText.detail.copyWith(color: color),
              ),
            ),
          ),
          if (eligible && !singleOnly)
            OutlinedButton.icon(
              onPressed: enabled || bridge.canStartAutoPrint
                  ? () => onChange(!enabled, name)
                  : null,
              style: OutlinedButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 10),
                foregroundColor: enabled
                    ? WorkstationStyle.ink
                    : WorkstationStyle.brandText,
                backgroundColor: enabled ? null : WorkstationStyle.accentSoft,
              ),
              icon: Icon(enabled ? Icons.pause : Icons.play_arrow, size: 16),
              label: Text(enabled ? '暂停' : '继续'),
            ),
        ],
      ),
    );
  }
}
