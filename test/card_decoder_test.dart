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

  test('从快照路径预扫能读到同一卡号，区分文件缺失与解码失败', () async {
    final root = await Directory.systemTemp.createTemp('card-snapshot-');
    addTearDown(() => root.delete(recursive: true));
    const secret = 'TEST00002522';
    final file = await photo(root, 'end', secret: secret);
    expect(await decodeEndingBarcode(file, throwOnError: true), secret);
    await file.writeAsBytes([1, 2, 3]);
    await expectLater(
      decodeEndingBarcode(file, throwOnError: true),
      throwsA(isA<Error>()),
    );
    expect(await decodeEndingBarcode(file), isNull);
    await file.delete();
    await expectLater(
      decodeEndingBarcode(file),
      throwsA(isA<FileSystemException>()),
    );
  });

  test('自动预扫在四个方向都能识别同一张卡，支持高位深和调色板', () async {
    final root = await Directory.systemTemp.createTemp('card-rotation-');
    addTearDown(() => root.delete(recursive: true));
    const secret = 'TEST00002522';
    final file = await photo(root, 'end', secret: secret);
    final source = img.decodePng(await file.readAsBytes())!;
    for (final angle in [0, 90, 180, 270]) {
      final rotated = img.copyRotate(source, angle: angle);
      for (final image in [
        rotated,
        rotated.convert(format: img.Format.uint16),
        rotated.convert(withPalette: true),
      ]) {
        expect(
          decodeCardBytes(img.encodePng(image), barcodeOnly: true),
          secret,
          reason: '方向 $angle，格式 ${image.format}，调色板 ${image.hasPalette}',
        );
      }
    }
  });

  test('四向扫描保留只在反向底部取到的条码行', () async {
    final root = await Directory.systemTemp.createTemp('card-line-');
    addTearDown(() => root.delete(recursive: true));
    const secret = 'TEST00002522';
    final file = await photo(root, 'end', secret: secret);
    final source = img.decodePng(await file.readAsBytes())!;
    final image = img.Image(width: 801, height: 960);
    img.fill(image, color: img.ColorRgb8(255, 255, 255));
    // 正向底部不含第 80 行，全幅从中线每隔三行扫描也会错过它。
    for (var x = 0; x < source.width; x++) {
      image.setPixel(x, 80, source.getPixel(x, 180));
    }
    for (final angle in [0, 270]) {
      final bytes = img.encodePng(img.copyRotate(image, angle: angle));
      expect(decodeCardBytes(bytes, barcodeOnly: true), secret);
    }
  });

  test('多条码保持先底部后全图，非业务条码仍按原顺序处理', () async {
    final root = await Directory.systemTemp.createTemp('card-order-');
    addTearDown(() => root.delete(recursive: true));
    final image = img.Image(width: 800, height: 600);
    img.fill(image, color: img.ColorRgb8(255, 255, 255));
    Future<void> place(String code, int y) async {
      final file = await photo(root, code, secret: code);
      final source = img.decodePng(await file.readAsBytes())!;
      img.compositeImage(
        image,
        source,
        srcY: 110,
        srcH: 160,
        dstY: y,
        dstH: 160,
      );
    }

    await place('TEST00002521', 208);
    await place('TEST00002522', 400);
    expect(
      decodeCardBytes(img.encodePng(image), barcodeOnly: true),
      'TEST00002522',
    );
    await place('OTHER', 400);
    expect(
      decodeCardBytes(img.encodePng(image), barcodeOnly: true),
      'TEST00002521',
    );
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
