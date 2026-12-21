import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:lvpai_ftp_client/printing/print_bridge.dart';
import 'package:lvpai_ftp_client/printing/ui/printer_status.dart';

class _QueueBridge extends PrintBridge {
  _QueueBridge() {
    connected = true;
    snapshot = {
      'config': {'activeScenicProfileId': 'profile'},
      'state': <String, dynamic>{
        'printerStates': <Json>[
          for (final name in ['A', 'B', 'C', 'D'])
            <String, dynamic>{'printer': name, 'status': 'ready'},
        ],
      },
    };
  }
  final calls = <String>[];
  @override
  Future<dynamic> call(String method, [List<dynamic> args = const []]) async {
    calls.add(method);
    if (method == 'printerDiagnosticEvents') return <Json>[];
    if (method != 'readSystemPrintQueue') throw StateError('unexpected');
    if (printerStates.length == 1) {
      return {...printerStates.single, 'jobs': <Json>[]};
    }
    if (args.first == 'B') throw StateError('failure');
    return {
      'printer': args.first,
      'status': args.first == 'A' ? 'offline' : 'ready',
      'reason': args.first == 'A' ? '缺纸、离线、故障' : '',
      'checkedAt': 123456789,
      'jobs': <Json>[
        if (args.first == 'A')
          for (var i = 0; i < 24; i++)
            {
              'id': i + 1,
              'status': i == 0 ? '缺纸、故障、离线' : '等待中',
              if (i == 1) 'submittedAt': '2023-11-14T22:13:20.000Z',
            },
      ],
    };
  }
}

void main() {
  for (final (port, offline, label, hint) in [
    ('USB', false, '系统报错', 'USB 连接线'),
    ('TCP/IP', false, '系统报错', 'IP 地址'),
    ('EpsonNet', false, '系统报错', 'EpsonNet 打印端口'),
    ('WSD', false, '系统报错', '设备发现'),
    ('USB', true, '脱机模式', '脱机使用打印机'),
  ]) {
    testWidgets('Windows 队列 $port $label 显示排查建议和原始状态', (tester) async {
      await tester.binding.setSurfaceSize(const Size(410, 540));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final bridge = _QueueBridge();
      addTearDown(bridge.dispose);
      bridge.snapshot['state']['printerStates'] = <Json>[
        {
          'printer': 'A',
          'status': offline ? 'offline' : 'fault',
          'reason': offline ? '离线' : '故障',
          'windowsStatus': offline ? 0 : 2,
          'workOffline': offline,
          'portType': port,
          'checkedAt': 123456789,
        },
      ];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: PrinterQueueButton(bridge: bridge)),
        ),
      );
      await tester.tap(find.text('打印队列 · $label'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('故障详情'));
      await tester.pumpAndSettle();
      expect(find.textContaining(hint), findsOneWidget);
      expect(find.text('连接类型　$port'), findsOneWidget);
      expect(
        find.textContaining(offline ? '0x00000000' : '0x00000002'),
        findsOneWidget,
      );
      expect(find.text('重新检测').hitTestable(), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });
  }

  for (final ready in [false, true]) {
    testWidgets('通信异常复查后显示实际派单状态 ready=$ready', (tester) async {
      final bridge = _QueueBridge();
      addTearDown(bridge.dispose);
      bridge.snapshot['state']['printerStates'] = <Json>[
        {
          'printer': 'Epson_L8058',
          'status': ready ? 'ready' : 'fault',
          'reason': ready ? '通信警告' : '通信异常',
          'reasonCode': 'com.epson.COM_001-error',
          'checkedAt': 123456789,
        },
      ];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: PrinterQueueButton(bridge: bridge)),
        ),
      );
      await tester.tap(find.text(ready ? '打印队列 · 通信警告' : '打印队列 · 通信异常'));
      await tester.pumpAndSettle();
      expect(find.text(ready ? '通信警告 · 可派单' : '通信异常 · 暂不派单'), findsOneWidget);
      await tester.tap(find.text('异常详情'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Epson 驱动报告通信异常'), findsOneWidget);
      expect(
        find.textContaining(ready ? '近期作业已由 Mac 报告完成' : '自动复查'),
        findsOneWidget,
      );
      expect(find.text('重新检测'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('队列入口优先提示故障，区分忙碌和正在打印', (tester) async {
    final bridge = _QueueBridge();
    addTearDown(bridge.dispose);
    Future<void> show(String label) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: PrinterQueueButton(bridge: bridge)),
        ),
      );
      expect(find.text(label), findsOneWidget);
    }

    final devices = bridge.printerStates.toList();
    devices.first['status'] = 'unavailable';
    devices.last['status'] = 'unavailable';
    await show('打印队列 · 等待检测');
    devices.last['status'] = 'ready';
    devices.first['checkedAt'] = 123456789;
    await show('打印队列 · 状态未知');
    devices.first['status'] = 'busy';
    await show('打印队列 · 忙碌');
    expect(find.byType(CircularProgressIndicator), findsNothing);
    bridge.snapshot['state']['printBusy'] = true;
    await show('打印队列 · 打印中');
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    devices.last.addAll({'status': 'fault', 'reason': '缺纸'});
    await show('打印队列 · 缺纸');
    expect(find.byType(CircularProgressIndicator), findsNothing);
    devices.last.addAll({'status': 'offline', 'reason': '故障、离线、缺纸'});
    await show('打印队列 · 缺纸');
    devices.last['reason'] = '缺纸、离线、卡纸';
    await show('打印队列 · 卡纸');
    devices.last['reason'] = '故障、离线';
    await show('打印队列 · 离线');
    devices.first['status'] = 'offline';
    await show('打印队列 · 2 台异常');
  });

  for (final size in [const Size(1280, 800), const Size(375, 540)]) {
    testWidgets('多机队列可横向查看，单机失败不影响其他列 $size', (tester) async {
      await tester.binding.setSurfaceSize(size);
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final bridge = _QueueBridge();
      addTearDown(bridge.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: PrinterQueueButton(bridge: bridge)),
        ),
      );
      await tester.tap(find.text('打印队列'));
      await tester.pumpAndSettle();
      expect(bridge.calls, List.filled(4, 'readSystemPrintQueue'));
      expect(find.text('24 个作业'), findsOneWidget);
      expect(find.text('缺纸'), findsNWidgets(2));
      expect(find.textContaining('缺纸、故障、离线'), findsNothing);
      expect(find.textContaining('缺纸、离线、故障'), findsNothing);
      expect(find.textContaining('提交 06:13:20'), findsOneWidget);
      expect(find.text('队列读取失败'), findsOneWidget);
      expect(find.text('0 个作业'), findsNWidgets(2));
      await tester.tap(find.text('故障详情'));
      await tester.pumpAndSettle();
      expect(find.text('请补充纸张后重新检测'), findsOneWidget);
      expect(find.textContaining('缺纸、离线、故障'), findsNothing);
      await tester.ensureVisible(find.text('技术信息'));
      await tester.tap(find.text('技术信息'));
      await tester.pumpAndSettle();
      expect(find.textContaining('系统报告　缺纸、离线、故障'), findsOneWidget);
      await tester.tap(find.text('关闭').last);
      await tester.pumpAndSettle();
      await tester.drag(find.text('作业 #1'), const Offset(0, -210));
      await tester.pumpAndSettle();
      expect(find.text('作业 #1').hitTestable(), findsNothing);
      final left = tester.getTopLeft(find.text('D')).dx;
      await tester.tap(find.byTooltip('向右查看'));
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(find.text('D')).dx, lessThan(left));
      await tester.drag(find.text('B'), const Offset(280, 0));
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(find.text('D')).dx, closeTo(left, 1));
      expect(find.text('故障详情').hitTestable(), findsOneWidget);
      await tester.trackpadFling(find.text('A'), const Offset(-300, 0), 800);
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(find.text('D')).dx, lessThan(left));
      bridge.connected = false;
      bridge.notifyListeners();
      await tester.pumpAndSettle();
      expect(find.textContaining('配置已变更'), findsOneWidget);
      expect(bridge.calls.toSet(), {
        'readSystemPrintQueue',
        'printerDiagnosticEvents',
      });
      expect(tester.takeException(), isNull);
    });
  }
}
