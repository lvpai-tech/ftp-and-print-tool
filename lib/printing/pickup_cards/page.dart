import 'dart:async';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as path;

import '../../ui/dropdown_field.dart';
import '../../ui/workstation_form_dialog.dart';
import '../../ui/workstation_selectable_text.dart';
import '../../workstation_account.dart';
import '../../workstation_session.dart';
import 'a4_layout.dart';
import 'a4_preview.dart';
import 'api.dart';
import 'layout.dart';
import 'layout_dialog.dart';
import 'printer_dialog.dart';

class PickupCardsPage extends StatefulWidget {
  const PickupCardsPage({
    super.key,
    required this.session,
    required this.visible,
  });

  final WorkstationSession session;
  final bool visible;

  @override
  State<PickupCardsPage> createState() => _PickupCardsPageState();
}

class _PickupCardsPageState extends State<PickupCardsPage> {
  String? _selectedScenicId;
  bool _preferA4 = false;

  @override
  Widget build(BuildContext context) {
    final session = widget.session;
    final identity = session.identity!;
    final scenics = identity.scenics;
    final current = session.scenic!;
    final selectedId = _selectedScenicId ?? current.id;
    final scenic =
        scenics.where((scenic) => scenic.id == selectedId).firstOrNull ??
        current;
    return _ScenicPickupCardsPage(
      key: ValueKey((identity.id, scenic.id)),
      session: session,
      visible: widget.visible,
      scenic: scenic,
      scenics: scenics,
      preferA4: _preferA4,
      onChangeMode: (a4) => _preferA4 = a4,
      onChangeScenic: (target) {
        if (target.id != scenic.id) {
          setState(() => _selectedScenicId = target.id);
        }
      },
    );
  }
}

class _ScenicPickupCardsPage extends StatefulWidget {
  const _ScenicPickupCardsPage({
    super.key,
    required this.session,
    required this.visible,
    required this.scenic,
    required this.scenics,
    required this.onChangeScenic,
    required this.preferA4,
    required this.onChangeMode,
  });

  final WorkstationSession session;
  final bool visible;
  final WorkstationScenic scenic;
  final List<WorkstationScenic> scenics;
  final ValueChanged<WorkstationScenic> onChangeScenic;
  final bool preferA4;
  final ValueChanged<bool> onChangeMode;

  @override
  State<_ScenicPickupCardsPage> createState() => _ScenicPickupCardsPageState();
}

enum _ExportType {
  all('全部'),
  a4('A4 批量打印'),
  card('取片卡打印'),
  excel('Excel');

  const _ExportType(this.label);
  final String label;
  static _ExportType of(PickupExport batch) =>
      batch.format == PickupFormat.excel
      ? excel
      : batch.paper.isA4
      ? a4
      : card;
}

class _ScenicPickupCardsPageState extends State<_ScenicPickupCardsPage> {
  late final _api = PickupCardsApi(
    widget.session.account!,
    widget.session.identity!.id,
    widget.scenic.id,
  );
  final _quantity = TextEditingController(text: '2');
  final _columns = TextEditingController(text: '3');
  final _rows = TextEditingController(text: '3');
  final _pages = TextEditingController(text: '1');
  late bool _a4 = widget.preferA4;
  bool _a4WithBackground = true;
  int _previewPage = 1;
  List<PickupExport> _exports = [];
  _ExportType _filter = _ExportType.all;
  Map<String, Set<int>>? _history;
  PickupExportRequest? _pending;
  PickupLayout _layout = PickupLayout.standard;
  Timer? _poll;
  String? _error, _listError, _message, _printer, _a4Printer;
  late Future<String?> _preferredPrinter = widget.session.account!
      .preferredPickupPrinter();
  late Future<String?> _preferredA4Printer = widget.session.account!
      .preferredPickupA4Printer();
  bool _restored = false;
  bool _layoutReady = false;
  bool _layoutLoading = true;
  bool _busy = false;
  bool _refreshing = false;

  @override
  void initState() {
    super.initState();
    unawaited(_restore());
    unawaited(_restoreLayout());
    unawaited(_refresh());
    _poll = Timer.periodic(const Duration(seconds: 4), (_) {
      if (widget.visible && _exports.any((batch) => batch.active)) {
        unawaited(_refresh());
      }
    });
  }

  @override
  void dispose() {
    _poll?.cancel();
    _quantity.dispose();
    _columns.dispose();
    _rows.dispose();
    _pages.dispose();
    super.dispose();
  }

  String _describe(Object error) => switch (error) {
    StateError(:final message) => message,
    FormatException(:final message) => message,
    TypeError() => '取片卡数据格式无效，请刷新或联系管理员',
    _ => '$error',
  };

  Future<void> _restoreLayout() async {
    try {
      final layout = await _api.restoreLayout();
      if (mounted) {
        setState(() {
          _layout = layout;
          _layoutReady = true;
        });
      }
    } catch (error) {
      if (mounted) {
        setState(() => _error = '读取排版失败。可重新编辑并应用排版。${_describe(error)}');
      }
    } finally {
      if (mounted) setState(() => _layoutLoading = false);
    }
  }

  Future<void> _configureLayout() => _perform(() async {
    final saved = await showDialog<PickupLayout>(
      context: context,
      barrierDismissible: false,
      builder: (_) => PickupLayoutDialog(
        initial: _layout,
        scenicCode: widget.scenic.code,
        onSave: _api.rememberLayout,
        onTest: _testPrint,
      ),
    );
    if (saved == null || !mounted) return;
    setState(() {
      _layout = saved;
      _layoutReady = true;
      _message = '已保存 ${saved.paper.label} 取片卡排版。';
    });
    if (Platform.isWindows) await _prepareSavedPaper(saved.paper);
  });

  Future<void> _prepareSavedPaper(PickupPaper paper) async {
    final bridge = widget.session.printBridge;
    final account = widget.session.account!;
    final preferred = await account.preferredPickupPrinter();
    if (!await _connectPrinter()) return;
    final queues = (await bridge.call('listPrinters', [true]) as List)
        .cast<Map>();
    if (!mounted || !widget.visible) return;
    final zenpertQueues = queues
        .where(
          (row) =>
              (row['DriverName'] as String).toLowerCase() ==
              pickupZenpertDriver,
        )
        .map((row) => row['Name'] as String)
        .toSet();
    final printer =
        preferred ?? (zenpertQueues.length == 1 ? zenpertQueues.single : null);
    if (printer == null || !queues.any((row) => row['Name'] == printer)) {
      setState(() => _message = '已保存 ${paper.label} 排版。请在打印配置中选择取片卡打印机。');
      return;
    }
    await _registerPaper(
      printer,
      paper,
      layoutSaved: true,
      remember: preferred == null,
    );
  }

  Future<void> _registerPaper(
    String printer,
    PickupPaper paper, {
    bool layoutSaved = false,
    bool remember = false,
  }) async {
    final result = await widget.session.printBridge.run(
      'registerPickupCardPaper',
      [printer, paper.width, paper.height],
    );
    final message = switch (result) {
      'listed' => '「$printer」已支持 ${paper.label}，可以试打。',
      'registered' => '已为「$printer」登记 ${paper.label} 纸型，可以试打。',
      'custom' => '「$printer」可按 ${paper.label} 自定义尺寸试打。',
      'unsupported' => throw StateError(
        '「$printer」未接受 ${paper.label}。请核对打印首选项中的纸型后重新保存。',
      ),
      _ => throw StateError('无法确认纸型配置结果，请重新保存。'),
    };
    if (remember) await widget.session.account!.rememberPickupPrinter(printer);
    if (!mounted) return;
    setState(() {
      _printer = printer;
      if (remember) _preferredPrinter = Future.value(printer);
      _message = layoutSaved ? '排版已保存。$message' : message;
    });
  }

  Future<String?> _testPrint(PickupLayout layout, {bool codesOnly = true}) =>
      _sendPdf(
        layout.grid == null ? '取片卡试打样张.pdf' : 'A4取片码试打样张.pdf',
        layout.outputPaper,
        sample: true,
        write: (file) async => file.writeAsBytes(
          await _api.sample(layout, codesOnly: codesOnly),
          flush: true,
        ),
      );

  Future<void> _restore() async {
    try {
      final pending = await _api.restorePending();
      if (!mounted) return;
      setState(() {
        _pending = pending;
        _restored = true;
        if (pending != null) {
          final grid = pending.layout?.grid;
          _a4 = grid != null;
          if (grid == null) {
            _quantity.text = '${pending.quantity}';
          }
        }
      });
    } catch (error) {
      if (mounted) setState(() => _error = _describe(error));
    }
  }

  Future<void> _refresh() async {
    if (_refreshing || _busy) return;
    setState(() => _refreshing = true);
    try {
      final exports = await _api.recent();
      String? historyError;
      try {
        _history ??= await _api.printHistory();
      } catch (error) {
        historyError = '无法读取本机打印记录，请刷新后核对。${_describe(error)}';
      }
      if (mounted) {
        setState(() {
          _exports = exports..sort(PickupExport.newestFirst);
          _listError = historyError;
        });
      }
    } catch (error) {
      if (mounted) setState(() => _listError = _describe(error));
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }

  Future<void> _perform(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
      _message = null;
    });
    try {
      await action();
    } catch (error) {
      if (mounted) setState(() => _error = _describe(error));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _showBatch(PickupExport batch) {
    if (!mounted) return;
    setState(() {
      if (_filter != _ExportType.of(batch)) _filter = _ExportType.all;
      _exports = <PickupExport>[
        batch,
        ..._exports.where((existing) => existing.route != batch.route),
      ]..sort(PickupExport.newestFirst);
    });
  }

  int? get _validCount {
    final count = int.tryParse(_quantity.text.trim());
    return count != null &&
            count >= 1 &&
            count <= PickupExportRequest.maxQuantity
        ? count
        : null;
  }

  PickupA4Draft? get _a4Draft {
    if (_pending case final pending? when pending.layout?.grid != null) {
      return PickupA4Draft.submitted(pending.layout!, pending.quantity);
    }
    if (!_layoutReady) return null;
    return PickupA4Draft(_layout, _columns.text, _rows.text, _pages.text);
  }

  Future<void> _submit(PickupFormat format) async {
    final pending = _pending;
    final draft = pending == null && _a4 ? _a4Draft : null;
    final layout = pending?.layout ?? (_a4 ? draft?.layout : _layout);
    if (pending == null &&
        (layout == null ||
            !_layoutReady ||
            draft?.pageError != null ||
            (_a4WithBackground && draft?.backgroundError != null))) {
      return;
    }
    final count = pending?.quantity ?? (_a4 ? draft?.quantity : _validCount);
    if (count == null) {
      setState(() => _error = '请输入 1–5,000 张');
      return;
    }
    await _perform(() async {
      final request =
          pending ??
          PickupExportRequest(
            count,
            !_a4 || !_a4WithBackground,
            format,
            layout: layout,
          );
      await _api.remember(request);
      if (!mounted) return;
      setState(() => _pending = request);
      final batch = await _api.submit(request);
      await _api.remember(null);
      if (!mounted) return;
      setState(() => _pending = null);
      _showBatch(batch);
    });
  }

  Future<void> _discardPending() => _perform(() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialog) => WorkstationFormDialog(
        title: '放弃本机的待确认提交？',
        content: const Text('后台可能已经收到该请求。请先在最近导出中核对，避免再次制卡。'),
        actions: [
          OutlinedButton(
            onPressed: () => Navigator.pop(dialog, false),
            child: const Text('返回'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('放弃此次提交'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await _api.remember(null);
    if (mounted) setState(() => _pending = null);
  });

  Future<void> _openExport(PickupExport batch, {required bool printing}) =>
      _perform(() async {
        final files = await _api.files(batch);
        if (!mounted || !widget.visible) return;
        final options = printing
            ? files.where((file) => file.part > 0).toList()
            : files;
        if (options.isEmpty) throw StateError('后台未返回可打印的 PDF 分卷');

        final file = options.length == 1
            ? options.single
            : await showDialog<PickupFile>(
                context: context,
                builder: (dialog) => WorkstationFormDialog(
                  title: printing ? '选择打印分卷' : '选择下载文件',
                  width: 640,
                  actions: const [],
                  content: Column(
                    children: [
                      for (final option in options)
                        ListTile(
                          leading: Icon(
                            printing
                                ? Icons.print_outlined
                                : Icons.download_outlined,
                          ),
                          title: Text(option.name),
                          subtitle: option.part == 0
                              ? const Text('整批 ZIP')
                              : printing &&
                                    (_history?[batch.batchNo]?.contains(
                                          option.part,
                                        ) ??
                                        false)
                              ? const Text('已打印')
                              : null,
                          onTap: () => Navigator.pop(dialog, option),
                        ),
                    ],
                  ),
                ),
              );
        if (!mounted || !widget.visible || file == null) return;
        if (printing) {
          await _print(batch, file);
        } else {
          await _save(batch, file);
        }
      });

  static bool get _supportsPrinting => Platform.isWindows || Platform.isMacOS;

  Future<void> _save(PickupExport batch, PickupFile file) async {
    final extension = file.part == 0 ? 'zip' : batch.format.extension;
    final location = await getSaveLocation(
      suggestedName: file.name,
      acceptedTypeGroups: [
        XTypeGroup(label: extension.toUpperCase(), extensions: [extension]),
      ],
    );
    if (location == null || !mounted) return;
    final target = File(location.path);
    final temporary = await target.parent.createTemp('.pickup-cards-');
    try {
      final download = File(path.join(temporary.path, file.name));
      await _api.download(batch, file, download);
      await download.rename(target.path);
    } finally {
      await temporary.delete(recursive: true);
    }
    if (mounted) setState(() => _message = '已保存到 ${target.path}');
  }

  Future<bool> _connectPrinter() async {
    final session = widget.session;
    final bridge = session.printBridge;
    if (!bridge.connected) await session.startPrinting();
    if (!mounted || !widget.visible) return false;
    if (!bridge.connected) throw StateError(bridge.error ?? '请先启动打印服务');
    return true;
  }

  Future<String?> _choosePrinter({
    required PickupPaper paper,
    String? fileName,
    bool sample = false,
    bool autoInstall = false,
  }) async {
    if (!await _connectPrinter() || !mounted) return null;
    final session = widget.session;
    final preferred = paper.isA4
        ? _a4Printer ?? await session.account!.preferredPickupA4Printer()
        : _printer ?? await session.account!.preferredPickupPrinter();
    if (!mounted || !widget.visible) return null;
    return showDialog<String>(
      context: context,
      builder: (_) => PickupPrinterDialog(
        bridge: session.printBridge,
        printer: preferred,
        fileName: fileName,
        paper: paper,
        sample: sample,
        autoInstall: autoInstall,
      ),
    );
  }

  Future<void> _configurePrinter({bool autoInstall = false}) =>
      _perform(() async {
        final printer = await _choosePrinter(
          paper: _layout.paper,
          autoInstall: autoInstall,
        );
        if (printer == null || !mounted) return;
        await widget.session.account!.rememberPickupPrinter(printer);
        if (!mounted) return;
        setState(() {
          _printer = printer;
          _preferredPrinter = Future.value(printer);
          _message = '已保存取片卡打印机「$printer」。';
        });
        if (Platform.isWindows) await _registerPaper(printer, _layout.paper);
      });

  Future<void> _configureA4Printer() => _perform(() async {
    final paper = const PickupPaper(
      PickupPaper.a4Width,
      PickupPaper.a4Height,
      grid: (columns: 2, rows: 2),
    );
    final printer = await _choosePrinter(paper: paper);
    if (printer == null || !mounted) return;
    await widget.session.account!.rememberPickupA4Printer(printer);
    if (!mounted) return;
    setState(() {
      _a4Printer = printer;
      _preferredA4Printer = Future.value(printer);
      _message = '已保存 A4 打印机「$printer」。';
    });
  });

  Future<void> _testA4(PickupLayout layout) => _perform(() async {
    final message = await _testPrint(layout, codesOnly: !_a4WithBackground);
    if (message != null && mounted) setState(() => _message = message);
  });

  Future<void> _print(PickupExport batch, PickupFile file) async {
    final session = widget.session;
    final history = _history ??= await _api.printHistory();
    if (!mounted) return;
    final message = await _sendPdf(
      file.name,
      batch.paper,
      write: (target) => _api.download(batch, file, target),
    );
    if (message == null) return;
    try {
      await _api.recordPrint(batch, file.part, history);
    } catch (error) {
      final warning = '$message 本机打印记录保存失败，勿重复送打。${_describe(error)}';
      if (mounted) {
        setState(() => _error = warning);
      } else {
        session.report(warning);
      }
      return;
    }
    if (mounted) {
      setState(() => _message = message);
    } else {
      session.report(message);
    }
  }

  Future<String?> _sendPdf(
    String filename,
    PickupPaper paper, {
    required Future<void> Function(File) write,
    bool sample = false,
  }) async {
    final session = widget.session;
    final bridge = session.printBridge;
    final printer = await _choosePrinter(
      fileName: filename,
      paper: paper,
      sample: sample,
    );
    if (printer == null || !mounted) return null;
    if (paper.isA4) {
      _a4Printer = printer;
    } else {
      _printer = printer;
    }
    final temporary = await Directory.systemTemp.createTemp('lvpai-pickup-');
    try {
      final pdf = File(path.join(temporary.path, filename));
      await write(pdf);
      if (!mounted ||
          !widget.visible ||
          session.personnelToken == null ||
          session.updating) {
        return null;
      }
      final result = await bridge.run('printPickupCardPdf', [
        printer,
        pdf.path,
        paper.width,
        paper.height,
      ]);
      if (result is! Map || result['submitted'] != true) {
        throw StateError('未收到送打确认，请核对系统队列和已出卡片后再决定是否补打');
      }
      final jobId = result['jobId'];
      final name = sample ? (paper.isA4 ? 'A4 样张' : '样卡') : '取片卡';
      return '$name已提交到「$printer」${jobId == null ? '' : ' · $jobId'}，请核对出纸。';
    } finally {
      await temporary.delete(recursive: true);
    }
  }

  Widget _toolbar(BuildContext context) => Card.outlined(
    margin: EdgeInsets.zero,
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      child: Wrap(
        spacing: 18,
        runSpacing: 10,
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.end,
        children: [
          Wrap(
            spacing: 18,
            runSpacing: 10,
            crossAxisAlignment: WrapCrossAlignment.end,
            children: [
              SizedBox(
                width: 224,
                child: DropdownField<WorkstationScenic>(
                  label: '取片卡景区',
                  placeholder: widget.scenic.name,
                  searchHint: '搜索景区名称',
                  options: widget.scenics,
                  labelFor: (scenic) => scenic.name,
                  value: widget.scenic,
                  onChanged: _busy ? null : widget.onChangeScenic,
                ),
              ),
              Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 4,
                children: [
                  Text('打印方式', style: Theme.of(context).textTheme.labelMedium),
                  SegmentedButton<bool>(
                    showSelectedIcon: false,
                    segments: const [
                      ButtonSegment(value: false, label: Text('单张取片卡')),
                      ButtonSegment(value: true, label: Text('A4 批量打印')),
                    ],
                    selected: {_a4},
                    onSelectionChanged: _busy || !_restored || _pending != null
                        ? null
                        : (selection) {
                            setState(() => _a4 = selection.single);
                            widget.onChangeMode(_a4);
                          },
                  ),
                ],
              ),
            ],
          ),
          OutlinedButton(
            onPressed: _busy || _layoutLoading || !_restored
                ? null
                : _configureLayout,
            child: const Text('单张排版设置'),
          ),
        ],
      ),
    ),
  );

  List<Widget> _pendingActions(
    BuildContext context,
    PickupExportRequest pending,
  ) => [
    _notice(
      context,
      '上一笔提交待确认。重试将沿用本次提交的 '
      '${(pending.layout?.outputPaper ?? PickupPaper.legacy).label} 排版。',
      icon: Icons.info_outline,
    ),
    Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        FilledButton(
          onPressed: !_restored || _busy || _refreshing
              ? null
              : () => _submit(pending.format),
          child: Text('核对并重试生成 ${pending.format.code}'),
        ),
        TextButton(
          onPressed: _busy ? null : _discardPending,
          child: const Text('放弃此次提交'),
        ),
      ],
    ),
  ];

  Widget _a4Field(
    TextEditingController controller,
    String label, {
    required bool editable,
    int? submittedValue,
  }) {
    final value = submittedValue?.toString() ?? controller.text;
    final decoration = InputDecoration(
      labelText: label,
      enabled: editable,
      border: const OutlineInputBorder(),
    );
    return SizedBox(
      width: 100,
      child: editable
          ? TextField(
              controller: controller,
              keyboardType: TextInputType.number,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
              decoration: decoration,
              onChanged: (_) => setState(() => _previewPage = 1),
            )
          : InputDecorator(
              decoration: decoration,
              isEmpty: value.isEmpty,
              child: Text(
                value,
                semanticsLabel: '$label $value',
                style: Theme.of(context).textTheme.bodyLarge,
              ),
            ),
    );
  }

  Widget _a4GeneratePanel(
    BuildContext context,
    PickupA4Draft? draft,
    PickupLayout? layout,
  ) {
    final theme = Theme.of(context);
    final pending = _pending;
    final editable = !_busy && _restored && _layoutReady && pending == null;
    final pageError = draft?.pageError;
    final backgroundError = _a4WithBackground ? draft?.backgroundError : null;
    final submitted = pending == null ? null : draft;
    return Card.outlined(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 12,
          children: [
            Text('生成 A4 取片码', style: theme.textTheme.headlineSmall),
            Text('排布与页数', style: theme.textTheme.titleSmall),
            Wrap(
              spacing: 10,
              runSpacing: 8,
              children: [
                _a4Field(
                  _columns,
                  '列数',
                  editable: editable,
                  submittedValue: submitted?.columns,
                ),
                _a4Field(
                  _rows,
                  '行数',
                  editable: editable,
                  submittedValue: submitted?.rows,
                ),
                if (pending == null) _a4Field(_pages, '页数', editable: editable),
              ],
            ),
            if (pending == null)
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('打印黑白底图'),
                value: _a4WithBackground,
                onChanged: editable
                    ? (value) => setState(() => _a4WithBackground = value)
                    : null,
              ),
            Text('裁切后单卡尺寸', style: theme.textTheme.titleSmall),
            Text(
              draft == null
                  ? (_layoutLoading ? '正在读取单张排版…' : '单张排版未就绪')
                  : '${draft.card.paper.dimensions} · '
                        '${pending == null ? '来自单张排版' : '本次提交'}',
            ),
            if ((draft?.error ??
                    pageError ??
                    (pending == null ? backgroundError : null))
                case final message?)
              _notice(context, message, icon: Icons.error_outline, error: true),
            if (pending != null) ...[
              Text('本次提交 ${pending.quantity} 个 · ${draft!.pages} 页 A4'),
              Text(pending.codesOnly ? '仅打印识别码' : '打印黑白底图'),
              ..._pendingActions(context, pending),
            ] else ...[
              if (layout != null && pageError == null)
                Text('生成 ${draft!.quantity} 个 · ${draft.pages} 页 A4'),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  if (!_restored)
                    OutlinedButton(
                      onPressed: _busy ? null : _restore,
                      child: const Text('读取生成设置'),
                    )
                  else
                    FilledButton.icon(
                      onPressed:
                          editable &&
                              !_refreshing &&
                              layout != null &&
                              pageError == null &&
                              backgroundError == null
                          ? () => _submit(PickupFormat.pdf)
                          : null,
                      icon: const Icon(Icons.picture_as_pdf_outlined, size: 18),
                      label: const Text('生成 PDF'),
                    ),
                  if (_supportsPrinting)
                    OutlinedButton.icon(
                      onPressed:
                          editable && layout != null && backgroundError == null
                          ? () => _testA4(layout)
                          : null,
                      icon: const Icon(Icons.print_outlined, size: 18),
                      label: const Text('试打一页样张'),
                    ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _a4SettingsPanel(BuildContext context) => Card.outlined(
    margin: EdgeInsets.zero,
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
      child: FutureBuilder<String?>(
        future: _preferredA4Printer,
        builder: (context, snapshot) => _setting(
          context,
          icon: Icons.print_outlined,
          title: 'A4 打印机',
          value: snapshot.connectionState == ConnectionState.waiting
              ? '正在读取…'
              : snapshot.hasError
              ? '读取配置失败'
              : snapshot.data ?? '未配置',
          action: '配置打印机',
          onPressed: _busy ? null : _configureA4Printer,
        ),
      ),
    ),
  );

  Widget _generatePanel(BuildContext context) {
    final theme = Theme.of(context);
    final pending = _pending;
    final canGenerate =
        _restored &&
        (pending != null || _layoutReady) &&
        !_busy &&
        !_refreshing;
    return Card.outlined(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 14,
          children: [
            Text(
              '生成取片卡',
              style: theme.textTheme.headlineSmall?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
            Wrap(
              spacing: 10,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                SizedBox(
                  width: 132,
                  child: TextField(
                    controller: _quantity,
                    enabled: !_busy && _restored && pending == null,
                    keyboardType: TextInputType.number,
                    inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                    decoration: const InputDecoration(
                      labelText: '生成数量',
                      suffixText: '张',
                      border: OutlineInputBorder(),
                    ),
                  ),
                ),
                if (!_restored)
                  OutlinedButton(
                    onPressed: _busy ? null : _restore,
                    child: const Text('读取生成设置'),
                  )
                else if (pending == null)
                  FilledButton.icon(
                    onPressed: canGenerate
                        ? () => _submit(PickupFormat.pdf)
                        : null,
                    icon: const Icon(Icons.picture_as_pdf_outlined, size: 18),
                    label: const Text('生成 PDF'),
                  ),
              ],
            ),
            if (pending == null)
              Text(
                '支持 1–5,000 张。PDF 每页一张，仅含太阳码、条形码和编号。',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              )
            else
              ..._pendingActions(context, pending),
          ],
        ),
      ),
    );
  }

  Widget _settingsPanel(BuildContext context) {
    final theme = Theme.of(context);
    return Card.outlined(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 18, 20, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('打印配置', style: theme.textTheme.titleMedium),
            const SizedBox(height: 8),
            _setting(
              context,
              icon: Icons.dashboard_customize_outlined,
              title: '纸张规格',
              value: _layoutLoading
                  ? '正在读取排版…'
                  : _layoutReady
                  ? _layout.paper.label
                  : '请设置取片卡排版',
              action: '排版设置',
              onPressed: _busy || _layoutLoading || !_restored
                  ? null
                  : _configureLayout,
            ),
            if (_supportsPrinting) ...[
              const Divider(height: 1),
              FutureBuilder<String?>(
                future: _preferredPrinter,
                builder: (context, snapshot) => Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    _setting(
                      context,
                      icon: Icons.print_outlined,
                      title: '取片卡打印机',
                      value: snapshot.connectionState == ConnectionState.waiting
                          ? '正在读取…'
                          : snapshot.hasError
                          ? '读取配置失败'
                          : snapshot.data ?? '未配置',
                      action: '配置打印机',
                      onPressed: _busy ? null : _configurePrinter,
                    ),
                    if (Platform.isWindows &&
                        snapshot.connectionState == ConnectionState.done &&
                        !snapshot.hasError &&
                        snapshot.data == null)
                      FilledButton(
                        onPressed: _busy
                            ? null
                            : () => _configurePrinter(autoInstall: true),
                        child: const Text('配置打印机驱动'),
                      ),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _setting(
    BuildContext context, {
    required IconData icon,
    required String title,
    required String value,
    required String action,
    required VoidCallback? onPressed,
  }) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(
        spacing: 10,
        children: [
          Icon(icon, size: 20, color: theme.colorScheme.primary),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 2,
              children: [
                Text(title, style: theme.textTheme.labelMedium),
                Text(value, style: theme.textTheme.bodyMedium),
              ],
            ),
          ),
          TextButton(onPressed: onPressed, child: Text(action)),
        ],
      ),
    );
  }

  Widget _notice(
    BuildContext context,
    String text, {
    required IconData icon,
    bool error = false,
  }) {
    final colors = Theme.of(context).colorScheme;
    final foreground = error ? colors.onErrorContainer : colors.onSurface;
    return Semantics(
      liveRegion: true,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: error ? colors.errorContainer : colors.surfaceContainerLow,
          borderRadius: BorderRadius.circular(8),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          child: Row(
            spacing: 10,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(icon, size: 18, color: foreground),
              Expanded(
                child: WorkstationSelectableText(
                  text,
                  style: TextStyle(color: foreground),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _badge(
    BuildContext context,
    String label,
    IconData icon,
    Color color,
  ) => Align(
    alignment: Alignment.centerLeft,
    widthFactor: 1,
    child: DecoratedBox(
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.09),
        borderRadius: BorderRadius.circular(
          icon == Icons.circle || icon == Icons.check ? 18 : 7,
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: 6,
          children: [
            Icon(icon, color: color, size: icon == Icons.circle ? 7 : 16),
            Flexible(
              child: Text(
                label,
                style: Theme.of(context).textTheme.labelMedium
                    ?.copyWith(color: color),
              ),
            ),
          ],
        ),
      ),
    ),
  );

  Widget _exportColumns({
    required Widget type,
    required Widget timestamp,
    required Widget details,
    required Widget status,
    required Widget actions,
  }) => Row(
    spacing: 16,
    children: [
      SizedBox(width: 136, child: type),
      Expanded(flex: 6, child: details),
      SizedBox(width: 156, child: timestamp),
      Expanded(flex: 4, child: status),
      SizedBox(
        width: 212,
        child: Align(alignment: Alignment.centerRight, child: actions),
      ),
    ],
  );

  Widget _exportRow(
    BuildContext context,
    PickupExport batch, {
    required bool wide,
  }) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final grid = batch.format == PickupFormat.pdf ? batch.paper.grid : null;
    final metadata = [
      if (grid != null) ...[
        '${grid.columns} × ${grid.rows}',
        '${batch.quantity} 个 / ${_pagesForBatch(batch, grid)} 页',
      ] else
        '${batch.quantity} 张',
      if (batch.format == PickupFormat.pdf && !batch.paper.isA4)
        batch.paper.label,
    ].join(' · ');
    final details = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 3,
      children: [
        Text(
          batch.batchNo,
          style: theme.textTheme.titleSmall?.copyWith(
            fontWeight: FontWeight.w600,
          ),
        ),
        Text(
          metadata,
          style: theme.textTheme.bodySmall?.copyWith(
            color: colors.onSurfaceVariant,
          ),
        ),
      ],
    );
    final kind = _ExportType.of(batch);
    final dark = theme.brightness == Brightness.dark;
    final typeColor = switch (kind) {
      _ExportType.a4 => dark ? Colors.blue.shade200 : Colors.blue.shade800,
      _ExportType.card =>
        dark ? Colors.orange.shade200 : Colors.orange.shade900,
      _ => colors.onSurfaceVariant,
    };
    final type = _badge(context, kind.label, switch (kind) {
      _ExportType.a4 => Icons.grid_on,
      _ExportType.card => Icons.credit_card,
      _ => Icons.table_chart_outlined,
    }, typeColor);
    final timestamp = Text(batch.timestamp, style: theme.textTheme.bodySmall);
    final parts = batch.format == PickupFormat.pdf
        ? (_history?[batch.batchNo])
        : null;
    final count =
        parts?.where((p) => p > 0 && p <= batch.partCount).length ?? 0;
    final printed = count > 0 && count == batch.partCount;
    final status = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 4,
      children: [
        if (count > 0)
          Tooltip(
            message: '本机当前账号已提交到系统打印队列，请核对实际出纸。',
            child: _badge(
              context,
              printed ? '已打印' : '已打印 $count/${batch.partCount} 卷',
              printed ? Icons.check : Icons.print_outlined,
              printed
                  ? (dark ? Colors.teal.shade200 : Colors.teal.shade800)
                  : colors.primary,
            ),
          ),
        if (!batch.ready || count == 0)
          _badge(
            context,
            batch.ready ? '已生成' : batch.statusLabel,
            Icons.circle,
            batch.ready
                ? colors.tertiary
                : batch.status == 'FAILED'
                ? colors.error
                : colors.onSurfaceVariant,
          ),
        if (batch.error case final error? when batch.status == 'FAILED')
          Text(error, style: theme.textTheme.bodySmall),
      ],
    );
    final actions = Wrap(
      spacing: 4,
      runSpacing: 4,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        if (batch.ready) ...[
          TextButton.icon(
            onPressed: _busy ? null : () => _openExport(batch, printing: false),
            icon: const Icon(Icons.download_outlined, size: 18),
            label: const Text('下载'),
          ),
          if (batch.format == PickupFormat.pdf && _supportsPrinting)
            OutlinedButton.icon(
              onPressed: _busy
                  ? null
                  : () => _openExport(batch, printing: true),
              icon: const Icon(Icons.print_outlined, size: 18),
              label: Text(printed ? '重新打印' : '打印'),
            ),
        ],
        if (batch.retryable)
          OutlinedButton(
            onPressed: _busy || _refreshing
                ? null
                : () =>
                      _perform(() async => _showBatch(await _api.retry(batch))),
            child: const Text('重新导出此批'),
          ),
      ],
    );
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
      child: wide
          ? _exportColumns(
              type: type,
              timestamp: timestamp,
              details: details,
              status: status,
              actions: actions,
            )
          : Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 8,
              children: [
                Wrap(spacing: 12, runSpacing: 6, children: [type, status]),
                details,
                timestamp,
                if (batch.ready || batch.retryable) actions,
              ],
            ),
    );
  }

  int _pagesForBatch(PickupExport batch, PickupGrid grid) {
    final capacity = grid.columns * grid.rows;
    return (batch.quantity + capacity - 1) ~/ capacity;
  }

  Widget _recentExports(BuildContext context, {required bool wide}) {
    final theme = Theme.of(context);
    final visible = _exports.where(
      (batch) => _filter == _ExportType.all || _ExportType.of(batch) == _filter,
    );
    final filters = Wrap(
      spacing: 6,
      runSpacing: 4,
      children: [
        for (final value in [_ExportType.all, _ExportType.a4, _ExportType.card])
          ChoiceChip(
            label: Text(value.label),
            selected: _filter == value,
            showCheckmark: false,
            onSelected: (_) => setState(() => _filter = value),
          ),
      ],
    );
    final heading = theme.textTheme.titleMedium?.copyWith(
      fontWeight: FontWeight.w600,
    );
    final columnLabel = theme.textTheme.labelMedium?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
    );
    return Card.outlined(
      margin: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 8, 10, 8),
            child: Row(
              children: [
                Text('最近导出', style: heading),
                const SizedBox(width: 20),
                Expanded(child: wide ? filters : const SizedBox.shrink()),
                TextButton.icon(
                  onPressed: _busy || _refreshing
                      ? null
                      : () {
                          setState(() => _error = null);
                          unawaited(_refresh());
                        },
                  icon: const Icon(Icons.refresh, size: 18),
                  label: const Text('刷新'),
                ),
              ],
            ),
          ),
          if (!wide)
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 0, 18, 12),
              child: filters,
            ),
          if (_listError case final listError?)
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 0, 18, 12),
              child: _notice(
                context,
                listError,
                icon: Icons.error_outline,
                error: true,
              ),
            ),
          if (visible.isEmpty && _listError == null)
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 0, 18, 18),
              child: Text(
                _refreshing ? '正在读取导出记录…' : '暂无符合条件的导出记录。',
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          if (wide && visible.isNotEmpty)
            ColoredBox(
              color: theme.colorScheme.surfaceContainerLow,
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 18,
                  vertical: 8,
                ),
                child: _exportColumns(
                  type: Text('打印类型', style: columnLabel),
                  timestamp: Text('生成时间 ↓', style: columnLabel),
                  details: Text('批次编号 / 文件规格', style: columnLabel),
                  status: Text('状态', style: columnLabel),
                  actions: Text('操作', style: columnLabel),
                ),
              ),
            ),
          for (final batch in visible) ...[
            const Divider(height: 1),
            _exportRow(context, batch, wide: wide),
          ],
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) => ListView(
    padding: const EdgeInsets.all(20),
    children: [
      Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1040),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final wide = constraints.maxWidth >= 768;
              final draft = _a4 ? _a4Draft : null;
              final layout = draft?.layout;
              final generate = _a4
                  ? Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      spacing: 12,
                      children: [
                        _a4GeneratePanel(context, draft, layout),
                        if (_supportsPrinting) _a4SettingsPanel(context),
                      ],
                    )
                  : _generatePanel(context);
              final settings = _a4
                  ? PickupA4Preview(
                      draft: draft,
                      layout: draft?.pageError == null ? layout : null,
                      page: _previewPage,
                      onPage: (page) => setState(() => _previewPage = page),
                      scenicCode: widget.scenic.code,
                      withBackground: _pending == null
                          ? _a4WithBackground
                          : !_pending!.codesOnly,
                    )
                  : _settingsPanel(context);
              final panels = Row(
                spacing: 16,
                crossAxisAlignment: _a4
                    ? CrossAxisAlignment.start
                    : CrossAxisAlignment.stretch,
                children: [
                  Expanded(flex: _a4 ? 5 : 6, child: generate),
                  Expanded(flex: _a4 ? 5 : 4, child: settings),
                ],
              );
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 16,
                children: [
                  _toolbar(context),
                  if (wide)
                    _a4 ? panels : IntrinsicHeight(child: panels)
                  else ...[
                    generate,
                    settings,
                  ],
                  if (_busy || _refreshing) const LinearProgressIndicator(),
                  if (_error case final error?)
                    _notice(
                      context,
                      error,
                      icon: Icons.error_outline,
                      error: true,
                    ),
                  if (_message case final message?)
                    _notice(context, message, icon: Icons.check_circle_outline),
                  _recentExports(context, wide: constraints.maxWidth >= 910),
                ],
              );
            },
          ),
        ),
      ),
    ],
  );
}
