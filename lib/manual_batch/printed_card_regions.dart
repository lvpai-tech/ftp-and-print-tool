import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui';

import 'package:image/image.dart' as img;

img.Image _locatorImage(img.Image photo) {
  final longest = math.max(photo.width, photo.height);
  return longest <= 2000
      ? photo
      : img.copyResize(
          photo,
          width: photo.width >= photo.height ? 2000 : null,
          height: photo.height > photo.width ? 2000 : null,
        );
}

/// Locates the printed line close to dense vertical bars, even when the bars
/// cannot be decoded. Coordinates are relative to the oriented full image.
List<Rect> printedCardRegions(img.Image photo) {
  final image = _locatorImage(photo);
  final w = image.width;
  final h = image.height;
  if (w < 100 || h < 100) return [];
  final gray = Uint8List(w * h);
  for (final px in image) {
    gray[px.y * w + px.x] = (px.luminanceNormalized * 255).round();
  }
  final stride = w + 1;
  final integral = Int32List(stride * (h + 1));
  for (var y = 1; y < h - 1; y++) {
    var row = 0;
    for (var x = 1; x < w - 1; x++) {
      final i = y * w + x;
      final gx =
          gray[i - w + 1] +
          2 * gray[i + 1] +
          gray[i + w + 1] -
          gray[i - w - 1] -
          2 * gray[i - 1] -
          gray[i + w - 1];
      final gy =
          gray[i + w - 1] +
          2 * gray[i + w] +
          gray[i + w + 1] -
          gray[i - w - 1] -
          2 * gray[i - w] -
          gray[i - w + 1];
      row += math.max(0, gx.abs() - gy.abs());
      integral[(y + 1) * stride + x + 1] = integral[y * stride + x + 1] + row;
    }
  }
  // 梯度已写入积分图，灰度缓冲区现在可用作二值掩码。边缘未参与检测，须清零。
  final mask = gray..fillRange(0, gray.length, 0);
  for (var y = 3; y < h - 3; y++) {
    for (var x = 6; x < w - 6; x++) {
      if (_sum(integral, stride, x - 5, y - 2, x + 6, y + 3) > 45 * 55) {
        mask[y * w + x] = 1;
      }
    }
  }
  _morphInPlace(mask, integral, w, h, 14, 4, expand: true);
  _morphInPlace(mask, integral, w, h, 14, 4);
  _morphInPlace(mask, integral, w, h, 6, 6);
  _morphInPlace(mask, integral, w, h, 6, 6, expand: true);
  final boxes = _components(
    mask,
    w,
    h,
    (width, height, area) =>
        width >= w * .12 &&
        height >= h * .02 &&
        width > height * 1.35 &&
        width < height * 9 &&
        area >= width * height * .44,
    scratch: integral,
  )..sort((a, b) => (b.width * b.height).compareTo(a.width * a.height));

  final result = <Rect>[];
  for (final box in boxes.take(3)) {
    for (final top in [-.105, -.08, -.055, -.025, .015]) {
      for (final bottom in [.017, .045, .085, .125]) {
        final y0 = (box.bottom + box.width * top).round().clamp(0, h);
        final y1 = (box.bottom + box.width * bottom).round().clamp(0, h);
        if (y1 - y0 < 12) continue;
        result.add(
          Rect.fromLTRB(
            (box.left + box.width * .08) / w,
            y0 / h,
            (box.left + box.width * .83) / w,
            y1 / h,
          ),
        );
        result.add(
          Rect.fromLTRB(
            (box.left + box.width * .16) / w,
            y0 / h,
            (box.left + box.width * .96) / w,
            y1 / h,
          ),
        );
      }
    }
  }
  return result;
}

/// Enhance faint ink relative to the surrounding paper on a bounded image.
/// The summed-area table keeps this linear even for large windows.
img.Image enhancePrintedText(img.Image photo) {
  final image = _locatorImage(photo);
  final w = image.width, h = image.height;
  final stride = w + 1;
  final integral = Int32List(stride * (h + 1));
  final gray = Uint8List(w * h);
  for (final px in image) {
    final i = px.y * w + px.x;
    gray[i] = (px.luminanceNormalized * 255).round();
    final j = i + px.y;
    integral[j + stride + 1] =
        gray[i] + integral[j + 1] + integral[j + stride] - integral[j];
  }
  final radius = math.max(12, math.min(w, h) ~/ 40);
  final result = img.Image(width: w, height: h);
  for (final px in result) {
    final x0 = math.max(0, px.x - radius), x1 = math.min(w, px.x + radius + 1);
    final y0 = math.max(0, px.y - radius), y1 = math.min(h, px.y + radius + 1);
    final mean =
        _sum(integral, stride, x0, y0, x1, y1) ~/ ((x1 - x0) * (y1 - y0));
    final value = (230 + 4 * (gray[px.y * w + px.x] - mean)).clamp(0, 255);
    px.setRgb(value, value, value);
  }
  return result;
}

/// Find rows of dark printed characters even when all barcode bars are hidden.
/// Transposing the boxes lets us search both axes without rotating full photos.
List<({Rect region, int angle})> printedTextRegions(
  img.Image photo, {
  bool extendPrefix = false,
}) {
  final image = _locatorImage(photo);
  final w = image.width;
  final h = image.height;
  final ink = Uint8List(w * h);
  for (final px in image) {
    if (px.luminanceNormalized < .43) ink[px.y * w + px.x] = 1;
  }
  final glyphs = _components(
    ink,
    w,
    h,
    (width, height, area) =>
        math.min(width, height) >= 2 &&
        math.max(width, height) >= 8 &&
        math.max(width, height) <= math.max(w, h) * .15 &&
        area >= width * height * .13,
  );
  Rect transpose(Rect r) => Rect.fromLTRB(r.top, r.left, r.bottom, r.right);
  final lines = <Rect>[
    ..._textRows(glyphs.toList()),
    ..._textRows(glyphs.map(transpose).toList()).map(transpose),
  ]..sort((a, b) => b.longestSide.compareTo(a.longestSide));

  final result = <({Rect region, int angle})>[];
  // Keep inference bounded on text-heavy backgrounds. Each row is read in
  // both directions, with distinct crops for the existing agreement check.
  for (final line in lines.take(3)) {
    final vertical = line.height > line.width;
    final crops = <Rect>{};
    for (final margin in [.15, .32, .5]) {
      final box = line.inflate((line.shortestSide * margin).ceilToDouble());
      crops.add(
        Rect.fromLTRB(
          math.max(0, box.left / w),
          math.max(0, box.top / h),
          math.min(1, box.right / w),
          math.min(1, box.bottom / h),
        ),
      );
    }
    for (final angle in vertical ? [90, 270] : [0, 180]) {
      for (final region in crops) {
        // Faint leading letters may be absent from the connected components.
        final pad = extendPrefix
            ? (vertical ? region.width * w : region.height * h) * 2
            : 0;
        final expanded = Rect.fromLTRB(
          angle == 0 ? math.max(0, region.left - pad / w) : region.left,
          angle == 270 ? math.max(0, region.top - pad / h) : region.top,
          angle == 180 ? math.min(1, region.right + pad / w) : region.right,
          angle == 90 ? math.min(1, region.bottom + pad / h) : region.bottom,
        );
        result.add((region: expanded, angle: angle));
      }
    }
  }
  return result;
}

/// Group similarly sized glyphs along a baseline. Leave room for a dash
/// between the prefix and the six digits, without requiring it to be a glyph.
Iterable<Rect> _textRows(List<Rect> glyphs) sync* {
  glyphs.removeWhere(
    (g) => g.height < 8 || g.width > 1.7 * g.height || g.width < .12 * g.height,
  );
  glyphs.sort((a, b) => a.left.compareTo(b.left));
  final used = Uint8List(glyphs.length);
  for (var i = 0; i < glyphs.length; i++) {
    if (used[i] != 0) continue;
    final first = glyphs[i];
    var row = first;
    var count = 1;
    for (var j = i + 1; j < glyphs.length; j++) {
      final next = glyphs[j];
      if (next.left - row.right > first.height) break;
      if (used[j] != 0 ||
          next.left < row.right - first.height * .1 ||
          (next.height - first.height).abs() > first.height * .32 ||
          (next.center.dy - first.center.dy).abs() > first.height * .4) {
        continue;
      }
      used[j] = 1;
      count++;
      row = row.expandToInclude(next);
    }
    if (count >= 6 &&
        row.width >= 4 * row.height &&
        row.width <= 24 * row.height) {
      yield row;
    }
  }
}

int _sum(Int32List prefix, int stride, int x0, int y0, int x1, int y1) =>
    prefix[y1 * stride + x1] -
    prefix[y0 * stride + x1] -
    prefix[y1 * stride + x0] +
    prefix[y0 * stride + x0];

// 每轮先重建整张积分图（首行、首列始终为零），再仅读积分图并覆盖掩码。
void _morphInPlace(
  Uint8List pixels,
  Int32List prefix,
  int w,
  int h,
  int dx,
  int dy, {
  bool expand = false,
}) {
  final stride = w + 1;
  for (var y = 0; y < h; y++) {
    var row = 0;
    for (var x = 0; x < w; x++) {
      row += pixels[y * w + x];
      prefix[(y + 1) * stride + x + 1] = prefix[y * stride + x + 1] + row;
    }
  }
  for (var y = 0; y < h; y++) {
    final y0 = math.max(0, y - dy);
    final y1 = math.min(h, y + dy + 1);
    for (var x = 0; x < w; x++) {
      final x0 = math.max(0, x - dx);
      final x1 = math.min(w, x + dx + 1);
      final n = _sum(prefix, stride, x0, y0, x1, y1);
      final active = expand ? n > 0 : n == (x1 - x0) * (y1 - y0);
      pixels[y * w + x] = active ? 1 : 0;
    }
  }
}

List<Rect> _components(
  Uint8List mask,
  int w,
  int h,
  bool Function(int width, int height, int area) keep, {
  Int32List? scratch,
}) {
  final queue = scratch ?? Int32List(mask.length);
  assert(queue.length >= mask.length);
  final boxes = <Rect>[];
  for (var index = 0; index < mask.length; index++) {
    if (mask[index] == 0) continue;
    mask[index] = 0;
    queue[0] = index;
    var end = 1;
    var left = w;
    var right = 0;
    var top = h;
    var bottom = 0;
    void visit(int i) {
      if (mask[i] == 0) return;
      mask[i] = 0;
      queue[end++] = i;
    }

    for (var head = 0; head < end; head++) {
      final point = queue[head];
      final x = point % w;
      final y = point ~/ w;
      left = math.min(left, x);
      right = math.max(right, x);
      top = math.min(top, y);
      bottom = math.max(bottom, y);
      if (x > 0) visit(point - 1);
      if (x + 1 < w) visit(point + 1);
      if (y > 0) visit(point - w);
      if (y + 1 < h) visit(point + w);
    }
    final width = right - left + 1;
    final height = bottom - top + 1;
    if (keep(width, height, end)) {
      boxes.add(
        Rect.fromLTRB(
          left.toDouble(),
          top.toDouble(),
          (right + 1).toDouble(),
          (bottom + 1).toDouble(),
        ),
      );
    }
  }
  return boxes;
}
