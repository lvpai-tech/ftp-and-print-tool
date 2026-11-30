import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lvpai_ftp_client/printing/pickup_cards/page.dart';
import 'package:lvpai_ftp_client/printing/print_bridge.dart';
import 'package:lvpai_ftp_client/ui/workstation_home.dart';
import 'package:lvpai_ftp_client/workstation_account.dart';
import 'package:lvpai_ftp_client/workstation_session.dart';
import 'package:material_ui/material_ui.dart';

class _PickupAccount extends WorkstationAccount {
  _PickupAccount() : super(Uri.parse('https://test.invalid'));

  String? pending;
  String? printer;
  final requests = <Map<String, Object>>[];
  bool ready = false;

  static const batch = {
    'batchNo': 'QR-TEST-001',
    'quantity': 2,
    'export': {
      'format': 'PDF',
      'status': 'READY',
      'prepared': 2,
      'completedParts': 1,
      'partCount': 1,
    },
  };

  @override
  Future<String?> pendingPickupExport(String userId, String scenicId) async =>
      pending;

  @override
  Future<String?> preferredPickupPrinter() async => printer;

  @override
  Future<void> rememberPickupPrinter(String printer) async =>
      this.printer = printer;

  @override
  Future<void> rememberPickupExport(
    String userId,
    String scenicId,
    String? request,
  ) async => pending = request;

  @override
  Future<Map<String, dynamic>> requestPickupCards(
    String scenicId,
    String suffix, {
    Map<String, Object>? body,
    bool post = false,
  }) async {
    expect(scenicId, '42');
    if (post) {
      requests.add(body!);
      if (requests.length == 1) throw StateError('提交结果待确认');
      ready = true;
      return batch;
    }
    if (suffix.isEmpty) {
      return {
        'exports': [if (ready) batch],
      };
    }
    expect(suffix, '/QR-TEST-001/PDF');
    return {
      ...batch,
      'files': [
        {'partNo': 1, 'fileName': 'QR-TEST-001.pdf', 'sizeBytes': 100},
      ],
    };
  }
}

class _PickupBridge extends PrintBridge {
  _PickupBridge() {
    connected = true;
  }

  List<String> drivers = [];
  bool paperAvailable = true;
  String? preferencesPrinter;
  Map<String, String> queues = {
    '卡纸打印机 A': 'Other Label Driver',
    '卡纸打印机 B': 'Other Label Driver',
  };

  @override
  Future<dynamic> call(String method, [List<dynamic> args = const []]) async {
    if (method == 'listPrinterDrivers') return drivers;
    if (method == 'checkPickupCardPaper') {
      expect(queues.containsKey(args.single), isTrue);
      return paperAvailable;
    }
    if (method == 'printerPreferences') {
      preferencesPrinter = args.single as String;
      return null;
    }
    expect(method, 'listPrinters');
    if (!Platform.isWindows) return queues.keys.toList();
    expect(args, [true]);
    return [
      for (final entry in queues.entries)
        {'Name': entry.key, 'DriverName': entry.value},
    ];
  }
}

void main() {
  for (final width in [375.0, 1280.0]) {
    testWidgets('更多操作在 ${width.toInt()} px 打开取片码入口', (tester) async {
      await tester.binding.setSurfaceSize(Size(width, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      WorkModule? selected;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: WorkstationHome(
              uploadStatus: '运行中',
              printStatus: '已关闭',
              uploadActive: true,
              printActive: false,
              showPickupCards: true,
              onOpen: (module) => selected = module,
            ),
          ),
        ),
      );
      await tester.tap(find.text('更多操作'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('打印取片码'));
      await tester.pumpAndSettle();
      expect(selected, WorkModule.pickupCards);
      expect(tester.takeException(), isNull);
    });

    testWidgets('取片卡打印机在 ${width.toInt()} px 检测驱动、添加队列并记住选择', (tester) async {
      await tester.binding.setSurfaceSize(Size(width, 700));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final account = _PickupAccount();
      final bridge = _PickupBridge()..queues = {};
      const scenic = (id: '42', name: '测试景区', code: 'TEST');
      final session = WorkstationSession(bridge, account: account)
        ..identity = const WorkstationIdentity('7', '测试人员', 'operator', [
          scenic,
        ])
        ..scenic = scenic;
      addTearDown(session.dispose);
      addTearDown(bridge.dispose);
      Widget page(Key key) => MaterialApp(
        home: Scaffold(
          body: PickupCardsPage(key: key, session: session, visible: true),
        ),
      );
      Future<void> tapInDialog(String label) async {
        await tester.tap(find.text(label));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
      }

      await tester.pumpWidget(page(const ValueKey('original')));
      await tester.pumpAndSettle();
      await tapInDialog('配置取片卡打印机');
      expect(find.textContaining('未检测到 Zenpert 4T530 驱动'), findsOneWidget);
      expect(find.text('下载 Zenpert 驱动'), findsOneWidget);
      expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '保存打印机'))
            .onPressed,
        isNull,
      );

      bridge.drivers = ['Zenpert 4T530'];
      await tapInDialog('刷新检测');
      expect(find.textContaining('驱动已安装'), findsOneWidget);
      expect(find.text('打开系统打印设置'), findsOneWidget);

      bridge.queues = {'柜台标签机': 'Zenpert 4T530', '照片机': 'EPSON L8050 Series'};
      await tapInDialog('刷新检测');
      expect(find.text('Zenpert 4T530 队列：柜台标签机'), findsOneWidget);
      await tapInDialog('请选择系统打印队列');
      bridge.paperAvailable = false;
      await tapInDialog('柜台标签机');
      expect(find.textContaining('当前队列缺少 54 × 90 mm 纸型'), findsOneWidget);
      expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '保存打印机'))
            .onPressed,
        isNull,
      );
      await tapInDialog('打开打印首选项');
      expect(bridge.preferencesPrinter, '柜台标签机');
      bridge.paperAvailable = true;
      await tapInDialog('刷新检测');
      expect(find.text('已检测到 54 × 90 mm 纸型。'), findsOneWidget);
      await tester.tap(find.text('保存打印机'));
      await tester.pumpAndSettle();
      expect(account.printer, '柜台标签机');

      account.ready = true;
      await tester.pumpWidget(page(const ValueKey('reopened')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('下载或打印'));
      await tapInDialog('下载或打印');
      await tapInDialog('选择打印机');
      expect(find.text('柜台标签机'), findsOneWidget);
      bridge.queues.remove('柜台标签机');
      await tapInDialog('刷新检测');
      expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '送打此卷'))
            .onPressed,
        isNull,
      );
      await tester.pumpWidget(const SizedBox.shrink());
      expect(tester.takeException(), isNull);
    }, skip: !Platform.isWindows);
  }

  testWidgets('取片卡保留原请求号，PDF 就绪后可选专用打印队列', (tester) async {
    final account = _PickupAccount();
    final bridge = _PickupBridge();
    const scenic = (id: '42', name: '测试景区', code: 'TEST');
    final session = WorkstationSession(bridge, account: account)
      ..identity = const WorkstationIdentity('7', '测试人员', 'operator', [scenic])
      ..scenic = scenic;
    addTearDown(session.dispose);
    addTearDown(bridge.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: PickupCardsPage(session: session, visible: true)),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('生成 PDF'));
    await tester.pumpAndSettle();
    expect(account.pending, isNotNull);
    expect(find.text('提交结果待确认'), findsOneWidget);
    await tester.tap(find.text('核对并重试生成 PDF'));
    await tester.pumpAndSettle();
    expect(account.pending, isNull);
    expect(account.requests.last, account.requests.first);

    if (Platform.isWindows || Platform.isMacOS) {
      await tester.ensureVisible(find.text('下载或打印'));
      await tester.tap(find.text('下载或打印'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.text('选择打印机'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '送打此卷'))
            .onPressed,
        isNull,
      );
      await tester.tap(find.text('请选择系统打印队列'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.text('卡纸打印机 B'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '送打此卷'))
            .onPressed,
        isNotNull,
      );
      expect(find.text('卡纸打印机 B'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
    }
    await tester.pumpWidget(const SizedBox.shrink());
    expect(tester.takeException(), isNull);
  });
}
