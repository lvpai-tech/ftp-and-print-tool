import 'dart:async';
import 'dart:convert';
import 'dart:ui' show PointerDeviceKind;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:lvpai_ftp_client/printing/app.dart';
import 'package:lvpai_ftp_client/printing/print_bridge.dart';
import 'package:lvpai_ftp_client/printing/print_enrollment.dart';
import 'package:lvpai_ftp_client/ui/workstation_form_dialog.dart';
import 'package:lvpai_ftp_client/workstation_session.dart';

import 'support/mock_workstation_credentials.dart';

class ControlledBridge extends PrintBridge {
  final calls = <String>[];
  final arguments = <String, List<dynamic>>{};
  bool askPaperConfirmation = false;
  Json? resultConflict;
  void finishPrinting() {
    snapshot['state'] = {...state, 'printBusy': false};
    notifyListeners();
  }

  ControlledBridge({bool configured = true}) {
    connected = true;
    snapshot = {
      'configured': configured,
      'config': {
        'scenicName': '隔离测试景区',
        'activeScenicProfileId': 'default',
        'scenicProfiles': [
          {
            'id': 'default',
            'token': '[已配置]',
            'scenicName': '隔离测试景区',
            'scenicIds': ['1'],
          },
        ],
        'printerStatusAvailable': true,
        'printers': {},
      },
      'state': {
        'jobPage': {
          'total': 1,
          'pageNum': 1,
          'list': [
            {
              'id': '9007199254740993',
              'cardTail': '4987',
              'attempt': 1,
              'status': 'FAILED',
              'contentSummary': '开头片 1 · 原片 2 · 创意 6',
              'completedSheets': 3,
              'totalSheets': 9,
            },
          ],
        },
      },
      'logs': [],
    };
  }
  @override
  Future<dynamic> call(String method, [List<dynamic> args = const []]) async {
    calls.add(method);
    arguments[method] = args;
    if (method == 'startSelectedPrintJob' && askPaperConfirmation) {
      askPaperConfirmation = false;
      return {'needConfirm': true, 'message': '驱动报告缺纸'};
    }
    if (method == 'listPrinters') {
      const printer = '真实系统适配的测试替身';
      if (args.isNotEmpty && args.first == true) {
        return [
          {'Name': printer, 'DriverName': '受控打印驱动'},
        ];
      }
      return [printer];
    }
    if (method == 'listBatchStations') {
      return <Json>[
        {'id': '317', 'code': 'A08', 'name': '隔离测试机位'},
      ];
    }
    if (method == 'listPhotoBatches') return {'batches': <Json>[]};
    if (method == 'revealToken' || method == 'revealScenicProfileToken') {
      return {'token': 'isolation-test-token'};
    }
    if (method == 'previewJob') {
      final suffix = args.elementAtOrNull(1) == true
          ? "?reprintRevision=${'a' * 64}"
          : '';
      return {
        'id': '${args.first}',
        'selectionRevision': 'a' * 64,
        'totalSheets': 3,
        'items': [
          {
            'kind': 'COVER',
            'label': '开头片',
            'copies': 1,
            'fileUrl':
                '/print-agents/jobs/${args.first}/preview-files/COVER/1$suffix',
          },
          {
            'kind': 'ORIGINAL',
            'label': '原片',
            'copies': 1,
            'fileUrl':
                '/print-agents/jobs/${args.first}/preview-files/PHOTO/2$suffix',
          },
          {
            'kind': 'CREATIVE',
            'label': '创意',
            'copies': 1,
            'fileUrl':
                '/print-agents/jobs/${args.first}/preview-files/WORK/3$suffix',
          },
        ],
      };
    }
    if (method == 'previewJobImage') {
      return {
        'contentType': 'image/gif',
        'url': 'https://preview.example.test/test.jpg',
        'expiresAt': DateTime.now()
            .add(const Duration(minutes: 2))
            .toIso8601String(),
      };
    }
    if (method == 'recoveryDetails') {
      return {
        if (resultConflict != null) ...{
          'resultPending': true,
          'completedSheets': 2,
          'resultConflict': resultConflict,
        },
        'sheets': [
          for (final (index, state) in ['DONE', 'UNCERTAIN', 'READY'].indexed)
            {
              'index': index,
              'state': state,
              'kind': 'ORIGINAL',
              'label': '原片',
              'fileUrl':
                  '/print-agents/jobs/${args.first}/preview-files/PHOTO/$index',
            },
        ],
      };
    }
    return snapshot;
  }
}

class _ReconnectingBridge extends ControlledBridge {
  int attempts = 0;

  @override
  Future<void> start({
    String? personnelToken,
    Uri? personnelOrigin,
    String? scenicId,
    bool resume = false,
  }) async {
    attempts++;
    connected = true;
    occupied = false;
    error = null;
    notifyListeners();
  }
}

class _ReadOnlyBridge extends ControlledBridge {
  _ReadOnlyBridge() {
    connected = false;
    occupied = true;
    error = '本机打印服务正在使用中';
  }

  @override
  bool get readOnly => true;
}

class GeneratingQueueBridge extends ControlledBridge {
  bool pending = true;
  bool hasDetails = true;
  String generationStatus = 'GENERATING';
  List<Json> checks = [];
  List<Json> retries = [];
  static const thumbnailBase =
      '/print-agents/generating/9007199254740994/original-thumbnails';

  @override
  Future<dynamic> call(String method, [List<dynamic> args = const []]) async {
    if (method == 'queryJobs') {
      final filter = (args.first as Json)['printStatus'];
      final current = snapshot['state'] as Json;
      final printPage = current['printPage'] ?? current['jobPage'];
      snapshot['state'] = {
        ...current,
        'jobQuery': {'printStatus': filter},
        'printPage': printPage,
        'jobPage': filter == 'GENERATING'
            ? {
                'list': [
                  if (pending)
                    {
                      'receiptId': '9007199254740994',
                      'cardTail': '3893',
                      'submittedAt': '2026-11-21T01:20:00Z',
                      if (hasDetails) ...{
                        'generationProgress': {
                          'status': generationStatus,
                          'completed': 5,
                          'expected': 6,
                          'checks': checks,
                          'retries': retries,
                          'issues': [
                            if (generationStatus == 'FAILED')
                              '第 2 套 · 第 4 张 · 生成失败',
                            if (generationStatus == 'UNKNOWN' &&
                                retries.isNotEmpty)
                              '第 3 张 · 供应商尚未确认生成结果',
                            if (generationStatus == 'UNKNOWN')
                              '第 1 张 · 如幻未查到原任务',
                          ],
                        },
                        'originalPhotoCount': 4,
                        'originalThumbnailUrls': [
                          '$thumbnailBase/101',
                          '$thumbnailBase/102',
                          '$thumbnailBase/103',
                        ],
                        'estimatedTotalSheets': 11,
                        'estimatedContentSummary': '开头片×1、原片×4、创意×6',
                      },
                    },
                ],
                'total': pending ? 1 : 0,
                'pageNum': 1,
              }
            : printPage,
      };
    }
    return super.call(method, args);
  }
}

class OfflineTrialBridge extends ControlledBridge {
  OfflineTrialBridge() {
    setStatus('offline');
  }

  Completer<Json>? trialResult;
  String printer = 'Epson';

  void setStatus(String status) {
    snapshot['state'] = {
      ...state,
      'printerStates': <Json>[
        {'printer': printer, 'status': status},
      ],
    };
    notifyListeners();
  }

  @override
  Future<dynamic> call(String method, [List<dynamic> args = const []]) async {
    if (method == 'trialPrintItem') {
      calls.add(method);
      final pending = trialResult;
      if (pending != null) return pending.future;
      return printerStates.single['status'] == 'ready'
          ? {'skipped': false}
          : {'unreadyPrinter': printer, 'message': '打印机未就绪：$printer（离线）'};
    }
    if (method == 'refreshPrinterStatus') {
      calls.add(method);
      arguments[method] = args;
      setStatus('ready');
      printerStates.single['checkedAt'] = DateTime.now().millisecondsSinceEpoch;
      return printerStates.single;
    }
    if (method == 'readSystemPrintQueue') {
      calls.add(method);
      return {
        ...printerStates.single,
        'checkedAt': printerStates.single['lastReadAt'] ?? 123456789,
        'jobs': <Json>[],
      };
    }
    if (method == 'printerDiagnosticEvents') {
      calls.add(method);
      arguments[method] = args;
      return <Json>[
        {'at': '2026-12-07T04:26:00Z', 'action': '状态变化', 'status': 'offline'},
      ];
    }
    if (method == 'readPrinterDiagnostics') {
      calls.add(method);
      return 'Epson · WSD · 离线';
    }
    if (method == 'listReadyTrialPrinters') {
      calls.add(method);
      arguments[method] = args;
      return <Json>[
        {
          'Name': 'Epson_Backup',
          'Description': '备用 Epson',
          'DriverName': 'EPSON L8050 Series',
          'Location': '右侧出纸口',
        },
      ];
    }
    if (method == 'switchTrialPrinter') {
      calls.add(method);
      arguments[method] = args;
      printer = args[1] as String;
      setStatus('ready');
      return snapshot;
    }
    return super.call(method, args);
  }
}

class LocationSwitchBridge extends ControlledBridge {
  bool rejectSwitch = false;

  LocationSwitchBridge() {
    snapshot['config']['scenicProfiles'].add({
      'id': 'other',
      'scenicName': '另一景区',
      'scenicCode': 'NEXT',
    });
    snapshot['state'] = {...state, 'autoPrint': true};
  }

  @override
  Future<dynamic> call(String method, [List<dynamic> args = const []]) {
    if (method == 'autoPrint') {
      snapshot['state']['autoPrint'] = args.single;
      notifyListeners();
    }
    if (method == 'activateScenicProfile') {
      if (rejectSwitch) return Future.error(StateError('打印权限已撤销'));
      snapshot['config']['activeScenicProfileId'] = args.single['id'];
      snapshot['config']['scenicName'] = '另一景区';
      notifyListeners();
    }
    return super.call(method, args);
  }
}

Future<void> openCurrentPrintLocation(WidgetTester tester) async {
  await tester.pumpAndSettle();
  final location = find.byKey(const ValueKey('print-location-default'));
  await tester.ensureVisible(location);
  await tester.pumpAndSettle();
  await tester.tap(location);
  await tester.pumpAndSettle();
}

void testWidgetsWithThumbnailDownloads(
  String description,
  Future<void> Function(WidgetTester tester, List<Uri> downloads) callback,
) {
  testWidgets(description, (tester) async {
    final downloads = <Uri>[];
    final client = MockClient((request) async {
      expect(request.url.host, 'preview.example.test');
      downloads.add(request.url);
      return http.Response.bytes(
        base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNwaDgAAAKEAYEml6crAAAAAElFTkSuQmCC',
        ),
        200,
        headers: {'content-type': 'image/png'},
      );
    });
    await http.runWithClient(() => callback(tester, downloads), () => client);
  });
}

void main() {
  testWidgets('跨点查询只改变待打印列表，不切换设备', (tester) async {
    final bridge = ControlledBridge();
    addTearDown(bridge.dispose);
    (bridge.snapshot['state'] as Json)['jobPage'] = {
      'total': 1,
      'pageNum': 1,
      'printPoints': [
        {'id': '1', 'location': '东厅', 'current': true, 'count': 1},
        {'id': '0', 'location': '待分配', 'current': false, 'count': 0},
        {'id': '2', 'location': '西厅', 'current': false, 'count': 3},
      ],
      'list': [
        {'id': '651', 'status': 'QUEUED', 'printPointId': '1'},
      ],
    };
    await tester.pumpWidget(
      MaterialApp(home: Workstation(bridge: bridge, embedded: true)),
    );
    await openCurrentPrintLocation(tester);
    final remote = find.widgetWithText(OutlinedButton, '西厅');
    expect(find.widgetWithText(OutlinedButton, '东厅'), findsOneWidget);
    expect(find.byTooltip('D01 · 东厅\n待打印 1 单'), findsOneWidget);
    expect(find.byTooltip('待分配\n待打印 0 单'), findsOneWidget);
    expect(
      find.descendant(of: remote, matching: find.text('3')),
      findsOneWidget,
    );
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    await mouse.moveTo(tester.getCenter(remote));
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(find.text('D02 · 西厅\n待打印 3 单'), findsOneWidget);
    await mouse.moveTo(Offset.zero);
    await tester.pumpAndSettle();
    await tester.tap(remote);
    await tester.pumpAndSettle();
    expect(bridge.arguments['queryJobs']?.first['printPointId'], '2');
    expect(bridge.calls, isNot(contains('activateScenicProfile')));
    expect(find.text('在 D01 打印'), findsOneWidget);
    await tester.tap(find.text('已打印'));
    await tester.pumpAndSettle();
    expect(bridge.arguments['queryJobs']?.first['printPointId'], '');
    expect(remote, findsNothing);
  });

  testWidgets('待打印工单的创建时间按北京时间显示', (tester) async {
    final bridge = ControlledBridge();
    addTearDown(bridge.dispose);
    (bridge.snapshot['state'] as Json)['jobPage'] = {
      'total': 3,
      'pageNum': 1,
      'list': [
        {'id': '651', 'status': 'QUEUED', 'createdAt': '2026-12-07T03:08:00Z'},
        {
          'id': '650',
          'status': 'QUEUED',
          'createdAt': '2026-12-06T23:50:00+01:00',
        },
        {'id': '649', 'status': 'QUEUED'},
      ],
    };
    await tester.pumpWidget(
      MaterialApp(home: Workstation(bridge: bridge, embedded: true)),
    );
    await openCurrentPrintLocation(tester);

    expect(find.text('创建时间'), findsOneWidget);
    expect(find.text('2026-12-07 11:08'), findsOneWidget);
    expect(find.text('2026-12-07 06:50'), findsOneWidget);
    expect(find.text('—'), findsOneWidget);
  });

  testWidgets('打印锁占用时自动重连，打印点首页提示待核对工单', (tester) async {
    final bridge = _ReconnectingBridge()
      ..connected = false
      ..occupied = true
      ..error = '打印服务暂被占用';
    bridge.snapshot['state'] = {
      ...bridge.state,
      'recoveryJobs': [
        {'id': '9007199254740993', 'status': 'RECOVERY_REQUIRED'},
      ],
    };
    await tester.pumpWidget(
      MaterialApp(home: Workstation(bridge: bridge, embedded: true)),
    );
    expect(find.text('恢复打印'), findsOneWidget);
    expect(bridge.attempts, 0);
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    expect(bridge.attempts, 1);
    expect(find.text('核对工单 9007199254740993'), findsOneWidget);
  });

  testWidgets('占用时可打开打印点、查看和刷新已打印工单', (tester) async {
    final bridge = _ReadOnlyBridge();
    bridge.snapshot['state'] = {
      ...bridge.state,
      'jobPage': {
        'total': 1,
        'pageNum': 1,
        'list': [
          {'id': '9007199254740993', 'status': 'PRINTED', 'cardTail': '4987'},
        ],
      },
    };
    await tester.pumpWidget(
      MaterialApp(
        home: Workstation(bridge: bridge, embedded: true, onBack: () {}),
      ),
    );
    await openCurrentPrintLocation(tester);
    await tester.tap(find.text('已打印').hitTestable().first);
    await tester.pumpAndSettle();
    expect(find.text('4987'), findsOneWidget);
    expect(find.text('重新打印'), findsNothing);
    expect(find.byType(Switch), findsNothing);
    expect(bridge.arguments['queryJobs']?.first['printStatus'], 'PRINTED');
    await tester.tap(find.byTooltip('刷新打印任务'));
    await tester.pumpAndSettle();
    expect(bridge.calls.where((method) => method == 'queryJobs'), hasLength(2));
    expect(bridge.calls, contains('previewJob'));
    expect(bridge.calls, contains('previewJobImage'));
  });

  testWidgets('手动停止打印先暂停接单，活动工单结束后才关闭', (tester) async {
    final bridge = ControlledBridge();
    bridge.snapshot['state'] = {...bridge.state, 'printBusy': true};
    await tester.pumpWidget(
      MaterialApp(home: Workstation(bridge: bridge, embedded: true)),
    );
    await tester.tap(find.text('打印设置').hitTestable().first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('停止打印服务').hitTestable());
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '停止打印服务'));
    await tester.pumpAndSettle();
    expect(bridge.calls, contains('pauseForExit'));
    expect(bridge.connected, isTrue);
    expect(bridge.stopping, isTrue);
    bridge.finishPrinting();
    await tester.pumpAndSettle();
    expect(bridge.connected, isFalse);
    expect(bridge.stoppedByUser, isTrue);
    expect(bridge.stopping, isFalse);
  });

  testWidgets('已打印列表重打开选片，短窗口可清空、全选和提交', (tester) async {
    tester.view.physicalSize = const Size(740, 430);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final bridge = ControlledBridge()..askPaperConfirmation = true;
    addTearDown(bridge.dispose);
    final state = bridge.state;
    final job = {...bridge.jobs.single, 'status': 'PRINTED'};
    state['jobQuery'] = {'printStatus': 'PRINTED'};
    state['jobPage'] = {
      'list': [job],
      'pageNum': 1,
      'total': 1,
    };
    bridge.snapshot['state'] = state;
    await tester.pumpWidget(
      MaterialApp(home: Workstation(bridge: bridge, embedded: true)),
    );
    await openCurrentPrintLocation(tester);
    await tester.tap(find.widgetWithText(OutlinedButton, '重新打印'));
    await tester.pumpAndSettle();
    expect(bridge.arguments['previewJob'], [job['id'], true]);
    final selectAll = find.byWidgetPredicate(
      (widget) => widget is Checkbox && widget.semanticLabel == '全选',
    );
    await tester.tap(selectAll);
    await tester.pumpAndSettle();
    final empty = find.widgetWithText(FilledButton, '打印 0 张');
    expect(tester.widget<FilledButton>(empty).onPressed, isNull);
    await tester.tap(selectAll);
    await tester.pumpAndSettle();
    expect(find.text('已选 3 / 3 张'), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, '打印 3 张'));
    await tester.pumpAndSettle();
    final firstSelection =
        (bridge.arguments['startSelectedPrintJob']![1] as Map)['selection'];
    await tester.tap(find.text('已核实，继续打印'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    final args = bridge.arguments['startSelectedPrintJob']!;
    expect(args.first, [job['id']]);
    final selection = (args[1] as Map)['selection'] as Map;
    expect((args[1] as Map)['ignorePaperOut'], isTrue);
    expect(selection, firstSelection);
    expect(selection['indexes'], [0, 1, 2]);
    expect(selection['reprintRequestId'], matches(RegExp(r'^[0-9a-f-]{36}$')));
  });

  testWidgetsWithThumbnailDownloads('试印离线弹窗可只读重检，恢复后由用户重新试印', (
    tester,
    _,
  ) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final bridge = OfflineTrialBridge();
    addTearDown(bridge.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Workstation(bridge: bridge, embedded: true, onBack: () {}),
      ),
    );
    await openCurrentPrintLocation(tester);
    expect(find.text('打印队列 · 离线').hitTestable(), findsOneWidget);
    await tester.tap(find.byTooltip('查看照片'));
    await tester.pumpAndSettle();
    final trial = find.text('试打印当前张（实际出纸）');
    tester.view.physicalSize = const Size(375, 620);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(trial.hitTestable(), findsOneWidget);
    expect(find.text('下载本单 ZIP').hitTestable(), findsOneWidget);
    tester.view.physicalSize = const Size(1280, 800);
    await tester.pumpAndSettle();
    await tester.tap(trial);
    await tester.pumpAndSettle();
    expect(find.text('打印机未就绪'), findsOneWidget);

    await tester.tap(find.text('重新检测'));
    await tester.pumpAndSettle();
    expect(bridge.arguments['refreshPrinterStatus'], ['Epson']);
    expect(
      bridge.calls.where((method) => method == 'trialPrintItem'),
      hasLength(1),
    );
    expect(find.text('打印机已就绪'), findsOneWidget);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    await tester.tap(trial);
    await tester.pumpAndSettle();
    expect(
      bridge.calls.where((method) => method == 'trialPrintItem'),
      hasLength(2),
    );
    expect(find.textContaining('试打印命令已受理'), findsOneWidget);
  });

  testWidgetsWithThumbnailDownloads('试印未完成时关闭预览，工作台仍会显示受理结果', (
    tester,
    _,
  ) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final pending = Completer<Json>();
    final bridge = OfflineTrialBridge()..trialResult = pending;
    addTearDown(bridge.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Workstation(bridge: bridge, embedded: true, onBack: () {}),
      ),
    );
    await openCurrentPrintLocation(tester);
    await tester.tap(find.byTooltip('查看照片'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('试打印当前张（实际出纸）'));
    await tester.pump();
    expect(find.text('正在试打印…'), findsOneWidget);
    await tester.tap(find.byTooltip('关闭预览'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.byTooltip('关闭预览'), findsNothing);

    pending.complete({'skipped': false});
    await tester.pumpAndSettle();
    expect(find.textContaining('试打印命令已受理'), findsOneWidget);
  });

  testWidgetsWithThumbnailDownloads('窄窗离线试印可搜索并确认切换，关闭后才主动重新试印', (
    tester,
    _,
  ) async {
    tester.view.physicalSize = const Size(680, 520);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final bridge = OfflineTrialBridge();
    addTearDown(bridge.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Workstation(bridge: bridge, embedded: true, onBack: () {}),
      ),
    );
    await openCurrentPrintLocation(tester);
    await tester.tap(find.byTooltip('查看照片'));
    await tester.pumpAndSettle();
    final trial = find.text('试打印当前张（实际出纸）');
    await tester.tap(trial);
    await tester.pumpAndSettle();
    await tester.tap(find.text('切换打印机'));
    await tester.pumpAndSettle();
    expect(bridge.arguments['listReadyTrialPrinters'], ['Epson']);
    expect(find.text('重新检测'), findsOneWidget);
    final confirm = find.widgetWithText(FilledButton, '确认切换');
    expect(tester.widget<FilledButton>(confirm).onPressed, isNull);
    await tester.tap(find.text('请选择已就绪的队列'));
    await tester.pumpAndSettle();
    final search = find.byWidgetPredicate(
      (widget) => widget is TextField && widget.decoration?.hintText == '搜索打印机',
    );
    await tester.enterText(search, 'Backup');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Epson_Backup').hitTestable());
    await tester.pumpAndSettle();
    expect(find.text('备用 Epson · EPSON L8050 Series · 右侧出纸口'), findsOneWidget);
    expect(bridge.calls, isNot(contains('switchTrialPrinter')));
    await tester.tap(confirm);
    await tester.pumpAndSettle();
    expect(bridge.arguments['switchTrialPrinter'], ['Epson', 'Epson_Backup']);
    expect(
      bridge.calls.where((method) => method == 'trialPrintItem'),
      hasLength(1),
    );
    expect(find.textContaining('关闭后请重新试印'), findsOneWidget);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    await tester.tap(trial);
    await tester.pumpAndSettle();
    expect(
      bridge.calls.where((method) => method == 'trialPrintItem'),
      hasLength(2),
    );
    expect(find.textContaining('试打印命令已受理'), findsOneWidget);
  });

  testWidgets('待打印隐藏历史送打错误，当前故障只在队列入口提示', (tester) async {
    final bridge = OfflineTrialBridge()..setStatus('ready');
    addTearDown(bridge.dispose);
    bridge.snapshot['state'] = {
      ...bridge.state,
      'autoPrint': true,
      'printerErrors': {'Epson': 'Bad state: 已送打印机后出现异常'},
    };
    await tester.pumpWidget(
      MaterialApp(
        home: Workstation(bridge: bridge, embedded: true, onBack: () {}),
      ),
    );
    await openCurrentPrintLocation(tester);
    expect(find.textContaining('已送打印机后出现异常'), findsNothing);
    bridge.setStatus('fault');
    await tester.pumpAndSettle();
    expect(find.text('打印队列 · 故障'), findsOneWidget);
    expect(find.textContaining('请查看设备面板'), findsNothing);
    expect(find.text('重新检测'), findsNothing);
    expect(bridge.calls, isNot(contains('printJobs')));
    expect(bridge.calls, isNot(contains('trialPrintItem')));
  });

  testWidgets('窄窗口故障详情可以展开技术信息并重检恢复', (tester) async {
    await tester.binding.setSurfaceSize(const Size(410, 540));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final bridge = OfflineTrialBridge();
    bridge.snapshot['state'] = {...bridge.state, 'autoPrint': true};
    addTearDown(bridge.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Workstation(bridge: bridge, embedded: true, onBack: () {}),
      ),
    );
    await openCurrentPrintLocation(tester);
    await tester.tap(find.text('打印队列 · 离线'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('故障详情'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('技术信息'));
    await tester.tap(find.text('技术信息'));
    await tester.pumpAndSettle();
    expect(find.textContaining('工作台 '), findsWidgets);
    await tester.tap(find.text('重新检测').last);
    await tester.pumpAndSettle();
    expect(find.text('就绪'), findsOneWidget);
    expect(bridge.arguments['refreshPrinterStatus'], ['Epson']);
    expect(bridge.calls, isNot(contains('printJobs')));
    expect(tester.takeException(), isNull);
  });

  testWidgets('打印机状态可以复制专用诊断摘要', (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final bridge = OfflineTrialBridge();
    addTearDown(bridge.dispose);
    bridge.printerStates.single['lastReadAt'] = DateTime.utc(
      2026,
      12,
      7,
      4,
      26,
    ).millisecondsSinceEpoch;
    Object? clipboardText;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        clipboardText = (call.arguments as Map)['text'];
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Workstation(bridge: bridge, embedded: true, onBack: () {}),
      ),
    );
    await openCurrentPrintLocation(tester);
    final queue = find.text('打印队列 · 离线');
    expect(
      find.ancestor(of: queue, matching: find.byType(AppBar)),
      findsOneWidget,
    );
    expect(
      tester.getCenter(queue).dx,
      lessThan(tester.getCenter(find.text('自动打印')).dx),
    );
    await tester.tap(queue);
    await tester.pumpAndSettle();
    expect(find.text('上次读数 12:26'), findsOneWidget);
    await tester.tap(find.text('故障详情').last);
    await tester.pumpAndSettle();
    expect(find.textContaining('12:26:00  状态变化'), findsOneWidget);
    await tester.tap(find.text('复制诊断信息'));
    await tester.pumpAndSettle();
    expect(clipboardText, contains('打印机　Epson'));
    expect(clipboardText, contains('12:26:00  状态变化'));
    expect(bridge.calls, isNot(contains('refreshPrinterStatus')));
    expect(find.text('打印机诊断已复制'), findsOneWidget);
    expect(bridge.calls, isNot(contains('trialPrintItem')));
    expect(bridge.calls, isNot(contains('printJobs')));
  });

  testWidgets('打印点使用同一授权的点位名称，并在自动打印时只允许进入当前点', (tester) async {
    tester.view.physicalSize = const Size(375, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    setMockWorkstationCredentials({
      '${PrintEnrollment.prefix}default': jsonEncode({
        'id': 'default',
        'location': '一楼取片区',
        'createdAt': '2026-11-24T00:00:00Z',
      }),
    });
    final bridge = LocationSwitchBridge();
    addTearDown(bridge.dispose);
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: const TextScaler.linear(1.4),
            disableAnimations: true,
          ),
          child: child!,
        ),
        home: Workstation(bridge: bridge, embedded: true, onBack: () {}),
      ),
    );
    await tester.pumpAndSettle();
    final other = find.byKey(const ValueKey('print-location-other'));
    expect(find.text('打印点'), findsOneWidget);
    expect(find.text('本机已开通 2 个打印点'), findsOneWidget);
    expect(find.text('一楼取片区'), findsOneWidget);
    expect(find.text('隔离测试景区'), findsNothing);
    expect(find.text('另一景区 · NEXT'), findsOneWidget);
    expect(find.text('请在当前打印点关闭自动打印后再切换。'), findsOneWidget);
    expect(find.text('待打印'), findsNothing);
    await tester.tap(other);
    await tester.pumpAndSettle();
    expect(bridge.calls, isNot(contains('activateScenicProfile')));
    await openCurrentPrintLocation(tester);
    expect(find.byTooltip('自动打印已开启'), findsOneWidget);
    expect(tester.widget<Switch>(find.byType(Switch)).value, isTrue);
    await tester.tap(find.byType(Switch));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('返回打印点列表'));
    await tester.pumpAndSettle();
    bridge.rejectSwitch = true;
    await tester.tap(other);
    await tester.pumpAndSettle();
    expect(find.text('打印权限已撤销'), findsOneWidget);
    await tester.tap(find.text('知道了'));
    await tester.pumpAndSettle();
    expect(find.text('待打印'), findsNothing);
    bridge.rejectSwitch = false;
    await tester.tap(other);
    await tester.pumpAndSettle();
    expect(bridge.arguments['activateScenicProfile'], [
      {'id': 'other'},
    ]);
    expect(find.text('待打印'), findsOneWidget);
    expect(find.text('另一景区'), findsNothing);
    expect(find.textContaining('打印服务已连接', findRichText: true), findsNothing);
    expect(find.text('检查更新'), findsNothing);
    await tester.tap(find.byTooltip('返回打印点列表'));
    await tester.pumpAndSettle();
    final current = find.byKey(const ValueKey('print-location-other'));
    expect(
      find.descendant(of: current, matching: find.text('当前使用')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('首次进入打印点列表可申请或查记录', (tester) async {
    setMockWorkstationCredentials({});
    final bridge = ControlledBridge(configured: false)
      ..snapshot['config'] = <String, dynamic>{};
    await tester.pumpWidget(
      MaterialApp(home: Workstation(bridge: bridge, embedded: true)),
    );
    await tester.pumpAndSettle();
    expect(find.text('还没有打印点'), findsOneWidget);
    expect(find.text('申请打印权限'), findsOneWidget);
    await tester.tap(find.text('申请记录（0）'));
    await tester.pumpAndSettle();
    expect(find.text('打印申请记录'), findsOneWidget);
    expect(find.text('暂无打印申请记录'), findsOneWidget);
    expect(find.text('待打印'), findsNothing);
    await tester.tap(find.widgetWithText(FilledButton, '关闭'));
    await tester.pumpAndSettle();
    expect(find.text('暂无打印申请记录'), findsNothing);
    expect(find.text('还没有打印点'), findsOneWidget);
  });

  testWidgets('短窗口可滚动查看打印申请记录，关闭按钮位置固定', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(375, 300);
    addTearDown(tester.view.reset);
    setMockWorkstationCredentials({
      for (var index = 1; index <= 6; index++)
        '${PrintEnrollment.prefix}print-$index': jsonEncode({
          'id': 'print-$index',
          'scenicName': '测试景区',
          'location': '点位 $index',
          'status': 'PENDING',
          'createdAt': DateTime.utc(2026, 11, index).toIso8601String(),
        }),
    });
    addTearDown(() => setMockWorkstationCredentials({}));
    final bridge = ControlledBridge();
    addTearDown(bridge.dispose);
    await tester.pumpWidget(
      MaterialApp(home: Workstation(bridge: bridge, embedded: true)),
    );
    await tester.pumpAndSettle();

    final open = find.text('申请记录（6）');
    final printPoint = find.byKey(const ValueKey('print-location-default'));
    final printPointBounds = tester.getRect(printPoint);
    final newest = find.text('测试景区 · 点位 6');
    final oldest = find.text('测试景区 · 点位 1');
    expect(newest, findsNothing);
    await tester.tap(open);
    await tester.pumpAndSettle();
    final dialog = find.byType(WorkstationFormDialog);
    final close = find.widgetWithText(FilledButton, '关闭');
    final closeBounds = tester.getRect(close);
    expect(newest.hitTestable(), findsOneWidget);
    expect(oldest.hitTestable(), findsNothing);
    await tester.scrollUntilVisible(
      oldest,
      100,
      scrollable: find
          .descendant(of: dialog, matching: find.byType(Scrollable))
          .first,
    );
    expect(oldest.hitTestable(), findsOneWidget);
    expect(tester.getRect(close), closeBounds);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(dialog, findsNothing);
    expect(open.hitTestable(), findsOneWidget);
    expect(tester.getRect(printPoint), printPointBounds);
    expect(tester.takeException(), isNull);
  });

  for (final (width, table) in [
    (375.0, false),
    (760.0, false),
    (768.0, true),
    (1280.0, true),
  ]) {
    testWidgetsWithThumbnailDownloads('生成中在宽度 $width 显示只读取片单并支持刷新', (
      tester,
      _,
    ) async {
      tester.view.physicalSize = Size(width, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final bridge = GeneratingQueueBridge();
      await tester.pumpWidget(
        MaterialApp(home: Workstation(bridge: bridge, embedded: true)),
      );
      await openCurrentPrintLocation(tester);
      bridge.calls.clear();
      final queueColumns = {
        '取片卡尾号 / 任务': '取片卡尾号 / 小票',
        '照片预览': '照片预览',
        '打印内容': '打印内容',
        '状态': '状态',
        '创建时间': '提交时间',
      };
      final columnStarts = table
          ? queueColumns.keys
                .map((label) => tester.getTopLeft(find.text(label)).dx)
                .toList()
          : const <double>[];

      await tester.tap(find.text('生成中'));
      await tester.pumpAndSettle();
      expect(
        bridge.arguments['queryJobs']?.first,
        containsPair('printStatus', 'GENERATING'),
      );
      expect(find.text('3893'), findsOneWidget);
      expect(find.text('小票 #9007199254740994'), findsOneWidget);
      expect(find.text('2026-11-21 09:20'), findsOneWidget);
      expect(find.text('AI 创意生成中'), findsOneWidget);
      expect(find.text('创意已生成 5 / 6 张'), findsOneWidget);
      if (table) {
        final generatingStarts = queueColumns.values.map(
          (label) => tester.getTopLeft(find.text(label)).dx,
        );
        expect(generatingStarts, orderedEquals(columnStarts));
      } else {
        expect(find.text('照片预览'), findsNothing);
      }
      expect(find.text('预计 11 张'), findsOneWidget);
      expect(find.text('开头片×1、原片×4、创意×6'), findsOneWidget);
      expect(
        find.byWidgetPredicate((w) => w is Image && w.image is MemoryImage),
        findsNWidgets(3),
      );
      expect(find.text('+1'), findsOneWidget);
      expect(bridge.arguments['previewJobImage'], [
        '${GeneratingQueueBridge.thumbnailBase}/103',
      ]);
      expect(find.byType(Checkbox), findsNothing);
      expect(find.byTooltip('查看照片'), findsNothing);
      expect(find.text('操作'), findsNothing);
      expect(find.text('打印本单'), findsNothing);
      expect(bridge.calls, ['queryJobs', ...List.filled(3, 'previewJobImage')]);

      bridge.generationStatus = 'UNKNOWN';
      await tester.tap(find.byTooltip('刷新生成中的任务'));
      await tester.pumpAndSettle();
      expect(find.text('创意已生成 5 / 6 张'), findsOneWidget);
      expect(find.text('需处理'), findsOneWidget);
      expect(find.text('第 1 张 · 如幻未查到原任务'), findsOneWidget);
      expect(find.text('打印本单'), findsNothing);

      if (width == 1280) {
        bridge.hasDetails = false;
        await tester.tap(find.byTooltip('刷新生成中的任务'));
        await tester.pumpAndSettle();
        expect(find.text('当前服务未提供打印明细'), findsOneWidget);
        expect(find.text('当前服务未提供原片预览'), findsOneWidget);
        expect(find.text('当前服务未提供生成进度'), findsOneWidget);
      }

      bridge.pending = false;
      await tester.tap(find.byTooltip('刷新生成中的任务'));
      await tester.pumpAndSettle();
      expect(find.text('暂无正在生成的任务'), findsOneWidget);

      await tester.tap(find.text('待打印'));
      await tester.pumpAndSettle();
      expect(
        bridge.arguments['queryJobs']?.first,
        containsPair('printStatus', 'UNPRINTED'),
      );
      expect(find.text('#9007199254740993'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }
  testWidgets('生成失败仅重试第 2 套第 4 张', (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final bridge = GeneratingQueueBridge()
      ..generationStatus = 'FAILED'
      ..retries = [
        {
          'taskId': '1989',
          'label': '第 2 套 · 第 4 张',
          'status': 'RESTART',
          'retryVersion': 'b' * 64,
        },
      ];
    final session = WorkstationSession(bridge);
    addTearDown(session.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Workstation(bridge: bridge, embedded: true, session: session),
      ),
    );
    await openCurrentPrintLocation(tester);
    await tester.tap(find.text('生成中'));
    await tester.pumpAndSettle();
    expect(find.text('可重试'), findsOneWidget);
    expect(find.text('第 2 套 · 第 4 张 · 生成失败'), findsOneWidget);
    expect(find.textContaining('再次计费'), findsNothing);
    expect(
      find.byTooltip('第 2 套 · 第 4 张 · 生成失败\n仅重试此张，供应商可能再次计费'),
      findsOneWidget,
    );
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(bridge.arguments['regenerateImage'], [
      '9007199254740994',
      '1989',
      'b' * 64,
    ]);
    await tester.pumpWidget(const SizedBox());
  });
  testWidgets('未确认的镜头一键重试，跳过查询和确认', (tester) async {
    tester.view.physicalSize = const Size(820, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final bridge = GeneratingQueueBridge()
      ..generationStatus = 'UNKNOWN'
      ..checks = [
        {'taskId': '9007199254740995', 'label': '第 3 张', 'status': 'READY'},
        {'taskId': '9007199254740997', 'label': '第 5 张', 'status': 'RUNNING'},
      ]
      ..retries = [
        {
          'taskId': '9007199254740996',
          'label': '第 1 张',
          'status': 'RESTART',
          'retryVersion': 'c' * 64,
        },
        {
          'taskId': '9007199254740995',
          'label': '第 3 张',
          'status': 'RESTART',
          'retryVersion': 'a' * 64,
        },
        {'taskId': '9007199254740998', 'label': '第 6 张', 'status': 'RUNNING'},
      ];
    final session = WorkstationSession(bridge);
    addTearDown(session.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Workstation(bridge: bridge, embedded: true, session: session),
      ),
    );
    await openCurrentPrintLocation(tester);
    await tester.tap(find.text('生成中'));
    await tester.pumpAndSettle();

    expect(find.text('可重试'), findsOneWidget);
    expect(find.textContaining('核对原任务'), findsNothing);
    expect(find.text('第 6 张 · 重试中'), findsOneWidget);
    expect(find.text('第 3 张 · 待确认'), findsOneWidget);
    expect(find.text('重试'), findsNWidgets(2));
    await tester.tap(find.text('重试').last);
    await tester.pumpAndSettle();
    expect(bridge.arguments['regenerateImage'], [
      '9007199254740994',
      '9007199254740995',
      'a' * 64,
    ]);
    expect(bridge.arguments.containsKey('checkGenerationImage'), isFalse);
    await tester.pumpWidget(const SizedBox());
  });
  for (final width in [820.0, 1280.0, 1600.0]) {
    testWidgets('工单在 $width 宽度可操作且ID不丢精度', (tester) async {
      tester.view.physicalSize = Size(width, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final bridge = ControlledBridge();
      await tester.pumpWidget(MaterialApp(home: Workstation(bridge: bridge)));
      await tester.pumpAndSettle();
      expect(find.text('#9007199254740993'), findsOneWidget);
      expect(find.text('4987'), findsOneWidget);
      expect(find.text('共 9 张'), findsOneWidget);
      expect(find.text('已完成 3 / 9 张'), findsOneWidget);
      expect(find.text('继续剩余'), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.tap(find.byType(Checkbox).last);
      await tester.pumpAndSettle();
      expect(find.text('已选 1 单'), findsOneWidget);
      expect(find.text('打印选中'), findsNothing);
      await tester.tap(find.text('继续剩余'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '续打'));
      await tester.pumpAndSettle();
      expect(bridge.calls, contains('continueJobs'));
      expect(bridge.arguments['continueJobs'], [
        ['9007199254740993'],
        {
          'progress': {
            '9007199254740993': {'attempt': 1, 'completedSheets': 3},
          },
        },
      ]);
    });
  }
  testWidgets('首次启动显示打印申请和申请记录', (tester) async {
    final bridge = ControlledBridge(configured: false);
    await tester.pumpWidget(MaterialApp(home: Workstation(bridge: bridge)));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(FilledButton, '申请打印权限'), findsOneWidget);
    expect(find.text('#9007199254740993'), findsNothing);
    expect(find.byType(TextField), findsNothing);
    await tester.tap(find.text('申请记录（0）'));
    await tester.pumpAndSettle();
    expect(find.text('暂无打印申请记录'), findsOneWidget);
  });

  testWidgets('打印申请景区使用浮层，点外收起且不移动点位输入框', (tester) async {
    setMockWorkstationCredentials({});
    addTearDown(() => setMockWorkstationCredentials({}));
    final bridge = ControlledBridge(configured: false)
      ..snapshot['config'] = <String, dynamic>{};
    addTearDown(bridge.dispose);
    Map<String, dynamic>? submitted;
    final client = MockClient((request) async {
      final Object data;
      if (request.url.path == '/api/miniprogram/scenics') {
        data = [
          {'id': '1', 'name': '景区甲'},
          {'id': '2', 'name': '景区乙'},
          {'id': '3', 'name': '景区丙'},
        ];
      } else if (request.method == 'POST') {
        expect(
          request.url.path,
          '/api/operation/print-workstation-enrollment/applications',
        );
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        submitted = body;
        data = {
          'id': body['requestId'],
          'scenicId': body['scenicId'],
          'status': 'PENDING',
        };
      } else {
        expect(request.method, 'GET');
        expect(
          request.url.path,
          '/api/operation/print-workstation-enrollment/applications/${submitted!['requestId']}',
        );
        data = {
          'id': submitted!['requestId'],
          'scenicId': submitted!['scenicId'],
          'status': 'REJECTED',
          'reviewReason': '请核对打印点名称',
        };
      }
      return http.Response(
        jsonEncode({'code': 200, 'data': data}),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    });
    await http.runWithClient(() async {
      await tester.pumpWidget(
        MaterialApp(home: Workstation(bridge: bridge, embedded: true)),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('申请打印权限'));
      // The progress indicator behind the dialog animates until it closes.
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));

      final dialog = find.byType(WorkstationFormDialog);
      final picker = find.widgetWithText(OutlinedButton, '选择景区');
      final name = find.widgetWithText(TextField, '申请人姓名');
      final location = find.widgetWithText(TextField, '具体地点');
      final submit = find.widgetWithText(FilledButton, '提交申请');
      for (final label in ['0/20', '0/60']) {
        final counter = find.text(label);
        final container = InputDecorator.containerOf(tester.element(counter))!;
        final bounds = container.localToGlobal(Offset.zero) & container.size;
        expect(bounds.contains(tester.getCenter(counter)), isTrue);
      }
      await tester.tap(submit);
      await tester.pump();
      expect(find.text('请选择景区').hitTestable(), findsWidgets);
      expect(find.text('请填写申请人姓名'), findsOneWidget);
      expect(find.text('请填写具体地点'), findsOneWidget);
      expect(submitted, isNull);

      final fieldBefore = tester.getRect(location);
      final buttonBefore = tester.getRect(submit);
      final close = find.byTooltip('关闭弹窗');
      expect(
        tester.getRect(close).right,
        greaterThan(tester.getRect(picker).center.dx),
      );
      expect(
        tester.getRect(close).bottom,
        lessThan(tester.getRect(picker).top),
      );
      await tester.tap(picker);
      await tester.pump();
      final lastOption = find.text('景区丙');
      final menu = tester.getRect(
        find.ancestor(of: lastOption, matching: find.byType(ListView)).first,
      );
      final trigger = tester.getRect(picker);
      expect(menu.top, greaterThan(trigger.bottom));
      expect(menu.left, trigger.left);
      expect(menu.width, trigger.width);
      expect(tester.getRect(location), fieldBefore);
      expect(tester.getRect(submit), buttonBefore);
      await tester.tap(find.text('申请打印权限').last);
      await tester.pump();
      expect(lastOption, findsNothing);
      expect(location.hitTestable(), findsOneWidget);
      await tester.enterText(name, '  李四  ');
      await tester.tap(picker);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      await tester.tap(find.text('景区乙'));
      await tester.pump();
      final longestLocation = '前台' * 30;
      final overlongLocation = '东$longestLocation';
      await tester.enterText(location, overlongLocation);
      await tester.pump();
      expect(find.text('61/60'), findsOneWidget);
      await tester.tap(submit);
      await tester.pump();
      expect(find.text('地点最多 60 个字符'), findsOneWidget);
      expect(find.text(overlongLocation), findsOneWidget);
      expect(submitted, isNull);
      await tester.enterText(location, '\u{20000}' * 49);
      await tester.tap(submit);
      await tester.pump();
      expect(find.text('姓名和地点合计过长，请缩短后提交'), findsOneWidget);
      expect(submitted, isNull);
      await tester.enterText(location, longestLocation);
      await tester.tap(submit);
      await tester.pumpAndSettle();

      expect(submit, findsNothing);
      expect(dialog, findsOneWidget);
      expect(find.text('打印申请记录'), findsOneWidget);
      expect(submitted, containsPair('scenicId', '2'));
      expect(submitted, containsPair('location', '李四 · $longestLocation'));
      expect(find.text('景区乙 · 李四 · $longestLocation'), findsOneWidget);
      expect(find.text('待审核'), findsOneWidget);
      await tester.tap(find.text('刷新申请状态'));
      await tester.pumpAndSettle();
      expect(find.text('已驳回'), findsOneWidget);
      expect(find.text('请核对打印点名称'), findsOneWidget);
      await tester.tap(find.widgetWithText(FilledButton, '关闭'));
      await tester.pumpAndSettle();
      expect(dialog, findsNothing);
      expect(find.text('申请记录（1）'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    }, () => client);
  });

  testWidgets('打印记录随内容收起，窄窗口可滚动、复制全部和关闭', (tester) async {
    tester.view.physicalSize = const Size(1000, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final bridge = ControlledBridge();
    addTearDown(bridge.dispose);
    final messenger = tester.binding.defaultBinaryMessenger;
    String? copiedText;
    var clipboardAvailable = false;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        if (!clipboardAvailable) throw PlatformException(code: 'unavailable');
        copiedText = (call.arguments as Map)['text'] as String;
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    await tester.pumpWidget(
      MaterialApp(home: Workstation(bridge: bridge, embedded: true)),
    );
    await openCurrentPrintLocation(tester);

    final entry = find.widgetWithText(TextButton, '打印记录');
    final dialog = find.byType(Dialog);
    final close = find.byTooltip('关闭弹窗');
    final copy = find.widgetWithText(TextButton, '复制');
    await tester.tap(entry);
    await tester.pumpAndSettle();
    expect(find.text('暂无打印记录'), findsOneWidget);
    expect(tester.widget<TextButton>(copy).onPressed, isNull);
    await tester.tap(close);
    await tester.pumpAndSettle();

    const at = '2026-11-25T09:21:03.123Z';
    const path =
        r'C:\Users\Workstation\AppData\Roaming\printing\configuration.json';
    bridge.snapshot['logs'] = [
      {'at': at, 'message': '配置 $path'},
      {'at': at, 'message': '代理已启动'},
    ];
    await tester.tap(entry);
    await tester.pumpAndSettle();
    final newest = find.text('代理已启动');
    final oldest = find.text('配置 $path');
    const displayTime = '2026-11-25 17:21:03.123';
    final dialogSurface = find
        .descendant(of: dialog, matching: find.byType(Material))
        .first;
    expect(tester.getSize(dialogSurface).height, lessThan(300));
    expect(
      tester.getTopLeft(newest).dy,
      lessThan(tester.getTopLeft(oldest).dy),
    );
    expect(tester.getTopLeft(find.text('事件')).dx, tester.getTopLeft(newest).dx);
    expect(find.text('北京时间'), findsOneWidget);
    expect(find.text(displayTime), findsNWidgets(2));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(dialog, findsNothing);

    bridge.snapshot['logs'] = [
      {'at': at, 'message': '配置 $path'},
      for (var i = 0; i < 24; i++) {'at': at, 'message': '运行事件 $i'},
    ];
    await tester.tap(entry);
    await tester.pumpAndSettle();
    tester.view.physicalSize = const Size(375, 420);
    await tester.pumpAndSettle();
    final logList = find.descendant(
      of: dialog,
      matching: find.byType(Scrollable),
    );
    expect(find.text('事件'), findsNothing);
    expect(find.text('运行事件 23').hitTestable(), findsOneWidget);
    expect(oldest.hitTestable(), findsNothing);
    await tester.tap(copy);
    await tester.pumpAndSettle();
    expect(find.text('复制失败，请重试'), findsOneWidget);
    expect(copiedText, isNull);
    clipboardAvailable = true;
    await tester.tap(copy);
    await tester.pumpAndSettle();
    expect(find.text('已复制全部日志'), findsOneWidget);
    expect(copiedText?.split('\n'), [
      for (var i = 23; i >= 0; i--) '$displayTime  运行事件 $i',
      '$displayTime  配置 $path',
    ]);
    await tester.scrollUntilVisible(oldest, 160, scrollable: logList);
    await tester.pumpAndSettle();
    expect(oldest.hitTestable(), findsOneWidget);
    expect(close.hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.tap(close);
    await tester.pumpAndSettle();
    expect(dialog, findsNothing);
  });

  testWidgets('自动和手动打印中可切换标签且不能重复打印', (tester) async {
    final bridge = ControlledBridge();
    addTearDown(bridge.dispose);
    await tester.pumpWidget(
      MaterialApp(home: Workstation(bridge: bridge, embedded: true)),
    );
    await openCurrentPrintLocation(tester);
    bridge.snapshot['state'] = {
      ...bridge.state,
      'autoPrint': true,
      'printBusy': true,
    };
    bridge.notifyListeners();
    await tester.pump();
    for (final entry in const {
      '生成中': 'GENERATING',
      '已打印': 'PRINTED',
      '查看批次': null,
      '待打印': 'UNPRINTED',
    }.entries) {
      await tester.tap(find.widgetWithText(TextButton, entry.key));
      await tester.pump();
      await tester.pump();
      if (entry.value == null) {
        expect(find.text('当天暂无收图'), findsOneWidget);
      } else {
        expect(
          bridge.arguments['queryJobs']?.first['printStatus'],
          entry.value,
        );
        expect(find.text('当天暂无收图'), findsNothing);
      }
      expect(find.text('正在打印，请勿关闭设备'), findsNothing);
    }
    await expectLater(bridge.run('printJobs'), throwsStateError);
    bridge.working = true;
    bridge.snapshot['state'] = {
      ...bridge.state,
      'autoPrint': false,
      'manualPrintBusy': true,
    };
    bridge.notifyListeners();
    await tester.pump();
    await tester.tap(find.widgetWithText(TextButton, '已打印'));
    await tester.pump();
    expect(bridge.arguments['queryJobs']?.first['printStatus'], 'PRINTED');
    await bridge.run('autoPrint', [true]);
    expect(bridge.arguments['autoPrint'], [true]);
    expect(bridge.working, isTrue);
  });

  testWidgets('查看批次在打印页标签栏内切换并读取机位', (tester) async {
    final bridge = ControlledBridge();
    addTearDown(bridge.dispose);
    await tester.pumpWidget(
      MaterialApp(home: Workstation(bridge: bridge, embedded: true)),
    );
    await openCurrentPrintLocation(tester);

    final tab = find.widgetWithText(TextButton, '查看批次');
    final printed = find.widgetWithText(TextButton, '已打印');
    expect(tester.getRect(printed).center.dy, tester.getRect(tab).center.dy);
    expect(tester.getRect(tab).left, greaterThan(tester.getRect(printed).left));
    expect(bridge.calls, isNot(contains('listBatchStations')));
    await tester.tap(tab);
    await tester.pumpAndSettle();
    expect(find.text('打印记录'), findsOneWidget);
    expect(find.byTooltip('刷新打印任务'), findsNothing);
    expect(find.text('待打印'), findsOneWidget);
    expect(find.textContaining('A08'), findsOneWidget);
    expect(find.text('当天暂无收图'), findsOneWidget);
    expect(bridge.arguments['listBatchStations'], isEmpty);
    expect(
      bridge.arguments['listPhotoBatches']?.single,
      containsPair('stationId', '317'),
    );
    await tester.tap(find.widgetWithText(TextButton, '待打印'));
    await tester.pumpAndSettle();
    expect(find.text('当天暂无收图'), findsNothing);
    expect(find.byTooltip('刷新打印任务'), findsOneWidget);
  });

  testWidgets('自动打印必须经过实际出纸确认', (tester) async {
    final bridge = ControlledBridge();
    await tester.pumpWidget(MaterialApp(home: Workstation(bridge: bridge)));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(Switch));
    await tester.pumpAndSettle();
    expect(find.text('开启自动打印'), findsNWidgets(2));
    expect(bridge.calls, isNot(contains('autoPrint')));
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(bridge.calls, isNot(contains('autoPrint')));
  });

  testWidgetsWithThumbnailDownloads('混选仅登记可确认的工单，按整单核对后提交', (tester, _) async {
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final bridge = ControlledBridge();
    final page = bridge.snapshot['state']['jobPage'];
    final job = page['list'][0] as Json;
    page['total'] = 3;
    page['list'] = [
      for (final id in ['679', '622'])
        {
          ...job,
          'id': id,
          'status': 'QUEUED',
          'attempt': 0,
          'completedSheets': 0,
        },
      {...job, 'id': '624', 'status': 'PRINTED'},
    ];
    await tester.pumpWidget(
      MaterialApp(
        home: Workstation(bridge: bridge, embedded: true, onBack: () {}),
      ),
    );
    await openCurrentPrintLocation(tester);
    await tester.tap(find.byType(Checkbox).first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('标记已打印（2 单）'));
    await tester.pumpAndSettle();
    expect(find.textContaining('跳过 1 单'), findsOneWidget);
    expect(find.textContaining('共 18 张'), findsOneWidget);
    expect(bridge.calls, isNot(contains('confirmPrinted')));
    await tester.tap(find.widgetWithText(FilledButton, '确认已打印'));
    await tester.pumpAndSettle();
    expect(bridge.arguments['confirmPrinted'], [
      ['679', '622'],
      {'679': 0, '622': 0},
      null,
      {'679': 9, '622': 9},
    ]);
  });

  testWidgetsWithThumbnailDownloads('勾选后原位显示批量操作，缩略图可直接打开预览', (
    tester,
    _,
  ) async {
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final bridge = ControlledBridge();
    final job = bridge.snapshot['state']['jobPage']['list'][0] as Json;
    job['status'] = 'QUEUED';
    job['completedSheets'] = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Workstation(bridge: bridge, embedded: true, onBack: () {}),
      ),
    );
    await openCurrentPrintLocation(tester);
    final tail = find.text('4987');
    final top = tester.getTopLeft(tail).dy;
    expect(find.text('隔离测试景区'), findsNothing);
    expect(find.textContaining('打印服务已连接', findRichText: true), findsNothing);
    expect(find.text('检查更新'), findsNothing);
    expect(find.text('自动打印'), findsOneWidget);
    expect(find.byTooltip('自动打印已关闭'), findsOneWidget);
    expect(tester.widget<Switch>(find.byType(Switch)).value, isFalse);
    expect(
      find.byKey(const ValueKey('print-settings-button')).hitTestable(),
      findsOneWidget,
    );
    expect(find.text('打印本单'), findsOneWidget);
    expect(find.text('打印选中'), findsNothing);
    await tester.tap(find.byType(Checkbox).last);
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(tail).dy, top);
    expect(find.text('打印选中'), findsOneWidget);
    expect(find.text('继续剩余'), findsNothing);
    await tester.tap(find.text('取消选择'));
    await tester.pumpAndSettle();
    expect(find.text('待打印'), findsWidgets);
    expect(find.text('生成中'), findsOneWidget);
    expect(find.text('已打印'), findsOneWidget);
    expect(find.text('全部任务'), findsNothing);
    expect(find.text('需处理'), findsNothing);
    await tester.tap(find.byTooltip('查看照片'));
    await tester.pumpAndSettle();
    expect(find.textContaining('取片码'), findsOneWidget);
    expect(find.textContaining('4987'), findsWidgets);
    expect(find.textContaining('打印预览'), findsOneWidget);
    expect(bridge.arguments['previewJob'], ['9007199254740993']);
    expect(bridge.calls, isNot(contains('printJobs')));
  });

  testWidgets('已打印列表在空领单期间保持筛选、勾选和重打入口稳定，写入仍互斥', (tester) async {
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final bridge = ControlledBridge();
    addTearDown(bridge.dispose);
    final job = {...bridge.jobs.single, 'status': 'PRINTED'};
    bridge.snapshot['state'] = {
      ...bridge.state,
      'jobQuery': {'printStatus': 'PRINTED'},
      'jobPage': {
        'list': [job],
        'pageNum': 1,
        'total': 1,
      },
    };
    await tester.pumpWidget(
      MaterialApp(
        home: Workstation(bridge: bridge, embedded: true, onBack: () {}),
      ),
    );
    await openCurrentPrintLocation(tester);
    final button = find.widgetWithText(OutlinedButton, '重新打印');
    final tab = find.widgetWithText(TextButton, '已打印');
    final pos = tester.getCenter(button);
    for (final polling in [true, false, true]) {
      bridge.snapshot['state'] = {
        ...bridge.state,
        'autoPrint': true,
        'pollingForJobs': polling,
        'printBusy': polling,
      };
      bridge.notifyListeners();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(tester.getCenter(button), pos);
      expect(tester.widget<OutlinedButton>(button).onPressed, isNotNull);
      expect(tester.widget<TextButton>(tab).onPressed, isNotNull);
      expect(find.byType(Checkbox), findsWidgets);
      for (final box in tester.widgetList<Checkbox>(find.byType(Checkbox))) {
        expect(box.onChanged, isNotNull);
      }
    }
    await tester.tap(find.byTooltip('刷新打印任务'));
    await tester.pump();
    expect(bridge.arguments['queryJobs']?.first['printStatus'], 'PRINTED');
    await expectLater(bridge.run('printJobs'), throwsStateError);
    expect(bridge.calls, isNot(contains('printJobs')));
  });

  testWidgets('空领单与后台刷新只更新队列指示，列表位置和空状态稳定', (tester) async {
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final bridge = ControlledBridge();
    addTearDown(bridge.dispose);
    bridge.snapshot['state'] = {
      ...bridge.state,
      'jobPage': {'total': 0, 'list': []},
      'printerStates': <Json>[
        {'printer': 'A', 'status': 'ready'},
      ],
    };
    tester.view.physicalSize = const Size(1280, 720);
    await tester.pumpWidget(
      MaterialApp(
        home: Workstation(bridge: bridge, embedded: true, onBack: () {}),
      ),
    );
    await openCurrentPrintLocation(tester);
    final label = find.text('打印队列');
    final empty = find.text('暂无符合条件的打印任务');
    final origin = tester.getCenter(empty);
    final button = tester.getCenter(label);
    for (final poll in [true, false]) {
      bridge.snapshot['state'] = {
        ...bridge.state,
        'autoPrint': true,
        'pollingForJobs': poll,
        'printBusy': poll,
        'listBusy': !poll,
        'quietListing': !poll,
      };
      bridge.notifyListeners();
      await tester.pump();
      if (poll) {
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.byType(CircularProgressIndicator), findsNothing);
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(bridge.busy, poll);
      expect(find.byType(LinearProgressIndicator), findsNothing);
      expect(find.text('正在打印，请勿关闭设备'), findsNothing);
      expect(tester.getCenter(empty), origin);
      expect(tester.getCenter(label), button);
      expect(
        tester.getCenter(find.byType(CircularProgressIndicator)).dx,
        lessThan(button.dx),
      );
    }
    bridge.snapshot['state'] = {
      ...bridge.state,
      'printBusy': true,
      'listBusy': false,
      'quietListing': false,
    };
    bridge.notifyListeners();
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(find.byTooltip(RegExp('正在打印，请勿关闭设备')), findsOneWidget);
    expect(tester.getCenter(empty), origin);
    expect(find.text('打印队列 · 打印中'), findsOneWidget);
  });

  testWidgets('自动打印无需 printStage，状态下方按完成张数更新进度', (tester) async {
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final bridge = LocationSwitchBridge();
    addTearDown(bridge.dispose);
    final job = {...bridge.jobs.single, 'status': 'PRINTING'};
    bridge.snapshot['state'] = {
      ...bridge.state,
      'autoPrint': true,
      'printBusy': true,
      'activePrintJobs': [job],
    };
    tester.view.physicalSize = const Size(1280, 800);
    await tester.pumpWidget(MaterialApp(home: Workstation(bridge: bridge)));
    for (final count in [0, 5, 9]) {
      job['completedSheets'] = count;
      bridge.notifyListeners();
      await tester.pump();
      final bar = find.byWidgetPredicate(
        (w) => w is LinearProgressIndicator && w.semanticsLabel == '工单打印进度',
      );
      expect(tester.widget<LinearProgressIndicator>(bar).value, count / 9);
      final label = find.text('$count / 9 张');
      final badge = find.widgetWithText(StatusBadge, '打印中');
      expect(
        tester.getTopLeft(bar).dy,
        greaterThan(tester.getBottomLeft(badge).dy),
      );
      expect(
        tester.getTopLeft(label).dy,
        greaterThan(tester.getBottomLeft(bar).dy),
      );
      expect(find.text('已完成 $count / 9 张'), findsNothing);
      expect(find.text('取消本单'), findsNothing);
      tester.view.physicalSize = const Size(820, 800);
    }
    job['printStage'] = 'WAITING_PAPER';
    job['completedSheets'] = 2;
    bridge.snapshot['state']['printerStates'] = <Json>[
      {'printer': 'A', 'status': 'fault', 'reason': '缺纸', 'reasonCode': 'PaperOut'},
    ];
    bridge.notifyListeners();
    await tester.pump();
    expect(find.text('等待补纸'), findsOneWidget);
    expect(find.text('打印队列 · 缺纸'), findsOneWidget);
    expect(find.text('补纸后队列正常 5 秒自动续打'), findsOneWidget);
    expect(find.text('2 / 9 张'), findsOneWidget);
    expect(find.text('打印中'), findsNothing);

    Future<void> tapDuringPrint(Finder target) async {
      await tester.tap(target);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
    }

    await tapDuringPrint(find.byType(Switch));
    expect(bridge.arguments['autoPrint'], [false]);
    expect(find.text('当前单结束后停止'), findsNothing);
    await tapDuringPrint(find.byTooltip('选择工单 #9007199254740993'));
    await tapDuringPrint(find.text('标记未打印'));
    expect(bridge.calls, isNot(contains('markWaitingJob')));
    await tapDuringPrint(find.text('确认标记未打印'));
    expect(bridge.arguments['markWaitingJob'], ['9007199254740993', 1, false]);
    await tapDuringPrint(find.byType(Switch));
    await tapDuringPrint(find.text('开启自动打印').last);
    expect(bridge.arguments['autoPrint'], [true]);
    expect(find.byTooltip('自动打印已开启'), findsOneWidget);
    expect(find.text('等待补纸'), findsOneWidget);
    expect(find.text('2 / 9 张'), findsOneWidget);

    job['printStage'] = 'WAITING_JAM';
    bridge.snapshot['state']['printerStates'] = <Json>[
      {'printer': 'A', 'status': 'fault', 'reason': '卡纸', 'reasonCode': 'PaperJam'},
    ];
    bridge.notifyListeners();
    await tester.pump();
    expect(find.text('等待清除卡纸'), findsOneWidget);
    expect(find.text('标记未打印前请先关闭自动打印'), findsOneWidget);
    await tapDuringPrint(find.text('标记已打印'));
    await tapDuringPrint(find.text('确认标记已打印'));
    expect(bridge.arguments['markWaitingJob'], ['9007199254740993', 1, true]);
    expect(find.text('打印队列 · 卡纸'), findsOneWidget);
    expect(find.text('清除卡纸后队列正常 5 秒自动续打'), findsOneWidget);
    expect(find.text('2 / 9 张'), findsOneWidget);
    expect(find.text('打印中'), findsNothing);
  });

  testWidgets('工单刷新后留在待打印，缺纸时可从同一行续打', (tester) async {
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final bridge = ControlledBridge();
    addTearDown(bridge.dispose);
    final job = bridge.jobs.single;
    final state = bridge.state;
    bridge.snapshot['state'] = state;
    void showQueue(List<Json> rows) {
      state['jobPage'] = {'list': rows, 'total': rows.length, 'pageNum': 1};
      bridge.notifyListeners();
    }

    showQueue([
      {...job, 'status': 'QUEUED', 'completedSheets': 0},
    ]);
    await tester.pumpWidget(
      MaterialApp(home: Workstation(bridge: bridge, embedded: true)),
    );
    await openCurrentPrintLocation(tester);
    final printLabelHeight = tester.getSize(find.text('打印本单')).height;
    await tester.tap(find.text('打印本单'));
    await tester.pumpAndSettle();
    expect(bridge.arguments['startSelectedPrintJob'], isNull);
    expect(find.text('已选 3 / 3 张'), findsOneWidget);
    final selectionDialog = find.byType(WorkstationFormDialog);
    final fullPreview = find.descendant(
      of: selectionDialog,
      matching: find.byIcon(Icons.open_in_full),
    );
    await tester.tap(fullPreview.at(1));
    await tester.pumpAndSettle();
    expect(bridge.arguments['previewJobImage'], [
      '/print-agents/jobs/${job['id']}/preview-files/PHOTO/2?preview=true',
    ]);
    await tester.tap(find.byTooltip('关闭弹窗').last);
    await tester.pumpAndSettle();
    expect(find.text('已选 3 / 3 张'), findsOneWidget);
    await tester.tap(find.text('原片'));
    await tester.pumpAndSettle();
    expect(find.text('已选 2 / 3 张 · 本单跳过 1 张'), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, '打印 2 张'));
    await tester.pumpAndSettle();
    expect(bridge.arguments['startSelectedPrintJob'], [
      [job['id']],
      {
        'selection': {
          'revision': 'a' * 64,
          'indexes': [0, 2],
        },
      },
    ]);

    expect(selectionDialog, findsNothing);
    state['printBusy'] = true;
    state['backgroundPrintBusy'] = true;
    state['activePrintJob'] = {
      ...job,
      'status': 'PRINTING',
      'printStage': 'PRINTING',
      'canCancel': true,
    };
    showQueue([]);
    await tester.pump();
    expect(find.text('#${job['id']}'), findsOneWidget);
    expect(find.text('打印中'), findsOneWidget);
    expect(find.text('3 / 9 张'), findsOneWidget);
    expect(find.text('已完成'), findsOneWidget);
    expect(find.text('打印本单'), findsNothing);
    expect(
      tester.widget<Switch>(find.byType(Switch).first).onChanged,
      isNotNull,
    );
    expect(tester.getSize(find.text('取消本单')).height, printLabelHeight);
    await tester.tap(find.text('取消本单'));
    // 打印队列持续转动，只推进弹窗过渡。
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.tap(find.text('确认取消本单'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(bridge.arguments['cancelPrintJob'], [job['id']]);

    state['printBusy'] = false;
    state.remove('backgroundPrintBusy');
    state.remove('activePrintJob');
    final failed = {...job, 'errorReason': '作业缺纸'};
    state['localPrintIssues'] = [failed];
    state['printIssues'] = {
      'list': [failed],
      'total': 1,
      'pageNum': 1,
      'pageSize': 10,
    };
    showQueue([]);
    await tester.pumpAndSettle();
    expect(find.text('#${job['id']}'), findsOneWidget);
    expect(find.text('缺纸中断'), findsOneWidget);
    expect(find.text('续打'), findsOneWidget);
    await tester.tap(find.text('续打'));
    await tester.pumpAndSettle();
    expect(bridge.calls, isNot(contains('continueJobs')));
    failed['attempt'] = 2;
    failed['completedSheets'] = 4;
    await tester.tap(find.widgetWithText(FilledButton, '续打'));
    await tester.pumpAndSettle();
    expect(bridge.arguments['continueJobs'], [
      [job['id']],
      {
        'progress': {
          job['id']: {'attempt': 1, 'completedSheets': 3},
        },
      },
    ]);

    state.remove('printIssues');
    state['localPrintIssues'] = [
      {...job, 'status': 'RESULT_UNCONFIRMED'},
    ];
    showQueue([]);
    await tester.pumpAndSettle();
    expect(find.text('#${job['id']}'), findsOneWidget);
    expect(find.text('待核对'), findsOneWidget);
    expect(find.text('续打'), findsNothing);

    state.remove('localPrintIssues');
    showQueue([]);
    await tester.pumpAndSettle();
    expect(find.text('#${job['id']}'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('左侧勾选中断工单后可直接标记整单已打印', (tester) async {
    tester.view.physicalSize = const Size(1280, 820);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final bridge = ControlledBridge();
    addTearDown(bridge.dispose);
    final job = bridge.snapshot['state']['jobPage']['list'][0] as Json;
    job['status'] = 'CLAIMED';
    bridge.snapshot['state'] = {
      ...bridge.state,
      'recoveryJobs': [
        {...job, 'status': 'RECOVERY_REQUIRED', 'attempt': 3},
      ],
    };
    await tester.pumpWidget(
      MaterialApp(home: Workstation(bridge: bridge, embedded: true)),
    );
    await openCurrentPrintLocation(tester);
    await tester.tap(find.byType(Checkbox).last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('标记已打印（1 单）'));
    await tester.pumpAndSettle();
    expect(find.textContaining('不会取消系统队列'), findsOneWidget);
    expect(bridge.calls, isNot(contains('confirmInterrupted')));
    await tester.tap(find.widgetWithText(FilledButton, '确认已打印'));
    await tester.pumpAndSettle();
    expect(bridge.arguments['confirmInterrupted'], [
      {job['id']: 3},
    ]);
    expect(bridge.calls, isNot(contains('confirmPrinted')));
    expect(bridge.calls, isNot(contains('printJobs')));
  });

  testWidgets('全选待打印和中断工单，只需确认一次，分别提交对应的领取次数', (tester) async {
    tester.view.physicalSize = const Size(1280, 820);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final bridge = ControlledBridge();
    addTearDown(bridge.dispose);
    final job = bridge.snapshot['state']['jobPage']['list'][0] as Json;
    job['status'] = 'QUEUED';
    job['attempt'] = 0;
    job['totalSheets'] = 9;
    bridge.snapshot['state'] = {
      ...bridge.state,
      'recoveryJobs': [
        {...job, 'id': '687', 'status': 'RECOVERY_REQUIRED', 'attempt': 2},
      ],
    };
    await tester.pumpWidget(
      MaterialApp(home: Workstation(bridge: bridge, embedded: true)),
    );
    await openCurrentPrintLocation(tester);
    await tester.tap(find.byType(Checkbox).first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('标记已打印（2 单）'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '确认已打印'));
    await tester.pumpAndSettle();
    expect(bridge.arguments['confirmInterrupted'], [
      {'687': 2},
    ]);
    expect(bridge.arguments['confirmPrinted'], [
      [job['id']],
      {job['id']: 0},
      null,
      {job['id']: 9},
    ]);
  });

  testWidgets('待核对按单张选择补印并阻止整单直接送打', (tester) async {
    tester.view.physicalSize = const Size(1280, 820);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final bridge = ControlledBridge();
    addTearDown(bridge.dispose);
    final job = bridge.snapshot['state']['jobPage']['list'][0] as Json;
    job['status'] = 'CLAIMED';
    bridge.snapshot['state'] = {
      ...bridge.state,
      'recoveryJobs': [
        {
          ...job,
          'status': 'RECOVERY_REQUIRED',
          'totalSheets': 3,
          'completedSheets': 1,
        },
      ],
    };
    await tester.pumpWidget(
      MaterialApp(home: Workstation(bridge: bridge, embedded: true)),
    );
    await openCurrentPrintLocation(tester);
    expect(find.text('打印本单'), findsNothing);
    final interrupted = bridge.state['recoveryJobs'].single as Json;
    interrupted['autoRecovering'] = true;
    bridge.notifyListeners();
    await tester.pump();
    expect(find.text('准备续打'), findsOneWidget);
    expect(find.text('核对打印'), findsNothing);
    interrupted.remove('autoRecovering');
    bridge.notifyListeners();
    await tester.pump();
    await tester.tap(find.text('核对打印'));
    await tester.pumpAndSettle();
    expect(find.text('已确认完成'), findsOneWidget);
    expect(find.text('尚未送打'), findsOneWidget);
    final firstPhoto = find.text('第 1 张 · 原片');
    final secondPhoto = find.text('第 2 张 · 原片');
    expect(
      tester.getTopLeft(firstPhoto).dx,
      lessThan(tester.getTopLeft(secondPhoto).dx),
    );
    final initial = tester.widget<FilledButton>(
      find.widgetWithText(FilledButton, '补印 1 张'),
    );
    expect(initial.onPressed, isNull);
    await tester.tap(find.text('第 3 张 · 原片'));
    await tester.pumpAndSettle();
    expect(find.text('确认已出齐'), findsOneWidget);
    tester.view.physicalSize = const Size(375, 540);
    await tester.pumpAndSettle();
    expect(find.text('确认已出齐').hitTestable(), findsOneWidget);
    expect(tester.getTopLeft(firstPhoto).dx, tester.getTopLeft(secondPhoto).dx);
    await tester.drag(firstPhoto, const Offset(0, -260));
    await tester.pumpAndSettle();
    expect(find.text('第 3 张 · 原片').hitTestable(), findsOneWidget);
    expect(find.text('已选 0 张补印'), findsOneWidget);
    expect(find.byTooltip('关闭弹窗').hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
    tester.view.physicalSize = const Size(1280, 820);
    await tester.pumpAndSettle();
    await tester.tap(find.text('第 3 张 · 原片'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('第 2 张 · 原片'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('已核对纸面和系统打印队列'));
    await tester.tap(find.text('已核对纸面和系统打印队列'));
    await tester.pumpAndSettle();
    expect(find.text('已选 2 张补印'), findsOneWidget);
    await tester.tap(find.text('第 3 张 · 原片'));
    await tester.pumpAndSettle();
    final changed = tester.widget<FilledButton>(
      find.widgetWithText(FilledButton, '补印 1 张'),
    );
    expect(changed.onPressed, isNull);
    await tester.tap(find.text('已核对纸面和系统打印队列'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '补印 1 张'));
    await tester.pumpAndSettle();
    expect(bridge.arguments['recoverPrintJob'], [
      job['id'],
      [1],
    ]);
    expect(bridge.calls, isNot(contains('printJobs')));
    expect(tester.takeException(), isNull);
  });

  for (final size in const [Size(1280, 820), Size(375, 620)]) {
    testWidgets('打印回执冲突需人工核对后才能归档，窗口 $size', (tester) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final bridge = ControlledBridge();
      addTearDown(bridge.dispose);
      bridge.resultConflict = {
        'attempt': 1,
        'status': 'FAILED',
        'completedSheets': 1,
      };
      final job = bridge.snapshot['state']['jobPage']['list'][0] as Json;
      bridge.snapshot['state'] = {
        ...bridge.state,
        'recoveryJobs': [
          {
            ...job,
            'status': 'RECOVERY_REQUIRED',
            'totalSheets': 2,
            'completedSheets': 2,
          },
        ],
      };
      await tester.pumpWidget(
        MaterialApp(home: Workstation(bridge: bridge, embedded: true)),
      );
      await openCurrentPrintLocation(tester);
      await tester.ensureVisible(find.text('核对打印'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('核对打印'));
      await tester.pumpAndSettle();
      expect(find.textContaining('本机已完成 2 张'), findsOneWidget);
      expect(find.textContaining('打印失败（1 张）'), findsOneWidget);
      expect(find.text('重试回写'), findsNothing);
      final submit = find.widgetWithText(FilledButton, '归档本机记录');
      expect(tester.widget<FilledButton>(submit).onPressed, isNull);
      await tester.ensureVisible(find.text('已核对纸面和系统打印队列'));
      await tester.tap(find.text('已核对纸面和系统打印队列'));
      await tester.pumpAndSettle();
      await tester.tap(submit);
      await tester.pumpAndSettle();
      expect(bridge.arguments['recoverPrintJob'], [
        job['id'],
        [],
        null,
        bridge.resultConflict,
      ]);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('重排保留打开弹窗时的状态和次数', (tester) async {
    final bridge = ControlledBridge();
    final job = bridge.snapshot['state']['jobPage']['list'][0] as Json;
    job['attempt'] = 2;
    await tester.pumpWidget(
      MaterialApp(
        home: Workstation(bridge: bridge, embedded: true, onBack: () {}),
      ),
    );
    await openCurrentPrintLocation(tester);
    await tester.tap(find.byTooltip('处理异常'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('标记未打印'));
    await tester.pumpAndSettle();
    expect(bridge.calls, isNot(contains('markUnprinted')));
    job['status'] = 'PRINTED';
    job['attempt'] = 3;
    await tester.tap(find.widgetWithText(FilledButton, '标记未打印'));
    await tester.pumpAndSettle();
    expect(bridge.arguments['markUnprinted'], [
      ['9007199254740993'],
      {'9007199254740993': 2},
      {'9007199254740993': 'FAILED'},
    ]);
    expect(bridge.calls, isNot(contains('printJobs')));
  });

  testWidgets('无清单的旧工单需要核对实物，禁止少报，保留原次数', (tester) async {
    tester.view.physicalSize = const Size(375, 620);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final bridge = ControlledBridge();
    final job = bridge.snapshot['state']['jobPage']['list'][0] as Json;
    job['completedSheets'] = 2;
    job['attempt'] = 2;
    job['paperCountRequired'] = true;
    job['errorReason'] = '缺纸';
    await tester.pumpWidget(
      MaterialApp(
        home: Workstation(bridge: bridge, embedded: true, onBack: () {}),
      ),
    );
    await openCurrentPrintLocation(tester);
    await tester.tap(find.byTooltip('处理异常'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认已打印'));
    await tester.pumpAndSettle();
    final field = find
        .descendant(of: find.byType(Form), matching: find.byType(TextFormField))
        .last;
    final submit = find.widgetWithText(FilledButton, '确认已打印');
    await tester.enterText(field, '1');
    await tester.tap(submit);
    await tester.pumpAndSettle();
    expect(find.textContaining('不能少于此数量'), findsOneWidget);
    expect(bridge.calls, isNot(contains('confirmPrinted')));
    job['attempt'] = 3;
    await tester.enterText(field, '3');
    await tester.tap(submit);
    await tester.pumpAndSettle();
    expect(bridge.arguments['confirmPrinted'], [
      ['9007199254740993'],
      {'9007199254740993': 2},
      {'9007199254740993': 3},
    ]);
    expect(bridge.calls, isNot(contains('printJobs')));
    expect(tester.takeException(), isNull);
  });

  testWidgets('异常菜单核对纸面后才确认已打印', (tester) async {
    tester.view.physicalSize = const Size(375, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final bridge = ControlledBridge();
    final job = bridge.snapshot['state']['jobPage']['list'][0] as Json;
    job['completedSheets'] = 9;
    job['attempt'] = 2;
    job['errorReason'] = '缺纸';
    await tester.pumpWidget(
      MaterialApp(
        home: Workstation(bridge: bridge, embedded: true, onBack: () {}),
      ),
    );
    await openCurrentPrintLocation(tester);
    expect(find.text('缺纸'), findsOneWidget);
    await tester.tap(find.byTooltip('处理异常'));
    await tester.pumpAndSettle();
    expect(find.text('继续剩余'), findsNothing);
    await tester.tap(find.text('确认已打印'));
    await tester.pumpAndSettle();
    expect(find.textContaining('请先核对纸面已齐'), findsOneWidget);
    expect(bridge.calls, isNot(contains('confirmPrinted')));
    job['attempt'] = 3; // 其他工作台在弹窗打开后已重试。
    await tester.tap(find.widgetWithText(FilledButton, '确认已打印'));
    await tester.pumpAndSettle();
    expect(bridge.arguments['confirmPrinted'], [
      ['9007199254740993'],
      {'9007199254740993': 2},
    ]);
    expect(bridge.calls, isNot(contains('printJobs')));
    expect(tester.takeException(), isNull);
  });
}
