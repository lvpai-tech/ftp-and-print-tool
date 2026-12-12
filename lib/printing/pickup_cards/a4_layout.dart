import 'dart:math' as math;

import 'api.dart';
import 'layout.dart';

class PickupA4Draft {
  PickupA4Draft(this.card, String columns, String rows, String pages)
    : columns = int.tryParse(columns.trim()) ?? 0,
      rows = int.tryParse(rows.trim()) ?? 0,
      _requestedPages = int.tryParse(pages.trim()) ?? 0,
      _submittedQuantity = null;

  PickupA4Draft.submitted(this.card, int quantity)
    : columns = card.grid!.columns,
      rows = card.grid!.rows,
      _requestedPages = 0,
      _submittedQuantity = quantity;

  final PickupLayout card;
  final int columns, rows;
  final int _requestedPages;
  final int? _submittedQuantity;

  int get capacity => columns * rows;
  int get quantity => _submittedQuantity ?? capacity * _requestedPages;
  int get pages => _submittedQuantity == null
      ? _requestedPages
      : (quantity + capacity - 1) ~/ capacity;

  static int _fitCount(double pageSize, double cardSize) =>
      ((pageSize + 1e-8) / cardSize).floor();

  int get _maxColumns => _fitCount(PickupPaper.a4Width, card.paper.width);
  int get _maxRows => _fitCount(PickupPaper.a4Height, card.paper.height);

  bool get exceedsPaper =>
      columns > 0 && rows > 0 && (columns > _maxColumns || rows > _maxRows);
  String get occupiedLabel =>
      '${pickupMeasurement(card.paper.width * columns)} × '
      '${pickupMeasurement(card.paper.height * rows)} mm';

  String? get error {
    if (_submittedQuantity != null) return null;
    if (columns <= 0 || rows <= 0) return '请输入正整数列数与行数。';
    if (_maxColumns == 0 || _maxRows == 0) {
      return '当前单卡放不进 A4 拼版范围，请在单张排版设置中调整尺寸。';
    }
    if (exceedsPaper) {
      return '超出 A4 拼版范围。当前尺寸最多可排 $_maxColumns 列 × $_maxRows 行。';
    }
    return null;
  }

  String? get pageError {
    if (_submittedQuantity != null || error != null) return null;
    final maxPages = PickupExportRequest.maxQuantity ~/ capacity;
    if (pages < 1 || pages > maxPages) {
      return '请输入 1–$maxPages 页，每批最多生成 5,000 个取片码。';
    }
    return null;
  }

  String? get backgroundError {
    // The asset is contained and aligned at the top; the heading fits in its first 324 px.
    final headingBottom =
        324 * math.min(card.paper.width / 750, card.paper.height / 1063);
    final overlaps = PickupElement.values.any(
      (element) => card[element].y < headingBottom,
    );
    return overlaps ? '识别码与 A4 底图页眉重叠，请调整码位或关闭底图。' : null;
  }

  PickupLayout? get layout {
    if (_submittedQuantity != null) return card;
    if (error != null) return null;
    return PickupLayout.fromJson({
      ...card.fields,
      'grid': {'columns': columns, 'rows': rows},
    });
  }
}
