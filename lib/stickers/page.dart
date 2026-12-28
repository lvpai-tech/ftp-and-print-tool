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
import 'layout.dart';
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
  StickerSheet? _sheet = StickerSheet([]);
  List<Placement> _cells = [];
  int _selected = 0;
  List<Placement>? _beforeFill;
  String? _layoutError;

  void _edit(List<Placement> cells, int selected) {
    _cells = cells;
    _selected = selected;
    _fill = false;
    _beforeFill = null;
    _message = null;
  }

  void _copy(int index) {
    final sheet = _sheet!;
    final art = _cells[index].art;
    for (int i = 0; i < sheet.capacity; i++) {
      final next = sheet.slot(i, art);
      if (!_cells.any((c) => sheet.overlaps(c, next))) {
        _edit([..._cells, next], _cells.length);
        return;
      }
    }
    _error = true;
    _message = '没有空闲格位，请移动贴纸或先点「自动排版」。';
  }

  void _remove(int index) {
    final rest = [..._cells]..removeAt(index);
    _edit(rest, _selected.clamp(0, rest.length - 1));
    // A deleted design must not reappear on fill or count against capacity.
    final remaining = rest.map((c) => c.art.png).toSet();
    if (remaining.length != _art.length) {
      _art = _art.where((a) => remaining.contains(a.png)).toList();
      _sheet = StickerSheet(
        _art,
        length: double.parse(_length.text),
        border: double.parse(_border.text),
      );
    }
  }

  void _autoArrange() {
    _edit([
      for (final (i, c) in _cells.indexed) _sheet!.slot(i, c.art),
    ], _selected);
  }

  bool _fill = false, _lines = true, _busy = false;
  String? _message, _printer;
  bool _error = false;

  @override
  void dispose() {
    _length.dispose();
    _border.dispose();
    super.dispose();
  }

  void _reflow() {
    _beforeFill = null;
    _message = null;
    try {
      _sheet = StickerSheet(
        _art,
        length: double.tryParse(_length.text) ?? double.nan,
        border: double.tryParse(_border.text) ?? double.nan,
      );
      final sheet = _sheet!;
      if (_fill || _cells.isEmpty) {
        _cells = sheet.arrange(fill: _fill);
        _selected = 0;
      } else {
        final resized = {for (final c in sheet.arrange()) c.art.png: c.art};
        _cells = [
          for (final (i, c) in _cells.indexed)
            sheet.slot(i, resized[c.art.png]!),
        ];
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
    final lines = _lines;
    final printer = await showDialog<String>(
      context: context,
      builder: (_) => PickupPrinterDialog(
        bridge: bridge,
        printer: _printer,
        paper: paper,
        a4Document: '贴纸',
        fileName: '${cells.length} 枚贴纸 · ${lines ? '打印红色刀线' : '不打印刀线'}',
      ),
    );
    if (printer == null || !mounted) return;
    _printer = printer;
    final bytes = await compute(
      ((List<Placement>, bool) job) => stickerPdf(job.$1, lines: job.$2),
      (cells, lines),
    );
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
      final result = await bridge.run('printPickupCardPdf', [
        printer,
        file.path,
        paper.width,
        paper.height,
      ]);
      if (result is! Map ||
          result['submitted'] != true ||
          result['jobId'] == null) {
        throw StateError('送打结果未确认，请先检查系统队列和出纸情况');
      }
      _message = '已提交至「$printer」 · 任务 ${result['jobId']}，请核对出纸。';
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

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, bounds) {
      final wide = bounds.maxWidth >= 800;
      final sheet = _sheet;
      final excess = sheet != null && _cells.length > sheet.capacity;
      final cells = sheet == null || excess ? <Placement>[] : _cells;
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
                  '${sheet.columns} 列 × ${sheet.rows} 行 · 每页最多 ${sheet.capacity} 枚',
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
                      onPressed: !_busy && _cells.length < sheet.capacity
                          ? () => setState(() => _copy(_selected))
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
                      onPressed: enabled && cells.length < sheet.capacity
                          ? () => setState(() => _copy(_selected))
                          : null,
                      child: const Text('复制'),
                    ),
                    OutlinedButton(
                      onPressed: enabled && cells.length > 1
                          ? () => setState(() => _remove(_selected))
                          : null,
                      child: const Text('删除'),
                    ),
                    OutlinedButton(
                      onPressed: enabled ? () => setState(_autoArrange) : null,
                      child: const Text('自动排版'),
                    ),
                  ],
                ),
                if (excess || overlap)
                  Text(
                    excess ? '数量超出本页容量，请减少数量或缩小图案。' : '贴纸或白边有重叠，请拖开或自动排版。',
                    style: WorkText.detail.copyWith(
                      color: WorkstationStyle.bad,
                    ),
                  ),
              ],
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                title: Text(
                  sheet == null ? '重复排满' : '重复排满 ${sheet.capacity} 枚',
                  style: WorkText.body,
                ),
                value: _fill,
                onChanged: enabled
                    ? (v) => setState(() {
                        _fill = v!;
                        if (_fill) {
                          _beforeFill = _cells;
                          _cells = sheet!.arrange(fill: true);
                        } else {
                          _cells = _beforeFill ?? sheet!.arrange();
                          _beforeFill = null;
                        }
                        _selected = 0;
                        _message = null;
                      })
                    : null,
              ),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                title: const Text('显示并打印红色刀线', style: WorkText.body),
                value: _lines,
                onChanged: enabled ? (v) => setState(() => _lines = v!) : null,
              ),
              const Divider(height: 8),
              Text(
                '本页 ${_cells.length} 枚 · 210 × 297 mm',
                style: WorkText.card,
              ),
              const Text(
                '导出时图案 PDF 和刀线 SVG 分开保存。打印和导出均不含定位标记。',
                style: WorkText.detail,
              ),
              FilledButton.icon(
                onPressed: enabled && !overlap
                    ? () => _run(() => _print(cells))
                    : null,
                icon: const WorkGlyph(WorkIcon.printer),
                label: const Text('选择打印机并打印'),
              ),
              OutlinedButton(
                onPressed: enabled && !overlap
                    ? () => _run(() => _export(cells))
                    : null,
                child: const Text('导出 PDF 和 SVG'),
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
      final preview = StickerPreview(
        key: ObjectKey(_art),
        cells: cells,
        lines: _lines,
        selected: _selected,
        onSelect: enabled ? (i) => setState(() => _selected = i) : null,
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
            constraints: const BoxConstraints(maxWidth: 1120),
            child: wide
                ? Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    spacing: 24,
                    children: [
                      SizedBox(
                        width: 352,
                        child: SingleChildScrollView(child: controls),
                      ),
                      Expanded(child: preview),
                    ],
                  )
                : SingleChildScrollView(
                    child: Column(
                      spacing: 16,
                      children: [
                        controls,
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
