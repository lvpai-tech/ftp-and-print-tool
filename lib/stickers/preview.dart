import 'package:flutter/gestures.dart'
    show DragStartBehavior, PointerDeviceKind;
import 'package:material_ui/material_ui.dart';

import '../ui/design.dart';
import 'layout.dart';

class StickerPreview extends StatefulWidget {
  const StickerPreview({
    super.key,
    required this.cells,
    required this.lines,
    this.registration = false,
    this.selected,
    this.onSelect,
    this.onMove,
  });
  final int? selected;
  final ValueChanged<int?>? onSelect;
  final void Function(int, double, double)? onMove;
  final List<Placement> cells;
  final bool lines, registration;

  @override
  State<StickerPreview> createState() => _StickerPreviewState();
}

class _StickerPreviewState extends State<StickerPreview> {
  final _transform = TransformationController();
  static const _maxZoom = 8.0;

  @override
  void dispose() {
    _transform.dispose();
    super.dispose();
  }

  // Keep the visible centre fixed. Start on the first sticker for a partial sheet.
  void _zoom(double target, Size paper) {
    final current = _transform.value.getMaxScaleOnAxis();
    final zoom = target.clamp(1.0, _maxZoom);
    final first = widget.cells.first;
    final anchor = current == 1 && widget.cells.length == 1
        ? Offset(
            (first.x + first.art.width / 2) * paper.width / 210,
            (first.y + first.art.height / 2) * paper.height / 297,
          )
        : _transform.toScene(paper.center(Offset.zero));
    double shift(double centre, double extent) =>
        (extent / 2 - centre * zoom).clamp(extent * (1 - zoom), 0.0);
    _transform.value = Matrix4.diagonal3Values(zoom, zoom, 1)
      ..setTranslationRaw(
        shift(anchor.dx, paper.width),
        shift(anchor.dy, paper.height),
        0,
      );
  }

  @override
  Widget build(BuildContext context) {
    final cells = widget.cells;
    return LayoutBuilder(
      builder: (_, bounds) {
        const bar = 52.0;
        final paper = applyBoxFit(
          BoxFit.contain,
          const Size(210, 297),
          Size(bounds.maxWidth, bounds.maxHeight - bar),
        ).destination;
        if (paper.isEmpty) return const SizedBox.shrink();
        final scale = paper.width / 210;
        return Column(
          children: [
            SizedBox(
              height: bar,
              child: ValueListenableBuilder(
                valueListenable: _transform,
                builder: (_, matrix, _) {
                  final zoom = matrix.getMaxScaleOnAxis();
                  return Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      IconButton(
                        tooltip: '缩小预览',
                        onPressed: zoom > 1
                            ? () => _zoom(zoom / 1.5, paper)
                            : null,
                        icon: const Icon(Icons.zoom_out),
                      ),
                      SizedBox(
                        width: 56,
                        child: Text(
                          '${(zoom * 100).round()}%',
                          textAlign: TextAlign.center,
                          style: WorkText.body,
                        ),
                      ),
                      IconButton(
                        tooltip: '放大预览',
                        onPressed: cells.isNotEmpty && zoom < _maxZoom
                            ? () => _zoom(zoom * 1.5, paper)
                            : null,
                        icon: const Icon(Icons.zoom_in),
                      ),
                      TextButton(
                        onPressed: zoom > 1
                            ? () => _transform.value = Matrix4.identity()
                            : null,
                        child: const Text('整页'),
                      ),
                      if (widget.selected case final index?)
                        Flexible(
                          child: Text(
                            widget.lines
                                ? '已选第 ${index + 1} 枚 · 打印全部刀线'
                                : '已选第 ${index + 1} 枚 · 红线仅预览',
                            style: WorkText.detail.copyWith(
                              color: WorkstationStyle.bad,
                            ),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                        )
                      else if (bounds.maxWidth > 420)
                        const Text('拖动贴纸 · 滚轮缩放', style: WorkText.detail),
                    ],
                  );
                },
              ),
            ),
            SizedBox.fromSize(
              size: paper,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: Colors.white,
                  border: Border.all(color: WorkstationStyle.line),
                ),
                child: cells.isEmpty
                    ? const Center(child: Text('暂无预览', style: WorkText.body))
                    : InteractiveViewer(
                        transformationController: _transform,
                        minScale: 1,
                        maxScale: _maxZoom,
                        child: Stack(
                          children: [
                            if (widget.registration)
                              for (final (x, y, w, h) in registrationRects)
                                Positioned(
                                  left: x * scale,
                                  top: y * scale,
                                  width: w * scale,
                                  height: h * scale,
                                  child: const ColoredBox(color: Colors.black),
                                ),
                            Positioned.fill(
                              child: GestureDetector(
                                behavior: HitTestBehavior.opaque,
                                onTap: () => widget.onSelect?.call(null),
                              ),
                            ),
                            for (final (i, c) in cells.indexed)
                              Positioned(
                                left: c.x * scale,
                                top: c.y * scale,
                                width: c.art.width * scale,
                                height: c.art.height * scale,
                                child: MouseRegion(
                                  cursor: widget.onMove == null
                                      ? MouseCursor.defer
                                      : SystemMouseCursors.move,
                                  child: GestureDetector(
                                    key: ValueKey('sticker-$i'),
                                    // Two-finger gestures belong to the viewer even over artwork.
                                    supportedDevices: const {
                                      PointerDeviceKind.mouse,
                                      PointerDeviceKind.touch,
                                      PointerDeviceKind.stylus,
                                      PointerDeviceKind.invertedStylus,
                                    },
                                    behavior: HitTestBehavior.opaque,
                                    dragStartBehavior: DragStartBehavior.down,
                                    onTap: () => widget.onSelect?.call(i),
                                    onPanStart: widget.onMove == null
                                        ? null
                                        : (_) => widget.onSelect?.call(i),
                                    onPanUpdate: widget.onMove == null
                                        ? null
                                        : (d) => widget.onMove?.call(
                                            i,
                                            d.delta.dx / scale,
                                            d.delta.dy / scale,
                                          ),
                                    child: Image.memory(
                                      c.art.png,
                                      fit: BoxFit.fill,
                                    ),
                                  ),
                                ),
                              ),
                            if (widget.lines || widget.selected != null)
                              Positioned.fill(
                                child: IgnorePointer(
                                  child: CustomPaint(
                                    painter: _CutLines(
                                      cells,
                                      widget.lines,
                                      widget.selected,
                                      _transform,
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
              ),
            ),
          ],
        );
      },
    );
  }
}

class _CutLines extends CustomPainter {
  _CutLines(this.cells, this.showAll, this.selected, this.transform)
    : super(repaint: transform);
  final List<Placement> cells;
  final bool showAll;
  final int? selected;
  final TransformationController transform;

  @override
  void paint(Canvas canvas, Size size) {
    final scale = size.width / 210;
    final zoom = transform.value.getMaxScaleOnAxis();
    final pen = Paint()
      ..style = PaintingStyle.stroke
      ..strokeJoin = StrokeJoin.round;
    for (final (i, c) in cells.indexed) {
      final highlighted = i == selected;
      if (!showAll && !highlighted) continue;
      pen
        ..color = highlighted ? const Color(0xffe12235) : WorkstationStyle.bad
        ..strokeWidth = (highlighted ? 2.5 : 1) / zoom;
      final line = Path()
        ..addPolygon([
          for (final p in c.art.outline)
            Offset((c.x + p.x) * scale, (c.y + p.y) * scale),
        ], true);
      canvas.drawPath(line, pen);
    }
  }

  @override
  bool shouldRepaint(_CutLines old) =>
      old.cells != cells || old.showAll != showAll || old.selected != selected;
}
