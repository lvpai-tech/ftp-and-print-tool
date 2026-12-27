import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:lvpai_ftp_client/manual_batch/card_decoder.dart';

import 'support/card_photo.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('方向正常复用原像素，八种 EXIF 方向与原识别结果一致', () {
    final source = img.Image(width: 3, height: 2);
    source.setPixelRgb(0, 0, 255, 0, 0);
    source.setPixelRgb(2, 1, 0, 255, 0);
    expect(orientCardPhoto(source), same(source));
    for (var orientation = 1; orientation <= 8; orientation++) {
      source.exif.imageIfd.orientation = orientation;
      final expected = img.bakeOrientation(source);
      final actual = orientCardPhoto(source);
      if (orientation == 1) expect(actual, same(source));
      expect((actual.width, actual.height), (expected.width, expected.height));
      expect(actual.getBytes(), expected.getBytes());
    }
  });

  test('预扫异常不能当作无条码命中，正式识别失败仍允许上传', () async {
    final broken = Uint8List.fromList([1, 2, 3]);
    await expectLater(
      decodeEndingBarcodeBytes(broken, throwOnError: true),
      throwsA(anything),
    );
    expect(await decodeEndingBarcodeBytes(broken), isNull);
  });

  test('真实Code128识别，普通游客照无条码仍保留', () async {
    final root = await Directory.systemTemp.createTemp('card-decoder-');
    addTearDown(() => root.delete(recursive: true));
    final end = await photo(root, 'end', secret: 'TEST00002522');
    expect(await decodeCard(end), 'TEST00002522');
    expect(await decodeCard(await photo(root, 'visitor')), isNull);
    expect(cardSecret('2522'), isNull);
    expect(
      cardSecret('https://test.invalid/?qrSecret=TEST00002522'),
      'TEST00002522',
    );
  });
}
