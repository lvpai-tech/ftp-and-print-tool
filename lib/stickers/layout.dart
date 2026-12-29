import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as path;
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

import 'contour.dart';

const maxStickerFiles = 12;
const minLengthMm = 10;
const maxLengthMm = 150;
const minBorderMm = 0.5;
const maxBorderMm = 10;

class Sticker {
  Sticker(this.png, this.mask);
  final Uint8List png;
  final StickerMask mask;

  static Sticker decode(Uint8List bytes) {
    final decoder = img.PngDecoder();
    final info = decoder.startDecode(bytes);
    if (info == null ||
        info.width < 1 ||
        info.height < 1 ||
        decoder.numFrames() > 1) {
      throw const FormatException('请选择静态 PNG');
    }
    if (info.width * info.height > 16000000 ||
        max(info.width, info.height) > 8192) {
      throw const FormatException('图片过大，请缩小到 1600 万像素以内，长边不超过 8192 像素');
    }
    final source = decoder.decodeFrame(0);
    if (source == null) throw const FormatException('PNG 解码失败');
    int left = source.width, top = source.height, right = -1, bottom = -1;
    bool transparent = false;
    for (final pixel in source) {
      if (pixel.aNormalized < .05) {
        transparent = true;
        continue;
      }
      left = min(left, pixel.x);
      top = min(top, pixel.y);
      right = max(right, pixel.x);
      bottom = max(bottom, pixel.y);
    }
    if (!transparent || right < left) {
      throw const FormatException('请使用包含图案的透明背景 PNG');
    }
    final w = right - left + 1, h = bottom - top + 1;
    var art = img.copyCrop(source, x: left, y: top, width: w, height: h);
    // Retain enough pixels for the largest setting at 300 dpi.
    final limit = (maxLengthMm * 300 / 25.4).ceil();
    if (max(w, h) > limit) {
      art = img.copyResize(
        art,
        width: max(1, (w * limit / max(w, h)).round()),
        height: max(1, (h * limit / max(w, h)).round()),
        interpolation: img.Interpolation.average,
      );
    }
    return Sticker(img.encodePng(art), StickerMask(art));
  }
}

List<Sticker> readStickers(List<String> paths) {
  if (paths.isEmpty || paths.length > maxStickerFiles) {
    throw const FormatException('每次请选择 1 至 12 个 PNG');
  }
  return paths.map((name) {
    try {
      final file = File(name);
      if (file.lengthSync() > 32 * 1024 * 1024) {
        throw const FormatException('文件超过 32 MB');
      }
      return Sticker.decode(file.readAsBytesSync());
    } on FormatException catch (e) {
      throw FormatException('${path.basename(name)} · ${e.message}');
    }
  }).toList();
}

typedef SizedSticker = ({
  Uint8List png,
  double width,
  double height,
  List<Point<double>> outline,
});
typedef Placement = ({SizedSticker art, double x, double y});

// Studio 5, Portrait 4, A4 portrait. The 5/8" inset displays as 15.88 mm.
// The registration origin is on the stroke centreline, not the ink edge.
const markInset = 15.875;
const markLength = 20.0;
const markThickness = .5;
const cutMargin = markInset + markLength + 2;
const markWidth = 210 - 2 * markInset;
const markHeight = 297 - 2 * markInset;
const _inkStart = markInset - markThickness / 2;
const _square = 5.0 + markThickness;
const _arm = markLength + markThickness;
const _right = _inkStart + markWidth;
const _bottom = _inkStart + markHeight;
const registrationRects = [
  (_inkStart, _inkStart, _square, _square),
  (_right - markLength, _inkStart, _arm, markThickness),
  (_right, _inkStart, markThickness, _arm),
  (_inkStart, _bottom - markLength, markThickness, _arm),
  (_inkStart, _bottom, _arm, markThickness),
];

class StickerSheet {
  final double _margin;
  static const _gap = 4.0;
  double get _width => 210 - 2 * _margin;
  double get _height => 297 - 2 * _margin;

  StickerSheet._(
    this.columns,
    this.rows,
    this._compact,
    this._art,
    this.border,
    this._margin,
  );
  final int columns, rows;
  final ({int columns, int rows}) _compact;
  final double border;
  final List<SizedSticker> _art;

  // The regular grid reserves a gap for each cell. Neither grid limits
  // manually placed stickers, which may have different aspect ratios.
  int get capacity => columns * rows;
  int get compactCapacity => _compact.columns * _compact.rows;

  factory StickerSheet(
    List<Sticker> images, {
    double length = 50,
    double border = 2,
    bool registration = false,
  }) {
    if (!length.isFinite || length < minLengthMm || length > maxLengthMm) {
      throw const FormatException('图案长边请输入 $minLengthMm–$maxLengthMm mm');
    }
    if (!border.isFinite || border < minBorderMm || border > maxBorderMm) {
      throw const FormatException('白边请输入 $minBorderMm–$maxBorderMm mm');
    }
    final sizes = images.map((image) {
      final m = image.mask;
      final longest = max(m.width, m.height);
      return (
        width: length * m.width / longest,
        height: length * m.height / longest,
      );
    }).toList();
    int fit(double available, Iterable<double> sides, double gap) {
      final side = sides.isEmpty ? length : sides.reduce(max);
      return (available / (side + 2 * border + gap)).floor();
    }

    final margin = registration ? cutMargin : 15.0;
    int across(double gap) =>
        fit(210 - 2 * margin, sizes.map((s) => s.width), gap);
    int down(double gap) =>
        fit(297 - 2 * margin, sizes.map((s) => s.height), gap);
    final compact = (columns: across(0), rows: down(0));
    var columns = across(_gap), rows = down(_gap);
    if (images.length > columns * rows) {
      columns = compact.columns;
      rows = compact.rows;
    }
    if (images.length > columns * rows) {
      throw FormatException(
        '当前尺寸网格可排 ${columns * rows} 枚，已选 ${images.length} 张。请缩小尺寸或减少图片。',
      );
    }
    final art = <SizedSticker>[];
    for (final (index, image) in images.indexed) {
      final size = sizes[index];
      art.add((
        png: image.png,
        width: size.width,
        height: size.height,
        outline: stickerContour(image.mask, size.width, size.height, border),
      ));
    }
    return StickerSheet._(columns, rows, compact, art, border, margin);
  }

  List<Placement> arrange({bool fill = false, bool compact = false}) {
    if (_art.isEmpty) return [];
    final count = fill ? (compact ? compactCapacity : capacity) : _art.length;
    return [
      for (int i = 0; i < count; i++)
        slot(i, _art[i % _art.length], compact: compact),
    ];
  }

  List<Placement> rearrange(List<Placement> cells, {bool compact = false}) => [
    for (final (i, c) in cells.indexed)
      slot(i, c.art, compact: compact || cells.length > capacity),
  ];

  Placement slot(int i, SizedSticker art, {bool compact = false}) {
    final cols = compact ? _compact.columns : columns;
    final lines = compact ? _compact.rows : rows;
    RangeError.checkValueInInterval(i, 0, cols * lines - 1);
    return (
      art: art,
      x: _margin + (i % cols + .5) * _width / cols - art.width / 2,
      y: _margin + (i ~/ cols + .5) * _height / lines - art.height / 2,
    );
  }

  // Keep the existing sheet stationary. Try evenly spaced positions first,
  // then sweep the top edge and every lower edge of the occupied rectangles.
  Placement? findSpace(List<Placement> cells, SizedSticker art) {
    final compact = cells.length >= capacity;
    final count = compact ? compactCapacity : capacity;
    for (var i = 0; i < count; i++) {
      final p = slot(i, art, compact: compact);
      if (!cells.any((c) => overlaps(c, p))) return p;
    }
    final start = _margin + border;
    final sorted = [...cells]..sort((a, b) => a.x.compareTo(b.x));
    for (final gap in [1.0, 0.0]) {
      final space = 2 * border + gap;
      final rows = {
        start,
        for (final c in cells) c.y + c.art.height + space,
      }.toList()..sort();
      for (final y in rows) {
        if (y + art.height > 297 - start + _epsilon) break;
        var x = start;
        for (final c in sorted) {
          if (c.y + c.art.height + space <= y + _epsilon ||
              y + art.height + space <= c.y + _epsilon) {
            continue;
          }
          if (x + art.width + space <= c.x + _epsilon) break;
          x = max(x, c.x + c.art.width + space);
        }
        if (x + art.width <= 210 - start + _epsilon) {
          return (art: art, x: x, y: y);
        }
      }
    }
    return null;
  }

  Placement move(Placement c, double dx, double dy) {
    final edge = _margin + border;
    return (
      art: c.art,
      x: (c.x + dx).clamp(edge, 210 - edge - c.art.width),
      y: (c.y + dy).clamp(edge, 297 - edge - c.art.height),
    );
  }

  static const _epsilon = 1e-8;

  bool overlaps(Placement a, Placement b) =>
      a.x < b.x + b.art.width + 2 * border - _epsilon &&
      b.x < a.x + a.art.width + 2 * border - _epsilon &&
      a.y < b.y + b.art.height + 2 * border - _epsilon &&
      b.y < a.y + a.art.height + 2 * border - _epsilon;

  bool hasOverlap(List<Placement> cells) {
    for (var i = 0; i < cells.length; i++) {
      for (var j = 0; j < i; j++) {
        if (overlaps(cells[i], cells[j])) return true;
      }
    }
    return false;
  }
}

typedef StickerPaths = List<List<Point<double>>>;

// Freeze absolute A4 coordinates once, including manual moves and duplicates.
class StickerSnapshot {
  StickerSnapshot(List<Placement> cells, {this.printLines = false})
    : _cells = List.unmodifiable(cells),
      paths = List.unmodifiable([
        for (final c in cells)
          List<Point<double>>.unmodifiable([
            for (final p in c.art.outline) Point(c.x + p.x, c.y + p.y),
          ]),
      ]);

  final List<Placement> _cells;
  final StickerPaths paths;
  final bool printLines;

  String get svg => _svg(paths);
  Future<Uint8List> printPdf(bool registration) =>
      _pdf(_cells, lines: printLines ? svg : null, registration: registration);
}

Future<Uint8List> stickerPdf(
  List<Placement> cells, {
  bool lines = false,
  bool registration = false,
}) {
  return _pdf(
    cells,
    lines: lines ? stickerSvg(cells) : null,
    registration: registration,
  );
}

Future<Uint8List> _pdf(
  List<Placement> cells, {
  String? lines,
  required bool registration,
}) {
  final doc = pw.Document();
  const mm = PdfPageFormat.mm;
  final images = <Uint8List, pw.MemoryImage>{};
  doc.addPage(
    pw.Page(
      pageFormat: PdfPageFormat.a4,
      margin: pw.EdgeInsets.zero,
      build: (_) => pw.Stack(
        fit: pw.StackFit.expand,
        children: [
          for (final c in cells)
            pw.Positioned(
              left: c.x * mm,
              top: c.y * mm,
              child: pw.Image(
                images.putIfAbsent(c.art.png, () => pw.MemoryImage(c.art.png)),
                width: c.art.width * mm,
                height: c.art.height * mm,
                fit: pw.BoxFit.fill,
              ),
            ),
          if (registration)
            for (final (x, y, w, h) in registrationRects)
              pw.Positioned(
                left: x * mm,
                top: y * mm,
                child: pw.Container(
                  width: w * mm,
                  height: h * mm,
                  color: PdfColors.black,
                ),
              ),
          if (lines != null)
            pw.SvgImage(
              svg: lines,
              width: PdfPageFormat.a4.width,
              height: PdfPageFormat.a4.height,
            ),
        ],
      ),
    ),
  );
  return doc.save();
}

String stickerSvg(List<Placement> cells) => StickerSnapshot(cells).svg;

String _svg(StickerPaths paths) {
  final svg = StringBuffer(
    '<svg xmlns="http://www.w3.org/2000/svg" width="210mm" height="297mm" viewBox="0 0 210 297" fill="none" stroke="red" stroke-width="0.1">',
  );
  for (final path in paths) {
    final points = path.map(
      (p) => '${p.x.toStringAsFixed(3)},${p.y.toStringAsFixed(3)}',
    );
    svg.write('<path d="M${points.join(' L')} Z"/>');
  }
  return (svg..write('</svg>')).toString();
}

Future<Uint8List> stickerArchive(List<Placement> cells) async {
  final archive = Archive()
    ..addFile(ArchiveFile.bytes('print.pdf', await stickerPdf(cells)))
    ..addFile(ArchiveFile.string('cut.svg', stickerSvg(cells)));
  return ZipEncoder().encodeBytes(archive);
}
