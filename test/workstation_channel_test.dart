import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lvpai_ftp_client/workstation_account.dart';
import 'package:lvpai_ftp_client/workstation_channel.dart';

class _Account extends WorkstationAccount {
  _Account(super.origin);
  @override
  String get token => 'test';
}

void main() {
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
    final channel = WorkstationChannel(
      account,
      '5',
      () => notifications++,
      statuses.add,
      onJobs: () => jobs++,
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
    await channel.report({'scenicId': '5'});
    expect(sockets, hasLength(1));
    sockets.single.add('{"type":"changed"}');
    sockets.single.add('{"type":"jobs"}');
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
