import 'package:material_ui/material_ui.dart';

import '../../ui/app_dialogs.dart';
import '../../ui/design.dart';
import '../../ui/workstation_form_dialog.dart';
import '../native/print_store.dart';
import '../print_bridge.dart';
import 'design.dart';
import 'job_thumbnails.dart';

class PrintSelectionDialog extends StatefulWidget {
  const PrintSelectionDialog({
    super.key,
    required this.bridge,
    required this.jobId,
    required this.cardTail,
    required this.reprint,
    required this.perform,
  });

  final PrintBridge bridge;
  final String jobId;
  final String cardTail;
  final bool reprint;
  final Perform perform;

  @override
  State<PrintSelectionDialog> createState() => _PrintSelectionDialogState();
}

class _PrintSelectionDialogState extends State<PrintSelectionDialog> {
  late final _reprintRequestId = widget.reprint ? printUuid() : null;
  final _selected = <int>{};
  List<({String label, String url, bool cover})> _sheets = [];
  String? _revision;
  String? _error;
  bool _loading = true;
  bool _sending = false;
  int _previewVersion = 0;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final data = await widget.bridge.call('previewJob', [
        widget.jobId,
        if (widget.reprint) true,
      ]);
      if (!mounted) return;
      final revision = data['selectionRevision'];
      final items = data['items'];
      if (data['id'] != widget.jobId || items is! List || items.isEmpty) {
        throw StateError('服务未返回当前工单的打印清单');
      }
      if (revision is! String ||
          !RegExp(r'^[0-9a-f]{64}$').hasMatch(revision)) {
        throw StateError('当前工单无法选片，请刷新列表并核对打印服务版本');
      }
      final sheets = <({String label, String url, bool cover})>[];
      for (final item in items) {
        final url = item['fileUrl'];
        final label = item['label'];
        final copies = item['copies'];
        final kind = item['kind'];
        if (url is! String ||
            !url.startsWith(
              '/print-agents/jobs/${widget.jobId}/preview-files/',
            ) ||
            label is! String ||
            label.isEmpty ||
            !const {'COVER', 'SIZE_6', 'ORIGINAL', 'CREATIVE'}.contains(kind) ||
            copies is! int ||
            copies <= 0 ||
            copies > 32767) {
          throw StateError('工单包含不完整的打印条目');
        }
        if (widget.reprint &&
            Uri.parse(url).queryParameters['reprintRevision'] != revision) {
          throw StateError('重打预览未匹配当前清单，请核对打印服务版本');
        }
        for (var i = 0; i < copies; i++) {
          sheets.add((
            label: copies == 1 ? label : '$label · 第 ${i + 1} 份',
            url: url,
            cover: kind == 'COVER',
          ));
        }
      }
      if (data['totalSheets'] != sheets.length) {
        throw StateError('工单张数与打印清单不符');
      }
      setState(() {
        _revision = revision;
        _sheets = sheets;
        _previewVersion++;
        _selected
          ..clear()
          ..addAll(Iterable<int>.generate(sheets.length));
        _loading = false;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _error = appErrorMessage(error);
        _loading = false;
      });
    }
  }

  Future<void> _submit() async {
    setState(() => _sending = true);
    final done = await widget.perform('startSelectedPrintJob', [
      [widget.jobId],
      {
        'selection': {
          'revision': _revision,
          'indexes': _selected.toList()..sort(),
          if (_reprintRequestId != null) 'reprintRequestId': _reprintRequestId,
        },
      },
    ]);
    if (!mounted) return;
    setState(() => _sending = false);
    if (done) Navigator.of(context).pop();
  }

  String _imageUrl(
    ({String label, String url, bool cover}) sheet,
    String flag,
  ) {
    if (sheet.cover) return sheet.url;
    final uri = Uri.parse(sheet.url);
    return uri
        .replace(queryParameters: {...uri.queryParameters, flag: 'true'})
        .toString();
  }

  void _openImage(({String label, String url, bool cover}) sheet) {
    showDialog<void>(
      context: context,
      builder: (_) => WorkstationFormDialog(
        title: sheet.label,
        width: 640,
        actions: const [],
        scrollContent: false,
        content: SizedBox(
          height: 540,
          child: _PrintSelectionImage(
            bridge: widget.bridge,
            url: _imageUrl(sheet, 'preview'),
            thumbnail: false,
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final tail = widget.cardTail;
    final title = widget.reprint ? '重新打印' : '打印本单';
    final size = _selected.length;
    final skipped = _sheets.length - size;
    return PopScope(
      canPop: !_sending,
      child: WorkstationFormDialog(
        title: title,
        titleLeading: const WorkGlyph(
          WorkIcon.printer,
          color: WorkstationStyle.accent,
        ),
        width: 1040,
        canClose: !_sending,
        scrollContent: false,
        content: SizedBox(
          height: 540,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                '${tail.isEmpty ? '' : '取片卡 $tail · '}工单 #${widget.jobId}',
                style: const TextStyle(color: WorkstationStyle.muted),
              ),
              const Divider(height: 17, color: WorkstationStyle.line),
              if (_loading)
                const LinearProgressIndicator()
              else if (_error case final error?)
                Expanded(
                  child: Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          error,
                          textAlign: TextAlign.center,
                          style: const TextStyle(color: WorkstationStyle.bad),
                        ),
                        TextButton(onPressed: _load, child: const Text('重新加载')),
                      ],
                    ),
                  ),
                )
              else ...[
                Align(
                  alignment: Alignment.centerLeft,
                  child: Row(
                    children: [
                      Checkbox(
                        tristate: true,
                        value: size == 0 ? false : (skipped == 0 ? true : null),
                        semanticLabel: '全选',
                        onChanged: _sending
                            ? null
                            : (_) => setState(() {
                                _selected.clear();
                                if (skipped > 0) {
                                  _selected.addAll(
                                    Iterable<int>.generate(_sheets.length),
                                  );
                                }
                              }),
                      ),
                      const Text('全选'),
                      const Spacer(),
                      Text('共 ${_sheets.length} 张'),
                    ],
                  ),
                ),
                Expanded(
                  child: GridView.builder(
                    primary: false,
                    key: ValueKey(_previewVersion),
                    padding: const EdgeInsets.all(2),
                    gridDelegate:
                        const SliverGridDelegateWithMaxCrossAxisExtent(
                          maxCrossAxisExtent: 207,
                          mainAxisExtent: 174,
                          crossAxisSpacing: 10,
                          mainAxisSpacing: 10,
                        ),
                    itemCount: _sheets.length,
                    itemBuilder: (context, index) {
                      final sheet = _sheets[index];
                      final checked = _selected.contains(index);
                      void toggle() => setState(() {
                        if (checked) {
                          _selected.remove(index);
                        } else {
                          _selected.add(index);
                        }
                      });
                      return Material(
                        key: ValueKey(index),
                        color: checked
                            ? WorkstationStyle.accentSoft
                            : WorkstationStyle.card,
                        clipBehavior: Clip.antiAlias,
                        shape: RoundedRectangleBorder(
                          side: BorderSide(
                            color: checked
                                ? WorkstationStyle.accent
                                : WorkstationStyle.line,
                          ),
                          borderRadius: BorderRadius.circular(9),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Expanded(
                              child: Stack(
                                fit: StackFit.expand,
                                children: [
                                  _PrintSelectionImage(
                                    bridge: widget.bridge,
                                    url: _imageUrl(sheet, 'thumbnail'),
                                    thumbnail: true,
                                  ),
                                  Material(
                                    color: Colors.transparent,
                                    child: InkWell(
                                      onTap: _sending
                                          ? null
                                          : () => _openImage(sheet),
                                      child: Align(
                                        alignment: Alignment.topRight,
                                        child: Padding(
                                          padding: const EdgeInsets.all(8),
                                          child: Tooltip(
                                            message: '查看大图',
                                            child: DecoratedBox(
                                              decoration: BoxDecoration(
                                                color: Colors.white,
                                                borderRadius:
                                                    BorderRadius.circular(5),
                                              ),
                                              child: const Padding(
                                                padding: EdgeInsets.all(4),
                                                child: Icon(
                                                  Icons.open_in_full,
                                                  size: 15,
                                                ),
                                              ),
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                  Positioned(
                                    left: 4,
                                    top: 4,
                                    child: DecoratedBox(
                                      decoration: BoxDecoration(
                                        color: Colors.white,
                                        borderRadius: BorderRadius.circular(6),
                                      ),
                                      child: Checkbox(
                                        semanticLabel: sheet.label,
                                        visualDensity: VisualDensity.compact,
                                        value: checked,
                                        onChanged: _sending
                                            ? null
                                            : (_) => toggle(),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            InkWell(
                              onTap: _sending ? null : toggle,
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 9,
                                  vertical: 8,
                                ),
                                child: Text(
                                  sheet.label,
                                  style: TextStyle(
                                    fontWeight: checked
                                        ? FontWeight.w700
                                        : FontWeight.w500,
                                    color: checked
                                        ? WorkstationStyle.brandText
                                        : WorkstationStyle.ink,
                                  ),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
                ),
              ],
            ],
          ),
        ),
        actions: [
          if (!_loading && _error == null)
            Text(
              '已选 $size / ${_sheets.length} 张'
              '${size == 0 ? ' · 请选择照片' : (skipped > 0 ? ' · 本单跳过 $skipped 张' : '')}',
              style: TextStyle(
                color: size == 0
                    ? WorkstationStyle.warn
                    : WorkstationStyle.brandText,
                fontWeight: FontWeight.w600,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          OutlinedButton(
            onPressed: _sending ? null : () => Navigator.of(context).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: _loading || _error != null || size == 0 || _sending
                ? null
                : _submit,
            style: FilledButton.styleFrom(minimumSize: const Size(120, 40)),
            child: Text(_sending ? '提交中…' : '打印 $size 张'),
          ),
        ],
      ),
    );
  }
}

class _PrintSelectionImage extends StatefulWidget {
  const _PrintSelectionImage({
    required this.bridge,
    required this.url,
    required this.thumbnail,
  });

  final PrintBridge bridge;
  final String url;
  final bool thumbnail;

  @override
  State<_PrintSelectionImage> createState() => _PrintSelectionImageState();
}

class _PrintSelectionImageState extends State<_PrintSelectionImage> {
  late final _data = widget.thumbnail
      ? PrintThumbnailQueue.run(_download)
      : _download();

  Future<String?> _download() async {
    if (!mounted) return null;
    final response = await widget.bridge.call('previewJobImage', [widget.url]);
    return response['url'] as String;
  }

  @override
  Widget build(BuildContext context) => ColoredBox(
    color: WorkstationStyle.bg,
    child: FutureBuilder<String?>(
      future: _data,
      builder: (context, snapshot) {
        const errorLabel = Center(child: Text('预览加载失败'));
        if (snapshot.hasError) return errorLabel;
        final url = snapshot.data;
        if (url == null) {
          return const Center(
            child: SizedBox.square(
              dimension: 16,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
          );
        }
        return Image.network(
          url,
          fit: BoxFit.contain,
          cacheWidth: widget.thumbnail ? 320 : null,
          errorBuilder: (_, _, _) => errorLabel,
        );
      },
    ),
  );
}
