import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:lvpai_ftp_client/auto_upload/cos_upload.dart';
import 'package:lvpai_ftp_client/auto_upload/station_photo_batches.dart';
import 'package:lvpai_ftp_client/printing/print_bridge.dart';
import 'package:lvpai_ftp_client/ui/point_binding.dart';

class _Bridge extends PrintBridge {
  @override
  Future<dynamic> call(String method, [List<dynamic> args = const []]) async {
    expect(method, 'getPointBinding');
    return {
      'id': args.single,
      'location': '东厅',
      'stations': [
        if (args.single == '1')
          for (int i = 1; i <= 4; i++) {'code': 'A0$i', 'name': '观景台$i'},
      ],
    };
  }
}

void main() {
  testWidgets('机位切换校验双凭据和原绑定，短窗可选择并确认', (tester) async {
    await tester.binding.setSurfaceSize(const Size(760, 440));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final token = 'a' * 64;
    int posts = 0;
    final client = MockClient((req) async {
      expect(
        req.url.path,
        '/api/operation/workstation-upload/stations/8/print-point',
      );
      expect(req.headers['X-Workstation-Token'], token);
      expect(req.headers['Authorization'], 'Bearer personnel');
      if (req.method == 'POST') {
        posts++;
        expect(jsonDecode(req.body), {
          'expectedPointId': '1',
          'printPointId': '2',
        });
      }
      return http.Response.bytes(
        utf8.encode(
          jsonEncode({
            'code': 200,
            'data': {
              'printPointId': posts == 0 ? '1' : '2',
              'canWrite': true,
              'points': [
                {'id': '1', 'location': '东厅'},
                {'id': '2', 'location': '西厅'},
              ],
            },
          }),
        ),
        200,
      );
    });
    final api = StationPhotoBatches(
      client,
      CosUploadProfile('https://example.com', '8', token),
      () => 'personnel',
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: UploadPoint(api: api, name: 'A08'),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('D01 · 东厅'), findsOneWidget);
    for (final label in ['切换', '请选择打印点', 'D02 · 西厅', '确认切换']) {
      await tester.tap(find.text(label).last);
      await tester.pumpAndSettle();
    }
    expect(posts, 1);
    expect(find.textContaining('D02 · 西厅'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
  testWidgets('打印点列表和队列只显示绑定数量，点击查看详情，切换档案清除原清单', (tester) async {
    final bridge = _Bridge();
    Future<void> show(String id) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: BoundStations(bridge: bridge, profileId: id, queue: true),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    var opened = false;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: InkWell(
            onTap: () => opened = true,
            child: BoundStations(
              bridge: bridge,
              profileId: '1',
              fallbackTitle: '东厅',
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('D01 · 东厅'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('D01 · 东厅')).dy,
      lessThan(tester.getTopLeft(find.text('绑定机位（4）')).dy),
    );
    expect(find.text('A01'), findsNothing);
    expect(find.text('+1'), findsNothing);
    expect(find.text('查看详情'), findsNothing);
    expect(find.byTooltip('刷新绑定关系'), findsNothing);
    await tester.tap(find.text('绑定机位（4）'));
    await tester.pumpAndSettle();
    expect(opened, isFalse);
    expect(find.textContaining('观景台4'), findsOneWidget);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('D01 · 东厅'));
    expect(opened, isTrue);
    await show('1');
    expect(find.text('本机打印点　D01 · 东厅'), findsOneWidget);
    expect(find.text('A01'), findsNothing);
    expect(find.text('+1'), findsNothing);
    expect(find.text('查看详情'), findsNothing);
    expect(find.byTooltip('刷新绑定关系'), findsNothing);
    await tester.tap(find.text('绑定机位（4）'));
    await tester.pumpAndSettle();
    expect(find.textContaining('观景台4'), findsOneWidget);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    await show('2');
    await tester.tap(find.text('绑定机位（0）'));
    await tester.pumpAndSettle();
    expect(find.text('暂未绑定上传机位'), findsOneWidget);
    expect(find.text('A01'), findsNothing);
  });
}
