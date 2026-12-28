import 'dart:math';
import 'dart:typed_data';

import 'package:image/image.dart' as img;

// Keep the visible intervals of each scanline. Changing dimensions doesn't
// require reading the user's files again or decoding the colour images.
class StickerMask {
  StickerMask(img.Image art) : width = art.width, height = art.height {
    for (int y = 0; y < height; y++) {
      int start = -1;
      for (int x = 0; x <= width; x++) {
        if (x < width && art.getPixel(x, y).aNormalized >= .05) {
          if (start < 0) start = x;
        } else if (start >= 0) {
          runs.add((y, start, x));
          start = -1;
        }
      }
    }
  }
  final int width, height;
  final runs = <(int, int, int)>[];
}

List<Point<double>> stickerContour(
  StickerMask art,
  double width,
  double height,
  double border,
) {
  // At most 0.2 mm per cell, an integer radius and one empty row around it.
  final radius = (border / .2).ceil();
  final step = border / radius;
  final pad = radius + 1;
  final w = max(1, (width / step).round());
  final h = max(1, (height / step).round());
  final stride = w + 2 * pad;
  final mask = Uint8List(stride * (h + 2 * pad));
  final ink = Uint8List(w * h);
  for (final (row, start, end) in art.runs) {
    final left = start * w ~/ art.width;
    final right = (end * w / art.width).ceil();
    final bottom = ((row + 1) * h / art.height).ceil();
    for (int y = row * h ~/ art.height; y < bottom; y++) {
      ink.fillRange(y * w + left, y * w + right, 1);
    }
  }
  final spans = [
    for (int y = -radius; y <= radius; y++)
      sqrt(radius * radius - y * y).floor(),
  ];
  // Expand each opaque run with round ends. Interior holes are not cut.
  for (int y = 0; y < h; y++) {
    int start = -1;
    for (int x = 0; x <= w; x++) {
      if (x < w && ink[y * w + x] != 0) {
        if (start < 0) start = x;
      } else if (start >= 0) {
        for (int i = 0; i < spans.length; i++) {
          final row = (y + 1 + i) * stride + pad;
          mask.fillRange(row + start - spans[i], row + x + spans[i], 1);
        }
        start = -1;
      }
    }
  }

  // Close diagonal-only contacts (one cell) so a narrow notch can't give
  // the same vertex two outgoing edges when the size changes.
  for (int y = 1; y < h + 2 * pad - 1; y++) {
    for (int x = 1; x < stride - 2; x++) {
      final p = y * stride + x;
      if (mask[p] == mask[p + 1] || mask[p + stride] == mask[p + stride + 1]) {
        continue;
      }
      if (mask[p] != mask[p + stride]) {
        mask[p + stride] = mask[p + stride + 1] = 1;
      }
    }
  }

  // Clockwise pixel edges in paper coordinates.
  final edges = <int, int>{};
  void edge(int a, int b) {
    if (edges.containsKey(a)) throw const FormatException('轮廓相切，请调整素材间距');
    edges[a] = b;
  }

  for (int p = 0; p < mask.length; p++) {
    if (mask[p] == 0) continue;
    if (mask[p - stride] == 0) edge(p, p + 1);
    if (mask[p + 1] == 0) edge(p + 1, p + 1 + stride);
    if (mask[p + stride] == 0) edge(p + 1 + stride, p + stride);
    if (mask[p - 1] == 0) edge(p + stride, p);
  }
  List<Point<double>>? outline;
  while (edges.isNotEmpty) {
    final first = edges.keys.first;
    var p = first;
    final points = <Point<double>>[];
    var area = 0;
    do {
      final next = edges.remove(p)!;
      area += (p % stride) * (next ~/ stride) - (next % stride) * (p ~/ stride);
      points.add(Point((p % stride - pad) * step, (p ~/ stride - pad) * step));
      p = next;
    } while (p != first);
    if (area <= 0) continue;
    if (outline != null) throw const FormatException('发现多个分离图案，请每个 PNG 只放一枚贴纸');
    outline = _simplify([...points, points.first]);
  }
  if (outline == null) throw const FormatException('未找到清晰的贴纸轮廓');
  return outline;
}

// Douglas–Peucker, omit the duplicate endpoint. SVG and preview both close it.
List<Point<double>> _simplify(List<Point<double>> points) {
  final result = <Point<double>>[];
  void visit(int a, int b) {
    final start = points[a], delta = points[b] - start;
    final length = delta.x * delta.x + delta.y * delta.y;
    var maxError = .18;
    int split = -1;
    for (int i = a + 1; i < b; i++) {
      final offset = points[i] - start;
      final t = length == 0
          ? 0.0
          : ((offset.x * delta.x + offset.y * delta.y) / length).clamp(
              0.0,
              1.0,
            );
      final error = (offset - delta * t).magnitude;
      if (error > maxError) {
        maxError = error;
        split = i;
      }
    }
    if (split < 0) {
      result.add(start);
      return;
    }
    visit(a, split);
    visit(split, b);
  }

  visit(0, points.length - 1);
  return result;
}
