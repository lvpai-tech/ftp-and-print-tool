import 'dart:async';

import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';

import '../../ui/app_dialogs.dart';
import '../../ui/design.dart';
import '../print_bridge.dart';
import 'design.dart';
import 'job_thumbnails.dart';

class PreviewDialog extends StatefulWidget {
  const PreviewDialog({
    super.key,
    required this.bridge,
    required this.jobId,
    required this.cardTail,
    required this.perform,
    this.contentSummary = '',
  });
  final PrintBridge bridge;
  final String jobId;
  final String cardTail;
  final String contentSummary;
  final Perform perform;
  @override
  State<PreviewDialog> createState() => _PreviewDialogState();
}

class _PreviewDialogState extends State<PreviewDialog> {
  List<Json> items = [];
  int index = 0;
  final _images = <String, _PreviewImages>{};
  final _photoTransform = TransformationController();
  Timer? _prepareTrialTimer;
  String? error;
  bool loading = true;
  bool trialPrintBusy = false;
  bool zipBusy = false;
  bool _expanded = false;

  String get _titleTail {
    final tail = widget.cardTail.trim();
    return tail.isEmpty ? '无取片卡' : tail;
  }

  @override
  void initState() {
    super.initState();
    load();
  }

  @override
  void dispose() {
    _prepareTrialTimer?.cancel();
    unawaited(_prepareTrialImage());
    _photoTransform.dispose();
    super.dispose();
  }

  void _toggleExpanded() {
    _photoTransform.value = Matrix4.identity();
    setState(() => _expanded = !_expanded);
  }

  Future<void> load() async {
    setState(() {
      loading = true;
      error = null;
    });
    try {
      final job = await widget.bridge.call('previewJob', [widget.jobId]);
      if (!mounted) return;
      setState(() {
        items = (job['items'] as List)
            .map((e) => Map<String, dynamic>.from(e))
            .toList();
        loading = false;
      });
      showImage();
    } catch (e) {
      if (mounted) {
        setState(() {
          error = appErrorMessage(e);
          loading = false;
        });
      }
    }
  }

  void showImage() {
    if (items.isEmpty) return;
    _photoTransform.value = Matrix4.identity();
    setState(() => _loadImage());
    _prepareTrialTimer?.cancel();
    unawaited(_prepareTrialImage());
    final fileUrl = items[index]['fileUrl'] as String;
    _prepareTrialTimer = Timer(
      const Duration(milliseconds: 750),
      () => unawaited(_prepareTrialImage(fileUrl)),
    );
  }

  Future<void> _prepareTrialImage([String? fileUrl]) async {
    if (!widget.bridge.canSend) return;
    try {
      await widget.bridge.call('prepareTrialPrintItem', [?fileUrl]);
    } catch (_) {
      // Background preparation is optional. Trial print reports its own errors.
    }
  }

  void _loadImage({bool retry = false}) {
    final item = items[index];
    final fileUrl = item['fileUrl'] as String;
    final existing = _images.remove(fileUrl);
    final cached = retry
        ? null
        : JobThumbnails.cachedPhoto(
            widget.bridge,
            widget.jobId,
            widget.contentSummary,
            fileUrl,
          );
    final query = fileUrl.contains('?') ? '&' : '?';
    final thumbnail = !retry && existing?.thumbnail.reusable == true
        ? existing!.thumbnail
        : _ImageRequest(
            cached == null
                ? _previewLink('$fileUrl${query}thumbnail=true')
                : Future.value(cached),
          );
    final detail = !retry && existing?.detail.reusable == true
        ? existing!.detail
        : _ImageRequest(
            _previewLink(
              item['kind'] == 'COVER'
                  ? fileUrl
                  : '$fileUrl${query}preview=true',
            ),
          );
    _images[fileUrl] = (thumbnail: thumbnail, detail: detail);
    if (_images.length > 6) _images.remove(_images.keys.first);
  }

  Future<_PreviewLink> _previewLink(String path) async {
    final result = await widget.bridge.call('previewJobImage', [path]) as Json;
    return (
      url: result['url'] as String,
      expiresAt: DateTime.parse(result['expiresAt'] as String),
    );
  }

  @override
  Widget build(BuildContext context) => PopScope<void>(
    canPop: !_expanded,
    onPopInvokedWithResult: (didPop, _) {
      if (!didPop && _expanded) _toggleExpanded();
    },
    child: ListenableBuilder(
      listenable: widget.bridge,
      builder: (context, _) => _buildPreview(),
    ),
  );

  Widget _buildPreview() {
    final sheetLabel = items.isEmpty
        ? '只读预览，不占用工单'
        : '${items[index]['label']} × ${items[index]['copies']}';
    return Dialog(
      backgroundColor: WorkstationStyle.card,
      elevation: 0,
      insetPadding: _expanded
          ? EdgeInsets.zero
          : const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      shape: _expanded
          ? const RoundedRectangleBorder()
          : RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(WorkstationStyle.radius),
              side: const BorderSide(color: WorkstationStyle.line),
            ),
      child: ConstrainedBox(
        constraints: _expanded
            ? const BoxConstraints()
            : const BoxConstraints(maxWidth: 1040, maxHeight: 760),
        child: SizedBox(
          width: _expanded ? double.infinity : 1000,
          height: _expanded ? double.infinity : 700,
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(28, 22, 16, 0),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text.rich(
                            TextSpan(
                              children: [
                                const TextSpan(
                                  text: '取片码 ',
                                  style: TextStyle(
                                    fontSize: 15,
                                    fontWeight: FontWeight.w500,
                                    color: WorkstationStyle.muted,
                                  ),
                                ),
                                TextSpan(
                                  text: _titleTail,
                                  style: const TextStyle(
                                    fontSize: 22,
                                    fontWeight: FontWeight.w700,
                                    color: WorkstationStyle.ink,
                                    fontFeatures: [
                                      FontFeature.tabularFigures(),
                                    ],
                                  ),
                                ),
                                const TextSpan(
                                  text: '  ·  打印预览',
                                  style: TextStyle(
                                    fontSize: 15,
                                    fontWeight: FontWeight.w500,
                                    color: WorkstationStyle.muted,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(height: 6),
                          Text(
                            sheetLabel,
                            style: const TextStyle(
                              fontSize: 13,
                              color: WorkstationStyle.muted,
                              fontFeatures: [FontFeature.tabularFigures()],
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (items.isNotEmpty)
                      TextButton.icon(
                        onPressed: _toggleExpanded,
                        style: TextButton.styleFrom(
                          minimumSize: const Size(0, 40),
                        ),
                        icon: Icon(
                          _expanded
                              ? Icons.fullscreen_exit_rounded
                              : Icons.fullscreen_rounded,
                          size: 20,
                        ),
                        label: Text(_expanded ? '退出放大' : '放大查看'),
                      ),
                    IconButton(
                      tooltip: '关闭预览',
                      onPressed: () => Navigator.pop(context),
                      style: IconButton.styleFrom(
                        foregroundColor: WorkstationStyle.muted,
                        minimumSize: const Size(40, 40),
                        shape: WorkstationStyle.controlShape,
                      ),
                      icon: const WorkGlyph(WorkIcon.close),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(28, 18, 28, 12),
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: WorkstationStyle.subtle,
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: WorkstationStyle.line),
                    ),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(9),
                      child: _previewBody(),
                    ),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
                child: SizedBox(
                  width: double.infinity,
                  child: Wrap(
                    alignment: WrapAlignment.spaceBetween,
                    spacing: 8,
                    runSpacing: 8,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      OutlinedButton(
                        onPressed:
                            !widget.bridge.canSend ||
                                widget.bridge.busy ||
                                items.isEmpty ||
                                trialPrintBusy ||
                                zipBusy
                            ? null
                            : _trialPrint,
                        style: OutlinedButton.styleFrom(
                          foregroundColor: WorkstationStyle.ink,
                          side: const BorderSide(color: WorkstationStyle.line),
                          minimumSize: const Size(0, 40),
                          padding: const EdgeInsets.symmetric(horizontal: 16),
                          shape: WorkstationStyle.controlShape,
                          textStyle: const TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        child: Text(trialPrintBusy ? '正在试打印…' : '试打印当前张（实际出纸）'),
                      ),
                      _Pager(
                        index: items.isEmpty ? 0 : index + 1,
                        total: items.length,
                        onPrevious: index == 0
                            ? null
                            : () {
                                index--;
                                showImage();
                              },
                        onNext: index >= items.length - 1
                            ? null
                            : () {
                                index++;
                                showImage();
                              },
                      ),
                      FilledButton(
                        onPressed:
                            !widget.bridge.canSend ||
                                widget.bridge.busy ||
                                items.isEmpty ||
                                trialPrintBusy ||
                                zipBusy
                            ? null
                            : _downloadZip,
                        style: FilledButton.styleFrom(
                          backgroundColor: WorkstationStyle.accent,
                          foregroundColor: Colors.white,
                          minimumSize: const Size(0, 40),
                          padding: const EdgeInsets.symmetric(horizontal: 18),
                          shape: WorkstationStyle.controlShape,
                          textStyle: const TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        child: ListenableBuilder(
                          listenable: widget.bridge,
                          builder: (context, _) => Text(_zipButtonLabel),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _previewBody() {
    if (loading) {
      return const Center(
        child: SizedBox(
          width: 28,
          height: 28,
          child: CircularProgressIndicator(strokeWidth: 2.5),
        ),
      );
    }
    if (error != null) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(error!, style: const TextStyle(color: WorkstationStyle.bad)),
            const SizedBox(height: 10),
            TextButton(onPressed: load, child: const Text('重试')),
          ],
        ),
      );
    }
    if (items.isEmpty) {
      return const Center(
        child: Text('暂无照片', style: TextStyle(color: WorkstationStyle.muted)),
      );
    }
    final fileUrl = items[index]['fileUrl'] as String;
    final images = _images[fileUrl]!;
    const loadingImage = Text(
      '图片加载中',
      style: TextStyle(color: WorkstationStyle.muted, fontSize: 13),
    );
    final thumbnail = FutureBuilder<_PreviewLink?>(
      future: images.thumbnail.result,
      builder: (context, snapshot) {
        final link = snapshot.data;
        if (link == null) return loadingImage;
        return Image.network(
          link.url,
          fit: BoxFit.contain,
          errorBuilder: (_, _, _) => loadingImage,
          frameBuilder: (_, child, frame, _) =>
              frame == null ? loadingImage : child,
        );
      },
    );
    Widget retry(String message) => Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Flexible(child: thumbnail),
        Text(message, style: const TextStyle(color: WorkstationStyle.bad)),
        TextButton(
          onPressed: () => setState(() => _loadImage(retry: true)),
          child: const Text('重试图片'),
        ),
      ],
    );
    return InteractiveViewer(
      key: ValueKey(fileUrl),
      transformationController: _photoTransform,
      minScale: .5,
      maxScale: 5,
      child: Center(
        child: Padding(
          padding: const EdgeInsets.all(18),
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: WorkstationStyle.card,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: const Color(0x14000000)),
              boxShadow: WorkstationStyle.softShadow,
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(9),
              child: GestureDetector(
                onDoubleTap: _toggleExpanded,
                child: FutureBuilder<_PreviewLink?>(
                  key: ObjectKey(images.detail),
                  future: images.detail.result,
                  builder: (context, snapshot) {
                    if (snapshot.data case final link?) {
                      return Image.network(
                        link.url,
                        fit: BoxFit.contain,
                        frameBuilder: (_, child, frame, _) =>
                            frame == null ? thumbnail : child,
                        errorBuilder: (_, _, _) => retry('清晰图加载失败'),
                      );
                    }
                    final failure = images.detail.error;
                    return failure == null
                        ? thumbnail
                        : retry(appErrorMessage(failure));
                  },
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _trialPrint() async {
    _prepareTrialTimer?.cancel();
    final item = items[index];
    setState(() => trialPrintBusy = true);
    try {
      await widget.perform('trialPrintItem', [item]);
    } finally {
      if (mounted) setState(() => trialPrintBusy = false);
    }
  }

  String get _zipButtonLabel {
    if (!zipBusy) return '下载本单 ZIP';
    final progress = widget.bridge.zipProgress;
    if (progress == null) return '正在导出 ZIP…';
    if (progress.saving) return '正在保存 ZIP…';
    return '已下载 ${progress.completed} / ${progress.total} 张';
  }

  Future<void> _downloadZip() async {
    if (zipBusy || trialPrintBusy) return;
    setState(() => zipBusy = true);
    String message;
    var title = '提示';
    try {
      final location = await getSaveLocation(
        suggestedName: 'print-${widget.jobId}.zip',
        acceptedTypeGroups: [
          const XTypeGroup(label: 'ZIP', extensions: ['zip']),
        ],
      );
      if (!mounted || location == null) return;
      await widget.bridge.run('downloadJobZip', [widget.jobId, location.path]);
      message = 'ZIP 已保存：${location.path}';
    } catch (error) {
      title = 'ZIP 导出未完成';
      message = appErrorMessage(error);
    } finally {
      if (mounted) setState(() => zipBusy = false);
    }
    if (mounted) await showAppMessage(context, title: title, message: message);
  }
}

typedef _PreviewLink = ({String url, DateTime expiresAt});
typedef _PreviewImages = ({_ImageRequest thumbnail, _ImageRequest detail});

class _ImageRequest {
  _ImageRequest(Future<_PreviewLink> request) {
    result = request.then<_PreviewLink?>(
      (link) {
        expiresAt = link.expiresAt;
        return link;
      },
      onError: (Object failure) {
        error = failure;
        return null;
      },
    );
  }

  late final Future<_PreviewLink?> result;
  DateTime? expiresAt;
  Object? error;
  bool get reusable =>
      error == null &&
      (expiresAt?.isAfter(DateTime.now().add(const Duration(seconds: 10))) ??
          true);
}

class _Pager extends StatelessWidget {
  const _Pager({
    required this.index,
    required this.total,
    required this.onPrevious,
    required this.onNext,
  });

  final int index;
  final int total;
  final VoidCallback? onPrevious;
  final VoidCallback? onNext;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: WorkstationStyle.bg,
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: WorkstationStyle.line),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            tooltip: '上一张',
            onPressed: onPrevious,
            style: IconButton.styleFrom(
              foregroundColor: WorkstationStyle.ink,
              disabledForegroundColor: WorkstationStyle.muted.withValues(
                alpha: .35,
              ),
              minimumSize: const Size(36, 36),
              padding: EdgeInsets.zero,
            ),
            icon: const RotatedBox(
              quarterTurns: 2,
              child: WorkGlyph(WorkIcon.chevR),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: Text(
              '$index / $total',
              style: const TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: WorkstationStyle.ink,
                fontFeatures: [FontFeature.tabularFigures()],
              ),
            ),
          ),
          IconButton(
            tooltip: '下一张',
            onPressed: onNext,
            style: IconButton.styleFrom(
              foregroundColor: WorkstationStyle.ink,
              disabledForegroundColor: WorkstationStyle.muted.withValues(
                alpha: .35,
              ),
              minimumSize: const Size(36, 36),
              padding: EdgeInsets.zero,
            ),
            icon: const WorkGlyph(WorkIcon.chevR),
          ),
        ],
      ),
    );
  }
}
