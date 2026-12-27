import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:image/image.dart' as img;
import 'package:zxing_lib/zxing.dart';
import 'package:zxing_lib/common.dart';

/// 只在本机识别业务 Code128/二维码；识别结果只是分组建议，不能触发上传。
Future<String?> decodeCard(File file) async =>
    compute(decodeCardBytes, await file.readAsBytes());

Future<String?> decodeEndingBarcode(File file) async =>
    decodeEndingBarcodeBytes(await file.readAsBytes());

Future<String?> decodeEndingBarcodeBytes(
  Uint8List bytes, {
  bool throwOnError = false,
}) async {
  try {
    return await compute(_decodeEndingBarcode, bytes);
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
  for (final angle in [0, 90, 180, 270]) {
    final rotated = angle == 0 ? image : img.copyRotate(image, angle: angle);
    // 两个扫码区域都延伸到图底，直接共用这一方向的灰度行。
    final gray = Uint8List(rotated.width * rotated.height);
    var offset = 0;
    for (final pixel in rotated) {
      // 沿用原 RGB 打包和取低 8 位的规则，包括高位深 PNG。
      final rgb =
          (pixel.r.toInt() << 16) | (pixel.g.toInt() << 8) | pixel.b.toInt();
      gray[offset++] = RGBLuminanceSource.getLuminance(
        (rgb >> 16) & 255,
        (rgb >> 8) & 255,
        rgb & 255,
      );
    }
    for (final top in [0.55, 0.0]) {
      final y = (rotated.height * top).floor();
      final source = RGBLuminanceSource.orig(
        rotated.width,
        rotated.height - y,
        Uint8List.sublistView(gray, y * rotated.width),
      );
      final bitmap = BinaryBitmap(HybridBinarizer(source));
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
      } on ReaderException {
        // 正常游客照没有业务条码，保留照片，等待摄影师选择结束照。
      }
    }
  }
  return null;
}
