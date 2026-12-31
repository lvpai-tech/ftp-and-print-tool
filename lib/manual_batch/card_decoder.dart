import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:image/image.dart' as img;
import 'package:zxing_lib/zxing.dart';
import 'package:zxing_lib/common.dart';

/// 只在本机识别业务 Code128/二维码；识别结果只是分组建议，不能触发上传。
Future<String?> decodeCard(File file) async =>
    compute(decodeCardBytes, await file.readAsBytes());

// 快照在识别完成前不会被更改或移除。只传路径，避免跨 isolate 复制整张照片。
Future<String?> decodeEndingBarcode(File file, {bool throwOnError = false}) =>
    _endingResult(compute(_readEndingBarcode, file.path), throwOnError);

String? _readEndingBarcode(String path) =>
    _decodeEndingBarcode(File(path).readAsBytesSync());

Future<String?> decodeEndingBarcodeBytes(
  Uint8List bytes, {
  bool throwOnError = false,
}) => _endingResult(compute(_decodeEndingBarcode, bytes), throwOnError);

Future<String?> _endingResult(Future<String?> result, bool throwOnError) async {
  try {
    return await result;
  } on FileSystemException {
    rethrow;
  } catch (_) {
    if (throwOnError) rethrow;
    // 结束照识别是上传提示，交给服务端按收到的照片归集。
    return null;
  }
}

String? _decodeEndingBarcode(Uint8List bytes) =>
    decodeCardBytes(bytes, barcodeOnly: true);

/// 识别独占刚解码的图片，方向正常时无需让 bakeOrientation 复制整幅像素。
img.Image orientCardPhoto(img.Image photo) {
  final exif = photo.exif.imageIfd;
  if (!exif.hasOrientation || exif.orientation == 1) return photo;
  return img.bakeOrientation(photo);
}

String? cardSecret(String raw) {
  final query = Uri.tryParse(raw)?.queryParameters['qrSecret'];
  final value = (query ?? raw).trim().toUpperCase();
  return RegExp(r'^[A-Z0-9]{12}$').hasMatch(value) ? value : null;
}

String? decodeCardBytes(Uint8List bytes, {bool barcodeOnly = false}) {
  var image = img.decodeImage(bytes);
  if (image == null) throw StateError('照片无法解码，请检查文件是否完整');
  image = orientCardPhoto(image);
  if (image.width > 1800 || image.height > 1800) {
    image = img.copyResize(
      image,
      width: image.width >= image.height ? 1800 : null,
      height: image.height > image.width ? 1800 : null,
    );
  }
  var width = image.width;
  var height = image.height;
  var gray = _grayscale(image);
  // 直角旋转只改变像素位置。灰度只算一次，未命中时才转到下个方向。
  Uint8List? scratch;
  final checked = barcodeOnly ? [Uint8List(height), Uint8List(width)] : null;
  for (var turn = 0; turn < 4; turn++) {
    if (turn > 0) {
      final next = scratch ?? Uint8List(gray.length);
      _rotateClockwise(gray, next, width, height);
      scratch = gray;
      gray = next;
      (width, height) = (height, width);
    }
    final rows = checked?[turn % 2];
    for (final top in [0.55, 0.0]) {
      final y = (height * top).floor();
      final source = RGBLuminanceSource.orig(
        width,
        height - y,
        Uint8List.sublistView(gray, y * width),
      );
      final bitmap = BinaryBitmap(
        rows == null
            ? HybridBinarizer(source)
            : _Code128Binarizer(source, rows, y, turn >= 2),
      );
      try {
        final result = MultiFormatReader().decode(
          bitmap,
          DecodeHint(
            tryHarder: true,
            possibleFormats: [
              BarcodeFormat.code128,
              if (!barcodeOnly) BarcodeFormat.qrCode,
            ],
          ),
        );
        final secret = cardSecret(result.text);
        if (secret != null) return secret;
        // 读到了非业务条码，不能把命中行当成未命中，否则会改变多卡选择顺序。
        rows?.fillRange(0, rows.length, 0);
      } on ReaderException {
        // 正常游客照没有业务条码，保留照片，等待摄影师选择结束照。
      }
    }
  }
  return null;
}

Uint8List _grayscale(img.Image image) {
  final gray = Uint8List(image.width * image.height);
  var offset = 0;
  for (final pixel in image) {
    // 沿用原 RGB 打包和取低 8 位的规则，包括高位深 PNG。
    final rgb =
        (pixel.r.toInt() << 16) | (pixel.g.toInt() << 8) | pixel.b.toInt();
    gray[offset++] = RGBLuminanceSource.getLuminance(
      (rgb >> 16) & 255,
      (rgb >> 8) & 255,
      rgb & 255,
    );
  }
  return gray;
}

void _rotateClockwise(Uint8List gray, Uint8List next, int width, int height) {
  var index = 0;
  for (var x = 0; x < width; x++) {
    for (var y = height - 1; y >= 0; y--) {
      next[index++] = gray[y * width + x];
    }
  }
}

// ZXing 对每行正反各试一次。底部与全图、相差 180° 的方向只复用同一原始行的失败结果。
class _Code128Binarizer extends HybridBinarizer {
  _Code128Binarizer(super.source, this.checked, this.top, this.reversed);

  final Uint8List checked;
  final int top;
  final bool reversed;

  @override
  BitArray getBlackRow(int y, BitArray? row) {
    final line = reversed ? checked.length - 1 - top - y : top + y;
    if (checked[line] != 0) throw NotFoundException.instance;
    checked[line] = 1;
    return super.getBlackRow(y, row);
  }
}
