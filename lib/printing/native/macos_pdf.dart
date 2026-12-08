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
