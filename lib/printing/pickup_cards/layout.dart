import 'dart:math' as math;

String pickupMeasurement(double value) => value == value.roundToDouble()
    ? value.toStringAsFixed(0)
    : value.toStringAsFixed(1);

class PickupPaper {
  const PickupPaper(this.width, this.height);

  factory PickupPaper.fromJson(Map<String, dynamic> json) =>
      PickupPaper.checked(json['widthMm'], json['heightMm']);

  factory PickupPaper.checked(Object? width, Object? height) {
    if (width is! num ||
        height is! num ||
        !width.isFinite ||
        !height.isFinite ||
        width < 30 ||
        width > 300 ||
        height < 30 ||
        height > 400) {
      throw const FormatException('取片卡纸张尺寸无效');
    }
    return PickupPaper(width.toDouble(), height.toDouble());
  }

  static const legacy = PickupPaper(54, 90);
  static const standard = PickupPaper(80, 120);

  final double width, height;
  String get label =>
      '${pickupMeasurement(width)} × ${pickupMeasurement(height)} mm';
  Map<String, Object> get fields => {'widthMm': width, 'heightMm': height};
  bool matches(PickupPaper other) =>
      width == other.width && height == other.height;
}

enum PickupElement {
  sun('太阳码'),
  barcode('条形码'),
  number('编号');

  const PickupElement(this.label);
  final String label;
}

typedef PickupPlacement = ({double x, double y, double width, double height});

class PickupLayout {
  PickupLayout._(this.paper, this._placements);

  factory PickupLayout.fromJson(Map<String, dynamic> json) {
    final paper = PickupPaper.fromJson(json);
    double read(String key) {
      final value = json[key];
      if (value is! num || !value.isFinite) {
        throw const FormatException('取片卡排版参数无效');
      }
      return value.toDouble();
    }

    final size = read('sunSize');
    final font = read('numberFontPt');
    final placements = {
      PickupElement.sun: (
        x: read('sunX'),
        y: read('sunY'),
        width: size,
        height: size,
      ),
      PickupElement.barcode: (
        x: read('barcodeX'),
        y: read('barcodeY'),
        width: read('barcodeWidth'),
        height: read('barcodeHeight'),
      ),
      PickupElement.number: (
        x: read('numberX'),
        y: read('numberY'),
        width: font,
        height: font,
      ),
    };
    final layout = PickupLayout._(paper, placements);
    for (final entry in placements.entries) {
      if (layout._fit(entry.key, entry.value) != entry.value) {
        throw const FormatException('取片卡尺寸或元素位置超出范围');
      }
    }
    return layout;
  }

  static final standard = PickupLayout._(PickupPaper.standard, const {
    PickupElement.sun: (x: 22, y: 32, width: 36, height: 36),
    PickupElement.barcode: (x: 12, y: 82, width: 56, height: 12),
    PickupElement.number: (x: 26, y: 101, width: 12, height: 12),
  });
  static const numberWidthPerPoint = 2.35;
  static const numberHeightPerPoint = .48;

  final PickupPaper paper;
  final Map<PickupElement, PickupPlacement> _placements;

  PickupPlacement operator [](PickupElement element) => _placements[element]!;

  static ({double width, double height}) extent(
    PickupElement element,
    PickupPlacement placement,
  ) => element == PickupElement.number
      ? (
          width: placement.width * numberWidthPerPoint,
          height: placement.height * numberHeightPerPoint,
        )
      : (width: placement.width, height: placement.height);

  PickupPlacement _fit(PickupElement element, PickupPlacement value) {
    final (minWidth, maxWidth) = switch (element) {
      PickupElement.sun => (8.0, math.min(paper.width, paper.height)),
      PickupElement.barcode => (8.0, paper.width),
      PickupElement.number => (
        7.0,
        math.min(32.0, paper.width / numberWidthPerPoint),
      ),
    };
    final width = value.width.clamp(minWidth, maxWidth);
    final height = element == PickupElement.barcode
        ? value.height.clamp(5.0, paper.height)
        : width;
    final sized = (x: value.x, y: value.y, width: width, height: height);
    final bounds = extent(element, sized);
    return (
      x: value.x.clamp(0.0, math.max(0.0, paper.width - bounds.width)),
      y: value.y.clamp(0.0, math.max(0.0, paper.height - bounds.height)),
      width: width,
      height: height,
    );
  }

  PickupLayout resizePaper({double? width, double? height}) {
    final paper = PickupPaper(
      (width ?? this.paper.width).clamp(30.0, 300.0),
      (height ?? this.paper.height).clamp(30.0, 400.0),
    );
    final resized = PickupLayout._(paper, {});
    for (final entry in _placements.entries) {
      resized._placements[entry.key] = resized._fit(entry.key, entry.value);
    }
    return resized;
  }

  PickupLayout adjust(
    PickupElement element, {
    double? x,
    double? y,
    double? width,
    double? height,
  }) {
    final old = this[element];
    return PickupLayout._(paper, {
      ..._placements,
      element: _fit(element, (
        x: x ?? old.x,
        y: y ?? old.y,
        width: width ?? old.width,
        height: height ?? old.height,
      )),
    });
  }

  Map<String, Object> get fields {
    final sun = this[PickupElement.sun];
    final barcode = this[PickupElement.barcode];
    final number = this[PickupElement.number];
    return {
      ...paper.fields,
      'sunX': sun.x,
      'sunY': sun.y,
      'sunSize': sun.width,
      'barcodeX': barcode.x,
      'barcodeY': barcode.y,
      'barcodeWidth': barcode.width,
      'barcodeHeight': barcode.height,
      'numberX': number.x,
      'numberY': number.y,
      'numberFontPt': number.width,
    };
  }
}
