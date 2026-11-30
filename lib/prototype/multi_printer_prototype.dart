import 'package:material_ui/material_ui.dart';

import '../printing/ui/design.dart';
import '../ui/workstation_form_dialog.dart';

part 'multi_printer_detail.dart';

// Interactive design prototype. Each exercise uses an in-memory print queue.
enum _JobState { waiting, printing, interrupted, done }

enum _PaperCheck { pending, printed, cleared }

class _Printer {
  _Printer(this.name, this.location, this.queue, {this.online = true});

  final String name;
  String location;
  final String queue;
  bool online;
  bool enabled = true;
  bool paperOut = false;
  int dpi = 300;
  bool highQuality = true;
  bool get ready => enabled && online && !paperOut;
}

class _Job {
  _Job(this.ticket, this.card, this.title, this.total, this.time);

  final String ticket;
  final String card;
  final String title;
  final int total;
  final String time;
  final output = <({String printer, String location}), int>{};
  _JobState state = _JobState.waiting;
  _Printer? printer;
  int get printed => output.values.fold(0, (sum, count) => sum + count);

  void recordSheet() {
    final source = printer!;
    output.update(
      (printer: source.name, location: source.location),
      (count) => count + 1,
      ifAbsent: () => 1,
    );
    if (printed == total) state = _JobState.done;
  }
}

class MultiPrinterPrototype extends StatefulWidget {
  const MultiPrinterPrototype({super.key});

  @override
  State<MultiPrinterPrototype> createState() => _MultiPrinterPrototypeState();
}

class _MultiPrinterPrototypeState extends State<MultiPrinterPrototype> {
  static const canvas = Color(0xfff4f7f7);
  static const line = Color(0xffdae4e5);
  static const warning = Color(0xff99520c);
  static const warningBackground = Color(0xfffff2db);

  late List<_Printer> _printers;
  late List<_Job> _jobs;
  final _search = TextEditingController();
  bool _auto = true;
  bool _deviceView = false;
  bool _history = false;
  String _activity = '';

  @override
  void initState() {
    super.initState();
    _reset();
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  void _reset() {
    _auto = true;
    _history = false;
    _search.clear();
    _printers = [
      _Printer('A 打印机', '柜台左侧 · A 取片格', 'EPSON L8050 A'),
      _Printer('B 打印机', '柜台右侧 · B 取片格', 'EPSON L8050 B'),
      _Printer('C 打印机', '后场 · C 取片格', 'EPSON L8050 C', online: false),
    ];
    final a = _printers[0];
    final b = _printers[1];
    a.dpi = 1200;
    _jobs = [
      _Job('0211', '482388', '创意摄影', 8, '14:22')
        ..printer = a
        ..state = _JobState.printing
        ..output[(printer: a.name, location: a.location)] = 5,
      _Job('0212', '630417', '创意摄影', 6, '14:23')
        ..printer = b
        ..state = _JobState.printing
        ..output[(printer: b.name, location: b.location)] = 2,
      _Job('0213', '482388', '原片加印', 2, '14:25'),
      _Job('0214', '205861', '原片套餐', 2, '14:26'),
      _Job('0215', '814502', '创意摄影', 6, '14:27'),
      _Job('0210', '957126', '原片套餐', 2, '14:18')
        ..state = _JobState.done
        ..output[(printer: b.name, location: b.location)] = 2,
    ];
    _activity = 'A、B 两台正在并行打印';
  }

  _Job? _printingOn(_Printer printer) => _jobs
      .where((job) => job.printer == printer && job.state == _JobState.printing)
      .firstOrNull;

  _Job? _interruptedOn(_Printer printer) => _jobs
      .where(
        (job) => job.printer == printer && job.state == _JobState.interrupted,
      )
      .firstOrNull;

  bool _canRun(_Printer printer) =>
      printer.ready && _printingOn(printer) == null;

  void _dispatch() {
    if (!_auto) return;
    for (final job in _jobs.where((item) => item.state == _JobState.waiting)) {
      final printer = _printers
          .where(
            (printer) => _canRun(printer) && _interruptedOn(printer) == null,
          )
          .firstOrNull;
      if (printer == null) break;
      job
        ..printer = printer
        ..state = _JobState.printing;
      _activity = '${job.card} · 小票 ${job.ticket} 已派到 ${printer.name}';
    }
  }

  void _advance() => setState(() {
    final running = _jobs
        .where((job) => job.state == _JobState.printing)
        .toList();
    for (final job in running) {
      job.recordSheet();
    }
    _activity = running.isEmpty ? '当前没有工单在打印' : '${running.length} 台打印机各出 1 张';
    _dispatch();
  });

  void _simulatePaperOut() {
    final a = _printers.first;
    final job = _printingOn(a);
    if (job == null) return;
    setState(() {
      a.paperOut = true;
      job.state = _JobState.interrupted;
      _activity = '${a.name}缺纸 · ${job.card} 第 ${job.printed + 1} 张待核对';
      _dispatch();
    });
  }

  List<_Job> _visibleJobs(bool history) => _jobs.where((job) {
    final query = _search.text.trim();
    return (job.state == _JobState.done) == history &&
        (job.card.contains(query) || job.ticket.contains(query));
  }).toList();

  int get _interrupted =>
      _jobs.where((job) => job.state == _JobState.interrupted).length;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: canvas,
      body: SafeArea(
        child: Column(
          children: [
            _toolbar(),
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(24, 22, 24, 24),
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 1320),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        _heading(),
                        const SizedBox(height: 16),
                        if (_interrupted > 0) ...[
                          _alert(),
                          const SizedBox(height: 14),
                        ],
                        if (_deviceView && !_history)
                          _deviceBoard()
                        else ...[
                          _overview(),
                          const SizedBox(height: 20),
                          _queue(),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
            ),
            _controls(),
          ],
        ),
      ),
    );
  }

  Widget _toolbar() => Container(
    color: Colors.white,
    padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 10),
    child: Row(
      children: [
        const Icon(Icons.photo_library_outlined, color: accent, size: 22),
        const SizedBox(width: 10),
        const Expanded(
          child: Text(
            '帧集快拍  /  打印照片',
            style: TextStyle(color: ink, fontWeight: FontWeight.w700),
          ),
        ),
        const SizedBox(width: 8),
        OutlinedButton.icon(
          onPressed: _showPrinters,
          icon: const Icon(Icons.tune, size: 18),
          label: const Text('打印机管理'),
        ),
      ],
    ),
  );

  Widget _heading() {
    final busy = _jobs.where((job) => job.state == _JobState.printing).length;
    final waiting = _jobs.where((job) => job.state == _JobState.waiting).length;
    return Wrap(
      alignment: WrapAlignment.spaceBetween,
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 20,
      runSpacing: 10,
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              '照片打印工作台',
              style: TextStyle(
                fontSize: 27,
                color: ink,
                fontWeight: FontWeight.w800,
              ),
            ),
            Text(
              '$busy 台打印中 · $waiting 单排队 · $_interrupted 单待处理',
              style: const TextStyle(color: muted),
            ),
          ],
        ),
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text('自动打印', style: TextStyle(fontWeight: FontWeight.w700)),
            const SizedBox(width: 8),
            Switch(
              value: _auto,
              onChanged: (value) => setState(() {
                _auto = value;
                _activity = value ? '自动打印已开启' : '暂停派发新工单，在打工单继续';
                _dispatch();
              }),
            ),
          ],
        ),
      ],
    );
  }

  Widget _alert() {
    final job = _jobs.firstWhere((item) => item.state == _JobState.interrupted);
    return _surface(
      color: warningBackground,
      child: Wrap(
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 14,
        runSpacing: 8,
        children: [
          Text(
            '${job.printer!.name}缺纸  ·  ${job.card} 已出 ${job.printed}/${job.total} 张，第 ${job.printed + 1} 张待核对',
            style: const TextStyle(color: warning, fontWeight: FontWeight.w700),
          ),
          FilledButton(
            onPressed: () => _showRecovery(job),
            child: const Text('处理缺纸'),
          ),
        ],
      ),
    );
  }

  Widget _surface({required Widget child, Color color = Colors.white}) =>
      Container(
        decoration: BoxDecoration(
          color: color,
          border: Border.all(color: line),
          borderRadius: BorderRadius.circular(12),
        ),
        padding: const EdgeInsets.all(16),
        child: child,
      );

  String _printerState(_Printer printer) {
    if (!printer.online) return '离线';
    if (printer.paperOut) return '缺纸';
    if (_interruptedOn(printer) != null) return '待核对';
    if (_printingOn(printer) != null) return '打印中';
    return printer.enabled ? '空闲' : '暂停派单';
  }

  Widget _tag(
    String text, {
    Color color = accent,
    Color background = const Color(0xffe4f4ef),
  }) => DecoratedBox(
    decoration: BoxDecoration(
      color: background,
      borderRadius: BorderRadius.circular(6),
    ),
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      child: Text(
        text,
        style: TextStyle(
          color: color,
          fontSize: 12,
          fontWeight: FontWeight.w700,
        ),
      ),
    ),
  );

  Widget _printerCard(_Printer printer, {bool detail = false}) {
    final job = _printingOn(printer);
    final paused = _interruptedOn(printer);
    return _surface(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                Icons.print_outlined,
                size: 20,
                color: printer.ready ? accent : muted,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton(
                    style: TextButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 4),
                    ),
                    onPressed: () => _showPrinterDetail(printer),
                    child: Text(
                      printer.name,
                      style: const TextStyle(
                        fontWeight: FontWeight.w800,
                        color: ink,
                      ),
                    ),
                  ),
                ),
              ),
              _tag(
                _printerState(printer),
                color: printer.paperOut
                    ? warning
                    : (printer.ready ? accent : muted),
                background: printer.paperOut
                    ? warningBackground
                    : (printer.ready ? const Color(0xffe4f4ef) : canvas),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(printer.location, style: const TextStyle(color: muted)),
          const SizedBox(height: 10),
          if (paused != null)
            Text(
              '${paused.card} · 已出 ${paused.printed}/${paused.total} 张',
              style: const TextStyle(color: warning),
            )
          else if (job != null) ...[
            Text(
              '${job.card}   ·   ${job.printed}/${job.total} 张',
              style: const TextStyle(fontWeight: FontWeight.w700, color: ink),
            ),
            const SizedBox(height: 7),
            LinearProgressIndicator(
              value: job.printed / job.total,
              minHeight: 4,
            ),
          ] else
            Text(
              printer.ready ? '等待派单' : '暂停接收新工单',
              style: const TextStyle(color: muted),
            ),
          if (detail && paused != null) ...[
            const SizedBox(height: 10),
            OutlinedButton(
              onPressed: () => _showRecovery(paused),
              child: const Text('核对并续打'),
            ),
          ],
        ],
      ),
    );
  }

  Widget _overview({bool detail = false}) => LayoutBuilder(
    builder: (context, constraints) {
      final columns = constraints.maxWidth >= 690
          ? 3
          : (constraints.maxWidth >= 440 ? 2 : 1);
      final width = (constraints.maxWidth - 12 * (columns - 1)) / columns;
      return Wrap(
        spacing: 12,
        runSpacing: 12,
        children: [
          for (final printer in _printers)
            SizedBox(
              width: width,
              child: _printerCard(printer, detail: detail),
            ),
        ],
      );
    },
  );

  Widget _deviceBoard() => LayoutBuilder(
    builder: (context, constraints) {
      if (constraints.maxWidth < 740) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _overview(detail: true),
            const SizedBox(height: 16),
            _queue(waitingOnly: true),
          ],
        );
      }
      return Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 300,
            child: Column(
              children: [
                for (final printer in _printers)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: _printerCard(printer, detail: true),
                  ),
              ],
            ),
          ),
          const SizedBox(width: 16),
          Expanded(child: _queue(waitingOnly: true)),
        ],
      );
    },
  );

  Widget _queue({bool waitingOnly = false}) {
    final rows = _visibleJobs(_history)
        .where((job) => !waitingOnly || job.state == _JobState.waiting)
        .toList();
    return _surface(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 16,
            runSpacing: 10,
            children: [
              SegmentedButton<bool>(
                segments: [
                  ButtonSegment(
                    value: false,
                    label: SizedBox(
                      width: 54,
                      child: Text(
                        waitingOnly ? '待分配' : '待打印',
                        textAlign: TextAlign.center,
                        maxLines: 1,
                      ),
                    ),
                  ),
                  const ButtonSegment(
                    value: true,
                    label: SizedBox(
                      width: 54,
                      child: Text(
                        '已打印',
                        textAlign: TextAlign.center,
                        maxLines: 1,
                      ),
                    ),
                  ),
                ],
                selected: {_history},
                showSelectedIcon: false,
                onSelectionChanged: (value) =>
                    setState(() => _history = value.first),
              ),
              SizedBox(
                width: 256,
                child: TextField(
                  controller: _search,
                  onChanged: (_) => setState(() {}),
                  decoration: const InputDecoration(
                    isDense: true,
                    border: OutlineInputBorder(),
                    prefixIcon: Icon(Icons.search, size: 19),
                    hintText: '六位取片卡号 / 小票号',
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          if (rows.isEmpty)
            const Padding(
              padding: EdgeInsets.all(16),
              child: Text('没有符合条件的工单', style: TextStyle(color: muted)),
            ),
          for (final job in rows) ...[
            const Divider(height: 1, color: line),
            _jobRow(job),
          ],
        ],
      ),
    );
  }

  Widget _jobRow(_Job job) => LayoutBuilder(
    builder: (context, constraints) {
      final waiting = job.state == _JobState.waiting;
      final interrupted = job.state == _JobState.interrupted;
      final status = switch (job.state) {
        _JobState.waiting => '等待空闲打印机',
        _JobState.printing => '打印中 · ${job.printed}/${job.total} 张',
        _JobState.interrupted => '缺纸 · 已出 ${job.printed}/${job.total} 张',
        _JobState.done => '已打印 · ${job.total} 张',
      };
      final identity = Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            job.card,
            style: const TextStyle(
              fontSize: 18,
              fontWeight: FontWeight.w800,
              color: ink,
            ),
          ),
          Text(
            '小票 ${job.ticket}  ·  ${job.title}  ·  ${job.time}',
            style: const TextStyle(fontSize: 12, color: muted),
          ),
        ],
      );
      final progress = Text(
        status,
        style: TextStyle(
          color: interrupted ? warning : (waiting ? muted : accent),
          fontWeight: FontWeight.w700,
        ),
      );
      final location = job.state == _JobState.done
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (job.output.length > 1)
                  _tag('两处取片', color: warning, background: warningBackground),
                for (final entry in job.output.entries)
                  Text(
                    '${entry.key.printer} · ${entry.key.location} · ${entry.value} 张',
                    style: const TextStyle(color: ink, fontSize: 13),
                  ),
              ],
            )
          : Text(
              job.printer?.location ?? '待分配 · ${job.total} 张',
              style: const TextStyle(color: muted),
            );
      final action = interrupted
          ? TextButton(
              onPressed: () => _showRecovery(job),
              child: const Text('核对并续打'),
            )
          : const SizedBox.shrink();
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 11),
        child: constraints.maxWidth >= 720
            ? Row(
                children: [
                  Expanded(flex: 4, child: identity),
                  Expanded(flex: 3, child: progress),
                  Expanded(flex: 4, child: location),
                  SizedBox(width: 100, child: action),
                ],
              )
            : Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  identity,
                  const SizedBox(height: 5),
                  Wrap(
                    spacing: 12,
                    runSpacing: 6,
                    children: [progress, location],
                  ),
                  if (interrupted) action,
                ],
              ),
      );
    },
  );

  Widget _controls() => Container(
    color: const Color(0xff152f36),
    alignment: Alignment.center,
    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
    child: Wrap(
      spacing: 9,
      runSpacing: 2,
      alignment: WrapAlignment.center,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        Tooltip(
          message: _activity,
          child: Text(
            '交互原型 · $_activity',
            style: const TextStyle(
              color: Colors.white,
              fontSize: 12,
              fontWeight: FontWeight.w700,
            ),
          ),
        ),
        _control(
          _deviceView ? '视图 · 设备优先' : '视图 · 队列优先',
          () => setState(() => _deviceView = !_deviceView),
        ),
        _control('各机出 1 张', _advance),
        _control(
          '模拟 A 缺纸',
          _printingOn(_printers.first) == null ? null : _simulatePaperOut,
        ),
        _control('重置', () => setState(_reset)),
      ],
    ),
  );

  Widget _control(String name, VoidCallback? onPressed) => TextButton(
    style: TextButton.styleFrom(
      foregroundColor: const Color(0xffd8f1ee),
      disabledForegroundColor: const Color(0xff93a6aa),
      visualDensity: VisualDensity.compact,
    ),
    onPressed: onPressed,
    child: Text(name),
  );

  Future<void> _showPrinters() async {
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, refresh) {
          void update(VoidCallback change) {
            setState(() {
              change();
              _dispatch();
            });
            refresh(() {});
          }

          return WorkstationFormDialog(
            title: '打印机管理',
            width: 600,
            content: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Text('本机 6 寸照片队列', style: TextStyle(color: muted)),
                const SizedBox(height: 10),
                for (final printer in _printers) ...[
                  const Divider(height: 1),
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(
                      '${printer.name}  ·  ${_printerState(printer)}',
                    ),
                    subtitle: Text(
                      '${printer.location}\n${printer.dpi} DPI · ${printer.highQuality ? '高画质' : '标准画质'}',
                    ),
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        IconButton(
                          tooltip: '${printer.name}的打印机首选项',
                          onPressed: () =>
                              _showPrinterPreferences(context, printer),
                          icon: const Icon(Icons.settings_outlined),
                        ),
                        const Icon(Icons.chevron_right),
                      ],
                    ),
                    onTap: () async {
                      await _showPrinterDetail(printer);
                      if (dialogContext.mounted) refresh(() {});
                    },
                  ),
                ],
                if (_printers.length == 3)
                  OutlinedButton.icon(
                    onPressed: () async {
                      final location = await _askLocation('EPSON L8050 D');
                      if (location != null && dialogContext.mounted) {
                        update(
                          () => _printers.add(
                            _Printer('D 打印机', location, 'EPSON L8050 D'),
                          ),
                        );
                      }
                    },
                    icon: const Icon(Icons.add),
                    label: const Text('添加发现的队列 · EPSON L8050 D'),
                  ),
              ],
            ),
            actions: [
              FilledButton(
                onPressed: () => Navigator.pop(dialogContext),
                child: const Text('完成'),
              ),
            ],
          );
        },
      ),
    );
  }

  Future<void> _showPrinterDetail(_Printer printer) {
    return Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => _PrinterDetail(
          printer: printer,
          stateLabel: () => _printerState(printer),
          currentJob: () => _interruptedOn(printer) ?? _printingOn(printer),
          onSave: (location, dpi, highQuality, enabled) => setState(() {
            printer
              ..location = location
              ..dpi = dpi
              ..highQuality = highQuality
              ..enabled = enabled;
            _dispatch();
          }),
          onRecover: _showRecovery,
          onRefill: () => setState(() {
            printer.paperOut = false;
            _dispatch();
          }),
          onConnect: () => setState(() {
            printer.online = true;
            _dispatch();
          }),
        ),
      ),
    );
  }

  Future<String?> _askLocation(String queue, {String current = ''}) {
    var location = current;
    return showDialog<String>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, refresh) => WorkstationFormDialog(
          title: '设置现场取片位置',
          content: TextFormField(
            initialValue: current,
            autofocus: true,
            decoration: InputDecoration(
              labelText: queue,
              hintText: '例如：柜台中间 · D 取片格',
            ),
            onChanged: (value) => refresh(() => location = value.trim()),
          ),
          actions: [
            FilledButton(
              onPressed: location.isEmpty
                  ? null
                  : () => Navigator.pop(context, location),
              child: const Text('保存位置'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _showRecovery(_Job job) async {
    final original = job.printer!;
    var check = _PaperCheck.pending;
    _Printer? target;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, refresh) {
          final counted = job.printed + (check == _PaperCheck.printed ? 1 : 0);
          final remaining = job.total - counted;
          final canConfirm =
              check != _PaperCheck.pending &&
              (remaining == 0 || (target != null && _canRun(target!)));
          return WorkstationFormDialog(
            title: '缺纸续打 · ${job.card}',
            width: 620,
            titleLeading: const Icon(
              Icons.warning_amber_rounded,
              color: warning,
            ),
            content: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  '小票 ${job.ticket} · ${original.name} · ${original.location}',
                  style: const TextStyle(color: muted),
                ),
                const SizedBox(height: 12),
                _surface(
                  color: warningBackground,
                  child: Text(
                    '已确认 ${job.printed} 张。请核对第 ${job.printed + 1} 张的纸面和原队列。',
                    style: const TextStyle(
                      color: warning,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                const Text(
                  '在原机核对结果',
                  style: TextStyle(fontWeight: FontWeight.w800),
                ),
                Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  children: [
                    for (final entry in const {
                      _PaperCheck.pending: '未核清 / 仍在队列',
                      _PaperCheck.printed: '现场确认已出纸',
                      _PaperCheck.cleared: '未出纸，旧作业已清除',
                    }.entries)
                      ChoiceChip(
                        label: Text(entry.value),
                        selected: check == entry.key,
                        onSelected: (_) => refresh(() => check = entry.key),
                      ),
                  ],
                ),
                if (remaining > 0) ...[
                  const SizedBox(height: 10),
                  Text(
                    '选择续打设备 · 剩余 $remaining 张',
                    style: const TextStyle(fontWeight: FontWeight.w800),
                  ),
                  for (final printer in _printers)
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      enabled: _canRun(printer),
                      selected: printer == target,
                      leading: Icon(
                        printer == target
                            ? Icons.radio_button_checked
                            : Icons.radio_button_unchecked,
                      ),
                      title: Text(
                        printer == original
                            ? '原机续打 · ${printer.name}'
                            : '换机续打 · ${printer.name}',
                      ),
                      subtitle: Text(
                        '${printer.location} · ${_printerState(printer)}',
                      ),
                      trailing: printer == original && printer.paperOut
                          ? TextButton(
                              onPressed: () {
                                setState(() => original.paperOut = false);
                                refresh(() {});
                              },
                              child: const Text('模拟补纸'),
                            )
                          : null,
                      onTap: !_canRun(printer)
                          ? null
                          : () => refresh(() => target = printer),
                    ),
                  if (target != null && target != original)
                    Text(
                      '已出的 $counted 张留在原机，剩余 $remaining 张到 ${target!.location} 领取。',
                      style: const TextStyle(color: warning),
                    ),
                ],
              ],
            ),
            actions: [
              OutlinedButton(
                onPressed: () => Navigator.pop(dialogContext),
                child: const Text('稍后处理'),
              ),
              FilledButton(
                onPressed: canConfirm
                    ? () {
                        setState(() {
                          if (check == _PaperCheck.printed) job.recordSheet();
                          if (remaining > 0) {
                            job
                              ..printer = target
                              ..state = _JobState.printing;
                          }
                          _activity = remaining == 0
                              ? '${job.card} 已确认出齐'
                              : '${job.card} 在 ${target!.name} 续打 $remaining 张';
                          _dispatch();
                        });
                        Navigator.pop(dialogContext);
                      }
                    : null,
                child: Text(remaining == 0 ? '确认已出齐' : '确认续打 $remaining 张'),
              ),
            ],
          );
        },
      ),
    );
  }
}
