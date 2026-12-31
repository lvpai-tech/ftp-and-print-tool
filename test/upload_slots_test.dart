import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:lvpai_ftp_client/auto_upload/upload_slots.dart';

void main() {
  test('预扫积压时入队和卡照识别可以推进，两类任务轮流按各自顺序执行', () async {
    final slots = UploadSlots(1);
    final release = Completer<void>();
    final first = slots.runPrecheck(() => release.future);
    final order = <String>[];
    final jobs = [
      for (var i = 1; i <= 100; i++)
        slots.runPrecheck(() async => order.add('预扫$i')),
      slots.run(() async => order.add('入队')),
      slots.run(() async => order.add('识别')),
    ];

    expect(order, isEmpty);
    release.complete();
    await Future.wait([first, ...jobs]);
    expect(order.take(4), ['入队', '预扫1', '识别', '预扫2']);
    expect(order.skip(4), [for (var i = 3; i <= 100; i++) '预扫$i']);
  });

  test('两类任务共用并发上限，异常释放名额，普通任务保持先到先得', () async {
    final slots = UploadSlots(2);
    final release = Completer<void>();
    final active = slots.run(() => release.future);
    final failed = slots.runPrecheck(() async => throw StateError('预扫失败'));
    final order = <int>[];
    final pending = [
      for (var i = 1; i <= 3; i++) slots.run(() async => order.add(i)),
    ];
    expect(order, isEmpty);
    await expectLater(failed, throwsStateError);
    await Future.wait(pending);
    expect(order, [1, 2, 3]);
    release.complete();
    await active;
  });
}
