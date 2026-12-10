import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui';

import 'package:image/image.dart' as img;

/// Locates the printed line close to dense vertical bars, even when the bars
/// cannot be decoded. Coordinates are relative to the oriented full image.
List<Rect> printedCardRegions(img.Image photo) {
  final longest = math.max(photo.width, photo.height);
  final image = longest <= 2000
      ? photo
      : img.copyResize(
          photo,
          width: photo.width >= photo.height ? 2000 : null,
          height: photo.height > photo.width ? 2000 : null,
        );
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
  final edges = Uint8List(w * h);
  for (var y = 3; y < h - 3; y++) {
    for (var x = 6; x < w - 6; x++) {
      if (_sum(integral, stride, x - 5, y - 2, x + 6, y + 3) > 45 * 55) {
        edges[y * w + x] = 1;
      }
    }
  }
  final joined = _morph(_morph(edges, w, h, 14, 4, expand: true), w, h, 14, 4);
  final mask = _morph(_morph(joined, w, h, 6, 6), w, h, 6, 6, expand: true);
  final boxes = _components(mask, w, h)
    ..sort((a, b) => (b.width * b.height).compareTo(a.width * a.height));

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

int _sum(Int32List prefix, int stride, int x0, int y0, int x1, int y1) =>
    prefix[y1 * stride + x1] -
    prefix[y0 * stride + x1] -
    prefix[y1 * stride + x0] +
    prefix[y0 * stride + x0];

Uint8List _morph(
  Uint8List pixels,
  int w,
  int h,
  int dx,
  int dy, {
  bool expand = false,
}) {
  final stride = w + 1;
  final prefix = Int32List(stride * (h + 1));
  for (var y = 0; y < h; y++) {
    var row = 0;
    for (var x = 0; x < w; x++) {
      row += pixels[y * w + x];
      prefix[(y + 1) * stride + x + 1] = prefix[y * stride + x + 1] + row;
    }
  }
  final result = Uint8List(pixels.length);
  for (var y = 0; y < h; y++) {
    final y0 = math.max(0, y - dy);
    final y1 = math.min(h, y + dy + 1);
    for (var x = 0; x < w; x++) {
      final x0 = math.max(0, x - dx);
      final x1 = math.min(w, x + dx + 1);
      final n = _sum(prefix, stride, x0, y0, x1, y1);
      if (expand ? n > 0 : n == (x1 - x0) * (y1 - y0)) result[y * w + x] = 1;
    }
  }
  return result;
}

List<Rect> _components(Uint8List mask, int w, int h) {
  final queue = Int32List(mask.length);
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
    if (width >= w * .12 &&
        height >= h * .02 &&
        width > height * 1.35 &&
        width < height * 9 &&
        end >= width * height * .44) {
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
