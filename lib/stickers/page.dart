import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart' show compute;
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as path;

import '../printing/pickup_cards/layout.dart';
import '../printing/pickup_cards/printer_dialog.dart';
import '../ui/app_dialogs.dart';
import '../ui/design.dart';
import '../ui/workstation_selectable_text.dart';
import '../workstation_session.dart';
import 'cut_dialog.dart';
import 'layout.dart';
import 'portrait.dart';
import 'portrait_usb.dart';
import 'preview.dart';

class StickerPage extends StatefulWidget {
  const StickerPage({super.key, required this.session});
  final WorkstationSession session;

  @override
  State<StickerPage> createState() => _StickerPageState();
}

class _StickerPageState extends State<StickerPage> {
  List<Sticker> _art = [];
  final _length = TextEditingController(text: '50');
  final _border = TextEditingController(text: '2');
  late StickerSheet? _sheet = StickerSheet([], registration: _registration);
  List<Placement> _cells = [];
  int? _selected;
  bool _registration = true;
  bool _printLines = false;
  ({String id, String printer, StickerPaths paths})? _printedJob;
  final _cutButton = GlobalKey();
  String? _device;

  Future<void> _detect() async {
    _device = null;
    _device = await compute(portraitUsb, null);
  }

  Future<void> _cut() async {
    final job = _printedJob;
    if (job == null || !_registration) throw StateError('请先打印带定位标记的本页');
    final session = widget.session;
    final settings = await showDialog<BladeSettings>(
      context: context,
      builder: (_) => CutDialog(count: job.paths.length, jobId: job.id),
    );
    if (settings == null || !mounted) return;
    if (session.personnelToken == null ||
        session.updating ||
        session.closingWorkspace ||
        _printedJob != job) {
      throw StateError('工作台状态已变更，请重新确认');
    }
    setState(() {
      _printedJob = null;
      _device = null;
      _message = '正在连接、定位并切割，请勿移动纸张。';
    });
    try {
      _message = await compute(portraitUsb, (
        paths: job.paths,
        settings: settings,
      ));
    } catch (e) {
      throw StateError('${appErrorMessage(e)}。请先核对机器和纸面，不会自动重试。');
    }
  }

  List<Placement>? _beforeFill;
  String? _layoutError;
  bool _noSpace = false;

  void _edit(List<Placement> cells, int? selected) {
    _printedJob = null;
    _cells = cells;
    _selected = selected;
    _fill = false;
    _noSpace = false;
    _beforeFill = null;
    _message = null;
  }

  void _copy({bool rearrange = false}) {
    final sheet = _sheet!;
    final selected = _cells[_selected ?? 0];
    final next = sheet.findSpace(_cells, selected.art);
    if (next != null) {
      _edit([..._cells, next], _cells.length);
      return;
    }
    // Only compact automatically if the original grid is still untouched.
    final regular =
        _cells.length == sheet.capacity &&
        _cells.indexed.every((e) => e.$2 == sheet.slot(e.$1, e.$2.art));
    if ((regular || rearrange) && _cells.length < sheet.compactCapacity) {
      _edit(
        sheet.rearrange([..._cells, selected], compact: true),
        _cells.length,
      );
      return;
    }
    _noSpace = true;
  }

  void _remove(int index) {
    final rest = [..._cells]..removeAt(index);
    _edit(rest, _selected?.clamp(0, rest.length - 1));
    // A deleted design must not reappear on fill or count against capacity.
    final remaining = rest.map((c) => c.art.png).toSet();
    if (remaining.length != _art.length) {
      _art = _art.where((a) => remaining.contains(a.png)).toList();
      _sheet = StickerSheet(
        _art,
        registration: _registration,
        length: double.parse(_length.text),
        border: double.parse(_border.text),
      );
    }
  }

  void _autoArrange() {
    _edit(_sheet!.rearrange(_cells), _selected);
  }

  bool _fill = false, _busy = false;
  bool _error = false;
  String? _message, _printer;
  (String, int)? _lastJob;

  Future<void> _refreshJob(String printer, int id) async {
    final state = await widget.session.printBridge.call('cupsJobStatus', [
      printer,
      id,
    ]);
    if (state is! String || state.isEmpty) throw StateError('未返回任务状态，请核对系统队列');
    _message = '任务 $printer-$id · $state';
  }

  @override
  void dispose() {
    _length.dispose();
    _border.dispose();
    super.dispose();
  }

  void _reflow() {
    _printedJob = null;
    _noSpace = false;
    _beforeFill = null;
    _message = null;
    try {
      _sheet = StickerSheet(
        _art,
        registration: _registration,
        length: double.tryParse(_length.text) ?? double.nan,
        border: double.tryParse(_border.text) ?? double.nan,
      );
      final sheet = _sheet!;
      if (_fill || _cells.isEmpty) {
        _cells = sheet.arrange(fill: _fill);
        _selected = null;
      } else {
        final resized = {for (final c in sheet.arrange()) c.art.png: c.art};
        final updated = [
          for (final c in _cells) (art: resized[c.art.png]!, x: c.x, y: c.y),
        ];
        // Mixed sizes can fit by hand even when the largest-item grid cannot.
        _cells = updated.length <= sheet.compactCapacity
            ? sheet.rearrange(updated)
            : [for (final c in updated) sheet.move(c, 0, 0)];
      }
      _layoutError = null;
    } on FormatException catch (e) {
      _sheet = null;
      _layoutError = e.message;
    }
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _message = null;
      _error = false;
    });
    try {
      await action();
    } catch (e) {
      _error = true;
      _message = e is FormatException ? e.message : appErrorMessage(e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _import() async {
    final files = await openFiles(
      acceptedTypeGroups: const [
        XTypeGroup(label: '透明 PNG', extensions: ['png']),
      ],
    );
    if (files.isEmpty || !mounted) return;
    // A failed replacement must not leave the previous customer's sheet printable.
    setState(() {
      _art = [];
      _cells = [];
      _fill = false;
      _printLines = false;
      _reflow();
    });
    final images = await compute(
      readStickers,
      files.map((f) => f.path).toList(),
    );
    if (!mounted) return;
    _art = images;
    _reflow();
  }

  Future<void> _export(List<Placement> cells) async {
    final location = await getSaveLocation(
      suggestedName: '贴纸-A4.zip',
      acceptedTypeGroups: const [
        XTypeGroup(label: '打印 PDF 和刀线 SVG', extensions: ['zip']),
      ],
    );
    if (location == null || !mounted) return;
    final bytes = await compute(stickerArchive, cells);
    await File(location.path).writeAsBytes(bytes, flush: true);
    _message = '已导出打印 PDF 和刀线 SVG 到 ${location.path}';
  }

  Future<void> _print(List<Placement> cells) async {
    final session = widget.session;
    final bridge = session.printBridge;
    if (!bridge.connected) await session.startPrinting();
    if (!mounted) return;
    if (!bridge.connected) throw StateError(bridge.error ?? '请先启动打印服务');
    final paper = PickupPaper(
      210,
      297,
      grid: (columns: _sheet!.columns, rows: _sheet!.rows),
    );
    final registration = _registration;
    final snapshot = StickerSnapshot(cells, printLines: _printLines);
    final printer = await showDialog<String>(
      context: context,
      builder: (_) => PickupPrinterDialog(
        bridge: bridge,
        printer: _printer,
        paper: paper,
        a4Document: '贴纸',
        fileName: [
          '${cells.length} 枚贴纸',
          snapshot.printLines ? '打印红色刀线' : '不打印红色刀线',
          if (registration) '含定位标记',
        ].join(' · '),
      ),
    );
    if (printer == null || !mounted) return;
    _printer = printer;
    _printedJob = null;
    final bytes = await compute(snapshot.printPdf, registration);
    final temp = await Directory.systemTemp.createTemp('zhenji-stickers-');
    try {
      final file = await File(path.join(temp.path, 'stickers-A4.pdf'))
          .writeAsBytes(bytes, flush: true);
      if (!mounted) return;
      if (session.personnelToken == null ||
          session.updating ||
          session.closingWorkspace) {
        throw StateError('工作台状态已变更，请重新确认打印');
      }
      _lastJob = null;
      final result = await bridge.run('printPickupCardPdf', [
        printer,
        file.path,
        paper.width,
        paper.height,
      ]);
      if (result is! Map ||
          result['submitted'] != true ||
          result['jobId'] is! String ||
          (result['jobId'] as String).trim().isEmpty ||
          (Platform.isMacOS && result['cupsId'] is! int)) {
        throw StateError('送打结果未确认，请先检查系统队列和出纸情况');
      }
      if (result['cupsId'] case final int id) {
        if (id < 1) throw StateError('CUPS 未返回有效任务号，请核对系统队列');
        _lastJob = (printer, id);
      }
      _printLines = false;
      if (registration && identical(cells, _cells) && _registration) {
        _printedJob = (
          id: (_lastJob?.$2 ?? result['jobId']).toString(),
          printer: printer,
          paths: snapshot.paths,
        );
        WidgetsBinding.instance.addPostFrameCallback((_) {
          final button = _cutButton.currentContext;
          if (button != null && _printedJob != null) {
            Scrollable.ensureVisible(
              button,
              alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
            );
          }
        });
      } else {
        _message = '已提交至「$printer」 · 任务 ${result['jobId']}，请核对出纸。';
      }
    } finally {
      try {
        await temp.delete(recursive: true);
      } on FileSystemException {
        _message = '${_message ?? ''} 临时文件未清理：${temp.path}';
      }
    }
  }

  Widget _dimension(
    String label,
    TextEditingController controller,
    double step,
    num min,
    num max,
  ) {
    final value = double.tryParse(controller.text) ?? double.nan;
    void adjust(double delta) {
      final next = (value + delta).clamp(min, max);
      controller.text = pickupMeasurement(next.toDouble());
      setState(_reflow);
    }

    return Row(
      children: [
        Expanded(child: Text(label, style: WorkText.body)),
        IconButton(
          tooltip: '减小$label',
          onPressed: !_busy && value > min ? () => adjust(-step) : null,
          icon: const Icon(Icons.remove, size: 18),
        ),
        SizedBox(
          width: 104,
          child: TextField(
            controller: controller,
            enabled: !_busy,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            textAlign: TextAlign.center,
            selectAllOnFocus: true,
            decoration: const InputDecoration(
              isDense: true,
              suffixText: 'mm',
              border: OutlineInputBorder(),
            ),
            onChanged: (_) => setState(_reflow),
          ),
        ),
        IconButton(
          tooltip: '增大$label',
          onPressed: !_busy && value < max ? () => adjust(step) : null,
          icon: const Icon(Icons.add, size: 18),
        ),
      ],
    );
  }

  Widget _step(
    int number,
    String title, {
    required bool active,
    Widget? trailing,
  }) => Row(
    spacing: 10,
    children: [
      CircleAvatar(
        radius: 13,
        backgroundColor: active
            ? WorkstationStyle.accentSoft
            : WorkstationStyle.bg,
        child: Text(
          '$number',
          style: WorkText.action.copyWith(
            color: active ? WorkstationStyle.brandText : WorkstationStyle.muted,
          ),
        ),
      ),
      Expanded(child: Text(title, style: WorkText.card)),
      ?trailing,
    ],
  );

  Widget _output(List<Placement> cells, bool enabled) {
    final job = _printedJob;
    final ready = _registration && job != null;
    final printPage = enabled ? () => _run(() => _print(cells)) : null;
    const printer = WorkGlyph(WorkIcon.printer);
    return Card.outlined(
      margin: EdgeInsets.zero,
      color: WorkstationStyle.card,
      shape: WorkstationStyle.panelShape,
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 12,
          children: [
            _step(
              1,
              '打印贴纸',
              active: !ready,
              trailing: ready
                  ? const StatusTag(
                      label: '已提交',
                      color: WorkstationStyle.ok,
                      soft: WorkstationStyle.okSoft,
                    )
                  : null,
            ),
            Text(
              '本页 ${_cells.length} 枚 · 210 × 297 mm',
              style: WorkText.detail,
            ),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              dense: true,
              title: const Text('打印三点定位标记', style: WorkText.body),
              value: _registration,
              onChanged: _busy
                  ? null
                  : (v) => setState(() {
                      _registration = v!;
                      _reflow();
                    }),
            ),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              dense: true,
              title: const Text('显示并打印红色刀线', style: WorkText.body),
              value: _printLines,
              onChanged: _busy ? null : (v) => setState(() => _printLines = v!),
            ),
            if (ready) ...[
              OutlinedButton.icon(
                onPressed: printPage,
                icon: printer,
                label: const Text('重新打印本页'),
              ),
              WorkstationSelectableText(
                '任务 ${job.id} · ${job.printer}',
                style: WorkText.detail.copyWith(color: WorkstationStyle.muted),
              ),
            ] else
              FilledButton.icon(
                onPressed: printPage,
                icon: printer,
                label: const Text('选择打印机并打印'),
              ),
            if (_lastJob case (final printer, final id))
              TextButton(
                onPressed: _busy
                    ? null
                    : () => _run(() => _refreshJob(printer, id)),
                child: Text(ready ? '查询打印状态' : '查询上次打印状态 · $printer-$id'),
              ),
            const Divider(height: 12),
            _step(
              2,
              '切割贴纸',
              active: ready,
              trailing: TextButton(
                onPressed: _busy ? null : () => _run(_detect),
                child: const Text('检测切割机'),
              ),
            ),
            Text(
              _device ?? 'Silhouette Portrait 4 · USB',
              style: WorkText.body,
            ),
            Text(
              ready
                  ? '核对出纸后装垫，黑色方块朝左上。'
                  : _registration
                  ? '按 A4 原尺寸打印，改动排版后需重印。'
                  : '切割前请勾选三点定位标记并重新打印。',
              style: WorkText.detail,
            ),
            FilledButton.icon(
              key: _cutButton,
              onPressed: enabled && ready ? () => _run(_cut) : null,
              icon: const Icon(Icons.content_cut_rounded, size: 20),
              label: const Text('切割本页'),
            ),
            if (_busy) const LinearProgressIndicator(),
            if (_message != null)
              WorkstationSelectableText(
                _message!,
                style: WorkText.body.copyWith(
                  color: _error ? WorkstationStyle.bad : WorkstationStyle.ink,
                ),
              ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, bounds) {
      final wide = bounds.maxWidth >= 800;
      final separateOutput = bounds.maxWidth >= 1120;
      final sheet = _sheet;
      final cells = sheet == null ? <Placement>[] : _cells;
      final selected = cells.isEmpty ? null : _selected;
      final compact = sheet != null && cells.length > sheet.capacity;
      final fitsGrid = sheet != null && cells.length <= sheet.compactCapacity;
      final overlap = sheet?.hasOverlap(cells) ?? false;
      final enabled = !_busy && cells.isNotEmpty;
      final controls = Card.outlined(
        margin: EdgeInsets.zero,
        color: WorkstationStyle.card,
        shape: WorkstationStyle.panelShape,
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 12,
            children: [
              const Text('A4 贴纸', style: WorkText.section),
              const Text('每个透明 PNG 放一个图案，一次可选 1–12 张。', style: WorkText.detail),
              OutlinedButton.icon(
                onPressed: _busy ? null : () => _run(_import),
                icon: const WorkGlyph(WorkIcon.image),
                label: Text(_art.isEmpty ? '导入 PNG' : '重新选择 PNG'),
              ),
              const Divider(height: 8),
              _dimension('图案长边', _length, 5, minLengthMm, maxLengthMm),
              _dimension('白边宽度', _border, .5, minBorderMm, maxBorderMm),
              if (_layoutError != null)
                Text(
                  _layoutError!,
                  style: WorkText.detail.copyWith(color: WorkstationStyle.bad),
                )
              else if (sheet != null)
                Text(
                  compact
                      ? '自由排版 · ${cells.length} 枚'
                      : '自动排版 ${sheet.columns} 列 × ${sheet.rows} 行 · ${sheet.capacity} 枚',
                  style: WorkText.card,
                ),
              if (_cells.isNotEmpty && sheet != null) ...[
                Row(
                  children: [
                    const Expanded(child: Text('本页数量', style: WorkText.body)),
                    IconButton(
                      tooltip: '减少一枚',
                      onPressed: !_busy && _cells.length > 1
                          ? () => setState(() => _remove(_cells.length - 1))
                          : null,
                      icon: const Icon(Icons.remove, size: 18),
                    ),
                    SizedBox(
                      width: 58,
                      child: Text(
                        '${_cells.length} 枚',
                        textAlign: TextAlign.center,
                        style: WorkText.card,
                      ),
                    ),
                    IconButton(
                      tooltip: '增加一枚',
                      onPressed: enabled && !overlap
                          ? () => setState(() => _copy())
                          : null,
                      icon: const Icon(Icons.add, size: 18),
                    ),
                  ],
                ),
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  children: [
                    OutlinedButton(
                      onPressed: enabled && !overlap
                          ? () => setState(() => _copy())
                          : null,
                      child: const Text('复制'),
                    ),
                    OutlinedButton(
                      onPressed: enabled && cells.length > 1 && selected != null
                          ? () => setState(() => _remove(selected))
                          : null,
                      child: const Text('删除'),
                    ),
                    OutlinedButton(
                      onPressed: enabled && fitsGrid
                          ? () => setState(_autoArrange)
                          : null,
                      child: const Text('自动排版'),
                    ),
                  ],
                ),
                if (overlap)
                  Text(
                    fitsGrid ? '贴纸或白边有重叠，请拖开或自动排版。' : '贴纸或白边有重叠，请拖开、缩小图案或减少数量。',
                    style: WorkText.detail.copyWith(
                      color: WorkstationStyle.bad,
                    ),
                  ),
                if (_noSpace) ...[
                  const Text('没有足够的连续空位，请移动贴纸或缩小图案。', style: WorkText.detail),
                  if (cells.length < sheet.compactCapacity)
                    OutlinedButton(
                      onPressed: enabled
                          ? () => setState(() => _copy(rearrange: true))
                          : null,
                      child: const Text('紧凑排版并添加'),
                    ),
                ],
              ],
              if (sheet == null || fitsGrid)
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  title: Text(
                    sheet == null
                        ? '重复排满'
                        : '重复排满 ${compact ? sheet.compactCapacity : sheet.capacity} 枚',
                    style: WorkText.body,
                  ),
                  value: _fill,
                  onChanged: enabled
                      ? (v) => setState(() {
                          _printedJob = null;
                          _noSpace = false;
                          _fill = v!;
                          if (_fill) {
                            _beforeFill = _cells;
                            _cells = sheet!.arrange(
                              fill: true,
                              compact: compact,
                            );
                          } else {
                            _cells = _beforeFill ?? sheet!.arrange();
                            _beforeFill = null;
                          }
                          _selected = null;
                          _message = null;
                        })
                      : null,
                ),
              const Divider(height: 8),
              OutlinedButton(
                onPressed: enabled && !overlap
                    ? () => _run(() => _export(cells))
                    : null,
                child: const Text('导出 PDF 和 SVG'),
              ),
              const Text('图案 PDF 和刀线 SVG 分开保存，不含定位标记。', style: WorkText.detail),
            ],
          ),
        ),
      );
      final output = _output(cells, enabled && !overlap);
      final preview = StickerPreview(
        key: ObjectKey(_art),
        cells: cells,
        lines: _printLines,
        selected: selected,
        registration: _registration,
        onSelect: enabled
            ? (i) {
                if (_selected == i && !_noSpace) return;
                setState(() {
                  _selected = i;
                  _noSpace = false;
                });
              }
            : null,
        onMove: enabled
            ? (i, dx, dy) => setState(() {
                final moved = [..._cells]..[i] = sheet!.move(_cells[i], dx, dy);
                _edit(moved, i);
              })
            : null,
      );
      return Padding(
        padding: EdgeInsets.all(wide ? 24 : 12),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 1360),
            child: wide
                ? Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    spacing: 24,
                    children: [
                      SizedBox(
                        width: 344,
                        child: SingleChildScrollView(
                          primary: false,
                          child: separateOutput
                              ? controls
                              : Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  spacing: 16,
                                  children: [controls, output],
                                ),
                        ),
                      ),
                      Expanded(child: preview),
                      if (separateOutput)
                        SizedBox(
                          width: 336,
                          child: SingleChildScrollView(
                            primary: false,
                            child: output,
                          ),
                        ),
                    ],
                  )
                : SingleChildScrollView(
                    child: Column(
                      spacing: 16,
                      children: [
                        controls,
                        output,
                        SizedBox(
                          height: bounds.maxHeight.clamp(440.0, 740.0),
                          child: preview,
                        ),
                      ],
                    ),
                  ),
          ),
        ),
      );
    },
  );
}
