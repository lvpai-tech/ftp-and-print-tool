part of 'multi_printer_prototype.dart';

Future<void> _showPrinterPreferences(BuildContext context, _Printer printer) =>
    showDialog<void>(
      context: context,
      builder: (context) => WorkstationFormDialog(
        title: '打印机首选项',
        titleLeading: const Icon(Icons.settings_outlined, color: accent),
        content: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              printer.queue,
              style: const TextStyle(fontWeight: FontWeight.w800),
            ),
            const SizedBox(height: 12),
            const Text(
              '原型演示 · Windows 工作台会打开这条队列的驱动首选项，可调整相纸类型和双向打印。macOS 在系统打印设置中调整。',
            ),
          ],
        ),
        actions: [
          FilledButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('关闭'),
          ),
        ],
      ),
    );

class _PrinterDetail extends StatefulWidget {
  const _PrinterDetail({
    required this.printer,
    required this.stateLabel,
    required this.currentJob,
    required this.onSave,
    required this.onRecover,
    required this.onRefill,
    required this.onConnect,
  });

  final _Printer printer;
  final String Function() stateLabel;
  final _Job? Function() currentJob;
  final void Function(String location, int dpi, bool highQuality, bool enabled)
  onSave;
  final Future<void> Function(_Job job) onRecover;
  final VoidCallback onRefill;
  final VoidCallback onConnect;

  @override
  State<_PrinterDetail> createState() => _PrinterDetailState();
}

class _PrinterDetailState extends State<_PrinterDetail> {
  final _form = GlobalKey<FormState>();
  late final _location = TextEditingController(text: widget.printer.location);
  late final _dpi = TextEditingController(text: '${widget.printer.dpi}');
  late bool _highQuality = widget.printer.highQuality;
  late bool _enabled = widget.printer.enabled;
  bool _statusRead = false;
  bool _saved = false;

  @override
  void dispose() {
    _location.dispose();
    _dpi.dispose();
    super.dispose();
  }

  void _save() {
    if (!_form.currentState!.validate()) return;
    widget.onSave(
      _location.text.trim(),
      int.parse(_dpi.text.trim()),
      _highQuality,
      _enabled,
    );
    setState(() => _saved = true);
  }

  @override
  Widget build(BuildContext context) {
    final printer = widget.printer;
    final job = widget.currentJob();
    return Scaffold(
      appBar: AppBar(
        backgroundColor: Colors.white,
        leading: const BackButton(),
        title: const Text('打印机详情'),
      ),
      body: LayoutBuilder(
        builder: (context, constraints) => SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 1050),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _header(printer),
                  const SizedBox(height: 16),
                  if (constraints.maxWidth >= 870)
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(flex: 3, child: _settings(job)),
                        const SizedBox(width: 16),
                        Expanded(flex: 2, child: _deviceStatus(printer, job)),
                      ],
                    )
                  else ...[
                    _deviceStatus(printer, job),
                    const SizedBox(height: 16),
                    _settings(job),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _panel(Widget child) => Material(
    color: Colors.white,
    shape: RoundedRectangleBorder(
      side: const BorderSide(color: _MultiPrinterPrototypeState.line),
      borderRadius: BorderRadius.circular(12),
    ),
    child: Padding(padding: const EdgeInsets.all(20), child: child),
  );

  Widget _header(_Printer printer) => _panel(
    Row(
      children: [
        const Icon(Icons.print_outlined, color: accent, size: 30),
        const SizedBox(width: 14),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                printer.name,
                style: const TextStyle(
                  fontSize: 25,
                  fontWeight: FontWeight.w800,
                  color: ink,
                ),
              ),
              Text(
                '${printer.queue} · 6 寸照片队列',
                style: const TextStyle(color: muted),
              ),
            ],
          ),
        ),
        IconButton(
          tooltip: '打开打印机首选项',
          icon: const Icon(Icons.settings_outlined, color: accent),
          onPressed: () => _showPrinterPreferences(context, printer),
        ),
      ],
    ),
  );

  Widget _settings(_Job? job) => _panel(
    Form(
      key: _form,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text(
            '工作台设置',
            style: TextStyle(
              color: ink,
              fontSize: 18,
              fontWeight: FontWeight.w800,
            ),
          ),
          const SizedBox(height: 16),
          TextFormField(
            controller: _location,
            enabled: job == null,
            decoration: InputDecoration(
              labelText: '取片位置',
              border: const OutlineInputBorder(),
              helperText: job == null ? null : '当前工单结束后可修改取片位置',
            ),
            onChanged: (_) => setState(() => _saved = false),
            validator: (value) =>
                value == null || value.trim().isEmpty ? '请输入取片位置' : null,
          ),
          const SizedBox(height: 16),
          TextFormField(
            controller: _dpi,
            keyboardType: TextInputType.number,
            decoration: const InputDecoration(
              labelText: '送打位图分辨率',
              border: OutlineInputBorder(),
              suffixText: 'DPI',
              helperText: '默认 300 DPI，实际输出分辨率由驱动决定。',
            ),
            onChanged: (_) => setState(() => _saved = false),
            validator: (value) {
              final dpi = int.tryParse(value?.trim() ?? '');
              return dpi == null || dpi < 72 || dpi > 1200
                  ? '请输入 72 至 1200 的整数'
                  : null;
            },
          ),
          const SizedBox(height: 4),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('高画质'),
            subtitle: const Text('送打时请求驱动的高画质档'),
            value: _highQuality,
            onChanged: (value) => setState(() {
              _highQuality = value;
              _saved = false;
            }),
          ),
          const Divider(height: 16),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('参与自动打印'),
            subtitle: const Text('关闭后暂停给本机分派新工单'),
            value: _enabled,
            onChanged: job?.state == _JobState.interrupted
                ? null
                : (value) => setState(() {
                    _enabled = value;
                    _saved = false;
                  }),
          ),
          const SizedBox(height: 14),
          Wrap(
            spacing: 12,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              FilledButton(onPressed: _save, child: const Text('保存设置')),
              if (_saved)
                const Text('已保存 · 从后续工单生效', style: TextStyle(color: accent)),
            ],
          ),
        ],
      ),
    ),
  );

  Widget _deviceStatus(_Printer printer, _Job? job) => _panel(
    Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 12,
          runSpacing: 8,
          children: [
            const Text(
              '设备状态',
              style: TextStyle(
                color: ink,
                fontSize: 18,
                fontWeight: FontWeight.w800,
              ),
            ),
            Text(
              widget.stateLabel(),
              style: TextStyle(
                fontWeight: FontWeight.w700,
                color: printer.paperOut
                    ? _MultiPrinterPrototypeState.warning
                    : accent,
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        if (job != null) ...[
          Text(
            '${job.card} · 小票 ${job.ticket}',
            style: const TextStyle(fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 5),
          Text(
            '已确认出纸 ${job.printed}/${job.total} 张',
            style: const TextStyle(color: muted),
          ),
          const SizedBox(height: 8),
          LinearProgressIndicator(value: job.printed / job.total, minHeight: 4),
        ] else
          const Text('当前没有工单', style: TextStyle(color: muted)),
        const SizedBox(height: 10),
        Wrap(
          spacing: 8,
          runSpacing: 6,
          children: [
            OutlinedButton.icon(
              onPressed: () => setState(() => _statusRead = true),
              icon: const Icon(Icons.refresh, size: 18),
              label: const Text('读取打印机状态'),
            ),
            if (job?.state == _JobState.interrupted)
              TextButton(
                onPressed: () async {
                  await widget.onRecover(job!);
                  if (mounted) setState(() {});
                },
                child: const Text('核对并续打'),
              ),
            if (printer.paperOut)
              TextButton(
                onPressed: () => setState(widget.onRefill),
                child: const Text('模拟已补纸'),
              ),
            if (!printer.online)
              TextButton(
                onPressed: () => setState(widget.onConnect),
                child: const Text('模拟设备上线'),
              ),
          ],
        ),
        if (_statusRead) ...[
          const Divider(height: 22),
          Text(
            printer.online
                ? '模拟读回 · 驱动分辨率 360 × 360、720 × 720 DPI · 支持高画质'
                : '模拟读回 · 设备离线，暂时无法读取驱动能力',
            style: const TextStyle(color: muted),
          ),
        ],
      ],
    ),
  );
}
