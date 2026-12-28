import 'package:flutter/gestures.dart' show DragStartBehavior;
import 'package:material_ui/material_ui.dart';

import '../ui/design.dart';
import 'layout.dart';

class StickerPreview extends StatefulWidget {
  const StickerPreview({
    super.key,
    required this.cells,
    required this.lines,
    this.selected,
    this.onSelect,
    this.onMove,
  });
  final int? selected;
  final ValueChanged<int>? onSelect;
  final void Function(int, double, double)? onMove;
  final List<Placement> cells;
  final bool lines;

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
                      if (bounds.maxWidth > 420)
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
                                    child: Container(
                                      foregroundDecoration: widget.selected == i
                                          ? BoxDecoration(
                                              border: Border.all(
                                                color: Theme.of(context)
                                                    .colorScheme
                                                    .primary,
                                              ),
                                            )
                                          : null,
                                      child: Image.memory(
                                        c.art.png,
                                        fit: BoxFit.fill,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            if (widget.lines)
                              Positioned.fill(
                                child: IgnorePointer(
                                  child: CustomPaint(painter: _CutLines(cells)),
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
  _CutLines(this.cells);
  final List<Placement> cells;

  @override
  void paint(Canvas canvas, Size size) {
    final scale = size.width / 210;
    final pen = Paint()
      ..color = WorkstationStyle.bad
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1;
    for (final c in cells) {
      final line = Path()
        ..addPolygon([
          for (final p in c.art.outline)
            Offset((c.x + p.x) * scale, (c.y + p.y) * scale),
        ], true);
      canvas.drawPath(line, pen);
    }
  }

  @override
  bool shouldRepaint(_CutLines old) => old.cells != cells;
}
