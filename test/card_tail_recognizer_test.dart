import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lvpai_ftp_client/auto_upload/automatic_card_ocr.dart';
import 'package:lvpai_ftp_client/auto_upload/folder_uploader.dart';
import 'package:lvpai_ftp_client/auto_upload/pickup_card_detector.dart';
import 'package:lvpai_ftp_client/manual_batch/card_tail_recognizer.dart';
import 'package:path/path.dart' as p;

void main() {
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
      recognize: (_) async {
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
