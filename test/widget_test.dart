import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lvpai_ftp_client/auto_upload/cos_upload.dart';
import 'package:lvpai_ftp_client/auto_upload/station_upload.dart';
import 'package:lvpai_ftp_client/auto_upload/upload_slots.dart';
import 'package:lvpai_ftp_client/printing/print_bridge.dart';
import 'package:lvpai_ftp_client/printing/ui/photo_batch_page.dart';
import 'package:lvpai_ftp_client/profile_store.dart';
import 'package:lvpai_ftp_client/ui/auto_upload_panel.dart';
import 'package:lvpai_ftp_client/ui/transfer_page.dart';
import 'package:lvpai_ftp_client/workstation_account.dart';
import 'package:lvpai_ftp_client/workstation_session.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import 'support/mock_workstation_credentials.dart';

void main() {
  const apiBase = String.fromEnvironment(
    'LVPAI_WORKSTATION_API_BASE',
    defaultValue: 'https://hilvpai.com',
  );
  final gateway = Uri.parse(apiBase);
  late Directory support;

  setUp(() async {
    setMockWorkstationCredentials({});
    support = await Directory.systemTemp.createTemp('station-ui-');
  });

  tearDown(() async {
    await support.delete(recursive: true);
  });

  Future<void> showUpload(
    WidgetTester tester, {
    http.Client? batchClient,
    WorkstationSession? session,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: TransferPage(
          supportDirectory: () async => support,
          batchClient: batchClient,
          session: session,
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('拍摄点无需打印档案即可查询批次，切换页签保留筛选', (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    setMockWorkstationCredentials({
      'cos.auto.profile.v1': jsonEncode({
        'api': gateway.origin,
        'stationId': '317',
        'stationCode': 'A08',
        'scenicId': '5',
        'scenicName': '汉京中心',
        'token': 'a' * 64,
      }),
    });
    final calls = <Uri>[];
    final client = MockClient((request) async {
      expect(request.method, 'GET');
      expect(request.url.origin, gateway.origin);
      expect(
        request.url.path,
        '/api/operation/workstation-upload/stations/317/photo-batches',
      );
      expect(request.headers['x-workstation-token'], 'a' * 64);
      expect(request.headers, isNot(contains('x-print-agent-token')));
      expect(request.url.queryParameters.keys, unorderedEquals(['from', 'to']));
      calls.add(request.url);
      return http.Response(
        jsonEncode({
          'code': 200,
          'data': {
            'canWrite': false,
            'batches': [
              {
                'id': 'card-6969',
                'receivedAt': '2026-11-23T09:23:24Z',
                'status': 'CARD',
                'cardTail': '6969',
                'directory': 'aggregated',
                'targetPhotoId': '209',
                'targetCardId': '6969',
                'photos': [
                  {
                    'id': '209',
                    'receivedAt': '2026-11-23T09:23:24Z',
                    'ending': true,
                    'thumbnailUrl': 'https://example.invalid/photo.jpg',
                  },
                ],
              },
            ],
          },
        }),
        200,
      );
    });
    addTearDown(client.close);
    await showUpload(tester, batchClient: client);
    expect(find.text('最近入库'), findsOneWidget);
    expect(find.text('异常'), findsOneWidget);
    tester.view.physicalSize = const Size(680, 720);
    await tester.pumpAndSettle();
    expect(find.text('最近入库'), findsNothing);
    expect(find.textContaining('待传 0 · 异常 0'), findsOneWidget);
    expect(find.byTooltip('拍摄点操作'), findsOneWidget);
    tester.view.physicalSize = const Size(1280, 900);
    await tester.pumpAndSettle();
    await tester.tap(find.text('A08'));
    await tester.pumpAndSettle();
    if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) {
      final importButton = find.widgetWithText(OutlinedButton, '导入照片');
      expect(importButton, findsOneWidget);
      expect(find.text('拖入照片到这个拍摄点'), findsNothing);
      expect(
        find.ancestor(of: importButton, matching: find.byType(DropTarget)),
        findsOneWidget,
      );
      final importPosition = tester.getCenter(importButton);
      expect(
        importPosition.dy,
        greaterThan(tester.getBottomLeft(find.text('收图文件夹')).dy),
      );
      expect(
        importPosition.dx,
        greaterThan(tester.getCenter(find.text('失败')).dx),
      );
    }
    expect(find.text('照片批次'), findsOneWidget);
    expect(find.text('本机上传'), findsOneWidget);
    expect(find.text('本机暂无上传任务'), findsNothing);
    expect(find.text('取片批次'), findsNothing);
    expect(find.text('照片归属缺少景区档案'), findsNothing);
    final timeline = find.byType(PhotoBatchTimeline);
    expect(timeline, findsOneWidget);
    expect(tester.widget<PhotoBatchTimeline>(timeline).inline, isTrue);
    final date = find.descendant(
      of: timeline,
      matching: find.byTooltip('选择收图日期'),
    );
    expect(date, findsOneWidget);
    await tester.tap(find.textContaining('可疑归集').first);
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining('已归集').last);
    await tester.pumpAndSettle();
    expect(find.text('取片卡 6969'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('photo-actions-209')));
    await tester.pumpAndSettle();
    expect(find.text('查看图片'), findsOneWidget);
    expect(find.text('查询拍摄信息'), findsOneWidget);
    expect(find.text('删除照片'), findsNothing);
    expect(find.text('整批删除'), findsNothing);
    expect(calls, hasLength(1));
    expect(tester.takeException(), isNull);
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('刷新批次'));
    await tester.pumpAndSettle();
    expect(calls, hasLength(2));
    expect(find.text('取片卡 6969'), findsOneWidget);
    expect(find.byTooltip('选择拍摄点'), findsNothing);
    await tester.tap(find.text('本机上传'));
    await tester.pumpAndSettle();
    expect(find.text('本机暂无上传任务'), findsOneWidget);
    expect(timeline, findsNothing);
    await tester.tap(find.text('照片批次'));
    await tester.pumpAndSettle();
    expect(find.textContaining('已归集'), findsOneWidget);
    expect(calls, hasLength(2));
    tester.view.physicalSize = const Size(375, 812);
    await tester.pumpAndSettle();
    final uploadScroll = find
        .descendant(
          of: find.byType(CustomScrollView),
          matching: find.byType(Scrollable),
        )
        .first;
    tester.state<ScrollableState>(uploadScroll).position.jumpTo(0);
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(date, 160, scrollable: uploadScroll);
    await tester.pumpAndSettle();
    await tester.tap(date);
    await tester.pumpAndSettle();
    expect(find.textContaining(' · 今天'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  Future<void> pumpUntil(WidgetTester tester, bool Function() ready) async {
    for (var attempt = 0; attempt < 80; attempt++) {
      await tester.pump();
      if (ready()) break;
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
    }
    await tester.pumpAndSettle();
  }

  Future<void> waitForStationUi(
    WidgetTester tester,
    Finder finder, {
    bool present = true,
  }) async {
    await pumpUntil(tester, () => finder.evaluate().isNotEmpty == present);
    expect(finder, present ? findsOneWidget : findsNothing);
  }

  // 等待本地队列文件解锁，不释放服务端连接。
  Future<void> stopQueue(
    WidgetTester tester,
    WorkstationSession session,
  ) async {
    var stopped = false;
    final stop = session.updateUploads!(true).then((_) => stopped = true);
    await pumpUntil(tester, () => stopped);
    expect(stopped, isTrue);
    await stop;
  }

  testWidgets('桌面工作台默认并行处理四张图片、上传三张图片', (tester) async {
    final bridge = PrintBridge();
    final session = WorkstationSession(
      bridge,
      account: _StationDetailsAccount(gateway),
    )..scenic = _StationDetailsAccount.scenic;
    addTearDown(session.dispose);
    addTearDown(bridge.dispose);
    await showUpload(tester, session: session);
    await tester.tap(find.text('A08 · 原拍摄点'));
    await waitForStationUi(tester, find.text('返回拍摄点列表'));
    final panel = tester.widget<AutoUploadPanel>(find.byType(AutoUploadPanel));
    final uploader = panel.station.uploader;
    final release = Completer<void>();
    var preparing = 0, uploading = 0;
    final tasks = [
      for (var i = 0; i < 5; i++)
        uploader.preparationSlots!.runPrecheck(() {
          preparing++;
          return release.future;
        }),
      for (var i = 0; i < 4; i++)
        uploader.transferSlots!.run(() {
          uploading++;
          return release.future;
        }),
    ];
    final active = (preparing, uploading);
    release.complete();
    await Future.wait(tasks);
    await stopQueue(tester, session);
    expect(active, (4, 3));
    expect((preparing, uploading), (5, 4));
  });

  testWidgets('桌面监听状态与暂停操作并排，暂停后显示开始监听', (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final station = StationUpload(
      profile: CosUploadProfile(gateway.origin, '317', 'a' * 64),
      store: const ProfileStore(),
      support: support,
      inboxRoot: Directory(p.join(support.path, 'inbox')),
      transferSlots: UploadSlots(1),
      preparationSlots: UploadSlots(1),
    );
    try {
      await tester.runAsync(station.restore);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ListenableBuilder(
              listenable: station,
              builder: (context, child) => AutoUploadPanel(station: station),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final status = find.text('正在监听');
      final pause = find.widgetWithText(OutlinedButton, '暂停监听');
      expect(status, findsOneWidget);
      expect(pause, findsOneWidget);
      expect(find.text('监听中'), findsNothing);
      expect(find.text('正在监听 · 文件稳定后自动上传'), findsNothing);
      expect(tester.getCenter(status).dx, lessThan(tester.getCenter(pause).dx));
      expect(
        tester.getCenter(status).dy,
        closeTo(tester.getCenter(pause).dy, 1),
      );

      tester.view.physicalSize = const Size(375, 812);
      await tester.pumpAndSettle();
      expect(pause, findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.runAsync(() async {
        await tester.tap(pause);
        for (var attempt = 0; station.busy && attempt < 80; attempt++) {
          await Future<void>.delayed(const Duration(milliseconds: 25));
        }
      });
      await tester.pumpAndSettle();
      expect(find.text('开始监听'), findsOneWidget);
      expect(status, findsNothing);
      expect(station.uploader.running, isFalse);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(station.suspend);
      station.dispose();
    }
  }, skip: !(Platform.isWindows || Platform.isMacOS || Platform.isLinux));

  for (final size in [
    const Size(375, 812),
    const Size(812, 375),
    const Size(1280, 900),
  ]) {
    testWidgets('旧申请和手动绑定入口在 ${size.width}×${size.height} 不再显示', (
      tester,
    ) async {
      setMockWorkstationCredentials({
        'ftp.profile.v1': jsonEncode({'host': 'ftp.invalid'}),
      });
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await showUpload(tester);
      expect(find.text('申请拍摄点'), findsNothing);
      expect(find.text('手动关联拍摄点'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('收图操作菜单与三个点留有间距', (tester) async {
    const launchChannel = MethodChannel('plugins.flutter.io/url_launcher');
    final messenger = tester.binding.defaultBinaryMessenger;
    final openedFolders = <String>[];
    messenger.setMockMethodCallHandler(launchChannel, (call) async {
      expectSync(call.method, 'launch');
      openedFolders.add(call.arguments['url'] as String);
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(launchChannel, null));
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final folder = p.join(support.path, 'test-inbox');
    setMockWorkstationCredentials({
      'cos.auto.profile.v1': jsonEncode({
        'api': gateway.origin,
        'stationId': '317',
        'token': 'a' * 64,
        'stationCode': 'A17',
      }),
      'ftp.watch.v1': jsonEncode({'folder': folder, 'recursive': true}),
    });
    await showUpload(tester);
    expect(find.text('A17'), findsOneWidget);
    await tester.tap(find.text('A17'));
    await tester.pumpAndSettle();
    expect(find.text(folder), findsOneWidget);
    expect(find.text('恢复旧目录监听'), findsOneWidget);
    final trigger = find.byTooltip('文件夹操作');
    final changeFolder = find.widgetWithText(MenuItemButton, '更换收图文件夹');
    final openFolder = find.widgetWithText(MenuItemButton, '打开收图文件夹');
    for (final size in [const Size(1280, 900), const Size(375, 812)]) {
      tester.view.physicalSize = size;
      await tester.pumpAndSettle();
      expect(find.text('更换收图文件夹'), findsNothing);
      expect(find.text('打开收图文件夹'), findsNothing);
      final triggerRect = tester.getRect(trigger);
      await tester.tap(trigger);
      await tester.pumpAndSettle();
      expect(find.text('复制路径'), findsNothing);
      expect(find.text('更新拍摄点密钥'), findsNothing);
      expect(tester.getRect(trigger), triggerRect);
      expect(
        tester.getTopLeft(changeFolder).dy,
        greaterThan(triggerRect.bottom),
      );
      expect(
        tester.getBottomRight(openFolder).dx,
        lessThanOrEqualTo(size.width),
      );
      await tester.tap(openFolder);
      await tester.pumpAndSettle();
      expect(changeFolder, findsNothing);

      await tester.tap(trigger);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(changeFolder, findsNothing);
      expect(tester.takeException(), isNull);
    }
    expect(openedFolders, List.filled(2, p.toUri(folder).toString()));

    final narrowTrigger = tester.getRect(trigger);
    tester.view.physicalSize = Size(375, narrowTrigger.bottom + 64);
    await tester.pumpAndSettle();
    await tester.tap(trigger);
    await tester.pumpAndSettle();
    expect(tester.getBottomRight(openFolder).dy, lessThan(narrowTrigger.top));
    await tester.tapAt(Offset(12, narrowTrigger.bottom + 32));
    await tester.pumpAndSettle();
    expect(changeFolder, findsNothing);

    tester.view.physicalSize = const Size(1280, 900);
    await tester.pumpAndSettle();
    await tester.tap(find.text('返回拍摄点列表'));
    await tester.pumpAndSettle();
    expect(find.text('申请拍摄点'), findsNothing);
  });

  testWidgets('未分配时只显示一处刷新入口，分配后可直接连接拍摄点', (tester) async {
    final bridge = PrintBridge();
    final account = _StationDetailsAccount(gateway)..hasAssignment = false;
    final session = WorkstationSession(bridge, account: account)
      ..scenic = _StationDetailsAccount.scenic;
    addTearDown(session.dispose);
    addTearDown(bridge.dispose);
    await showUpload(tester, session: session);
    expect(find.text('暂未分配拍摄点'), findsOneWidget);
    expect(find.textContaining('这台电脑还没有关联拍摄点'), findsNothing);
    expect(find.text('刷新拍摄点'), findsOneWidget);
    account.hasAssignment = true;
    await tester.tap(find.text('刷新拍摄点'));
    await tester.pumpAndSettle();
    expect(find.text('暂未分配拍摄点'), findsNothing);
    expect(find.text('A08 · 原拍摄点'), findsOneWidget);
    expect(find.text('待连接'), findsOneWidget);
    expect(account.actions, isEmpty);
  });

  testWidgets('管理员看见摄影师和未分配拍摄点，仅已分配的可以进入', (tester) async {
    final bridge = PrintBridge();
    final account = _StationDetailsAccount(gateway)..admin = true;
    final session = WorkstationSession(bridge, account: account)
      ..scenic = _StationDetailsAccount.scenic;
    addTearDown(session.dispose);
    addTearDown(bridge.dispose);
    await showUpload(tester, session: session);
    expect(find.text('摄影师 · 张三'), findsOneWidget);
    expect(find.text('请先分配摄影师'), findsOneWidget);
    await tester.tap(find.text('A09 · 出口'), warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(account.actions, isEmpty);
    await tester.tap(find.text('A08 · 原拍摄点'));
    await tester.pumpAndSettle();
    expect(account.actions.containsKey('OPEN'), isTrue);
  });

  testWidgets('仅显示已分配的拍摄点，连接和释放使用同一份临时凭据', (tester) async {
    final bridge = PrintBridge();
    final account = _StationDetailsAccount(gateway);
    final session = WorkstationSession(bridge, account: account)
      ..scenic = _StationDetailsAccount.scenic;
    addTearDown(session.dispose);
    addTearDown(bridge.dispose);
    await showUpload(tester, session: session);
    await tester.tap(find.text('A08 · 原拍摄点'));
    await waitForStationUi(tester, find.text('返回拍摄点列表'));
    expect(account.actions.keys, ['OPEN']);
    await stopQueue(tester, session);
    await session.releaseStations!();
    expect(account.actions['OPEN'], hasLength(64));
    expect(account.actions['RELEASE'], account.actions['OPEN']);
  });

  testWidgets('重建工作台只续租本机占用，退出后清除凭据', (tester) async {
    late WorkstationSession session;
    Future<_StationDetailsAccount> start({String? holder}) async {
      final bridge = PrintBridge();
      final account = _StationDetailsAccount(gateway)
        ..occupied = holder != null
        ..holder = holder;
      session = WorkstationSession(bridge, account: account)
        ..scenic = _StationDetailsAccount.scenic;
      addTearDown(session.dispose);
      addTearDown(bridge.dispose);
      await showUpload(tester, session: session);
      return account;
    }

    await tester.binding.setSurfaceSize(const Size(1280, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final first = await start();
    expect(first.actions, isEmpty);
    expect(find.text('待连接'), findsOneWidget);
    expect(find.text('—'), findsNWidgets(3));
    expect(find.byTooltip('拍摄点操作'), findsNothing);
    final header = tester.getTopLeft(find.text('最近入库'));
    await tester.tap(find.text('A08 · 原拍摄点'));
    await waitForStationUi(tester, find.text('返回拍摄点列表'));
    final proof = first.actions['OPEN']!;
    await stopQueue(tester, session);
    await tester.pumpWidget(const SizedBox());
    final restarted = await start(holder: proof);
    await waitForStationUi(tester, find.byTooltip('拍摄点操作'));
    expect(restarted.actions, {'RENEW': proof});
    expect(tester.getTopLeft(find.text('最近入库')), header);
    expect(find.text('待连接'), findsNothing);
    expect(find.text('可连接'), findsNothing);
    await stopQueue(tester, session);
    await session.releaseStations!();
    expect(restarted.actions['RELEASE'], proof);
    await tester.pumpWidget(const SizedBox());
    final next = await start(holder: 'b' * 64);
    expect(next.actions, isEmpty);
    expect(tester.getTopLeft(find.text('最近入库')), header);
    expect(find.text('可同时连接'), findsOneWidget);
    expect(find.text('—'), findsNWidgets(3));
    expect(find.text('可连接'), findsOneWidget);
  });

  test('旧凭据不能接管其他设备，失效或空闲后不再自动申请', () async {
    final account = _StationDetailsAccount(gateway)..occupied = true;
    final r = (await account.assigned('5', 'UPLOAD')).single;
    final proof = 'a' * 64;
    await account.saveUploadProof(r, proof);
    expect(await account.restoreUploadProof(r), isNull);
    expect(account.actions, {'RENEW': proof});
    account.actions.clear();
    expect(await account.restoreUploadProof(r), isNull);
    await account.saveUploadProof(r, proof);
    account.occupied = false;
    final idle = (await account.assigned('5', 'UPLOAD')).single;
    expect(await account.restoreUploadProof(idle), isNull);
    expect(await account.restoreUploadProof(r), isNull);
    expect(account.actions, isEmpty);
  });

  test('恢复按环境、景区、拍摄点和授权隔离，短暂断网保留凭据', () async {
    final proof = 'c' * 64;
    final account = _StationDetailsAccount(gateway)
      ..occupied = true
      ..holder = proof;
    final r = (await account.assigned('5', 'UPLOAD')).single;
    await account.saveUploadProof(r, proof);
    final other = _StationDetailsAccount(Uri.parse('https://other.invalid'));
    expect(await other.restoreUploadProof(r), isNull);
    expect(other.actions, isEmpty);
    for (final (site, id, grant) in [
      ('6', '317', '1'),
      ('5', '318', '1'),
      ('5', '317', '2'),
    ]) {
      final changed = AssignedResource(site, {
        'id': id,
        'grantId': grant,
        'name': r.name,
        'code': r.code,
        'kind': r.kind,
        'occupied': true,
      });
      expect(await account.restoreUploadProof(changed), isNull);
    }
    expect(account.actions, isEmpty);
    account.offline = true;
    await expectLater(
      account.restoreUploadProof(r),
      throwsA(isA<WorkstationAccountError>()),
    );
    account.offline = false;
    expect(await account.restoreUploadProof(r), proof);
    expect(account.actions, {'RENEW': proof});
  });

  testWidgets('其他设备已连接时本机可同时进入', (tester) async {
    final bridge = PrintBridge();
    final account = _StationDetailsAccount(gateway)..occupied = true;
    final session = WorkstationSession(bridge, account: account)
      ..scenic = _StationDetailsAccount.scenic;
    addTearDown(session.dispose);
    addTearDown(bridge.dispose);
    await showUpload(tester, session: session);
    expect(find.text('可连接'), findsOneWidget);
    await tester.tap(find.text('A08 · 原拍摄点'));
    await tester.pumpAndSettle();
    await waitForStationUi(tester, find.text('返回拍摄点列表'));
    expect(account.actions.containsKey('OPEN'), isTrue);
    await stopQueue(tester, session);
  });

  testWidgets('刷新显示各拍摄点状态，移除单个拍摄点保留目录和旧配置隔离', (tester) async {
    const store = ProfileStore();
    final legacy = CosUploadProfile(
      gateway.origin,
      '317',
      'a' * 64,
      stationCode: 'A17',
    );
    setMockWorkstationCredentials({
      'cos.auto.profile.v1': jsonEncode(legacy.toJson()),
      'ftp.watch.v1': jsonEncode({'folder': 'test-inbox', 'recursive': true}),
    });
    await showUpload(tester);
    expect(find.text('未运行'), findsOneWidget);
    expect(find.textContaining('待恢复旧目录'), findsOneWidget);

    final added = CosUploadProfile(gateway.origin, '318', 'b' * 64);
    await store.saveCos(added, keepManagedDefault: true);
    await tester.tap(find.text('刷新拍摄点'));
    await waitForStationUi(tester, find.text('运行中'));
    expect(find.text('未运行'), findsOneWidget);
    final addedFolder = Directory(
      p.join(support.path, 'inbox', ProfileStore.uploadScope(gateway), '318'),
    );
    final marker = File(p.join(addedFolder.path, 'keep.txt'));
    await tester.runAsync(() => marker.writeAsString('保留本机文件'));
    final queueLog = await tester.runAsync(
      () async =>
          Directory(p.join(support.path, 'auto-upload'))
              .listSync(recursive: true)
              .whereType<File>()
              .singleWhere((file) => p.basename(file.path) == 'queue.jsonl'),
    );

    Future<void> openRemoval(String id) async {
      final row = find.byKey(ValueKey(id));
      await tester.tap(
        find.descendant(of: row, matching: find.byTooltip('拍摄点操作')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('释放拍摄点'));
      await tester.pumpAndSettle();
    }

    await openRemoval('318');
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.text('拍摄点 318'), findsOneWidget);
    await openRemoval('318');
    await tester.tap(find.text('确认释放'));
    await waitForStationUi(tester, find.text('拍摄点 318'), present: false);
    expect((await store.loadStations(gateway)).single.stationId, '317');
    expect(await tester.runAsync(marker.readAsString), '保留本机文件');
    expect(queueLog?.existsSync(), isTrue);

    await openRemoval('317');
    await tester.tap(find.text('确认释放'));
    await waitForStationUi(tester, find.text('A17'), present: false);
    await store.migrateUploads(gateway);
    expect(await store.loadStations(gateway), isEmpty);
    expect((await store.loadWatch(legacy))?['legacyFolder'], 'test-inbox');
    expect(find.text('A17'), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('另一个服务的拍摄点凭据和目录不会进入当前列表', (tester) async {
    setMockWorkstationCredentials({
      'cos.auto.profile.v1': jsonEncode({
        'api': 'https://old-upload.example',
        'stationId': '317',
        'token': 'a' * 64,
      }),
    });
    await showUpload(tester);
    expect(find.text('申请拍摄点'), findsNothing);
    expect(find.text('拍摄点 317'), findsNothing);
    expect(find.text('手动关联拍摄点'), findsNothing);
    for (final field in tester.widgetList<TextField>(find.byType(TextField))) {
      expect(field.controller?.text, isEmpty);
    }
  });
}

class _StationDetailsAccount extends WorkstationAccount {
  _StationDetailsAccount(super.origin);

  @override
  String get token => 'staff';

  static const scenic = (id: '5', name: '汉京中心', code: 'SOMA');
  ({WorkstationScenic scenic, String name, String code}) details = (
    scenic: scenic,
    name: '原拍摄点',
    code: 'A08',
  );

  @override
  Future<({WorkstationScenic scenic, String name, String code})> stationDetails(
    CosUploadProfile profile,
  ) async => details;

  final actions = <String, String>{};
  bool admin = false;
  bool hasAssignment = true;
  bool occupied = false;
  String? holder;
  bool offline = false;
  @override
  Future<List<AssignedResource>> assigned(String site, String kind) async => [
    if (admin)
      AssignedResource(site, {
        'id': '318',
        'grantId': '0',
        'name': '出口',
        'code': 'A09',
        'kind': kind,
        'occupied': false,
      }),
    if (hasAssignment)
      AssignedResource(site, {
        'id': '317',
        'grantId': '1',
        if (admin) 'photographer': '张三',
        'name': '原拍摄点',
        'code': 'A08',
        'kind': kind,
        'occupied': occupied,
      }),
  ];
  @override
  Future<void> connection(
    AssignedResource r,
    String action,
    String proof, {
    String? device,
  }) async {
    actions[action] = proof;
    if (offline) {
      throw const WorkstationAccountError('断网', temporarilyUnavailable: true);
    }
    if (action != 'OPEN' && occupied && proof != holder) {
      throw const WorkstationAccountError('拍摄点已被其他电脑占用', stateConflict: true);
    }
  }
}
