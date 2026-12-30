import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:lvpai_ftp_client/auto_upload/automatic_card_ocr.dart';
import 'package:lvpai_ftp_client/auto_upload/folder_uploader.dart';
import 'package:lvpai_ftp_client/auto_upload/pickup_card_detector.dart';
import 'package:lvpai_ftp_client/manual_batch/card_tail_recognizer.dart';
import 'package:lvpai_ftp_client/manual_batch/printed_card_regions.dart';
import 'package:path/path.dart' as p;

import 'support/card_photo.dart' as samples;

void main() {
  test('A08 相邻选区漏掉前缀开头时保留实际读到的完整印刷号', () {
    const readings = ['HJZX-444', 'HJZX-444337', 'JZX-444337', 'HJZX-444337'];
    final resolve = CardTailRecognizer.resolvePrintedMark;
    expect(resolve(readings), 'HJZX-444337');
    expect(resolve(['zx-012345', 'JZX-012345', 'HJZX-012345']), 'HJZX-012345');
    expect(resolve(['HJZX-012345', 'ZX-012345']), 'HJZX-012345');
    expect(resolve(['HX-000006', 'JZ-000006', 'HJZX-000006']), 'HJZX-000006');
    expect(resolve(['JZX-000006', 'JZX-000006']), 'JZX-000006');
    expect(resolve(['HJZX-444337', 'HJZ-444337']), 'HJZX-444337');
    expect(resolve(['TEST-012345', 'TEST-012345']), 'TEST-012345');
  });

  test('不同尾号或不兼容的前缀仍冲突，不以多数票覆盖，单次读数不能归批', () {
    final resolve = CardTailRecognizer.resolvePrintedMark;
    const conflict = CardTailRecognizer.ambiguousPrintedMark;
    const mark = 'HJZX-444337';
    expect(resolve([mark, mark, 'JZX-444338']), conflict);
    expect(resolve(['JZX-444337', mark, 'BJZX-444337']), conflict);
    expect(resolve([mark, 'HZJ-444337']), conflict);
    expect(resolve([mark, 'HH-444337']), conflict);
    expect(resolve(['HX-000006', 'JZ-000006']), conflict);
    expect(resolve([null, '444337', 'HJ2X-444337', mark]), isNull);
  });

  test('任一图案达标就标为卡照，分数须乘以物体置信度', () {
    final output = List<double>.filled(2100 * 7, 0);
    output[4] = .5;
    output[5] = .59;
    output[6] = .59;
    expect(hasPickupCardMarker(output), isFalse);
    output[5] = .60;
    expect(hasPickupCardMarker(output), isTrue);
    output[5] = 0;
    output[6] = .60;
    expect(hasPickupCardMarker(output), isTrue);
    expect(() => hasPickupCardMarker([]), throwsStateError);
  });

  test('CTC keeps leading zero and blank-separated repeated digits', () {
    const labels = ['', '0', '5', 'X'];
    List<double> scores(List<int> sequence, {double confidence = 0.99}) => [
      for (final winner in sequence)
        for (var index = 0; index < labels.length; index++)
          index == winner ? confidence : 0.0,
    ];
    expect(
      decodeCardTail(scores([1, 1, 0, 2, 0, 2, 1, 2, 1]), labels),
      '055050',
    );
    expect(decodeCardTail(scores([1, 2, 1, 2, 1, 2]), labels), '050505');
    expect(decodeCardTail(scores([1, 2, 1, 2]), labels), isNull);
    expect(decodeCardTail(scores([1, 2, 1, 2, 1]), labels), isNull);
    expect(decodeCardTail(scores([1, 2, 0, 2, 3]), labels), isNull);
    expect(
      decodeCardTail(scores([1, 2, 1, 2, 1, 2], confidence: 0.6), labels),
      isNull,
    );
    expect(decodeCardTail(scores([1, 2, 2, 1]), labels), isNull);
  });

  test('整图识别保留卡面前缀之后的六位尾号', () {
    final labels = ['', ...'HJZX-0123456789'.split('')];
    final text = 'HJZX-012345';
    final scores = [
      for (final character in text.split(''))
        for (final label in labels) label == character ? .99 : 0.0,
    ];
    expect(decodeCardTail(scores, labels, wholeImage: true), '012345');
    expect(decodeCardTail(scores, labels), isNull);
  });

  test('遮住全部条纹时，四种方向均有至少两个正向号码选区', () {
    final photo = img.Image(width: 480, height: 270)
      ..clear(img.ColorRgb8(240, 240, 240));
    expect(printedTextRegions(photo), isEmpty);
    img.drawString(
      photo,
      'ABCD-012345',
      font: img.arial24,
      x: 120,
      y: 170,
      color: img.ColorRgb8(20, 20, 20),
    );
    for (final angle in [0, 90, 180, 270]) {
      final rotated = img.copyRotate(photo, angle: angle);
      final regions = printedTextRegions(rotated);
      final upright = regions.where((r) => (r.angle + angle) % 360 == 0);
      expect(
        upright.map((r) => r.region).toSet().length,
        greaterThanOrEqualTo(2),
        reason: 'rotation $angle',
      );
      for (final line in upright) {
        expect(line.region.left, greaterThanOrEqualTo(0));
        expect(line.region.top, greaterThanOrEqualTo(0));
        expect(line.region.right, lessThanOrEqualTo(1));
        expect(line.region.bottom, lessThanOrEqualTo(1));
      }
    }
  });

  test('低对比度印刷行增强后可定位，重试最多处理三个文本行', () {
    final photo = img.Image(width: 480, height: 270)
      ..clear(img.ColorRgb8(220, 220, 220));
    img.drawString(
      photo,
      'ABCD-012345',
      font: img.arial24,
      x: 120,
      y: 170,
      color: img.ColorRgb8(150, 150, 150),
    );
    expect(printedTextRegions(photo), isEmpty);
    final regions = printedTextRegions(
      enhancePrintedText(photo),
      extendPrefix: true,
    );
    expect(regions.where((r) => r.angle == 0).length, greaterThanOrEqualTo(2));
    expect(regions.length, lessThanOrEqualTo(18));
  });

  test('仅卡照证据不足时重试一次，冲突不覆盖，不能跨轮凑票', () async {
    const a = 'HJZX-444337', b = 'HJZX-444338';
    var retries = 0;
    Future<String?> scan(
      List<String> first,
      List<String> second, {
      bool card = true,
    }) => CardTailRecognizer.resolveWithRetry(
      first,
      cardPhoto: card,
      retry: () async {
        retries++;
        return second;
      },
    );
    expect(await scan([], [a, a], card: false), isNull);
    expect(await scan([a, a], [b, b]), a);
    expect(await scan([a, b], [a, a]), CardTailRecognizer.ambiguousPrintedMark);
    expect(retries, 0);
    expect(await scan([], [a, 'JZX-444337']), a);
    expect(retries, 1);
    expect(await scan([a], [a]), isNull);
    expect(await scan([b], [a, a]), CardTailRecognizer.ambiguousPrintedMark);
    expect(await scan([], [a, b]), CardTailRecognizer.ambiguousPrintedMark);
    expect(retries, 4);
  });

  test('复用预扫未命中只跳过条码，仍执行卡照检测和数字 OCR', () async {
    final dir = await Directory.systemTemp.createTemp('ocr-barcode-');
    addTearDown(() => dir.delete(recursive: true));
    // 用可识别的条码验证两个分支确实绕过或调用了扫码器。
    final file = await samples.photo(dir, 'card', secret: 'ABCD12345678');
    final calls = <String>[];
    final scanner = AutomaticCardOcr(
      detectCardPhoto: (_) async {
        calls.add('detect');
        return true;
      },
      recognize: (_, {required cardPhoto}) async {
        calls.add('ocr:$cardPhoto');
        return null;
      },
    );
    await scanner.scan(file);
    expect(calls, isEmpty);
    await scanner.scan(file, barcodeNotFound: true);
    expect(calls, ['detect', 'ocr:true']);
  });

  test('只有卡照启用四向扫描，重试复用已保存的检测结果', () async {
    final dir = await Directory.systemTemp.createTemp('ocr-orientation-');
    final file = File(p.join(dir.path, 'photo.jpg'));
    await file.writeAsBytes([0, 1, 2]);
    addTearDown(() async {
      await file.delete();
      await dir.delete();
    });
    final scans = <bool>[];
    var detections = 0;
    final scanner = AutomaticCardOcr(
      detectCardPhoto: (_) async => ++detections == 1,
      recognize: (_, {required cardPhoto}) async {
        scans.add(cardPhoto);
        return null;
      },
    );
    await scanner.scan(file);
    await scanner.scan(file);
    await scanner.scan(file, detectedCardPhoto: true);
    await scanner.scan(file, detectedCardPhoto: false);
    expect(detections, 2);
    expect(scans, [true, false, true, false]);
  });

  test('自动 OCR 优先保留条码结果，运行失败时退避且恢复后清零', () async {
    final directory = await Directory.systemTemp.createTemp(
      'printed-card-ocr-',
    );
    final photo = File(p.join(directory.path, 'photo.jpg'));
    await photo.writeAsBytes([0, 1, 2]);
    addTearDown(() async {
      await photo.delete();
      await directory.delete();
    });
    var now = DateTime.utc(2026, 12, 10);
    var calls = 0;
    var detectorCalls = 0;
    var fail = true;
    final scanner = AutomaticCardOcr(
      clock: () => now,
      detectCardPhoto: (_) async {
        detectorCalls++;
        return true;
      },
      recognize: (_, {required cardPhoto}) async {
        calls++;
        if (fail) throw StateError('runtime unavailable');
        return 'ZJJWLY-730562';
      },
    );
    expect(
      (await scanner.scan(photo, barcodeAlreadyReported: true)).unavailable,
      isFalse,
    );
    expect(calls, 0);
    expect(detectorCalls, 0);
    for (final seconds in [30, 120, 300, 300]) {
      final result = await scanner.scan(photo);
      expect(result.failed, isTrue);
      expect(result.cardPhoto, isTrue);
      final callsBeforeWait = calls;
      now = now.add(Duration(seconds: seconds - 1));
      expect((await scanner.scan(photo)).unavailable, isTrue);
      expect(calls, callsBeforeWait);
      now = now.add(const Duration(seconds: 1));
    }
    fail = false;
    expect((await scanner.scan(photo)).mark, 'ZJJWLY-730562');
    fail = true;
    expect((await scanner.scan(photo)).failed, isTrue);
    now = now.add(const Duration(seconds: 30));
    expect((await scanner.scan(photo)).failed, isTrue);
  });

  test(
    'auto queue reviews the snapshot or the same original after upload',
    () async {
      final folder = await Directory.systemTemp.createTemp('card-tail-review-');
      addTearDown(() => folder.delete(recursive: true));
      final source = File(p.join(folder.path, 'source.png'));
      final snapshot = File(p.join(folder.path, 'snapshot.png'));
      final bytes = [1, 2, 3];
      await source.writeAsBytes([4, 5, 6]);
      await snapshot.writeAsBytes(bytes);
      final job = AutoJob(
        id: 'id',
        source: source.path,
        relative: 'source.png',
        signature: 'signature',
        digest: sha256.convert(bytes).toString(),
        snapshot: snapshot.path,
        printedCardScanned: true,
        printedCardMark: 'ZJJWLY-730562',
        detectedCardPhoto: true,
      );
      final restored = AutoJob.fromJson(job.toJson());
      expect(restored.printedCardScanned, isTrue);
      expect(restored.printedCardMark, 'ZJJWLY-730562');
      expect(restored.detectedCardPhoto, isTrue);
      expect(
        AutoJob.fromJson(job.toJson()..remove('detectedCardPhoto'))
            .detectedCardPhoto,
        isNull,
      );
      expect(await job.readPhotoForReview(), bytes);
      await snapshot.delete();
      await expectLater(job.readPhotoForReview(), throwsStateError);
      await source.writeAsBytes(bytes);
      expect(await job.readPhotoForReview(), bytes);
    },
  );
}
