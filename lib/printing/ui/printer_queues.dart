part of 'printer_status.dart';

class _PrinterQueues extends StatefulWidget {
  const _PrinterQueues({required this.bridge, required this.profile});
  final PrintBridge bridge;
  final Object? profile;

  @override
  State<_PrinterQueues> createState() => _PrinterQueuesState();
}

class _PrinterQueuesState extends State<_PrinterQueues> {
  final horizontal = ScrollController();
  final results = <String, Json>{};
  final pending = <String>{};
  late final printers = {
    for (final row in widget.bridge.printerStates)
      row['printer'] as String: row['location'] as String? ?? '',
  };
  Timer? timer;
  bool expired = false;

  @override
  void initState() {
    super.initState();
    widget.bridge.addListener(_validate);
    _refresh();
    timer = Timer.periodic(const Duration(seconds: 5), (_) {
      if (ModalRoute.of(context)?.isCurrent == true) _refresh();
    });
  }

  void _validate() {
    final bridge = widget.bridge;
    final names = bridge.printerStates.map((r) => r['printer']).toSet();
    if (!expired &&
        (!bridge.canSend ||
            widget.profile != bridge.config['activeScenicProfileId'] ||
            names.length != printers.length ||
            !names.containsAll(printers.keys))) {
      timer?.cancel();
      setState(() {
        expired = true;
        results.clear();
      });
    }
  }

  @override
  void dispose() {
    timer?.cancel();
    widget.bridge.removeListener(_validate);
    horizontal.dispose();
    super.dispose();
  }

  void _refresh() {
    if (expired) return;
    for (final printer in printers.keys) {
      if (pending.add(printer)) unawaited(_read(printer));
    }
    setState(() {});
  }

  Future<void> _read(String printer) async {
    Json result;
    try {
      result = await widget.bridge.call('readSystemPrintQueue', [
        printer,
        widget.profile,
      ]) as Json;
    } catch (_) {
      result = {'failed': true};
    }
    if (!mounted || expired) return;
    setState(() {
      pending.remove(printer);
      results[printer] = result;
    });
  }

  void _slide(double delta) {
    final position = horizontal.position;
    horizontal.animateTo(
      (position.pixels + delta).clamp(0.0, position.maxScrollExtent).toDouble(),
      duration: const Duration(milliseconds: 240),
      curve: Curves.easeOut,
    );
  }

  @override
  Widget build(BuildContext context) {
    final width = (printers.length * 340.0 + 28)
        .clamp(400.0, 1060.0)
        .toDouble();
    return WorkstationFormDialog(
      title: '打印队列',
      width: width,
      scrollContent: false,
      actions: [
        if (!expired)
          OutlinedButton.icon(
            onPressed: pending.length == printers.length ? null : _refresh,
            icon: const WorkGlyph(WorkIcon.refresh, size: 18),
            label: Text(pending.isEmpty ? '刷新' : '读取中…'),
          ),
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('关闭'),
        ),
      ],
      content: expired
          ? const Text('打印服务或设备配置已变更，请重新打开队列。')
          : SizedBox(
              height: 470,
              child: LayoutBuilder(
                builder: (context, box) {
                  final count = (box.maxWidth / 310).floor().clamp(
                    1,
                    printers.length,
                  );
                  final step = (box.maxWidth + 12) / count;
                  final slide = count < printers.length;
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              '${printers.length} 台打印机 · 每 5 秒刷新',
                              style: WorkText.detail.copyWith(
                                color: WorkstationStyle.muted,
                              ),
                            ),
                          ),
                          if (slide) ...[
                            IconButton(
                              tooltip: '向左查看',
                              onPressed: () => _slide(-step),
                              icon: const RotatedBox(
                                quarterTurns: 2,
                                child: WorkGlyph(WorkIcon.chevR),
                              ),
                            ),
                            IconButton(
                              tooltip: '向右查看',
                              onPressed: () => _slide(step),
                              icon: const WorkGlyph(WorkIcon.chevR),
                            ),
                          ],
                        ],
                      ),
                      const SizedBox(height: 8),
                      Expanded(
                        child: Scrollbar(
                          controller: horizontal,
                          thumbVisibility: slide,
                          notificationPredicate: (n) =>
                              n.metrics.axis == Axis.horizontal,
                          child: ScrollConfiguration(
                            behavior: ScrollConfiguration.of(context).copyWith(
                              scrollbars: false,
                              dragDevices: {
                                ...ScrollConfiguration.of(context).dragDevices,
                                PointerDeviceKind.mouse,
                              },
                            ),
                            child: NotificationListener<ScrollEndNotification>(
                              onNotification: (event) {
                                if (event.metrics.axis == Axis.horizontal &&
                                    slide) {
                                  final x = event.metrics.pixels;
                                  final correction =
                                      (x / step).round() * step - x;
                                  if (correction.abs() > 0.5) {
                                    WidgetsBinding.instance
                                        .addPostFrameCallback((_) {
                                          if (mounted &&
                                              horizontal.hasClients &&
                                              !horizontal
                                                  .position
                                                  .isScrollingNotifier
                                                  .value) {
                                            _slide(correction);
                                          }
                                        });
                                  }
                                }
                                return false;
                              },
                              child: SingleChildScrollView(
                                controller: horizontal,
                                scrollDirection: Axis.horizontal,
                                padding: EdgeInsets.only(
                                  bottom: slide ? 16 : 0,
                                ),
                                child: Row(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    for (final (i, name)
                                        in printers.keys.indexed) ...[
                                      if (i > 0) const SizedBox(width: 12),
                                      SizedBox(
                                        width: step - 12,
                                        child: _lane(name),
                                      ),
                                    ],
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        '仅显示系统队列中的作业。作业离开队列后，请核对实际出纸。',
                        style: WorkText.caption.copyWith(
                          color: WorkstationStyle.muted,
                        ),
                      ),
                    ],
                  );
                },
              ),
            ),
    );
  }

  Widget _lane(String name) {
    final result = results[name];
    final failed = result?['failed'] == true;
    final jobs = (result?['jobs'] as List?)?.cast<Json>();
    final issue = failed || result != null && _hasIssue(result);
    final communication = _communication(result);
    final color = communication
        ? WorkstationStyle.warn
        : const {'offline', 'fault'}.contains(result?['status'])
        ? WorkstationStyle.bad
        : issue
        ? WorkstationStyle.warn
        : result?['status'] == 'ready'
        ? WorkstationStyle.ok
        : WorkstationStyle.brandText;
    final location = result?['location'] as String? ?? printers[name]!;
    final status = result == null
        ? '读取中…'
        : failed
        ? '队列读取失败'
        : communication
        ? (issue ? '通信异常 · 暂不派单' : '通信警告 · 可派单')
        : _queueReason(result);
    return DecoratedBox(
      decoration: BoxDecoration(
        border: Border.all(color: WorkstationStyle.line),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 12, 12, 10),
            child: Row(
              children: [
                WorkGlyph(WorkIcon.printer, color: color, size: 24),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Tooltip(
                        message: name,
                        child: Text(
                          name,
                          style: WorkText.card,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      if ((result == null ? null : _readTime(result))
                          case final String time)
                        Text(
                          '上次读数 $time',
                          style: WorkText.caption.copyWith(
                            color: WorkstationStyle.muted,
                          ),
                        ),
                      if (location.isNotEmpty)
                        Text(
                          location,
                          style: WorkText.caption.copyWith(
                            color: WorkstationStyle.muted,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                    ],
                  ),
                ),
                if (jobs != null)
                  Text(
                    '${jobs.length} 个作业',
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
              ],
            ),
          ),
          ColoredBox(
            color: color.withValues(alpha: 0.07),
            child: Padding(
              padding: const EdgeInsets.only(left: 12, right: 4),
              child: Row(
                children: [
                  Expanded(
                    child: Tooltip(
                      message: status,
                      child: Text(
                        status,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: color,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ),
                  TextButton(
                    onPressed: () async {
                      await _showDiagnostics(
                        context,
                        widget.bridge,
                        name,
                        snapshot: jobs == null ? null : result,
                      );
                      if (mounted) _refresh();
                    },
                    child: Text(
                      communication
                          ? '异常详情'
                          : issue && !failed
                          ? '故障详情'
                          : '设备详情',
                    ),
                  ),
                ],
              ),
            ),
          ),
          Expanded(
            child: jobs == null || jobs.isEmpty
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(12),
                      child: Text(
                        result == null
                            ? '正在读取队列…'
                            : failed
                            ? '无法确认是否有作业，请刷新或查看系统队列。'
                            : '暂无系统作业',
                        style: const TextStyle(color: WorkstationStyle.muted),
                      ),
                    ),
                  )
                : ListView.separated(
                    key: PageStorageKey(name),
                    primary: false,
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    itemCount: jobs.length,
                    separatorBuilder: (_, _) => const Divider(height: 1),
                    itemBuilder: (_, i) => _job(jobs[i]),
                  ),
          ),
          if (result?['checkedAt'] case final int time)
            Padding(
              padding: const EdgeInsets.all(10),
              child: Text(
                '上次读取 ${_stamp(time).substring(11)}',
                style: WorkText.caption.copyWith(color: WorkstationStyle.muted),
              ),
            ),
        ],
      ),
    );
  }

  Widget _job(Json job) {
    final linked = job['order'] != null;
    final status = _primaryReason(job['status'] as String);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 13),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 12,
            runSpacing: 4,
            children: [
              Text(
                linked ? '工单 #${job['order']}' : '未关联工单',
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
              Text(
                status,
                style: TextStyle(
                  fontWeight: FontWeight.w600,
                  color: job['issue'] == true
                      ? WorkstationStyle.warn
                      : status == '等待中'
                      ? WorkstationStyle.muted
                      : WorkstationStyle.brandText,
                ),
              ),
            ],
          ),
          const SizedBox(height: 5),
          Text(
            [
              '作业 #${job['id']}',
              if (linked) '第 ${job['sheet']} / ${job['total']} 张',
              if (job['submittedAt'] case final String time)
                '提交 ${_stamp(time).substring(11)}',
            ].join('  ·  '),
            style: WorkText.detail.copyWith(color: WorkstationStyle.muted),
          ),
        ],
      ),
    );
  }
}
