import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lvpai_ftp_client/printing/print_bridge.dart';
import 'package:lvpai_ftp_client/runtime_reporter.dart';
import 'package:lvpai_ftp_client/workstation_session.dart';
import 'package:lvpai_ftp_client/workstation_account.dart';
import 'package:lvpai_ftp_client/workstation_channel.dart';

class _Account extends WorkstationAccount {
  _Account(super.origin);
  @override
  String get token => 'test';
  String? receipt;
  @override
  Future<String?> readPrintReceipt(String scope) async => receipt;
  @override
  Future<void> storePrintReceipt(String scope, String? value) async {
    receipt = value;
  }
}

void main() {
  test('握手退避独立随机，连续失败封顶一分钟', () {
    for (final (attempt, low, high) in [
      (0, 1, 14),
      (1, 5, 30),
      (2, 15, 60),
      (999, 15, 60),
    ]) {
      expect(workstationRetryDelay(attempt, (_) => 0), Duration(seconds: low));
      expect(
        workstationRetryDelay(attempt, (bound) => bound - 1),
        Duration(seconds: high),
      );
    }
  });

  for (final mobile in [false, true]) {
    test('${mobile ? '安卓' : '桌面'}断线等待握手期间按时 HTTP 续租，退出取消重连', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final account = _Account(Uri.parse('http://127.0.0.1:${server.port}'));
      final dropped = Completer<void>();
      final sockets = <WebSocket>[];
      var syncs = 0, posts = 0;
      final channel = WorkstationChannel(
        account,
        '5',
        () => syncs++,
        (state) {
          if (state == LinkState.polling && !dropped.isCompleted) {
            dropped.complete();
          }
        },
        uploadsOnly: mobile,
        jitter: (bound) => bound - 1,
      );
      addTearDown(() async {
        channel.dispose();
        await server.close(force: true);
      });
      final leases = [
        {'id': '7', 'grantId': '11', 'proof': 'b' * 64},
      ];
      final data = {
        'renewed': ['7'],
        'items': [],
        'version': 'v',
      };
      server.listen((request) async {
        if (request.method == 'POST') {
          posts++;
          expect(request.uri.path, endsWith('/scenics/5/pulse'));
          expect(jsonDecode(await utf8.decoder.bind(request).join()), {
            'leases': leases,
            if (mobile) 'uploadsOnly': true,
          });
          request.response.write(jsonEncode({'code': 200, 'data': data}));
          await request.response.close();
          return;
        }
        final socket = await WebSocketTransformer.upgrade(
          request,
          protocolSelector: (offered) => offered.single,
        );
        sockets.add(socket);
        socket.listen((message) {
          final frame = jsonDecode(message as String) as Map;
          socket.add(jsonEncode({'id': frame['id'], 'data': data}));
        });
      });
      await channel.start();
      expect((await channel.pulse(leases)).renewed, {'7'});
      await sockets.single.close();
      await dropped.future.timeout(const Duration(seconds: 2));
      expect(channel.ready, isFalse);
      expect(syncs, 1);
      final response = await channel
          .pulse(leases)
          .timeout(const Duration(seconds: 2));
      expect(response.renewed, {'7'});
      expect(posts, 1);
      expect(sockets, hasLength(1));
      channel.dispose();
      await channel.start();
      expect(sockets, hasLength(1));
    });
  }

  test('安卓复用连接、后台暂停后重新核权，只在退出时结束该会话', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final account = _Account(Uri.parse('http://127.0.0.1:${server.port}'));
    final session = WorkstationSession(
      PrintBridge(),
      account: account,
      uploadsOnly: true,
    )..scenic = (id: '5', name: '入口', code: 'A');
    final desktop = WorkstationSession(PrintBridge(), account: account)
      ..scenic = session.scenic;
    expect(runtimeBody(desktop, [])?['host'], {
      'kind': 'DESKTOP',
      'mode': 'FOREGROUND',
    });
    desktop.workspaceLocked = true;
    expect(runtimeBody(desktop, []), isNull);
    desktop.dispose();
    final reports = StreamController<Map>();
    final events = StreamIterator(reports.stream);
    final sockets = <WebSocket>[];
    addTearDown(() async {
      session.dispose();
      await events.cancel();
      await reports.close();
      for (final socket in sockets) {
        await socket.close();
      }
      await server.close(force: true);
    });
    server.listen((request) async {
      expect(request.method, 'GET');
      final socket = await WebSocketTransformer.upgrade(
        request,
        protocolSelector: (protocols) => protocols.single,
      );
      sockets.add(socket);
      socket.listen((event) {
        final frame = jsonDecode(event as String) as Map;
        final body = frame['body'] as Map;
        final pulse = frame['type'] == 'pulse';
        if (pulse) {
          expect(body['uploadsOnly'], true);
        } else {
          expect(body.containsKey('print'), isFalse);
          reports.add(body);
        }
        socket.add(
          jsonEncode({
            'id': frame['id'],
            'data': pulse
                ? {'renewed': [], 'items': [], 'version': 'v1'}
                : {'accepted': 1, 'rejected': 0},
          }),
        );
      });
    });
    session.attachRuntime(
      (mode) => runtimeBody(session, [], mode: mode),
      () async {
        final connection = session.channel!;
        await connection.pulse([]);
        session.runtimeSynced(connection);
      },
    );
    Future<Map> next() async {
      expect(await events.moveNext().timeout(const Duration(seconds: 3)), true);
      return events.current;
    }

    await session.runtimeActivity(foreground: true, active: true);
    final first = await next();
    expect(first['host'], {'kind': 'ANDROID', 'mode': 'FOREGROUND'});
    await session.runtimeActivity(foreground: false, active: true);
    expect((await next())['host']['mode'], 'BACKGROUND');
    expect(sockets, hasLength(1));
    await session.runtimeActivity(foreground: false, active: false);
    expect((await next())['host']['mode'], 'PAUSED');
    expect(session.channel, isNull);
    await session.runtimeActivity(foreground: true, active: true);
    final resumed = await next();
    expect(sockets, hasLength(2));
    expect(resumed['session'], first['session']);
    expect(resumed['sequence'], 4);
    await session.closeWorkspace();
    expect((await next())['stopped'], true);
    expect(session.channel, isNull);
  });

  test('握手被拒绝时使用 HTTP 心跳和上报，服务不可用时明确报错', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final account = _Account(Uri.parse('http://127.0.0.1:${server.port}'));
    final statuses = <LinkState>[];
    var requests = 0, unavailable = false;
    final channel = WorkstationChannel(
      account,
      '5',
      () => requests++,
      statuses.add,
    );
    addTearDown(() async {
      channel.dispose();
      await server.close(force: true);
    });
    final posts = <String>[];
    server.listen((request) async {
      await request.drain<void>();
      if (request.method == 'GET' || unavailable) {
        request.response.statusCode = 503;
      } else {
        posts.add(request.uri.path);
        request.response.write(
          jsonEncode({
            'code': 200,
            'data': request.uri.path.endsWith('/pulse')
                ? {'renewed': [], 'items': []}
                : {'accepted': 1, 'rejected': 0},
          }),
        );
      }
      await request.response.close();
    });
    await channel.start();
    expect(requests, 1);
    await channel.pulse([]);
    await channel.report({'scenicId': '5'});
    expect(posts, [
      '/api/operation/workstation-session/scenics/5/pulse',
      '/api/operation/workstation-session/runtime/report',
    ]);
    unavailable = true;
    await expectLater(
      channel.pulse([]),
      throwsA(isA<WorkstationAccountError>()),
    );
    expect(statuses, [LinkState.polling, LinkState.offline]);
  });

  test('工作台单连接双向通信，超时走 HTTP，重连确认后恢复', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final account = _Account(Uri.parse('http://127.0.0.1:${server.port}'));
    final statuses = <LinkState>[];
    final sockets = <WebSocket>[];
    var notifications = 0, posts = 0, jobs = 0;
    final ack = Completer<Map>();
    final retried = Completer<Map>();
    var executions = 0;
    final channel = WorkstationChannel(
      account,
      '5',
      () => notifications++,
      statuses.add,
      onJobs: () => jobs++,
      onResume: (queue, pauseId, current) async {
        executions++;
        expect([queue,pauseId,current()], ['A','paused',true]);
        return 'SUCCESS';
      },
      jitter: (_) => 0,
      timeout: const Duration(milliseconds: 600),
    );
    addTearDown(() async {
      channel.dispose();
      for (final socket in sockets) {
        await socket.close();
      }
      await server.close(force: true);
    });
    final response = {
      'renewed': ['317'],
      'items': [],
    };
    final leases = [
      {'id': '317', 'grantId': '1', 'proof': 'a' * 64},
    ];
    var ignore = false;
    final versions = <String?>[];
    server.listen((request) async {
      expect(request.headers.value('authorization'), 'Bearer test');
      if (request.method == 'POST') {
        posts++;
        expect(request.uri.path, endsWith('/scenics/5/pulse'));
        expect(jsonDecode(await utf8.decoder.bind(request).join()), {
          'leases': leases,
        });
        request.response.write(jsonEncode({'code': 200, 'data': response}));
        await request.response.close();
        return;
      }
      expect(request.uri.query, 'scenicId=5');
      final ws = await WebSocketTransformer.upgrade(
        request,
        protocolSelector: (offered) => offered.single,
      );
      sockets.add(ws);
      ws.listen((message) {
        if (ignore) return;
        final frame = jsonDecode(message as String) as Map;
        if (frame['type'] == 'resumeTake') {
          ws.add(jsonEncode({'id': frame['id'], 'data': {
            'id':'test','receipt':'proof','queue':'A','pauseId':'paused','remainingMs':5000,
          }}));
          return;
        }
        if (frame['type'] == 'resumeAck') {
          if (!ack.isCompleted) {
            ack.complete(frame['body'] as Map);
            return; // 故意丢弃确认包，下一次连接补传。
          }
          retried.complete(frame['body'] as Map);
          ws.add(jsonEncode({'id': frame['id'], 'data': {'accepted': true}}));
          return;
        }
        if (frame['type'] == 'pulse') {
          expect(frame['body']['leases'], leases);
          versions.add(frame['body']['version'] as String?);
        }
        ws.add(
          jsonEncode({
            'id': frame['id'],
            'data': frame['type'] == 'pulse'
                ? {
                    'version': 'one',
                    'changed': versions.last == null,
                    'renewed': ['317'],
                    if (versions.last == null) 'items': [],
                  }
                : {'accepted': 1, 'rejected': 0},
          }),
        );
      });
    });
    await channel.start();
    expect(channel.ready, isFalse);
    expect((await channel.pulse(leases)).renewed, {'317'});
    final unchanged = await channel.pulse(leases);
    expect(unchanged.items, isNull);
    expect(unchanged.renewed, {'317'});
    final report = {'scenicId': '5', 'print': {'token': 'printer'}};
    await channel.report(report);
    expect(sockets, hasLength(1));
    sockets.single.add('{"type":"changed"}');
    sockets.single.add('{"type":"jobs"}');
    sockets.single.add('{"type":"resumePending"}');
    expect(await ack.future.timeout(const Duration(seconds: 2)), {'id':'test','receipt':'proof','result':'SUCCESS'});
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(notifications, 2);
    expect(jobs, 1);
    expect((await channel.pulse(leases)).items, isEmpty);
    ignore = true;
    await channel.pulse(leases);
    expect(posts, 1);
    expect(channel.ready, isFalse);
    ignore = false;
    for (var i = 0; i < 40 && sockets.length < 2; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(sockets, hasLength(2));
    await channel.pulse(leases);
    expect(account.receipt, isNotNull);
    await channel.report(report);
    expect(await retried.future.timeout(const Duration(seconds: 2)), await ack.future);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(account.receipt, isNull);
    expect(executions, 1);
    expect(versions, [null, 'one', null, null]);
    expect(statuses, [
      LinkState.online,
      LinkState.online,
      LinkState.online,
      LinkState.polling,
      LinkState.online,
    ]);
    expect(posts, 1);
    expect(channel.ready, isTrue);
  });
}
