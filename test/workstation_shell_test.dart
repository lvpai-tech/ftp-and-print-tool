import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lvpai_ftp_client/app.dart';
import 'package:lvpai_ftp_client/auto_upload/cos_upload.dart';
import 'package:lvpai_ftp_client/desktop_lifecycle.dart';
import 'package:lvpai_ftp_client/profile_store.dart';
import 'package:lvpai_ftp_client/printing/print_assignment.dart';
import 'package:lvpai_ftp_client/ui/dropdown_field.dart';
import 'package:lvpai_ftp_client/ui/transfer_page.dart';
import 'package:lvpai_ftp_client/ui/workstation_shell.dart';
import 'package:lvpai_ftp_client/ui/workstation_activity_icon.dart';
import 'package:lvpai_ftp_client/workstation_account.dart';
import 'package:lvpai_ftp_client/workstation_session.dart';
import 'package:lvpai_ftp_client/workstation_storage.dart';
import 'package:material_ui/material_ui.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:tray_manager/tray_manager.dart';

import 'printing_workstation_test.dart'
    show ControlledBridge, testWidgetsWithThumbnailDownloads;
import 'support/mock_workstation_credentials.dart';

Finder keyed(String key) => find.byKey(ValueKey(key));

Future<void> open(WidgetTester tester, String key) async {
  await tester.ensureVisible(keyed(key));
  await tester.tap(keyed(key));
  await pumpTransition(tester);
}

Future<void> pumpTransition(WidgetTester tester) async {
  // 避免无尽动画导致 pumpAndSettle 超时（打印页/状态刷新可能持续重建）。
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

class WorkstationBridge extends ControlledBridge {
  static const printer = '隔离测试打印机';
  static const alternatePrinter = '备用测试打印机';
  String printerDriver = 'EPSON L8050 Series';
  bool failPrinterListing = false;
  bool failWindowsSave = false;
  Completer<void>? pendingWindowsSave;
  String? queueDefaultResolution = '360 x 360';
  List<Map<String, dynamic>> printerJobs = [];
  int shutdownCount = 0;

  WorkstationBridge({bool needsPrinterSelection = false}) {
    snapshot['config']['printer'] = needsPrinterSelection ? '' : printer;
    snapshot['config']['printerSelectionRequired'] = needsPrinterSelection;
  }

  void setPrinting(bool printing) {
    snapshot['state'] = {...state, 'printBusy': printing};
    notifyListeners();
  }

  @override
  Future<void> shutdown() async {
    await super.shutdown();
    shutdownCount++;
  }

  @override
  Future<dynamic> call(String method, [List<dynamic> args = const []]) async {
    if (method == 'windowsPhotoSettings') {
      calls.add(method);
      arguments[method] = args;
      final alternate = args.first == alternatePrinter;
      return {
        'driverName': printerDriver,
        'dpiX': 720,
        'dpiY': 720,
        'defaultMedia': '普通纸',
        'defaultQuality': 'Standard',
        'defaultResolution': '720 x 720 DPI',
        'photoOptions': {
          'media': [
            {'id': '1', 'label': '普通纸'},
            {'id': '325', 'label': 'Epson Premium Glossy'},
            {'id': '396', 'label': '光泽照片纸'},
            {'id': '353', 'label': '信封'},
          ],
          'quality': [
            {'id': 'HighQuality', 'label': 'HighQuality'},
          ],
          'resolution': [
            if (alternate)
              {'id': 'Normal', 'label': '360 x 360 DPI (Normal)'}
            else
              {'id': 'BestQuality', 'label': '720 x 720 DPI (BestQuality)'},
          ],
        },
      };
    }
    if (method == 'saveConfig' && Platform.isWindows) {
      calls.add(method);
      arguments[method] = args;
      await pendingWindowsSave?.future;
      if (failWindowsSave) throw StateError('保存打印机参数失败');
      snapshot['config'] = {...config, ...args.single as Map};
      notifyListeners();
      return snapshot;
    }
    if (method == 'listPrinters') {
      calls.add(method);
      arguments[method] = args;
      if (failPrinterListing) throw StateError('无法读取系统打印机');
      if (args.isNotEmpty && args.first == true) {
        return [
          {'Name': printer, 'DriverName': printerDriver},
          {'Name': alternatePrinter, 'DriverName': printerDriver},
        ];
      }
      return [printer, alternatePrinter];
    }
    if (method == 'printerStatus') {
      calls.add(method);
      arguments[method] = args;
      return {'printerStatus': 'Normal', 'jobs': printerJobs};
    }
    if (method == 'photoPrinterCapabilities') {
      calls.add(method);
      arguments[method] = args;
      return {
        if (queueDefaultResolution != null)
          'defaultResolution': queueDefaultResolution,
        'resolutions': ['360 x 360', '1440 x 1440', '720 x 720', '1200 x 600'],
        'epsonPhotoPreset': printerDriver == 'EPSON L8050 Series',
        'photoOptions': {
          'media': [
            if (printerDriver == 'EPSON L8050 Series') ...['0', '13'],
          ],
          'quality': ['4', '5'],
          'bidirectional': [
            if (printerDriver == 'EPSON L8050 Series') ...['0', '1'],
          ],
          'resolution': ['360 x 360', '720 x 720'],
        },
      };
    }
    if (method == 'photoPrinterResolution') {
      calls.add(method);
      arguments[method] = args;
      final dpi = args.last == true ? 720 : 360;
      return {'dpiX': dpi, 'dpiY': dpi};
    }
    return super.call(method, args);
  }
}

class _PreferencesBridge extends WorkstationBridge {
  final preferences = Completer<void>();

  @override
  Future<dynamic> call(String method, [List<dynamic> args = const []]) async {
    if (method == 'printerPreferences') return preferences.future;
    return super.call(method, args);
  }

  @override
  Future<void> shutdown() async {
    await preferences.future;
    await super.shutdown();
  }
}

class _RefreshingAccount extends WorkstationAccount {
  _RefreshingAccount() : super(Uri.https('workstation.example.test'));

  static const identity = WorkstationIdentity('1', '测试员工', 'operator', [
    (id: '1', name: '隔离测试景区', code: 'TEST'),
  ]);
  WorkstationIdentity? current = identity;
  String? savedScenic;
  WorkstationAccountError? refreshError;
  int refreshCount = 0;

  final points = <AssignedResource>[];
  void assignPrintPoint(String site) {
    points.add(
      AssignedResource(site, {
        'id': '4',
        'grantId': '7',
        'kind': 'PRINT',
        'name': '出口',
        'code': '',
        'occupied': false,
      }),
    );
    setMockWorkstationCredentials({
      '${PrintAssignment.prefix}7':
          '{"active":true,"id":"default","deviceToken":"test"}',
    });
  }

  @override
  Future<List<AssignedResource>> assigned(String site, String kind) async =>
      kind == 'PRINT' ? points.where((p) => p.site == site).toList() : [];

  @override
  String? get token => current == null ? null : 'test-workstation-session';

  @override
  Future<WorkstationIdentity?> restore() async {
    refreshCount++;
    if (refreshError case final error?) throw error;
    return current;
  }

  @override
  Future<String?> lastScenic(WorkstationIdentity user) async => savedScenic;

  @override
  Future<void> rememberScenic(
    WorkstationIdentity user,
    WorkstationScenic scenic,
  ) async => savedScenic = scenic.id;
}

class _SwitchingBridge extends WorkstationBridge {
  _SwitchingBridge({this.configuredScenicId});

  final String? configuredScenicId;
  late final _configuredSnapshot = snapshot;
  final scenicStarts = <String?>[];

  @override
  Future<void> start({
    String? personnelToken,
    Uri? personnelOrigin,
    String? scenicId,
    bool resume = false,
  }) async {
    scenicStarts.add(scenicId);
    snapshot = configuredScenicId == null || scenicId == configuredScenicId
        ? _configuredSnapshot
        : {};
    connected = true;
    notifyListeners();
  }
}

void main() {
  setUp(() {
    setMockWorkstationCredentials({});
    PackageInfo.setMockInitialValues(
      appName: '帧集快拍',
      packageName: 'ai.lvpai.lvpai_ftp_client',
      version: '2.3.4',
      buildNumber: '57',
      buildSignature: '',
    );
  });

  testWidgetsWithThumbnailDownloads('会话校验遇到 502 保留工作台和打开的弹窗，重试恢复后仍可识别失效会话', (
    tester,
    _,
  ) async {
    final account = _RefreshingAccount()..assignPrintPoint('1');
    final bridge = WorkstationBridge();
    final session = WorkstationSession(bridge, account: account);
    await tester.pumpWidget(PhotoFtpApp(session: session));
    await tester.pumpAndSettle();
    await open(tester, 'open-print');
    await open(tester, 'print-location-default');
    await tester.tap(find.byTooltip('查看照片'));
    await tester.pumpAndSettle();
    expect(find.text('1 / 3'), findsOneWidget);
    final shell = tester.state(
      find.byType(WorkstationShell, skipOffstage: false),
    );

    account.refreshError = const WorkstationAccountError(
      '工作台服务暂不可用（HTTP 502）',
      temporarilyUnavailable: true,
    );
    await tester.pump(const Duration(minutes: 1));
    await tester.pumpAndSettle();
    expect(find.text('1 / 3'), findsOneWidget);
    expect(bridge.shutdownCount, 0);
    expect(session.workspaceLocked, isFalse);
    expect(session.identity, same(_RefreshingAccount.identity));
    expect(find.textContaining('HTTP 502'), findsOneWidget);

    await tester.tap(find.byTooltip('关闭预览'));
    await tester.pumpAndSettle();
    expect(find.text('#9007199254740993'), findsOneWidget);
    account.refreshError = null;
    await tester.tap(find.text('重试连接'));
    await tester.pumpAndSettle();
    expect(find.textContaining('HTTP 502'), findsNothing);
    expect(tester.state(find.byType(WorkstationShell)), same(shell));
    expect(find.text('#9007199254740993'), findsOneWidget);

    account.current = null;
    await tester.pump(const Duration(minutes: 1));
    await tester.pumpAndSettle();
    expect(find.byType(WorkstationShell), findsNothing);
    expect(find.text('登录已失效，请重新登录。'), findsOneWidget);
    expect(bridge.shutdownCount, 1);
    await tester.pumpWidget(const SizedBox.shrink());
    session.dispose();
    bridge.dispose();
  });

  testWidgets('首次校验超时等待确认，工作台打开后超时会自动恢复', (tester) async {
    const timeout = WorkstationAccountError(
      '连接工作台服务超时，请重试',
      temporarilyUnavailable: true,
    );
    final account = _RefreshingAccount()..refreshError = timeout;
    final bridge = WorkstationBridge();
    final session = WorkstationSession(bridge, account: account);
    await tester.pumpWidget(PhotoFtpApp(session: session));
    await tester.pumpAndSettle();
    expect(find.byType(WorkstationShell), findsNothing);
    expect(find.text(timeout.message), findsOneWidget);
    expect(session.identity, isNull);

    account.refreshError = null;
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(find.byType(WorkstationShell), findsOneWidget);
    account.refreshError = timeout;
    await tester.pump(const Duration(minutes: 1));
    await tester.pumpAndSettle();
    expect(find.textContaining(timeout.message), findsOneWidget);
    final failedRefreshCount = account.refreshCount;

    account.refreshError = null;
    await tester.pump(const Duration(seconds: 10));
    await tester.pumpAndSettle();
    expect(account.refreshCount, failedRefreshCount + 1);
    expect(find.textContaining(timeout.message), findsNothing);
    expect(find.byType(WorkstationShell), findsOneWidget);
    expect(bridge.shutdownCount, 0);
    await tester.pumpWidget(const SizedBox.shrink());
    session.dispose();
    bridge.dispose();
  });

  testWidgets('上传存储检查失败时首页提示，重试通过后开放拍摄点列表', (tester) async {
    var accessible = false;
    final bridge = WorkstationBridge();
    final session = WorkstationSession(
      bridge,
      checkUploadStorage: () async {
        if (!accessible) throw WorkstationStorageError('钥匙串需要解锁');
      },
    );
    await tester.pumpWidget(PhotoFtpApp(session: session));
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(keyed('status-upload')).data, '上传配置需要处理');
    expect(tester.widget<Text>(keyed('status-print')).data, '自动打印已关闭');

    await open(tester, 'open-upload');
    expect(find.text('钥匙串需要解锁'), findsOneWidget);
    expect(find.text('申请拍摄点'), findsNothing);
    accessible = true;
    await tester.tap(find.text('重试读取拍摄点'));
    await tester.pumpAndSettle();
    expect(find.text('刷新拍摄点'), findsOneWidget);
  });

  testWidgets('Windows 和 macOS 首页可进入贴纸排版并返回', (tester) async {
    final bridge = WorkstationBridge();
    final session = WorkstationSession(bridge);
    addTearDown(bridge.dispose);
    addTearDown(session.dispose);
    await tester.pumpWidget(PhotoFtpApp(session: session));
    await tester.pumpAndSettle();
    await open(tester, 'open-stickers');
    expect(find.text('导入 PNG'), findsOneWidget);
    await tester.tap(find.byTooltip('返回工作台'));
    await tester.pumpAndSettle();
    expect(keyed('open-stickers'), findsOneWidget);
  }, skip: !Platform.isWindows && !Platform.isMacOS);

  testWidgets('桌面最小窗口的更多菜单提供检查更新入口', (tester) async {
    tester.view.physicalSize = const Size(820, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      PhotoFtpApp(session: WorkstationSession(WorkstationBridge())),
    );
    await tester.pumpAndSettle();

    final version = find.text('v2.3.4+57');
    final update = find.text('检查更新');
    expect(version, findsNothing);
    expect(update, findsNothing);
    await tester.tap(find.text('更多'));
    await tester.pumpAndSettle();
    expect(version, findsNothing);
    expect(update, findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  group('工作台顶栏', () {
    setUpAll(() async {
      final loader = FontLoader('SourceHanSansCN')
        ..addFont(rootBundle.load('assets/fonts/SourceHanSansCN-VF.ttf'));
      await loader.load();
    });
    for (final (width, dpi) in [
      (820.0, 1.0),
      (820.0, 1.25),
      (1426.0, 1.5),
      (1426.0, 1.75),
    ]) {
      testWidgets('${width.toInt()} 宽 $dpi 倍首页显示账号姓名，菜单在顶栏控件下方展开', (
        tester,
      ) async {
        tester.view.devicePixelRatio = dpi;
        tester.view.physicalSize = Size(width, 600) * dpi;
        addTearDown(tester.view.reset);
        const accountName = '测试值班员';
        final account = _RefreshingAccount()
          ..current = const WorkstationIdentity('7', accountName, 'admin', [
            (id: '21', name: '武陵源', code: 'WLY'),
            (id: '22', name: '蓝月谷', code: 'LYG'),
          ])
          ..savedScenic = '21';
        final session = WorkstationSession(
          _SwitchingBridge(),
          account: account,
        );
        await tester.pumpWidget(PhotoFtpApp(session: session));
        await tester.pumpAndSettle();

        final scenic = find.byTooltip('切换工作景区');
        for (final label in ['武陵源', accountName, '更多']) {
          final rich = tester.widget<RichText>(
            find.descendant(
              of: find.text(label),
              matching: find.byType(RichText),
            ),
          );
          final style = rich.text.style!;
          if (Platform.isWindows || Platform.isMacOS) {
            expect(style.fontFamily, 'SourceHanSansCN');
            expect(style.height, 20 / 14);
            expect(style.letterSpacing, 0);
          }
          expect(style.fontSize, 14);
          expect(style.fontWeight, FontWeight.w500);
        }
        final accountButton = find.byType(PopupMenuButton<String>);
        final moreButton = find.byType(PopupMenuButton<VoidCallback>);
        expect(find.text(accountName), findsOneWidget);
        for (final (button, item) in [
          (accountButton, '切换账号'),
          (moreButton, '打印取片码'),
        ]) {
          await tester.tap(button);
          await tester.pumpAndSettle();
          final popup = find.ancestor(
            of: find.text(item),
            matching: find.byWidgetPredicate(
              (widget) =>
                  widget is Material && widget.type == MaterialType.card,
            ),
          );
          final popupTop = tester.getTopLeft(popup).dy;
          for (final control in [scenic, accountButton, moreButton]) {
            expect(popupTop, greaterThan(tester.getBottomLeft(control).dy));
          }
          await tester.tapAt(const Offset(20, 240));
          await tester.pumpAndSettle();
          expect(find.text(item), findsNothing);
        }
        expect(find.byTooltip('当前账号：$accountName'), findsOneWidget);
      });
    }
  });

  testWidgets('顶栏直接展开可搜索下拉，切换受运行状态限制并保留上传页', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(420, 600);
    addTearDown(tester.view.reset);
    const first = (id: '21', name: '武陵源', code: 'WLY');
    const next = (id: '22', name: '蓝月谷', code: 'LYG');
    final account = _RefreshingAccount()
      ..current = const WorkstationIdentity('7', '测试员工', 'operator', [
        first,
        next,
      ])
      ..savedScenic = first.id;
    account.assignPrintPoint(first.id);
    final bridge = _SwitchingBridge(configuredScenicId: first.id);
    final session = WorkstationSession(bridge, account: account);
    await tester.pumpWidget(PhotoFtpApp(session: session));
    await tester.pumpAndSettle();
    expect(session.scenic, first);
    final switchScenic = find.byTooltip('切换工作景区');
    final search = find.widgetWithText(TextField, '搜索景区名称');
    await tester.tap(switchScenic);
    await tester.pumpAndSettle();
    expect(find.byType(Dialog), findsNothing);
    expect(find.text('照片工作台'), findsOneWidget);
    expect(
      tester.getRect(search).top,
      greaterThan(tester.getRect(switchScenic).bottom),
    );
    final currentOption = find.widgetWithText(ListTile, '武陵源');
    expect(tester.widget<ListTile>(currentOption).selected, isTrue);
    await tester.tap(currentOption);
    await tester.pumpAndSettle();
    expect(search, findsNothing);
    expect(bridge.shutdownCount, 0);

    await tester.tap(switchScenic);
    await tester.pumpAndSettle();
    await open(tester, 'open-upload');
    expect(search, findsNothing);
    final transfer = tester.state(find.byType(TransferPage));
    await tester.tap(switchScenic);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(search, findsNothing);
    expect(tester.state(find.byType(TransferPage)), same(transfer));

    Future<void> selectOtherScenic() async {
      await tester.tap(switchScenic);
      await tester.pumpAndSettle();
      await tester.enterText(search, '月谷');
      await tester.pumpAndSettle();
      expect(currentOption, findsNothing);
      await tester.tap(find.widgetWithText(ListTile, '蓝月谷'));
      await tester.pumpAndSettle();
    }

    session.setTransferActive(true);
    await tester.pumpAndSettle();
    await selectOtherScenic();
    expect(find.text('当前无法切换景区'), findsOneWidget);
    expect(session.scenic, first);
    expect(bridge.shutdownCount, 0);
    await tester.tap(find.text('关闭'));
    session.setTransferActive(false);
    await tester.pumpAndSettle();

    await selectOtherScenic();
    expect(session.scenic, next);
    expect(account.savedScenic, next.id);
    expect(bridge.shutdownCount, 1);
    expect(bridge.scenicStarts, [first.id, next.id]);
    expect(find.text('拍摄点'), findsOneWidget);
    expect(tester.state(find.byType(TransferPage)), isNot(same(transfer)));
    expect(session.updateUploads, isNotNull);

    await tester.tap(find.byTooltip('返回工作台'));
    await tester.pumpAndSettle();
    await open(tester, 'open-print');
    expect(find.text('取片点'), findsOneWidget);
    expect(find.text('暂未分配取片点'), findsOneWidget);
    expect(find.text('刷新取片点'), findsOneWidget);
    expect(find.text('本机已开通 0 个取片点'), findsNothing);
    expect(find.text('还没有取片点'), findsNothing);
    await tester.tap(switchScenic);
    await tester.pumpAndSettle();
    expect(
      tester.getTopLeft(search).dy,
      greaterThan(tester.getRect(switchScenic).bottom),
    );
    expect(
      tester.widget<ListTile>(find.widgetWithText(ListTile, '蓝月谷')).selected,
      isTrue,
    );
    await tester.tap(currentOption);
    await tester.pumpAndSettle();
    expect(session.scenic, first);
    expect(bridge.scenicStarts, [first.id, next.id, first.id]);
    expect(find.text('取片点'), findsOneWidget);
    tester.view.physicalSize = const Size(1280, 800);
    await tester.pumpAndSettle();
    await tester.tap(switchScenic);
    await tester.pumpAndSettle();
    expect(
      tester.getTopLeft(search).dy,
      greaterThan(tester.getRect(switchScenic).bottom),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(search, findsNothing);
    await open(tester, 'print-location-default');
    expect(switchScenic, findsNothing);
    expect(find.byTooltip('检查更新'), findsNothing);
    await tester.tap(find.byTooltip('返回取片点列表'));
    await tester.pumpAndSettle();
    expect(switchScenic, findsOneWidget);
  });

  testWidgets('拍摄点详情隐藏顶栏更新和景区选择，返回列表后恢复', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 800);
    addTearDown(tester.view.reset);
    final temporary = Directory.systemTemp.createTempSync('upload-header-');
    addTearDown(() => temporary.deleteSync(recursive: true));
    const pathProvider = MethodChannel('plugins.flutter.io/path_provider');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      pathProvider,
      (_) async => temporary.path,
    );
    addTearDown(() => messenger.setMockMethodCallHandler(pathProvider, null));
    const scenic = (id: '21', name: '武陵源', code: 'WLY');
    const other = (id: '22', name: '蓝月谷', code: 'LYG');
    await const ProfileStore().saveCos(
      CosUploadProfile(
        workstationUploadApiBase,
        '317',
        'a' * 64,
        stationCode: 'A08',
        scenicId: scenic.id,
        scenicName: scenic.name,
      ),
    );
    final bridge = WorkstationBridge();
    final session = WorkstationSession(bridge)
      ..scenic = scenic
      ..identity = const WorkstationIdentity('7', '测试员工', 'operator', [
        scenic,
        other,
      ]);
    addTearDown(bridge.dispose);
    addTearDown(session.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: WorkstationShell(
          session: session,
          onChangeScenic: (_, _) async {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    await open(tester, 'open-upload');
    final scenicSelector = find.byTooltip('切换工作景区');
    final update = keyed('workstation-update');
    expect(scenicSelector, findsOneWidget);
    expect(update, findsOneWidget);
    await open(tester, '317');
    expect(find.text('返回拍摄点列表'), findsOneWidget);
    expect(find.byTooltip('返回工作台'), findsOneWidget);
    expect(scenicSelector, findsNothing);
    expect(update, findsNothing);
    await tester.tap(find.text('返回拍摄点列表'));
    await tester.pumpAndSettle();
    expect(scenicSelector, findsOneWidget);
    expect(update, findsOneWidget);
    await open(tester, '317');
    await tester.tap(find.byTooltip('返回工作台'));
    await tester.pumpAndSettle();
    await open(tester, 'open-upload');
    expect(find.text('返回拍摄点列表'), findsNothing);
    expect(scenicSelector, findsOneWidget);
    expect(update, findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final width in [420.0, 820.0, 1280.0, 1600.0]) {
    testWidgets('工作台 ${width.toInt()}：首页进出并保留上传页', (tester) async {
      tester.view.physicalSize = Size(width, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final bridge = WorkstationBridge();
      await tester.pumpWidget(PhotoFtpApp(session: WorkstationSession(bridge)));
      await tester.pumpAndSettle();

      expect(find.text('照片工作台'), findsOneWidget);
      expect(
        width >= 800 ? find.bySemanticsLabel('帧集快拍') : find.text('帧集快拍'),
        findsOneWidget,
      );
      final version = find.text('v2.3.4+57');
      expect(version, findsNothing);
      expect(
        find.image(const AssetImage('assets/icons/home-upload-static.webp')),
        findsOneWidget,
      );
      expect(
        find.image(const AssetImage('assets/icons/home-print-static.webp')),
        findsOneWidget,
      );
      expect(tester.widget<Text>(keyed('status-upload')).data, '拍摄点待配置');
      expect(tester.widget<Text>(keyed('status-print')).data, '自动打印已关闭');
      final upload = keyed('open-upload');
      final print = keyed('open-print');
      expect(find.widgetWithText(FilledButton, '查看上传'), findsOneWidget);
      expect(find.widgetWithText(FilledButton, '进入打印'), findsOneWidget);
      final uploadButton = tester.getRect(upload);
      final printButton = tester.getRect(print);
      expect(uploadButton.width, printButton.width);
      if (width >= 800) {
        expect(uploadButton.right, lessThan(printButton.left));
        expect(uploadButton.top, printButton.top);
      } else {
        expect(uploadButton.left, printButton.left);
        expect(uploadButton.bottom, lessThan(printButton.top));
      }
      await open(tester, 'open-upload');
      expect(find.byType(TransferPage), findsOneWidget);
      expect(find.text('刷新拍摄点'), findsOneWidget);
      expect(version, findsNothing);
      final transferState = tester.state(find.byType(TransferPage));
      await tester.tap(find.byTooltip('返回工作台'));
      await tester.pumpAndSettle();
      await open(tester, 'open-print');
      expect(find.text('取片点'), findsOneWidget);
      expect(find.text('取片点名称'), width >= 820 ? findsOneWidget : findsNothing);
      expect(find.text('#9007199254740993'), findsNothing);
      await open(tester, 'print-location-default');
      expect(find.text('#9007199254740993'), findsOneWidget);
      expect(version, findsNothing);
      await tester.tap(find.byTooltip('返回取片点列表'));
      await tester.pumpAndSettle();
      await open(tester, 'print-settings-button');
      expect(find.text('景区档案'), findsNothing);
      await tester.ensureVisible(keyed('print-inspect-printers'));
      await tester.tap(keyed('print-inspect-printers'));
      await tester.pumpAndSettle();
      expect(find.text('隔离测试打印机：正常（0 项任务）'), findsOneWidget);
      expect(bridge.arguments['printerStatus'], [WorkstationBridge.printer]);
      expect(bridge.calls, isNot(contains('printJobs')));
      expect(bridge.calls, isNot(contains('autoPrint')));
      await tester.tap(find.byTooltip('返回工作台'));
      await tester.pumpAndSettle();
      expect(version, findsNothing);
      await open(tester, 'open-upload');
      expect(tester.state(find.byType(TransferPage)), same(transferState));
      expect(tester.takeException(), isNull);
    });
  }

  for (final size in [const Size(375, 800), const Size(1000, 680)]) {
    testWidgets('打印设置在 ${size.width} 宽显示对应平台的选项', (tester) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final bridge = WorkstationBridge();
      if (Platform.isWindows) bridge.snapshot['config']['printDpi'] = 1200;
      await tester.pumpWidget(PhotoFtpApp(session: WorkstationSession(bridge)));
      await tester.pumpAndSettle();
      await open(tester, 'open-print');
      await open(tester, 'print-settings-button');
      expect(find.text('打印参数'), findsOneWidget);
      final field = keyed('print-dpi-field');
      final save = find.text('保存打印设置');
      if (Platform.isMacOS) {
        expect(field, findsNothing);
        expect(find.text('使用最高 DPI'), findsNothing);
        expect(save, findsNothing);
        expect(bridge.calls, isNot(contains('saveConfig')));
        expect(find.textContaining('队列默认分辨率：360 × 360 DPI'), findsOneWidget);
        expect(find.textContaining('队列支持的分辨率：'), findsOneWidget);
        expect(find.textContaining('分辨率（IPP 读回）'), findsNothing);
        return;
      }
      if (Platform.isWindows) {
        expect(field, findsNothing);
        expect(save, findsNothing);
        final parameters = find.byTooltip('打印机参数');
        await tester.ensureVisible(parameters);
        await tester.tap(parameters);
        await tester.pumpAndSettle();
        expect(find.text('照片尺寸：4 × 6 英寸'), findsOneWidget);
        expect(find.text('相纸：有涂层，适合打印正式照片。'), findsOneWidget);
        expect(find.text('普通纸：日常复印纸，适合试打。'), findsOneWidget);
        expect(find.text('当前作业画布：720 × 720 DPI'), findsOneWidget);
        expect(find.text('双向打印在系统打印首选项中设置。'), findsOneWidget);
        final paper = tester.widget<DropdownField<Object>>(
          keyed('windows-photo-paper'),
        );
        expect(paper.options, hasLength(2));
        expect(keyed('windows-photo-media'), findsNothing);
        expect(keyed('windows-photo-quality'), findsOneWidget);
        expect(keyed('windows-photo-resolution'), findsOneWidget);
        expect(find.text('更多设置'), findsNothing);
        expect(find.text('打开系统打印首选项'), findsOneWidget);
        expect(bridge.arguments['windowsPhotoSettings'], [
          WorkstationBridge.printer,
          false,
          <String, String>{},
        ]);
        expect(bridge.calls, isNot(contains('saveConfig')));
        expect(tester.takeException(), isNull);
        return;
      } else if (!Platform.isMacOS) {
        await tester.ensureVisible(field);
        expect(tester.widget<TextFormField>(field).controller!.text, '300');
        await tester.enterText(field, '300.5');
        await tester.ensureVisible(save);
        await tester.tap(save);
        await tester.pumpAndSettle();
        expect(find.text('请输入 72–1200 之间的整数'), findsOneWidget);
        expect(bridge.calls, isNot(contains('saveConfig')));
        await tester.ensureVisible(field);
        await tester.enterText(field, '360');
      }
      await tester.ensureVisible(save);
      await tester.pumpAndSettle();
      await tester.tap(save);
      await tester.pumpAndSettle();
      expect(bridge.arguments['saveConfig'], [
        {
          'printer': WorkstationBridge.printer,
          if (!Platform.isMacOS && !Platform.isWindows) 'printDpi': 360,
          if (Platform.isWindows) 'highPrintQuality': true,
          if (Platform.isMacOS) 'epsonPhotoPreset': false,
        },
      ]);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('macOS 只为有 IPP 读数的作业显示分辨率，队列刷新后重新读取', (tester) async {
    final bridge = WorkstationBridge()
      ..printerJobs = [
        {'id': 7, 'resolution': '720 x 360'},
        {'id': 8},
      ];
    await tester.pumpWidget(PhotoFtpApp(session: WorkstationSession(bridge)));
    await tester.pumpAndSettle();
    await open(tester, 'open-print');
    await open(tester, 'print-settings-button');
    await open(tester, 'print-inspect-printers');
    expect(
      find.textContaining('作业 #7 分辨率（IPP 读回）：720 × 360 DPI'),
      findsOneWidget,
    );
    expect(find.textContaining('作业 #8 分辨率'), findsNothing);
    bridge.queueDefaultResolution = null;
    final refresh = find.text('刷新打印机');
    await tester.ensureVisible(refresh);
    await tester.pumpAndSettle();
    await tester.tap(refresh);
    await tester.pumpAndSettle();
    expect(find.textContaining('队列默认分辨率：CUPS 未报告'), findsOneWidget);
  }, skip: !Platform.isMacOS);

  testWidgets('macOS 打印设置在刷新时区分驱动缺失、查询失败与已发现队列', (tester) async {
    final bridge = WorkstationBridge()..printerDriver = 'Generic Printer';
    await tester.pumpWidget(PhotoFtpApp(session: WorkstationSession(bridge)));
    await tester.pumpAndSettle();
    await open(tester, 'open-print');
    await open(tester, 'print-settings-button');

    final guidance = find.text('未检测到 Epson L8050');
    final refresh = find.text('刷新打印机');
    expect(bridge.arguments['listPrinters'], [true]);
    expect(guidance, findsOneWidget);
    expect(find.text('打开 Epson L8050 官方驱动页'), findsOneWidget);

    bridge.failPrinterListing = true;
    await tester.tap(refresh);
    await tester.pumpAndSettle();
    expect(find.text('无法读取系统打印机', findRichText: true), findsOneWidget);
    expect(guidance, findsNothing);

    bridge.failPrinterListing = false;
    bridge.printerDriver = 'Epson L8050 Series - AirPrint';
    await tester.tap(refresh);
    await tester.pumpAndSettle();
    expect(guidance, findsNothing);
    expect(find.text('无法读取系统打印机', findRichText: true), findsNothing);

    final preferences = find.byTooltip('打印机参数');
    await tester.ensureVisible(preferences);
    await tester.tap(preferences);
    await tester.pumpAndSettle();
    expect(find.text('打印机参数'), findsOneWidget);
    expect(keyed('mac-photo-media'), findsNothing);
    await tester.tap(find.text('打开系统打印偏好'));
    await tester.pumpAndSettle();
    expect(bridge.arguments['printerPreferences'], [WorkstationBridge.printer]);
  }, skip: !Platform.isMacOS);

  testWidgets('窄窗通过 Mac 参数面板独立设置相纸与 DPI 并随队列保存', (tester) async {
    tester.view.physicalSize = const Size(420, 620);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final bridge = WorkstationBridge();
    await tester.pumpWidget(PhotoFtpApp(session: WorkstationSession(bridge)));
    await tester.pumpAndSettle();
    await open(tester, 'open-print');
    await open(tester, 'print-settings-button');

    final parameters = find.byTooltip('打印机参数');
    await tester.ensureVisible(parameters);
    await tester.tap(parameters);
    await tester.pumpAndSettle();
    expect(find.text('照片纸型：4 × 6 英寸'), findsOneWidget);
    expect(find.text('队列默认分辨率：360 × 360 DPI'), findsWidgets);
    Future<void> select(String field, String option) async {
      final trigger = find.descendant(
        of: keyed('mac-photo-$field'),
        matching: find.byType(OutlinedButton),
      );
      await tester.ensureVisible(trigger);
      await tester.tap(trigger);
      await tester.pumpAndSettle();
      await tester.tap(find.text(option).hitTestable().last);
      await tester.pumpAndSettle();
    }

    await tester.tap(find.byTooltip('关闭弹窗'));
    await tester.pumpAndSettle();

    await tester.tap(parameters);
    await tester.pumpAndSettle();
    expect(
      tester.widget<DropdownField<String>>(keyed('mac-photo-media')).value,
      '',
    );
    await select('media', 'Epson Premium Glossy');
    expect(bridge.arguments['saveConfig'], [
      {
        'printer': WorkstationBridge.printer,
        'epsonPhotoPreset': false,
        'macPhotoOptions': {'media': '13'},
      },
    ]);
    await select('resolution', '720 × 720 DPI');
    await tester.tap(find.text('完成'));
    await tester.pumpAndSettle();
    expect(find.text('保存打印设置'), findsNothing);
    expect(bridge.arguments['saveConfig'], [
      {
        'printer': WorkstationBridge.printer,
        'epsonPhotoPreset': false,
        'macPhotoOptions': {'media': '13', 'resolution': '720 x 720'},
      },
    ]);
    expect(tester.takeException(), isNull);
  }, skip: !Platform.isMacOS);

  testWidgets('窄窗可搜索并保存唯一打印机，旧配置有多个队列时提示重选', (tester) async {
    tester.view.physicalSize = const Size(420, 780);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final bridge = WorkstationBridge(needsPrinterSelection: true);
    await tester.pumpWidget(PhotoFtpApp(session: WorkstationSession(bridge)));
    await tester.pumpAndSettle();
    await open(tester, 'open-print');
    await open(tester, 'print-settings-button');
    final field = find.byType(DropdownField<String>);
    expect(field, findsOneWidget);
    expect(
      find.byTooltip(
        Platform.isMacOS || Platform.isWindows ? '打印机参数' : '打开系统打印偏好设置',
      ),
      findsOneWidget,
    );
    expect(
      find.text(
        Platform.isMacOS || Platform.isWindows
            ? '旧设置使用了多台打印机，请选择一台。'
            : '旧设置使用了多台打印机，请选择一台并保存。',
      ),
      findsOneWidget,
    );
    final save = find.widgetWithText(FilledButton, '保存打印设置');
    if (Platform.isMacOS || Platform.isWindows) {
      expect(save, findsNothing);
    } else {
      expect(tester.widget<FilledButton>(save).onPressed, isNull);
    }
    final arrow = find.descendant(
      of: field,
      matching: find.byIcon(Icons.keyboard_arrow_down_rounded),
    );
    await tester.ensureVisible(arrow);
    await tester.tap(arrow);
    await tester.pumpAndSettle();
    expect(
      find.text(WorkstationBridge.alternatePrinter).hitTestable(),
      findsOneWidget,
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(
      find.text(WorkstationBridge.alternatePrinter).hitTestable(),
      findsNothing,
    );
    await tester.tap(arrow);
    await tester.pumpAndSettle();
    final search = find.byWidgetPredicate(
      (widget) => widget is TextField && widget.decoration?.hintText == '搜索打印机',
    );
    await tester.enterText(search, '备用');
    await tester.pumpAndSettle();
    expect(
      find.widgetWithText(ListTile, WorkstationBridge.printer),
      findsNothing,
    );
    await tester.tap(
      find.text(WorkstationBridge.alternatePrinter).hitTestable(),
    );
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: field,
        matching: find.text(WorkstationBridge.alternatePrinter),
      ),
      findsOneWidget,
    );
    if (!Platform.isMacOS && !Platform.isWindows) {
      expect(bridge.calls, isNot(contains('saveConfig')));
    }
    if (Platform.isMacOS) {
      expect(bridge.arguments['photoPrinterCapabilities'], [
        WorkstationBridge.alternatePrinter,
      ]);
    }
    await open(tester, 'print-inspect-printers');
    expect(bridge.arguments['printerStatus'], [
      WorkstationBridge.alternatePrinter,
    ]);
    expect(find.text('备用测试打印机：正常（0 项任务）'), findsOneWidget);
    if (Platform.isWindows) {
      final patch = bridge.arguments['saveConfig']!.single as Map;
      expect(patch['printer'], WorkstationBridge.alternatePrinter);
      expect(
        (patch['photoPrinters'] as List).single['highPrintQuality'],
        isFalse,
      );
      expect(tester.takeException(), isNull);
      return;
    }
    if (!Platform.isMacOS) {
      await tester.ensureVisible(save);
      await tester.tap(save);
      await tester.pumpAndSettle();
    }
    expect(bridge.arguments['saveConfig'], [
      {
        'printer': WorkstationBridge.alternatePrinter,
        if (!Platform.isMacOS && !Platform.isWindows) 'printDpi': 300,
        if (Platform.isWindows) 'highPrintQuality': true,
        if (Platform.isMacOS) 'epsonPhotoPreset': false,
      },
    ]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('窄窗添加打印机弹窗保留抽屉选择并在确认后独立保存', (tester) async {
    tester.view.physicalSize = const Size(375, 520);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final bridge = WorkstationBridge();
    await tester.pumpWidget(PhotoFtpApp(session: WorkstationSession(bridge)));
    await tester.pumpAndSettle();
    await open(tester, 'open-print');
    await open(tester, 'print-settings-button');
    final add = find.widgetWithText(TextButton, '添加打印机');
    final dialog = find.byType(Dialog);
    Finder inDialog(Finder finder) =>
        find.descendant(of: dialog, matching: finder);
    final arrow = find.descendant(
      of: inDialog(find.byType(DropdownField<String>)),
      matching: find.byIcon(Icons.keyboard_arrow_down_rounded),
    );
    final location = inDialog(find.widgetWithText(TextFormField, '打印拍摄点置备注'));
    final save = inDialog(find.widgetWithText(FilledButton, '添加此打印机'));
    final cancel = inDialog(find.widgetWithText(OutlinedButton, '取消'));
    final alternate = find
        .text(WorkstationBridge.alternatePrinter)
        .hitTestable();
    Future<void> tap(Finder finder) async {
      await tester.ensureVisible(finder);
      await tester.tap(finder);
      await tester.pumpAndSettle();
    }

    await tap(add);
    expect(inDialog(find.text('添加打印机')), findsOneWidget);
    expect(tester.widget<FilledButton>(save).onPressed, isNull);
    final dialogBounds = tester.getRect(dialog);
    final saveBounds = tester.getRect(save);
    final trigger = inDialog(find.widgetWithText(OutlinedButton, '选择打印机'));
    final triggerBounds = tester.getRect(trigger);
    await tap(arrow);
    expect(
      find.widgetWithText(ListTile, WorkstationBridge.printer),
      findsNothing,
    );
    expect(alternate, findsOneWidget);
    expect(tester.getRect(dialog), dialogBounds);
    expect(tester.getRect(save), saveBounds);
    expect(tester.getTopLeft(alternate).dy, greaterThan(triggerBounds.bottom));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(alternate, findsNothing);
    expect(dialog, findsOneWidget);

    await tap(arrow);
    await tap(alternate);
    await tester.enterText(location, '取消的备注');
    await tap(cancel);
    expect(dialog, findsNothing);
    expect(
      tester
          .widget<DropdownField<String>>(find.byType(DropdownField<String>))
          .value,
      WorkstationBridge.printer,
    );
    expect(bridge.calls, isNot(contains('saveConfig')));

    await tap(add);
    await tap(arrow);
    await tap(alternate);
    expect(tester.widget<TextFormField>(location).controller!.text, isEmpty);
    await tap(save);
    expect(inDialog(find.text('请输入打印拍摄点置备注')), findsOneWidget);
    expect(bridge.calls, isNot(contains('saveConfig')));
    await tester.enterText(location, '右侧出纸口');

    if (Platform.isWindows) {
      await tap(inDialog(find.byTooltip('打印机参数')));
      final media = find.descendant(
        of: keyed('windows-photo-paper'),
        matching: find.byType(OutlinedButton),
      );
      await tap(media);
      await tap(find.text('相纸').hitTestable());
      await tap(find.text('应用到打印设置'));
      expect(bridge.calls, isNot(contains('saveConfig')));

      final pending = bridge.pendingWindowsSave = Completer<void>();
      bridge.failWindowsSave = true;
      await tap(save);
      expect(tester.widget<OutlinedButton>(cancel).onPressed, isNull);
      expect(
        tester
            .widget<IconButton>(
              inDialog(
                find.byWidgetPredicate(
                  (widget) => widget is IconButton && widget.tooltip == '关闭弹窗',
                ),
              ),
            )
            .onPressed,
        isNull,
      );
      expect(bridge.calls.where((call) => call == 'saveConfig'), hasLength(1));
      pending.complete();
      await tester.pumpAndSettle();
      await tap(find.text('知道了'));
      expect(tester.widget<TextFormField>(location).controller!.text, '右侧出纸口');
      bridge.failWindowsSave = false;
    }

    await tap(save);
    expect(dialog, findsNothing);
    expect(
      tester
          .widget<DropdownField<String>>(find.byType(DropdownField<String>))
          .value,
      WorkstationBridge.alternatePrinter,
    );
    final patch = bridge.arguments['saveConfig']!.single as Map;
    final devices = (patch['photoPrinters'] as List).cast<Map>();
    expect(devices.map((device) => device['printer']), [
      WorkstationBridge.printer,
      WorkstationBridge.alternatePrinter,
    ]);
    expect(devices.last['location'], '右侧出纸口');
    expect(patch.containsKey('printer'), isFalse);
    expect(
      devices.last['printDpi'],
      Platform.isMacOS || Platform.isWindows ? isNull : 300,
    );
    if (Platform.isMacOS) expect(devices.last['epsonPhotoPreset'], isFalse);
    if (Platform.isWindows) {
      expect(devices.last['windowsPhotoOptions'], {'media': '325'});
    }
    expect(devices.last['autoPrint'], isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('默认窗口的添加弹窗提示所有系统队列均已加入时无法添加', (tester) async {
    final bridge = WorkstationBridge()
      ..snapshot['config']['photoPrinters'] = [
        for (final name in [
          WorkstationBridge.printer,
          WorkstationBridge.alternatePrinter,
        ])
          {'printer': name, 'location': '', 'printDpi': 300, 'autoPrint': true},
      ];
    await tester.pumpWidget(PhotoFtpApp(session: WorkstationSession(bridge)));
    await tester.pumpAndSettle();
    await open(tester, 'open-print');
    await open(tester, 'print-settings-button');
    final add = find.widgetWithText(TextButton, '添加打印机');
    await tester.ensureVisible(add);
    await tester.tap(add);
    await tester.pumpAndSettle();
    final dialog = find.byType(Dialog);
    expect(dialog, findsOneWidget);
    expect(tester.getCenter(dialog), tester.getCenter(find.byType(Navigator)));
    expect(find.textContaining('没有可添加的打印机'), findsOneWidget);
    expect(
      tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, '添加此打印机'))
          .onPressed,
      isNull,
    );
    await tester.tap(find.byTooltip('关闭弹窗'));
    await tester.pumpAndSettle();
    expect(dialog, findsNothing);
    expect(bridge.calls, isNot(contains('saveConfig')));
  });

  testWidgets('Windows 和 Mac 完成位置备注后自动保存', (tester) async {
    final bridge = WorkstationBridge();
    await tester.pumpWidget(PhotoFtpApp(session: WorkstationSession(bridge)));
    await tester.pumpAndSettle();
    await open(tester, 'open-print');
    await open(tester, 'print-settings-button');
    final location = find.widgetWithText(InputDecorator, '打印拍摄点置备注');
    await tester.ensureVisible(location);
    await tester.pumpAndSettle();
    await tester.tap(location);
    await tester.pumpAndSettle();
    final editor = find.descendant(
      of: find.byType(Dialog),
      matching: find.byType(TextFormField),
    );
    await tester.enterText(editor, '前台左侧');
    expect(bridge.calls, isNot(contains('saveConfig')));
    await tester.tap(find.text('完成'));
    await tester.pumpAndSettle();
    final patch = bridge.arguments['saveConfig']!.single as Map;
    expect(patch['photoPrinters'].single['location'], '前台左侧');
    expect(find.text('前台左侧'), findsOneWidget);
    expect(find.text('保存打印设置'), findsNothing);
  }, skip: !Platform.isMacOS && !Platform.isWindows);

  testWidgets('Windows 窄窗保存纸张、失败回退并保留队列参数', (tester) async {
    tester.view.physicalSize = const Size(375, 650);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    const originalOptions = {
      'media': '396',
      'quality': 'HighQuality',
      'resolution': 'BestQuality',
    };
    final bridge = WorkstationBridge()
      ..snapshot['config']['photoPrinters'] = [
        for (final printer in [
          WorkstationBridge.printer,
          WorkstationBridge.alternatePrinter,
        ])
          {
            'printer': printer,
            'location': '',
            'highPrintQuality': false,
            'autoPrint': true,
            if (printer == WorkstationBridge.printer)
              'windowsPhotoOptions': originalOptions,
          },
      ];
    await tester.pumpWidget(PhotoFtpApp(session: WorkstationSession(bridge)));
    await tester.pumpAndSettle();
    await open(tester, 'open-print');
    await open(tester, 'print-settings-button');

    Future<void> tap(Finder finder) async {
      await tester.ensureVisible(finder);
      await tester.tap(finder);
      await tester.pumpAndSettle();
    }

    Future<void> parameter(String name) => tap(find.byTooltip('打印机参数 · $name'));
    Future<void> select(String field, String label) async {
      await tap(
        find.descendant(
          of: keyed('windows-photo-$field'),
          matching: find.byType(OutlinedButton),
        ),
      );
      await tap(find.text(label).hitTestable().last);
    }

    Map row(int index) =>
        (bridge.config['photoPrinters'] as List)[index] as Map;

    Finder paperLabel(String label) => find.descendant(
      of: keyed('windows-photo-paper'),
      matching: find.text(label),
    );

    await parameter(WorkstationBridge.printer);
    expect(paperLabel('相纸'), findsOneWidget);
    expect(row(0)['windowsPhotoOptions'], originalOptions);
    await select('paper', '相纸');
    expect(row(0)['windowsPhotoOptions'], {...originalOptions, 'media': '325'});
    await select('paper', '普通纸');
    expect(paperLabel('普通纸'), findsOneWidget);
    expect(row(0)['windowsPhotoOptions'], {...originalOptions, 'media': '1'});
    expect(row(1)['windowsPhotoOptions'], isNull);

    bridge.failWindowsSave = true;
    await select('paper', '相纸');
    expect(find.text('保存打印机参数失败', findRichText: true), findsOneWidget);
    await tap(find.text('知道了'));
    expect(paperLabel('普通纸'), findsOneWidget);
    expect(row(0)['windowsPhotoOptions'], {...originalOptions, 'media': '1'});
    bridge.failWindowsSave = false;
    await select('paper', '相纸');
    expect(paperLabel('相纸'), findsOneWidget);
    expect(row(0)['windowsPhotoOptions'], {...originalOptions, 'media': '325'});
    await select('quality', '跟随驱动（标准）');
    expect(row(0)['windowsPhotoOptions'], {
      'media': '325',
      'resolution': 'BestQuality',
    });
    await tap(find.text('完成'));

    await parameter(WorkstationBridge.alternatePrinter);
    expect(paperLabel('普通纸'), findsOneWidget);
    await select('paper', '相纸');
    expect(paperLabel('相纸'), findsOneWidget);
    expect(row(1)['windowsPhotoOptions'], {'media': '325'});
    await select('resolution', '360 × 360 DPI (Normal)');
    expect(row(1)['windowsPhotoOptions'], {
      'media': '325',
      'resolution': 'Normal',
    });
    expect(row(0)['windowsPhotoOptions'], {
      'media': '325',
      'resolution': 'BestQuality',
    });
    await tap(find.text('打开系统打印首选项'));
    expect(bridge.arguments['printerPreferences'], [
      WorkstationBridge.alternatePrinter,
    ]);
    await tap(find.text('完成'));
    expect(find.text('保存打印设置'), findsNothing);
    expect(tester.takeException(), isNull);
  }, skip: !Platform.isWindows);

  testWidgets('两项任务可以同时显示运行并各自更新', (tester) async {
    final bridge = WorkstationBridge();
    final session = WorkstationSession(bridge);
    await tester.pumpWidget(PhotoFtpApp(session: session));
    await tester.pumpAndSettle();
    await open(tester, 'open-upload');
    expect(find.text('刷新拍摄点'), findsOneWidget);

    session.setTransferActive(true);
    session.setTransferUploading(true);
    bridge.setPrinting(true);
    await tester.pump();
    await tester.tap(find.byTooltip('返回工作台'));
    await tester.pump();
    expect(tester.widget<Text>(keyed('status-upload')).data, '上传中');
    expect(tester.widget<Text>(keyed('status-print')).data, '打印中');
    await tester.ensureVisible(keyed('open-print'));
    await tester.tap(keyed('open-print'));
    await tester.pump();
    expect(find.text('当前正在打印，完成后可切换取片点。'), findsOneWidget);
    await open(tester, 'print-location-default');
    expect(find.text('#9007199254740993'), findsOneWidget);
    await tester.tap(find.byTooltip('返回取片点列表'));
    await tester.pump();
    await tester.tap(find.byTooltip('返回工作台'));
    await tester.pump();
    await open(tester, 'open-upload');
    expect(find.byType(TransferPage), findsOneWidget);

    bridge.setPrinting(false);
    await tester.pump();
    await tester.tap(find.byTooltip('返回工作台'));
    await tester.pump();
    expect(tester.widget<Text>(keyed('status-upload')).data, '上传中');
    expect(tester.widget<Text>(keyed('status-print')).data, '自动打印已关闭');
  });

  test('首页 V2 动图可循环解码且周期匹配素材', () async {
    for (final (name, ms) in [('upload', 1600), ('print', 2400)]) {
      final bytes = await File('assets/icons/home-$name-active.webp')
          .readAsBytes();
      final codec = await ui.instantiateImageCodec(bytes);
      addTearDown(codec.dispose);
      expect(codec.repetitionCount, -1);
      expect(codec.frameCount, greaterThan(1));
      var duration = Duration.zero;
      for (var i = 0; i < codec.frameCount; i++) {
        final frame = await codec.getNextFrame();
        duration += frame.duration;
        frame.image.dispose();
      }
      expect(duration, Duration(milliseconds: ms));
    }
  });

  testWidgets('首页动效区分监听、执行、异常、关闭和减少动态效果', (tester) async {
    final bridge = WorkstationBridge();
    final session = WorkstationSession(bridge);
    await tester.pumpWidget(PhotoFtpApp(session: session));
    await tester.pumpAndSettle();
    final icons = find.byType(WorkstationActivityIcon);
    List<ModuleActivity> modes() => tester
        .widgetList<WorkstationActivityIcon>(icons)
        .map((i) => i.activity)
        .toList();
    void expectIcons(String variant) {
      final images = find.descendant(of: icons, matching: find.byType(Image));
      expect(
        tester
            .widgetList<Image>(images)
            .map((image) => (image.image as AssetImage).assetName),
        [
          'assets/icons/home-upload-$variant.webp',
          'assets/icons/home-print-$variant.webp',
        ],
      );
    }

    final origin = tester.getTopLeft(keyed('open-upload'));
    bridge.snapshot['state'] = {...bridge.state, 'autoPrint': true};
    session.setTransferActive(true);
    await pumpTransition(tester);
    expect(modes(), [ModuleActivity.idle, ModuleActivity.idle]);
    expectIcons('active');
    session.setTransferUploading(true);
    bridge.setPrinting(true);
    await pumpTransition(tester);
    expect(modes(), [ModuleActivity.running, ModuleActivity.running]);
    expectIcons('active');
    expect(tester.getTopLeft(keyed('open-upload')), origin);
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    await tester.pumpAndSettle();
    expectIcons('static');
    tester.platformDispatcher.clearAccessibilityFeaturesTestValue();
    await pumpTransition(tester);
    expectIcons('active');
    session.setTransferIssue('上传异常');
    bridge.systemPrinterIssue = '打印异常';
    await tester.pumpAndSettle();
    expect(modes(), [ModuleActivity.error, ModuleActivity.error]);
    expectIcons('static');
    session.setTransferUploading(false);
    session.setTransferActive(false);
    session.setTransferIssue(null);
    bridge.systemPrinterIssue = null;
    bridge.snapshot['state'] = {...bridge.state, 'autoPrint': false};
    bridge.setPrinting(false);
    await tester.pumpAndSettle();
    expect(modes(), [ModuleActivity.off, ModuleActivity.off]);
    expectIcons('static');
  });

  test('退出检查分别保护上传与打印', () {
    final bridge = ControlledBridge();
    final session = WorkstationSession(bridge);
    expect(session.canExit(), true);
    session.setTransferActive(true);
    expect(session.canExit(), false);
    session.setTransferActive(false);
    bridge.working = true;
    expect(session.canExit(), false);
    bridge.working = false;
    expect(session.canExit(), true);
  });

  testWidgets('Windows 托盘退出提示关闭打印首选项，窗口关闭后继续退出', (tester) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    const windowChannel = MethodChannel('window_manager');
    const trayChannel = MethodChannel('tray_manager');
    final nativeCalls = <String>[];
    for (final channel in [windowChannel, trayChannel]) {
      messenger.setMockMethodCallHandler(channel, (call) async {
        nativeCalls.add('${channel.name}:${call.method}');
        if (call.method == 'isMinimized') return false;
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    }
    final bridge = _PreferencesBridge();
    final session = WorkstationSession(bridge);
    final navigatorKey = GlobalKey<NavigatorState>();
    final lifecycle = DesktopLifecycle(session, navigatorKey);
    await tester.pumpWidget(
      PhotoFtpApp(session: session, navigatorKey: navigatorKey),
    );
    await tester.pumpAndSettle();

    final preferences = bridge.openPrinterPreferences(
      WorkstationBridge.printer,
    );
    final exitItem = MenuItem(key: 'exit', label: '退出客户端');
    final exit = lifecycle.onTrayMenuItemClick(exitItem);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('等待关闭打印首选项'), findsOneWidget);
    expect(find.textContaining('关闭后，工作台会自动继续退出'), findsOneWidget);
    expect(nativeCalls, contains('window_manager:show'));
    expect(nativeCalls, isNot(contains('window_manager:destroy')));

    await lifecycle.onTrayMenuItemClick(exitItem);
    expect(find.byType(AlertDialog), findsOneWidget);
    bridge.preferences.complete();
    await preferences;
    await exit;
    expect(bridge.printerPreferencesOpen, isFalse);
    expect(bridge.shutdownCount, 1);
    expect(
      nativeCalls,
      containsAllInOrder(['tray_manager:destroy', 'window_manager:destroy']),
    );
    await tester.pumpWidget(const SizedBox.shrink());
    session.dispose();
    bridge.dispose();
  }, skip: !Platform.isWindows);

  testWidgets('托盘退出受阻时唤起窗口，只弹一次，任务完成后可以重试', (tester) async {
    final nativeCalls = <String>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    const windowChannel = MethodChannel('window_manager');
    const trayChannel = MethodChannel('tray_manager');
    const macLifecycle = MethodChannel('ai.lvpai.ftp/desktop-lifecycle');
    final nativeReplies = <Future<bool?>>[];
    var minimized = true;
    var trayDestroyFails = true;
    messenger.setMockMethodCallHandler(windowChannel, (call) async {
      nativeCalls.add('window:${call.method}');
      if (call.method == 'isMinimized') return minimized;
      if (call.method == 'restore') minimized = false;
      return null;
    });
    messenger.setMockMethodCallHandler(trayChannel, (call) async {
      nativeCalls.add('tray:${call.method}');
      if (call.method == 'destroy' && trayDestroyFails) {
        throw PlatformException(code: 'test', message: '托盘暂时无法关闭');
      }
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(windowChannel, null);
      messenger.setMockMethodCallHandler(trayChannel, null);
      messenger.setMockMethodCallHandler(macLifecycle, null);
      messenger.setMessageHandler(macLifecycle.name, null);
    });

    final bridge = WorkstationBridge();
    final session = WorkstationSession(bridge);
    final navigatorKey = GlobalKey<NavigatorState>();
    final lifecycle = DesktopLifecycle(session, navigatorKey);
    if (Platform.isMacOS) {
      lifecycle.connectMacQuit();
      messenger.setMockMethodCallHandler(macLifecycle, (call) async {
        expect(call.method, 'requestQuit');
        nativeReplies.add(
          messenger
              .handlePlatformMessage(
                macLifecycle.name,
                macLifecycle.codec.encodeMethodCall(
                  const MethodCall('prepareQuit'),
                ),
                null,
              )
              .then(
                (reply) => macLifecycle.codec.decodeEnvelope(reply!) as bool,
              ),
        );
        return null;
      });
    }
    final exit = MenuItem(key: 'exit', label: '退出客户端');
    await tester.pumpWidget(
      PhotoFtpApp(session: session, navigatorKey: navigatorKey),
    );
    await tester.pumpAndSettle();

    session.setTransferActive(true);
    final blocked = lifecycle.onTrayMenuItemClick(exit);
    await pumpTransition(tester);
    expect(nativeCalls, [
      'window:isMinimized',
      'window:restore',
      'window:show',
      'window:focus',
    ]);
    final dialog = find.byType(AlertDialog);
    expect(dialog, findsOneWidget);
    expect(find.text('当前无法退出'), findsOneWidget);
    expect(find.textContaining('等当前任务完成后再退出'), findsOneWidget);
    expect(find.byType(MaterialBanner), findsNothing);

    // 即使任务在弹窗打开时完成，也需要等用户关闭提示后再发起退出。
    session.setTransferActive(false);
    await lifecycle.onTrayMenuItemClick(exit);
    await tester.pumpAndSettle();
    expect(dialog, findsOneWidget);
    expect(bridge.shutdownCount, 0);
    expect(nativeCalls, isNot(contains('window:destroy')));

    await tester.tap(find.text('知道了'));
    await tester.pumpAndSettle();
    await blocked;
    if (Platform.isMacOS) expect(await nativeReplies.first, isFalse);
    expect(dialog, findsNothing);

    bridge.setPrinting(true);
    final failed = lifecycle.onTrayMenuItemClick(exit);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.text('处理完当前任务后退出'), findsOneWidget);
    expect(bridge.calls, contains('pauseForExit'));
    expect(bridge.shutdownCount, 0);
    bridge.setPrinting(false);
    await tester.pumpAndSettle();
    expect(find.text('退出失败'), findsOneWidget);
    expect(find.textContaining('托盘暂时无法关闭'), findsOneWidget);
    expect(bridge.shutdownCount, 1);
    expect(nativeCalls, isNot(contains('window:destroy')));
    await tester.tap(find.text('知道了'));
    await tester.pumpAndSettle();
    await failed;
    if (Platform.isMacOS) expect(await nativeReplies.last, isFalse);

    trayDestroyFails = false;
    await lifecycle.onTrayMenuItemClick(exit);
    if (Platform.isMacOS) expect(await nativeReplies.last, isTrue);
    expect(bridge.shutdownCount, 2);
    expect(
      nativeCalls.last,
      Platform.isMacOS ? 'tray:destroy' : 'window:destroy',
    );
  });

  testWidgets('Windows 首页更多菜单的卸载入口可打开程序文件夹', (tester) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    const launchChannel = MethodChannel('plugins.flutter.io/url_launcher');
    final launched = <Uri>[];
    var launchSucceeds = true;
    messenger.setMockMethodCallHandler(launchChannel, (call) async {
      expectSync(call.method, 'launch');
      launched.add(Uri.parse(call.arguments['url'] as String));
      return launchSucceeds;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(launchChannel, null);
    });

    final bridge = WorkstationBridge();
    final session = WorkstationSession(bridge)..setTransferActive(true);
    await tester.pumpWidget(PhotoFtpApp(session: session));
    await pumpTransition(tester);

    final uninstall = find.text('卸载客户端…');
    Future<void> openUninstall() async {
      await tester.tap(find.text('更多'));
      await pumpTransition(tester);
      await tester.tap(uninstall);
      await pumpTransition(tester);
    }

    expect(uninstall, findsNothing);
    await openUninstall();
    expect(find.text('卸载客户端'), findsOneWidget);
    expect(find.textContaining('请保留收图文件夹和照片'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await pumpTransition(tester);
    expect(launched, isEmpty);

    await openUninstall();
    await tester.tap(find.text('打开程序文件夹'));
    await pumpTransition(tester);
    expect(find.byType(AlertDialog), findsNothing);
    final folder = File(Platform.resolvedExecutable).parent.path;
    expect(launched.map((uri) => uri.toFilePath()), [folder]);

    launchSucceeds = false;
    await openUninstall();
    await tester.tap(find.text('打开程序文件夹'));
    await pumpTransition(tester);
    expect(find.text('无法打开程序文件夹'), findsOneWidget);
    expect(find.textContaining(folder), findsOneWidget);
    await tester.tap(find.text('知道了'));
    await pumpTransition(tester);
    expect(session.transferActive, isTrue);
    expect(bridge.shutdownCount, 0);
    await open(tester, 'open-upload');
    expect(uninstall, findsNothing);
  }, skip: !Platform.isWindows);

  testWidgets('打印不可用时，上传仍能查看拍摄点分配', (tester) async {
    final bridge = ControlledBridge()
      ..connected = false
      ..error = '隔离测试内核故障';
    await tester.pumpWidget(PhotoFtpApp(session: WorkstationSession(bridge)));
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(keyed('status-print')).data, '暂不可用');
    await open(tester, 'open-upload');
    expect(find.text('手动关联拍摄点'), findsNothing);
    expect(find.text('刷新拍摄点'), findsOneWidget);
  });
}
