part of 'printer_status.dart';

bool _hasIssue(Json value) =>
    const {'fault', 'offline'}.contains(value['status']) ||
    value['status'] == 'unavailable' && value['checkedAt'] != null;

String _reason(Json value) {
  final reason = value['reason'];
  return reason is String && reason.isNotEmpty
      ? reason
      : _label(value['status']);
}

String _stamp(Object? value) {
  final instant = switch (value) {
    int ms => DateTime.fromMillisecondsSinceEpoch(ms),
    String text => DateTime.tryParse(text),
    _ => null,
  };
  return instant == null ? '未记录' : formatWallClock(shanghaiWallClock(instant));
}

String _windowsCode(int status) =>
    '0x${status.toRadixString(16).toUpperCase().padLeft(8, '0')}';

String? _windowsHint(Json reading, String reason) {
  if (reading['windowsStatus'] is! int ||
      !const {'故障', '离线', '不可用'}.contains(reason)) {
    return null;
  }
  if (reading['workOffline'] == true) {
    return 'Windows 已启用「脱机使用打印机」。请在系统打印队列中核对脱机设置。';
  }
  final check = switch (reading['portType']) {
    'USB' => '请检查电源和 USB 连接线。',
    'WSD' => '请检查电源、局域网连接和 Windows 设备发现状态。',
    'EpsonNet' => '请检查电源、网络和 EpsonNet 打印端口配置。',
    'TCP/IP' => '请检查电源、网络和打印机 IP 地址是否与端口配置一致。',
    _ => '请检查电源、设备连接和系统打印队列。',
  };
  return '暂不向这台打印机派单。$check工作台会自动复查，已有作业请先核对出纸。';
}

String _eventText(Json row) {
  final status = row['action'] == '试打印'
      ? row['status']
      : _primaryReason(_reason(row));
  final time = _stamp(row['at']);
  return [
    time.length > 5 ? time.substring(5) : time,
    row['action'],
    status,
    if (row['failure'] case final String failure when failure.isNotEmpty)
      failure,
    if (row['previousCount'] case final int count) '此前异常 $count 次',
  ].join('  ');
}

Future<void> _showDiagnostics(
  BuildContext context,
  PrintBridge bridge,
  String printer, {
  Json? snapshot,
}) => showDialog<void>(
  context: context,
  builder: (_) => _PrinterDiagnostics(
    bridge: bridge,
    printer: printer,
    snapshot: snapshot,
    profile: bridge.config['activeScenicProfileId'],
  ),
);

class _PrinterDiagnostics extends StatefulWidget {
  const _PrinterDiagnostics({
    required this.bridge,
    required this.printer,
    required this.profile,
    this.snapshot,
  });
  final PrintBridge bridge;
  final String printer;
  final Object? profile;
  final Json? snapshot;
  @override
  State<_PrinterDiagnostics> createState() => _PrinterDiagnosticsState();
}

class _PrinterDiagnosticsState extends State<_PrinterDiagnostics> {
  PrintBridge get bridge => widget.bridge;
  Json? get current =>
      bridge.canSend && bridge.config['activeScenicProfileId'] == widget.profile
      ? bridge.printerStates
            .where((v) => v['printer'] == widget.printer)
            .firstOrNull
      : null;
  String version = '未读取';
  bool checking = false;
  String? error;
  Object? eventAt;
  late Future<List<Json>> events;

  @override
  void initState() {
    super.initState();
    bridge.addListener(_update);
    _load();
    _version();
  }

  Future<void> _version() async {
    try {
      final info = await PackageInfo.fromPlatform();
      if (mounted) {
        setState(() => version = '${info.version}+${info.buildNumber}');
      }
    } catch (_) {
      if (mounted) setState(() => version = '版本读取失败');
    }
  }

  void _load() {
    eventAt = current?['eventAt'];
    events = bridge
        .call('printerDiagnosticEvents', [widget.printer, widget.profile])
        .then((value) => (value as List).cast<Json>());
  }

  void _update() {
    setState(() {
      if (current != null && eventAt != current?['eventAt']) _load();
    });
  }

  @override
  void dispose() {
    bridge.removeListener(_update);
    super.dispose();
  }

  Future<void> _check() async {
    setState(() {
      checking = true;
      error = null;
    });
    try {
      await bridge.refreshPrinterStatus(widget.printer);
    } catch (_) {
      if (mounted) setState(() => error = '重新检测失败，请检查打印服务和设备配置');
    } finally {
      if (mounted) setState(() => checking = false);
    }
  }

  Future<void> _copy(String text) async {
    if (current == null) return;
    try {
      await Clipboard.setData(ClipboardData(text: text));
      if (mounted) await showAppMessage(context, message: '打印机诊断已复制');
    } catch (_) {
      if (mounted) await showAppMessage(context, message: '复制失败，请检查剪贴板后重试');
    }
  }

  @override
  Widget build(BuildContext context) {
    final live = current;
    final snapshot = widget.snapshot;
    final r =
        live != null &&
            snapshot != null &&
            (snapshot['checkedAt'] as int) > (live['checkedAt'] as int? ?? 0) &&
            (live['status'] != snapshot['status'] ||
                live['reason'] != snapshot['reason'] ||
                live['windowsStatus'] != snapshot['windowsStatus'] ||
                live['workOffline'] != snapshot['workOffline'])
        ? snapshot
        : live;
    final close = TextButton(
      onPressed: () => Navigator.pop(context),
      child: const Text('关闭'),
    );
    if (r == null) {
      return WorkstationFormDialog(
        title: '打印机状态',
        content: const Text('打印服务已断开或档案已变更，请重新打开。'),
        actions: [close],
      );
    }
    final issue = _hasIssue(r);
    final communication = _communication(r);
    final auto = bridge.state['autoPrint'] == true && r['autoPrint'] != false;
    final reported = _reason(r);
    final reason = _primaryReason(reported);
    final windowsHint = _windowsHint(r, reason);
    final facts = <String>[
      if (r['windowsStatus'] case final int code) ...[
        'Windows 状态　${_windowsCode(code)}',
        '连接类型　${(r['portType'] as String?)?.isNotEmpty == true ? r['portType'] : '未识别'}',
      ],
      '打印机　${widget.printer}',
      '自动打印　${auto ? '已开启' : '已关闭'}',
      '最近检测　${_stamp(r['checkedAt'])}',
      if (r['status'] == 'unavailable') '上次读数　${_stamp(r['lastReadAt'])}',
      if (r['since'] case final int start) ...[
        '本次异常开始　${_stamp(start)}',
        '持续　${Duration(milliseconds: max(0, (r['checkedAt'] as int) - start)).toString().split('.').first}　共 ${r['occurrences']} 次检测',
      ],
    ];
    final technical = [
      if (r['workOffline'] == true) 'Windows 脱机使用打印机　已启用',
      if (reported != reason) '系统报告　$reported',
      '工作台 $version · ${Platform.operatingSystem}',
      for (final e in {
        'driver': Platform.isMacOS ? 'CUPS 机型与驱动' : '驱动',
        if (r['windowsStatus'] == null)
          'portType': Platform.isMacOS ? '连接类型' : '端口类型',
        'reportedFlags': '系统状态',
        'reasonCode': '状态码',
        'failure': '读取错误',
      }.entries)
        if (r[e.key] case final String v when v.isNotEmpty) '${e.value}　$v',
      if (r['elapsedMs'] case final int ms) '查询耗时　$ms ms',
    ].join('\n');
    return FutureBuilder<List<Json>>(
      future: events,
      builder: (context, result) {
        final rows = result.data ?? const <Json>[];
        final historyError = result.hasError ? '历史诊断读取失败' : null;
        final summary = [
          '打印诊断 · 北京时间 · $reason',
          ...facts,
          technical,
          '近期事件',
          ?historyError,
          for (final row in rows)
            [
              _eventText(row),
              if (row['windowsStatus'] case final int status)
                _windowsCode(status),
              if (row['workOffline'] == true) '脱机模式',
              if (row['reportedFlags'] case final String flags
                  when flags.isNotEmpty)
                flags,
              if (row['elapsedMs'] case final int ms) '$ms ms',
            ].join(' · '),
        ].join('\n');
        return WorkstationFormDialog(
          width: 580,
          title: communication
              ? '异常详情'
              : issue
              ? '故障详情'
              : '打印机状态',
          content: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: issue || communication
                      ? const Color(0xfffff6e8)
                      : const Color(0xffeff5ff),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      communication
                          ? 'Epson 驱动报告通信异常（COM_001）'
                          : windowsHint != null
                          ? 'Windows 打印队列 · ${_queueReason(r)}'
                          : issue && reason == '故障'
                          ? '系统打印队列报告故障'
                          : reason,
                      style: TextStyle(
                        fontWeight: FontWeight.w600,
                        color: issue || communication
                            ? WorkstationStyle.warn
                            : WorkstationStyle.ink,
                      ),
                    ),
                    if (communication)
                      Text(
                        issue
                            ? '暂不向这台打印机派单，工作台会自动复查。请检查网络和设备面板。若队列空闲且面板正常，可用 Mac 打印测试页，确认出纸后点「重新检测」。'
                            : '队列空闲，近期作业已由 Mac 报告完成。驱动仍有通信警告，请核对实际出纸。',
                      )
                    else if (windowsHint != null)
                      Text(windowsHint)
                    else if (issue)
                      Text(
                        r['status'] == 'unavailable'
                            ? '无法确认设备是否就绪，请检查系统打印队列。'
                            : _hint(reason),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 12),
              LayoutBuilder(
                builder: (context, box) {
                  final wide = box.maxWidth >= 500;
                  return Wrap(
                    spacing: 16,
                    runSpacing: 8,
                    children: [
                      for (final line in facts)
                        SizedBox(
                          width: wide ? (box.maxWidth - 16) / 2 : box.maxWidth,
                          child: Text(line, style: WorkText.detail),
                        ),
                    ],
                  );
                },
              ),
              const Divider(),
              const Text(
                '近期事件 · 北京时间',
                style: TextStyle(fontWeight: FontWeight.w600),
              ),
              if (result.connectionState != ConnectionState.done)
                const LinearProgressIndicator()
              else if (rows.isEmpty)
                Text(historyError ?? '暂无记录'),
              for (final row in rows.take(5))
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Padding(
                        padding: EdgeInsets.only(top: 6, right: 8),
                        child: Icon(
                          Icons.circle,
                          size: 8,
                          color: WorkstationStyle.muted,
                        ),
                      ),
                      Expanded(
                        child: Text(_eventText(row), style: WorkText.detail),
                      ),
                    ],
                  ),
                ),
              ExpansionTile(
                tilePadding: EdgeInsets.zero,
                title: const Text('技术信息'),
                children: [
                  Align(
                    alignment: Alignment.centerLeft,
                    child: WorkstationSelectableText(technical),
                  ),
                ],
              ),
              if (auto && issue)
                const Text(
                  '已开启自动打印，设备就绪后可能继续派单。',
                  style: TextStyle(color: WorkstationStyle.warn),
                ),
              if (error != null) Text(error!),
            ],
          ),
          actions: [
            OutlinedButton.icon(
              onPressed:
                  result.connectionState == ConnectionState.done && !checking
                  ? () => _copy(summary)
                  : null,
              icon: const Icon(Icons.copy_outlined, size: 16),
              label: const Text('复制诊断信息'),
            ),
            close,
            FilledButton(
              onPressed: checking ? null : _check,
              child: Text(checking ? '正在检测…' : '重新检测'),
            ),
          ],
        );
      },
    );
  }
}
