import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:lvpai_ftp_client/runtime_reporter.dart';

void main() {
  test('切换取片点只结束旧打印档案，不下线拍摄点', () async {
    final sent = <RuntimeBody>[];
    var token = 'old';
    final reporter = RuntimeReporter(
      () => {
        'scenicId': '1',
        'stations': [
          {'id': '1'},
        ],
        'print': {'token': token},
      },
      (body) async => sent.add(body),
    );
    await reporter.tick();
    token = 'new';
    await reporter.tick();
    expect(sent, hasLength(3));
    expect(sent[1]['stations'], isEmpty);
    expect(sent[1]['stopped'], isTrue);
    expect((sent.last['print'] as Map)['token'], 'new');
    reporter.dispose();
  });

  test('状态去重、进度限频、重要变化与心跳共用递增序号', () async {
    int t = 0, pending = 0;
    bool listening = false;
    final sent = <RuntimeBody>[];
    final reporter = RuntimeReporter(
      () => {'pending': pending, 'listening': listening},
      (body) async => sent.add(body),
      elapsed: () => t,
    );
    await reporter.tick();
    t = 3000;
    pending++;
    await reporter.tick();
    expect(sent, hasLength(1));
    t = 6000;
    await reporter.tick();
    t = 9000;
    listening = true;
    await reporter.tick();
    t = 18000;
    await reporter.tick();
    expect(sent, hasLength(3));
    t = 39000;
    await reporter.tick();
    await reporter.stop();
    reporter.dispose();
    await reporter.tick();
    expect(sent.map((e) => e['sequence']), [1, 2, 3, 4, 5]);
    expect(sent.last['stopped'], true);
    expect(sent.map((e) => e['session']).toSet(), hasLength(1));
  });

  test('退出和慢请求相遇时串行结束完整主机并保留打印档案', () async {
    final gate = Completer<void>();
    final sent = <RuntimeBody>[];
    bool locked = false;
    final reporter = RuntimeReporter(
      () => locked
          ? null
          : {
              'scenicId': '1',
              'host': {'kind': 'DESKTOP', 'mode': 'FOREGROUND'},
              'print': {'token': 'print'},
              'stations': [],
            },
      (body) async {
        sent.add(body);
        await gate.future;
      },
    );
    final first = reporter.tick();
    locked = true;
    final ending = reporter.stop();
    gate.complete();
    await first;
    await ending;
    expect(sent, hasLength(2));
    expect(sent.last['host'], sent.first['host']);
    expect(sent.last['print'], sent.first['print']);
    expect(sent.last['stopped'], true);
    reporter.dispose();
  });

  test('慢请求不重叠，失败退避后只提交最新状态', () async {
    final gate = Completer<void>();
    int t = 0;
    final sent = <RuntimeBody>[];
    final reporter = RuntimeReporter(() => {'pending': t}, (body) async {
      sent.add(body);
      if (sent.length == 1) await gate.future;
    }, elapsed: () => t);
    final first = reporter.tick();
    t = 3000;
    await reporter.tick();
    gate.completeError(StateError('断网'));
    await first;
    t = 6000;
    await reporter.tick();
    expect(sent, hasLength(1));
    t = 15000;
    await reporter.tick();
    expect(sent.last['pending'], 15000);
    expect(sent, hasLength(2));
    reporter.dispose();
  });
}
