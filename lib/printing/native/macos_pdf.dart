import 'dart:ffi';

import 'package:ffi/ffi.dart';

import '../pickup_cards/layout.dart';

final class _Rect extends Struct {
  @Double()
  external double x;
  @Double()
  external double y;
  @Double()
  external double width;
  @Double()
  external double height;
}

final _coreGraphics = DynamicLibrary.open(
  '/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics',
);
final _openFile = _coreGraphics
    .lookupFunction<
      Pointer<Void> Function(Pointer<Utf8>),
      Pointer<Void> Function(Pointer<Utf8>)
    >('CGDataProviderCreateWithFilename');
final _openDocument = _coreGraphics
    .lookupFunction<
      Pointer<Void> Function(Pointer<Void>),
      Pointer<Void> Function(Pointer<Void>)
    >('CGPDFDocumentCreateWithProvider');
final _releaseProvider = _coreGraphics
    .lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>(
      'CGDataProviderRelease',
    );
final _releaseDocument = _coreGraphics
    .lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>(
      'CGPDFDocumentRelease',
    );
final _pageCount = _coreGraphics
    .lookupFunction<Size Function(Pointer<Void>), int Function(Pointer<Void>)>(
      'CGPDFDocumentGetNumberOfPages',
    );
final _pageAt = _coreGraphics
    .lookupFunction<
      Pointer<Void> Function(Pointer<Void>, Size),
      Pointer<Void> Function(Pointer<Void>, int)
    >('CGPDFDocumentGetPage');
final _pageBox = _coreGraphics
    .lookupFunction<
      _Rect Function(Pointer<Void>, Int32),
      _Rect Function(Pointer<Void>, int)
    >('CGPDFPageGetBoxRect');
final _rotation = _coreGraphics
    .lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>(
      'CGPDFPageGetRotationAngle',
    );

bool macPickupPdfMatches(String filename, PickupPaper paper) {
  final path = filename.toNativeUtf8();
  final provider = _openFile(path);
  malloc.free(path);
  if (provider == nullptr) return false;
  final document = _openDocument(provider);
  _releaseProvider(provider);
  if (document == nullptr) return false;
  try {
    final count = _pageCount(document);
    if (count < 1 || count > 500) return false;
    const pointsToMm = 25.4 / 72;
    const toleranceMm = 0.254; // Match the Windows PDF check.
    for (var index = 1; index <= count; index++) {
      final page = _pageAt(document, index);
      if (page == nullptr) return false;
      final rotated = _rotation(page) % 180 != 0;
      // CUPS may render the crop box. Both it and the physical page must fit.
      for (final box in [0, 1]) {
        final rect = _pageBox(page, box); // MediaBox, CropBox.
        final width = rotated ? rect.height : rect.width;
        final height = rotated ? rect.width : rect.height;
        if (!width.isFinite ||
            !height.isFinite ||
            (width * pointsToMm - paper.width).abs() > toleranceMm ||
            (height * pointsToMm - paper.height).abs() > toleranceMm) {
          return false;
        }
      }
    }
    return true;
  } finally {
    _releaseDocument(document);
  }
}

final class _Transform extends Struct {
  @Double()
  external double a;
  @Double()
  external double b;
  @Double()
  external double c;
  @Double()
  external double d;
  @Double()
  external double tx;
  @Double()
  external double ty;
}

final _graySpace = _coreGraphics
    .lookupFunction<Pointer<Void> Function(), Pointer<Void> Function()>(
      'CGColorSpaceCreateDeviceGray',
    );
final _releaseColor = _coreGraphics
    .lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>(
      'CGColorSpaceRelease',
    );
final _bitmap = _coreGraphics
    .lookupFunction<
      Pointer<Void> Function(
        Pointer<Uint8>,
        Size,
        Size,
        Size,
        Size,
        Pointer<Void>,
        Uint32,
      ),
      Pointer<Void> Function(
        Pointer<Uint8>,
        int,
        int,
        int,
        int,
        Pointer<Void>,
        int,
      )
    >('CGBitmapContextCreate');
final _releaseContext = _coreGraphics
    .lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>(
      'CGContextRelease',
    );
final _drawingTransform = _coreGraphics
    .lookupFunction<
      _Transform Function(Pointer<Void>, Int32, _Rect, Int32, Bool),
      _Transform Function(Pointer<Void>, int, _Rect, int, bool)
    >('CGPDFPageGetDrawingTransform');
final _concat = _coreGraphics
    .lookupFunction<
      Void Function(Pointer<Void>, _Transform),
      void Function(Pointer<Void>, _Transform)
    >('CGContextConcatCTM');
final _scale = _coreGraphics
    .lookupFunction<
      Void Function(Pointer<Void>, Double, Double),
      void Function(Pointer<Void>, double, double)
    >('CGContextScaleCTM');
final _draw = _coreGraphics
    .lookupFunction<
      Void Function(Pointer<Void>, Pointer<Void>),
      void Function(Pointer<Void>, Pointer<Void>)
    >('CGContextDrawPDFPage');

/// Renders each page to an 8-bit grayscale buffer, in top-to-bottom row order.
void macPickupPdfRaster(
  String filename,
  int width,
  int height,
  PickupPaper paper,
  void Function(Pointer<Uint8>, int) write,
) {
  final path = filename.toNativeUtf8();
  final provider = _openFile(path);
  malloc.free(path);
  if (provider == nullptr) throw StateError('无法打开取片卡 PDF');
  final document = _openDocument(provider);
  _releaseProvider(provider);
  if (document == nullptr) throw StateError('无法解析取片卡 PDF');
  final gray = _graySpace();
  final bounds = calloc<_Rect>();
  final stride = (width + 15) & ~15;
  final pixels = calloc<Uint8>(stride * height);
  try {
    if (gray == nullptr) throw StateError('无法初始化取片卡灰度颜色空间');
    bounds.ref
      ..width = paper.width * 72 / 25.4
      ..height = paper.height * 72 / 25.4;
    for (var index = 1; index <= _pageCount(document); index++) {
      final page = _pageAt(document, index);
      if (page == nullptr) throw StateError('无法读取取片卡第 $index 页');
      pixels.asTypedList(stride * height).fillRange(0, stride * height, 255);
      final context = _bitmap(pixels, width, height, 8, stride, gray, 0);
      if (context == nullptr) throw StateError('无法初始化取片卡位图');
      try {
        _scale(context, width / bounds.ref.width, height / bounds.ref.height);
        _concat(context, _drawingTransform(page, 1, bounds.ref, 0, false));
        _draw(context, page);
        write(pixels, stride);
      } finally {
        _releaseContext(context);
      }
    }
  } finally {
    calloc.free(pixels);
    calloc.free(bounds);
    if (gray != nullptr) _releaseColor(gray);
    _releaseDocument(document);
  }
}
