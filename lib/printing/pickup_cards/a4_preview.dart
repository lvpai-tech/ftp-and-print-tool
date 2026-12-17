import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../ui/design.dart';

import 'a4_layout.dart';
import 'layout.dart';
import 'preview_marks.dart';

const pickupA4Songti = AssetImage('assets/printing/a4-songti-v1.png');

class PickupA4Preview extends StatelessWidget {
  const PickupA4Preview({
    super.key,
    required this.draft,
    required this.layout,
    required this.page,
    required this.onPage,
    required this.scenicCode,
    required this.withBackground,
  });

  final PickupA4Draft? draft;
  final PickupLayout? layout;
  final int page;
  final ValueChanged<int> onPage;
  final String scenicCode;
  final bool withBackground;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final draft = this.draft;
    final layout = this.layout;
    final capacity = layout == null ? 0 : draft!.capacity;
    final count = layout == null ? 0 : draft!.quantity;
    final pages = layout == null ? 0 : draft!.pages;
    final current = pages == 0 ? 0 : page.clamp(1, pages);
    final error = draft?.error ?? draft?.pageError;
    return Card.outlined(
      color: WorkstationStyle.card,
      shape: WorkstationStyle.panelShape,
      margin: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            child: Wrap(
              spacing: 12,
              runSpacing: 4,
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('A4 纸面预览', style: theme.textTheme.titleMedium),
                    if (layout != null)
                      Text(
                        '${draft!.columns} 列 × ${draft.rows} 行 · $capacity 个/页',
                      ),
                  ],
                ),
                if (pages > 1)
                  TextButton(
                    onPressed: current < pages ? () => onPage(pages) : null,
                    child: const Text('查看末页'),
                  ),
              ],
            ),
          ),
          const Divider(height: 1),
          ColoredBox(
            color: WorkstationStyle.subtle,
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 242),
                  child: AspectRatio(
                    aspectRatio: PickupPaper.a4Width / PickupPaper.a4Height,
                    child: layout == null
                        ? ColoredBox(
                            color: error == null
                                ? colors.surfaceContainer
                                : colors.errorContainer,
                            child: Padding(
                              padding: const EdgeInsets.all(12),
                              child: Center(
                                child: Text(
                                  draft != null && draft.exceedsPaper
                                      ? '超出 A4 拼版范围\n排布占用 ${draft.occupiedLabel}\n'
                                            '可用 ${pickupMeasurement(PickupPaper.a4Width)} × '
                                            '${pickupMeasurement(PickupPaper.a4Height)} mm'
                                      : error ?? '等待单张排版',
                                  textAlign: TextAlign.center,
                                  style: TextStyle(
                                    color: error == null
                                        ? colors.onSurfaceVariant
                                        : colors.onErrorContainer,
                                  ),
                                ),
                              ),
                            ),
                          )
                        : _A4Sheet(
                            layout: layout,
                            first: current == 0 ? 0 : (current - 1) * capacity,
                            used: current == 0
                                ? 0
                                : math.min(
                                    capacity,
                                    count - (current - 1) * capacity,
                                  ),
                            scenicCode: scenicCode,
                            withBackground: withBackground,
                          ),
                  ),
                ),
              ),
            ),
          ),
          const Divider(height: 1),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
            child: Wrap(
              spacing: 4,
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text('虚线为裁切线 · 示意码', style: theme.textTheme.bodySmall),
                if (pages > 1)
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton(
                        tooltip: '上一页',
                        onPressed: current > 1
                            ? () => onPage(current - 1)
                            : null,
                        icon: const Icon(Icons.chevron_left),
                      ),
                      Text('$current / $pages'),
                      IconButton(
                        tooltip: '下一页',
                        onPressed: current < pages
                            ? () => onPage(current + 1)
                            : null,
                        icon: const Icon(Icons.chevron_right),
                      ),
                    ],
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _A4Sheet extends StatelessWidget {
  const _A4Sheet({
    required this.layout,
    required this.first,
    required this.used,
    required this.scenicCode,
    required this.withBackground,
  });

  final PickupLayout layout;
  final int first, used;
  final String scenicCode;
  final bool withBackground;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final grid = layout.grid!;
      final scale = constraints.maxWidth / PickupPaper.a4Width;
      final width = layout.paper.width * scale;
      final height = layout.paper.height * scale;
      return ColoredBox(
        color: Colors.white,
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (withBackground)
              for (var index = 0; index < used; index++)
                Positioned(
                  left: (index % grid.columns) * width,
                  top: (index ~/ grid.columns) * height,
                  width: width,
                  height: height,
                  child: const Image(
                    image: pickupA4Songti,
                    fit: BoxFit.contain,
                    alignment: Alignment.topCenter,
                    excludeFromSemantics: true,
                  ),
                ),
            CustomPaint(
              painter: _CutLines(grid, Rect.fromLTWH(0, 0, width, height)),
            ),
            for (var index = 0; index < used; index++)
              for (final element in PickupElement.values)
                _mark(
                  element,
                  Offset(
                    (index % grid.columns) * width,
                    (index ~/ grid.columns) * height,
                  ),
                  scale,
                  first + index + 1,
                ),
          ],
        ),
      );
    },
  );

  Widget _mark(
    PickupElement element,
    Offset origin,
    double scale,
    int sampleNumber,
  ) {
    final position = layout[element];
    final bounds = PickupLayout.extent(element, position);
    return Positioned(
      left: origin.dx + position.x * scale,
      top: origin.dy + position.y * scale,
      width: bounds.width * scale,
      height: bounds.height * scale,
      child: switch (element) {
        PickupElement.sun => const Image(
          image: pickupSunSample,
          fit: BoxFit.contain,
        ),
        PickupElement.barcode => const CustomPaint(
          painter: PickupBarcodeSample(),
        ),
        PickupElement.number => FittedBox(
          alignment: Alignment.centerLeft,
          fit: BoxFit.scaleDown,
          child: Text(
            '${scenicCode.toUpperCase()}-${sampleNumber.toString().padLeft(6, '0')}',
            style: TextStyle(
              color: Colors.black,
              fontSize: position.width * .3528 * scale,
            ),
          ),
        ),
      },
    );
  }
}

class _CutLines extends CustomPainter {
  const _CutLines(this.grid, this.cell);
  final PickupGrid grid;
  final Rect cell;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = Colors.black45
      ..strokeWidth = .65;
    final right = cell.left + grid.columns * cell.width;
    final bottom = cell.top + grid.rows * cell.height;
    for (var column = 0; column <= grid.columns; column++) {
      final x = cell.left + column * cell.width;
      for (var y = cell.top; y < bottom; y += 4) {
        canvas.drawLine(
          Offset(x, y),
          Offset(x, math.min(y + 2, bottom)),
          paint,
        );
      }
    }
    for (var row = 0; row <= grid.rows; row++) {
      final y = cell.top + row * cell.height;
      for (var x = cell.left; x < right; x += 4) {
        canvas.drawLine(Offset(x, y), Offset(math.min(x + 2, right), y), paint);
      }
    }
  }

  @override
  bool shouldRepaint(_CutLines oldDelegate) =>
      grid != oldDelegate.grid || cell != oldDelegate.cell;
}
