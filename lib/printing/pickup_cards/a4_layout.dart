import 'dart:math' as math;

import 'layout.dart';

class PickupA4Draft {
  PickupA4Draft(
    String columns,
    String rows,
    String width,
    String height, {
    required bool compact,
  }) : columns = int.tryParse(columns.trim()) ?? 0,
       rows = int.tryParse(rows.trim()) ?? 0,
       width = _readSize(width),
       height = _readSize(height),
       _face = compact ? _A4Face.compact : _A4Face.standard;

  final int columns, rows;
  final double? width, height;
  final _A4Face _face;

  bool get hasGrid => columns > 0 && rows > 0;
  double get maxWidth => _maxSize(PickupPaper.a4UsableWidth, columns);
  double get maxHeight => _maxSize(PickupPaper.a4UsableHeight, rows);

  bool get widthExceeded => hasGrid && width != null && width! > maxWidth;
  bool get heightExceeded => hasGrid && height != null && height! > maxHeight;
  bool get exceedsPaper => widthExceeded || heightExceeded;

  String get paperHint =>
      '单卡最大 ${pickupMeasurement(maxWidth)} × '
      '${pickupMeasurement(maxHeight)} mm · 四边至少留 10 mm';

  String get occupiedLabel =>
      '${pickupMeasurement(width! * columns)} × '
      '${pickupMeasurement(height! * rows)} mm';

  String? get error {
    if (!hasGrid) return '请输入正整数列数与行数。';
    if (width == null || height == null) return '请输入单卡宽高，精确到 0.1 mm。';
    if (exceedsPaper) return '超出 A4 可打印范围。$paperHint。';
    if (width! < _face.minWidth || height! < _face.minHeight) {
      return '当前码面无法放入单卡。请增大单卡尺寸、调整行列或应用推荐尺寸。';
    }
    return null;
  }

  ({double width, double height, bool compact})? get recommended {
    if (!hasGrid) return null;
    final face = _A4Face.standard.fits(maxWidth, maxHeight)
        ? _A4Face.standard
        : _A4Face.compact;
    if (!face.fits(maxWidth, maxHeight)) return null;
    return (
      width: math.min(face.width, maxWidth),
      height: math.min(face.height, maxHeight),
      compact: face == _A4Face.compact,
    );
  }

  PickupLayout? get layout {
    if (error != null) return null;
    final width = this.width!;
    final height = this.height!;
    final face = _face;
    final top = (height - face.contentHeight) / 2;
    return PickupLayout.fromJson({
      'widthMm': width,
      'heightMm': height,
      'sunX': (width - face.sun) / 2,
      'sunY': top,
      'sunSize': face.sun,
      'barcodeX': (width - face.barcode) / 2,
      'barcodeY': top + face.sun + _A4Face.gap,
      'barcodeWidth': face.barcode,
      'barcodeHeight': face.barcodeHeight,
      'numberX': (width - face.numberWidth) / 2,
      'numberY': top + face.sun + face.barcodeHeight + 2 * _A4Face.gap,
      'numberFontPt': face.font,
      'grid': {'columns': columns, 'rows': rows},
    });
  }

  static double _maxSize(double available, int count) =>
      count <= 0 ? 0 : (10 * available / count).floorToDouble() / 10;

  static double? _readSize(String value) {
    final text = value.trim();
    if (!RegExp(r'^\d+(\.\d)?$').hasMatch(text)) return null;
    final size = double.tryParse(text);
    return size != null && size.isFinite && size > 0 ? size : null;
  }
}

class _A4Face {
  const _A4Face(
    this.width,
    this.height,
    this.sun,
    this.barcode,
    this.barcodeHeight,
    this.font,
  );

  static const standard = _A4Face(60, 88, 32, 44, 9, 14);
  static const compact = _A4Face(45, 66, 24, 34, 7, 12);
  static const gap = 3.0;
  static const padding = 4.0;

  final double width, height, sun, barcode, barcodeHeight, font;
  double get numberWidth => font * PickupLayout.numberWidthPerPoint;
  double get contentHeight =>
      sun + barcodeHeight + font * PickupLayout.numberHeightPerPoint + 2 * gap;
  double get minWidth =>
      math.max(barcode, math.max(sun, numberWidth)) + 2 * padding;
  double get minHeight => contentHeight + 2 * padding;
  bool fits(double width, double height) =>
      width >= minWidth && height >= minHeight;
}
