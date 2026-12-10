import 'layout.dart';

class PickupA4Draft {
  PickupA4Draft(this.card, String columns, String rows)
    : columns = int.tryParse(columns.trim()) ?? 0,
      rows = int.tryParse(rows.trim()) ?? 0,
      _submittedQuantity = null;

  PickupA4Draft.submitted(this.card, int quantity)
    : columns = card.grid!.columns,
      rows = card.grid!.rows,
      _submittedQuantity = quantity;

  final PickupLayout card;
  final int columns, rows;
  final int? _submittedQuantity;

  int get capacity => columns * rows;
  int get quantity => _submittedQuantity ?? capacity;

  static PickupGrid defaultGrid(PickupPaper paper) => (
    columns: _fitCount(PickupPaper.a4Width, paper.width).clamp(1, 3),
    rows: _fitCount(PickupPaper.a4Height, paper.height).clamp(1, 3),
  );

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

  PickupLayout? get layout {
    if (_submittedQuantity != null) return card;
    if (error != null) return null;
    return PickupLayout.fromJson({
      ...card.fields,
      'grid': {'columns': columns, 'rows': rows},
    });
  }
}
