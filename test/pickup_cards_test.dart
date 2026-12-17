import 'dart:io';
import 'dart:convert';

// The platform interface lets the test exercise the real save-picker call.
// ignore: depend_on_referenced_packages
import 'package:file_selector_platform_interface/file_selector_platform_interface.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lvpai_ftp_client/printing/pickup_cards/api.dart';
import 'package:lvpai_ftp_client/printing/pickup_cards/a4_preview.dart';
import 'package:lvpai_ftp_client/printing/pickup_cards/driver_installer.dart';
import 'package:lvpai_ftp_client/printing/pickup_cards/layout.dart';
import 'package:lvpai_ftp_client/printing/pickup_cards/layout_dialog.dart';
import 'package:lvpai_ftp_client/printing/pickup_cards/page.dart';
import 'package:lvpai_ftp_client/printing/pickup_cards/printer_dialog.dart';
import 'package:lvpai_ftp_client/printing/print_bridge.dart';
import 'package:lvpai_ftp_client/release/update_service.dart';
import 'package:lvpai_ftp_client/ui/workstation_shell.dart';
import 'package:lvpai_ftp_client/workstation_account.dart';
import 'package:lvpai_ftp_client/workstation_session.dart';
import 'package:material_ui/material_ui.dart';

import 'support/mock_workstation_credentials.dart';

class _PickupAccount extends WorkstationAccount {
  _PickupAccount() : super(Uri.parse('https://test.invalid'));

  @override
  String get token => 'pickup-test-token';

  String? history;
  @override
  Future<String?> pickupPrintHistory(String userId, String scenicId) async =>
      history;
  @override
  Future<void> savePickupPrintHistory(
    String userId,
    String scenicId,
    String value,
  ) async => history = value;

  String? pending;
  String? printer;
  String? layout;
  Map<String, Object>? paper;
  final requests = <Map<String, Object>>[];
  bool ready = false;
  List<Map<String, Object>> files = const [
    {'partNo': 1, 'fileName': 'QR-TEST-001.pdf', 'sizeBytes': 100},
  ];

  static const batch = {
    'batchNo': 'QR-TEST-001',
    'createdAt': '2026-12-14T15:42:08',
    'quantity': 2,
    'export': {
      'format': 'PDF',
      'status': 'READY',
      'prepared': 2,
      'completedParts': 1,
      'partCount': 1,
    },
  };

  Map<String, dynamic> get response => {
    ...batch,
    if (paper != null) 'paper': paper,
  };

  @override
  Future<String?> pickupCardLayout(String userId, String scenicId) async =>
      layout;

  @override
  Future<void> rememberPickupCardLayout(
    String userId,
    String scenicId,
    String layout,
  ) async => this.layout = layout;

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
      expect(suffix, '/layout');
      requests.add(body!);
      if (requests.length == 1) throw StateError('提交结果待确认');
      final layout = body['layout'] as Map<String, Object>;
      paper = {
        for (final key in ['widthMm', 'heightMm']) key: layout[key]!,
      };
      ready = true;
      return response;
    }
    if (suffix.isEmpty) {
      return {
        'exports': [if (ready) response],
      };
    }
    expect(suffix, '/QR-TEST-001/PDF');
    return {...response, 'files': files};
  }
}

class _ScenicPickupAccount extends _PickupAccount {
  final recentScenics = <String>[];
  final exports = <(String, Map<String, Object>)>[];
  final pendingByScenic = <String, String?>{
    '42': jsonEncode(PickupExportRequest(9, true, PickupFormat.pdf).fields),
  };
  final alternatePaper = const {'widthMm': 90, 'heightMm': 140};

  @override
  Future<String?> pickupCardLayout(String userId, String scenicId) async =>
      scenicId == '43'
      ? jsonEncode({...PickupLayout.standard.fields, ...alternatePaper})
      : null;

  @override
  Future<String?> pendingPickupExport(String userId, String scenicId) async =>
      pendingByScenic[scenicId];

  @override
  Future<void> rememberPickupExport(
    String userId,
    String scenicId,
    String? request,
  ) async => pendingByScenic[scenicId] = request;

  @override
  Future<Map<String, dynamic>> requestPickupCards(
    String scenicId,
    String suffix, {
    Map<String, Object>? body,
    bool post = false,
  }) async {
    final batch = {..._PickupAccount.batch, 'batchNo': 'QR-TEST-$scenicId'};
    if (post) {
      expect(suffix, '/layout');
      exports.add((scenicId, body!));
      return {...batch, 'paper': alternatePaper};
    }
    expect(suffix, isEmpty);
    recentScenics.add(scenicId);
    return {
      'exports': [batch],
    };
  }
}

class _A4PickupAccount extends _PickupAccount {
  String? a4Printer = 'A4 办公打印机';
  final previews = <Map<String, Object>>[];

  @override
  Future<String?> preferredPickupA4Printer() async => a4Printer;

  @override
  Future<void> rememberPickupA4Printer(String printer) async =>
      a4Printer = printer;

  @override
  Future<Map<String, dynamic>> requestPickupCards(
    String scenicId,
    String suffix, {
    Map<String, Object>? body,
    bool post = false,
  }) async {
    if (!post) return super.requestPickupCards(scenicId, suffix);
    expect(scenicId, '42');
    final layout = body!['layout'] as Map<String, Object>;
    paper = {'widthMm': 210, 'heightMm': 297, 'grid': layout['grid']!};
    if (suffix == '/a4/preview') {
      previews.add(body);
      return {
        'paper': paper!,
        'pdf': base64.encode(utf8.encode('%PDF-fixture')),
      };
    }
    expect(suffix, '/a4');
    requests.add(body);
    return {...response, 'quantity': (body['export'] as Map)['quantity']};
  }
}

class _PickupSavePicker extends FileSelectorPlatform {
  final requests = <(String?, String)>[];

  @override
  Future<FileSaveLocation?> getSaveLocation({
    List<XTypeGroup>? acceptedTypeGroups,
    SaveDialogOptions options = const SaveDialogOptions(),
  }) async {
    requests.add((
      options.suggestedName,
      acceptedTypeGroups!.single.extensions!.single,
    ));
    return null;
  }
}

class _PickupBridge extends PrintBridge {
  _PickupBridge() {
    connected = true;
  }

  List<String> drivers = [];
  bool paperAvailable = true;
  String paperRegistration = 'registered';
  String? preferencesPrinter;
  int systemSettingsOpens = 0;
  List<dynamic>? paperArguments;
  final registrations = <List<dynamic>>[];
  Map<String, String> queues = {
    '卡纸打印机 A': 'Other Label Driver',
    '卡纸打印机 B': 'Other Label Driver',
  };

  @override
  Future<dynamic> call(String method, [List<dynamic> args = const []]) async {
    if (method == 'listPrinterDrivers') return drivers;
    if (method == 'checkPickupCardPaper') {
      expect(queues.containsKey(args.first), isTrue);
      paperArguments = args;
      return paperAvailable;
    }
    if (method == 'registerPickupCardPaper') {
      expect(queues.containsKey(args.first), isTrue);
      registrations.add(args);
      return paperRegistration;
    }
    if (method == 'printerPreferences') {
      preferencesPrinter = args.single as String;
      return null;
    }
    if (method == 'openPrinterSettings') {
      systemSettingsOpens++;
      return null;
    }
    expect(method, 'listPrinters');
    if (args.isEmpty) return queues.keys.toList();
    expect(
      args,
      Platform.isMacOS ? anyOf(equals([true]), equals([true, true])) : [true],
    );
    return [
      for (final entry in queues.entries)
        {'Name': entry.key, 'DriverName': entry.value},
    ];
  }
}

class _A4PickupBridge extends _PickupBridge {
  final printed = <List<dynamic>>[];

  @override
  Future<dynamic> call(String method, [List<dynamic> args = const []]) async {
    if (method == 'printPickupCardPdf') {
      printed.add(args);
      expect(File(args[1] as String).readAsStringSync(), '%PDF-fixture');
      return {'submitted': true, 'jobId': '123'};
    }
    return super.call(method, args);
  }
}

class _ControlledDriverInstaller implements PickupDriverInstaller {
  _ControlledDriverInstaller(this.afterInstall);

  final void Function() afterInstall;
  int calls = 0;

  @override
  Future<PickupDriverPackage?> find() async => PickupDriverPackage.parse(
    {
      'model': 'Zenpert 4T530',
      'platform': 'windows-x64',
      'channel': updateChannel,
      'version': '1',
      'sizeBytes': 10,
      'sha256': 'a' * 64,
      'signer': 'A' * 40,
    },
    'windows-x64',
    updateChannel,
  );

  @override
  Future<void> install(
    PickupDriverPackage package,
    void Function(PickupDriverStage, [double?]) report,
  ) async {
    calls++;
    report(PickupDriverStage.downloading, 1);
    report(PickupDriverStage.installing);
    afterInstall();
  }

  @override
  void close() {}
}

void main() {
  test('分卷记录重开后保留，补打同一卷不重复计数', () async {
    final account = _PickupAccount();
    final api = PickupCardsApi(account, '7', '42');
    final batch = PickupExport.fromJson({
      ...account.response,
      'export': {
        ...(_PickupAccount.batch['export'] as Map<String, dynamic>),
        'partCount': 2,
      },
    });
    await api.recordPrint(batch, 2, await api.printHistory());
    await api.recordPrint(batch, 2, await api.printHistory());
    expect((await api.printHistory())[batch.batchNo], {2});
    await api.recordPrint(batch, 1, await api.printHistory());
    expect((await api.printHistory())[batch.batchNo], {1, 2});
  });

  test('批次时间倒序，旧接口缺少时间时明确提示', () {
    for (final value in [
      '2026-12-13T16:30:00Z',
      '2026-12-14T00:30:00+08:00',
      '2026-12-14 00:30:00',
    ]) {
      final batch = PickupExport.fromJson({
        ..._PickupAccount.batch,
        'createdAt': value,
      });
      expect(batch.timestamp, '2026-12-14 00:30:00');
      expect(batch.createdAt, DateTime.utc(2026, 12, 13, 16, 30));
    }
    final older = PickupExport.fromJson({
      ..._PickupAccount.batch,
      'createdAt': '2026-12-14 09:08:07',
    });
    final newer = PickupExport.fromJson(_PickupAccount.batch);
    final legacy = PickupExport.fromJson(
      {..._PickupAccount.batch}..remove('createdAt'),
    );
    expect(
      ([
        legacy,
        older,
        newer,
      ]..sort(PickupExport.newestFirst)).map((b) => b.timestamp),
      ['2026-12-14 15:42:08', '2026-12-14 09:08:07', '时间未提供'],
    );
  });

  testWidgets('A4 用已保存的大卡排版时也默认 3 列 3 行', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1050, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final account = _A4PickupAccount()
      ..layout = jsonEncode(
        PickupLayout.standard.resizePaper(width: 80, height: 120).fields,
      );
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
    await tester.tap(find.text('A4 批量打印').first);
    await tester.pumpAndSettle();

    final columns = find.widgetWithText(TextField, '列数');
    final rows = find.widgetWithText(TextField, '行数');
    expect(tester.widget<TextField>(columns).controller!.text, '3');
    expect(tester.widget<TextField>(rows).controller!.text, '3');
    expect(find.textContaining('最多可排 2 列 × 2 行'), findsOneWidget);
    await tester.enterText(columns, '2');
    await tester.enterText(rows, '2');
    await tester.pump();
    expect(find.text('生成 4 个 · 1 页 A4'), findsOneWidget);
  });

  testWidgets('A4 按页数生成整页取片码，试打复用一页单张排版', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1050, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final account = _A4PickupAccount()..printer = '卡纸队列';
    final bridge = _A4PickupBridge()..queues = {'A4 办公打印机': 'Epson A4'};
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
    await tester.tap(find.text('A4 批量打印').first);
    await tester.pumpAndSettle();
    expect(find.text('3 列 × 3 行 · 9 个/页'), findsOneWidget);
    expect(find.text('生成 9 个 · 1 页 A4'), findsOneWidget);
    expect(find.text('63.5 × 90 mm · 来自单张排版'), findsOneWidget);
    expect(find.text('A4 办公打印机'), findsOneWidget);
    expect(find.widgetWithText(TextField, '生成数量'), findsNothing);
    expect(find.widgetWithText(TextField, '单卡宽度'), findsNothing);
    expect(find.widgetWithText(TextField, '单卡高度'), findsNothing);
    expect(find.text('用推荐尺寸'), findsNothing);
    expect(find.text('查看末页'), findsNothing);
    expect(find.text('TEST-000009'), findsOneWidget);
    expect(find.text('TEST-000010'), findsNothing);
    final backgroundSwitch = find.widgetWithText(SwitchListTile, '打印黑白底图');
    final background = find.byWidgetPredicate(
      (widget) => widget is Image && widget.image == pickupA4Songti,
    );
    expect(tester.widget<SwitchListTile>(backgroundSwitch).value, isTrue);
    expect(background, findsNWidgets(9));
    await tester.tap(backgroundSwitch);
    await tester.pumpAndSettle();
    expect(background, findsNothing);
    await tester.tap(backgroundSwitch);
    await tester.pumpAndSettle();
    final pagesField = find.widgetWithText(TextField, '页数');
    final generate = find.widgetWithText(FilledButton, '生成 PDF');
    expect(tester.widget<TextField>(pagesField).controller!.text, '1');
    final firstNumber = tester.element(find.text('TEST-000001'));
    final sheet = firstNumber.findAncestorWidgetOfExactType<Stack>()!;
    final numberPosition = firstNumber
        .findAncestorWidgetOfExactType<Positioned>()!;
    final scale = tester.getSize(find.byWidget(sheet)).width / 210;
    final origin = PickupLayout.standard[PickupElement.number];
    expect(numberPosition.left, closeTo(origin.x * scale, .01));
    expect(numberPosition.top, closeTo(origin.y * scale, .01));

    await tester.enterText(find.widgetWithText(TextField, '列数'), '4');
    await tester.enterText(find.widgetWithText(TextField, '行数'), '4');
    await tester.pump();
    expect(find.textContaining('排布占用 254 × 360 mm'), findsOneWidget);
    expect(find.textContaining('可用 210 × 297 mm'), findsOneWidget);
    expect(find.textContaining('最多可排 3 列 × 3 行'), findsOneWidget);
    expect(
      tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, '生成 PDF'))
          .onPressed,
      isNull,
    );
    if (Platform.isWindows || Platform.isMacOS) {
      expect(
        tester
            .widget<OutlinedButton>(
              find.widgetWithText(OutlinedButton, '试打一页样张'),
            )
            .onPressed,
        isNull,
      );
    }
    expect(account.requests, isEmpty);
    expect(account.previews, isEmpty);

    await tester.tap(find.text('单张排版设置'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.byTooltip('增加纸张宽度'));
    await tester.pump();
    expect(find.text('卡面预览 · 64.5 × 90 mm'), findsOneWidget);
    await tester.tap(find.text('恢复默认'));
    await tester.pump();
    expect(find.text('卡面预览 · 63.5 × 90 mm'), findsOneWidget);
    for (final (label, value) in [
      ('左边距 X', '14.4'),
      ('上边距 Y', '31.3'),
      ('边长', '34.6'),
    ]) {
      final field = tester.widget<TextField>(
        find.widgetWithText(TextField, label),
      );
      expect(field.controller!.text, value);
    }
    await tester.enterText(find.widgetWithText(TextField, '左边距 X'), '9.5');
    await tester.tap(find.text('应用排版'));
    await tester.pumpAndSettle();
    expect(find.text('63.5 × 90 mm · 来自单张排版'), findsOneWidget);
    await tester.enterText(find.widgetWithText(TextField, '列数'), '3');
    await tester.enterText(find.widgetWithText(TextField, '行数'), '3');
    await tester.pump();
    expect(find.text('3 列 × 3 行 · 9 个/页'), findsOneWidget);
    expect(find.text('生成 9 个 · 1 页 A4'), findsOneWidget);
    expect(find.text('TEST-000009'), findsOneWidget);
    for (final invalid in ['', '0', '556', '999999999999999999999']) {
      await tester.enterText(pagesField, invalid);
      await tester.pump();
      expect(find.textContaining('请输入 1–555 页'), findsWidgets);
      expect(tester.widget<FilledButton>(generate).onPressed, isNull);
    }
    await tester.enterText(pagesField, '555');
    await tester.pump();
    expect(find.text('生成 4995 个 · 555 页 A4'), findsOneWidget);
    expect(tester.widget<FilledButton>(generate).onPressed, isNotNull);
    await tester.enterText(pagesField, '3');
    await tester.pump();
    expect(find.text('生成 27 个 · 3 页 A4'), findsOneWidget);
    expect(find.text('1 / 3'), findsOneWidget);
    await tester.tap(find.byTooltip('下一页'));
    await tester.pumpAndSettle();
    expect(find.text('2 / 3'), findsOneWidget);
    expect(find.text('TEST-000010'), findsOneWidget);
    await tester.tap(find.text('查看末页'));
    await tester.pumpAndSettle();
    expect(find.text('3 / 3'), findsOneWidget);
    expect(find.text('TEST-000027'), findsOneWidget);
    await tester.enterText(find.widgetWithText(TextField, '行数'), '2');
    await tester.pump();
    expect(find.text('生成 18 个 · 3 页 A4'), findsOneWidget);
    expect(find.text('1 / 3'), findsOneWidget);
    await tester.enterText(find.widgetWithText(TextField, '行数'), '3');
    await tester.pump();
    final expectedLayout = {
      'widthMm': 63.5,
      'heightMm': 90,
      'sunX': 9.5,
      'sunY': 31.3,
      'sunSize': 34.6,
      'barcodeX': 6.5,
      'barcodeY': 66.9,
      'barcodeWidth': 50.4,
      'barcodeHeight': 12.3,
      'numberX': 17.6,
      'numberY': 79.8,
      'numberFontPt': 12,
      'grid': {'columns': 3, 'rows': 3},
    };
    if (Platform.isWindows || Platform.isMacOS) {
      await tester.tap(find.text('试打一页样张'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
      expect(find.text('确认试打 A4 样张'), findsOneWidget);
      expect(bridge.paperArguments, ['A4 办公打印机', 210, 297]);
      await tester.tap(find.text('送打一页样张'));
      final submitted = find.textContaining('A4 样张已提交到');
      for (
        var attempt = 0;
        attempt < 50 && submitted.evaluate().isEmpty;
        attempt++
      ) {
        await tester.pump(const Duration(milliseconds: 16));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
      }
      expect(submitted, findsOneWidget);
      await tester.pumpAndSettle();
      expect(bridge.printed.single.skip(2), [210, 297]);
      expect(account.previews.single, {
        'layout': expectedLayout,
        'codesOnly': false,
      });
      expect(account.requests, isEmpty);
    }
    await tester.tap(find.text('生成 PDF'));
    await tester.pumpAndSettle();
    expect(account.requests.single['layout'], expectedLayout);
    expect((account.requests.single['export'] as Map)['quantity'], 27);
    expect((account.requests.single['export'] as Map)['codesOnly'], isFalse);
    expect(find.text('3 × 3 · 27 个 / 3 页'), findsOneWidget);
    await tester.tap(find.text('单张取片卡'));
    await tester.pumpAndSettle();
    expect(find.text('63.5 × 90 mm'), findsOneWidget);
    final singleCount = find.widgetWithText(TextField, '生成数量');
    expect(tester.widget<TextField>(singleCount).controller!.text, '2');
    expect(find.text('卡纸队列'), findsOneWidget);
    expect(find.text('排版设置'), findsOneWidget);
    await tester.binding.setSurfaceSize(const Size(420, 900));
    await tester.pumpAndSettle();
    await tester.tap(find.text('A4 批量打印').first);
    await tester.pumpAndSettle();
    expect(find.text('生成 A4 取片码'), findsOneWidget);
    expect(tester.widget<TextField>(pagesField).controller!.text, '3');
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(tester.takeException(), isNull);
  });

  testWidgets('A4 待确认的旧批次仍使用原数量、卡面和请求编号重试', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1050, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final original = PickupExportRequest(
      5,
      true,
      PickupFormat.pdf,
      layout: PickupLayout.fromJson({
        ...PickupLayout.standard.resizePaper(width: 60, height: 88).fields,
        'grid': {'columns': 2, 'rows': 2},
      }),
    );
    final account = _A4PickupAccount()..pending = jsonEncode(original.fields);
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
    expect(find.text('60 × 88 mm · 本次提交'), findsOneWidget);
    expect(find.text('本次提交 5 个 · 2 页 A4'), findsOneWidget);
    expect(find.widgetWithText(TextField, '列数'), findsNothing);
    expect(find.widgetWithText(TextField, '行数'), findsNothing);
    expect(find.widgetWithText(TextField, '页数'), findsNothing);
    for (final label in ['列数', '行数']) {
      expect(
        find.descendant(
          of: find.widgetWithText(InputDecorator, label),
          matching: find.text('2'),
        ),
        findsOneWidget,
      );
    }
    await tester.tap(find.text('查看末页'));
    await tester.pumpAndSettle();
    expect(find.text('2 / 2'), findsOneWidget);
    expect(find.text('TEST-000005'), findsOneWidget);
    expect(find.text('TEST-000006'), findsNothing);

    await tester.tap(find.text('核对并重试生成 PDF'));
    await tester.pumpAndSettle();
    expect(account.requests.single, {
      'export': {'scenicId': scenic.id, ...original.exportFields},
      'layout': original.layout!.fields,
    });
    expect(account.pending, isNull);
    expect(find.text('2 × 2 · 5 个 / 2 页'), findsOneWidget);
    expect(find.text('63.5 × 90 mm · 来自单张排版'), findsOneWidget);
    expect(find.text('生成 9 个 · 1 页 A4'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  late _PickupSavePicker savePicker;
  setUp(() {
    final original = FileSelectorPlatform.instance;
    savePicker = _PickupSavePicker();
    FileSelectorPlatform.instance = savePicker;
    addTearDown(() => FileSelectorPlatform.instance = original);
  });

  testWidgets('安装后重新检测原批次纸型并等待确认送打', (tester) async {
    final bridge = _PickupBridge()..queues = {};
    addTearDown(bridge.dispose);
    final installer = _ControlledDriverInstaller(() {
      bridge.drivers = ['Zenpert 4T530'];
      bridge.queues = {'柜台取片卡': 'Zenpert 4T530'};
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PickupPrinterDialog(
            bridge: bridge,
            fileName: 'QR-TEST-001.pdf',
            paper: PickupPaper.legacy,
            createInstaller: () => installer,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(installer.calls, 0);
    await tester.tap(find.text('配置打印机驱动'));
    await tester.pumpAndSettle();
    expect(installer.calls, 1);
    expect(bridge.paperArguments, ['柜台取片卡', 54, 90]);
    expect(find.text('可按 54 × 90 mm 打印。'), findsOneWidget);
    expect(find.text('送打此卷'), findsOneWidget);
  }, skip: !Platform.isWindows);

  for (final width in [375.0, 1280.0]) {
    testWidgets('排版画布在 ${width.toInt()} px 步进、居中、试打和保存草稿', (tester) async {
      await tester.binding.setSurfaceSize(Size(width, 700));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final initial = PickupLayout.standard
          .adjust(PickupElement.sun, x: 23.2, y: 43)
          .adjust(PickupElement.barcode, x: 8, y: 84)
          .adjust(PickupElement.number, x: 19, y: 103);
      PickupLayout? sample;
      PickupLayout? saved;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => showDialog<PickupLayout>(
                  context: context,
                  builder: (_) => PickupLayoutDialog(
                    initial: initial,
                    scenicCode: 'TEST',
                    onSave: (draft) async {
                      saved = draft;
                    },
                    onTest: (draft) async {
                      sample = draft;
                      return '受控试打';
                    },
                  ),
                ),
                child: const Text('打开'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('打开'));
      await tester.pumpAndSettle();
      expect(
        find.image(
          const AssetImage('assets/printing/wechat-mini-program-demo-code.png'),
        ),
        findsOneWidget,
      );
      final paperWidth = find.widgetWithText(TextField, '纸张宽度');
      await tester.enterText(paperWidth, '83');
      await tester.tap(find.byTooltip('增加纸张宽度'));
      await tester.pumpAndSettle();
      expect(find.text('卡面预览 · 84 × 90 mm'), findsOneWidget);

      final paperLength = find.widgetWithText(TextField, '纸张长度');
      await tester.enterText(paperLength, '400');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(paperLength).controller!.text, '400');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      expect(find.text('卡面预览 · 84 × 399 mm'), findsOneWidget);
      await tester.enterText(paperLength, '125.5');
      final center = find.text('左右居中');
      for (final item in PickupElement.values) {
        final tile = find.widgetWithText(ListTile, item.label);
        await tester.ensureVisible(tile);
        await tester.tap(tile);
        await tester.pumpAndSettle();
        await tester.ensureVisible(center);
        await tester.tap(center);
        await tester.pumpAndSettle();
      }
      await tester.tap(find.text('试打一张'));
      await tester.pumpAndSettle();
      expect(sample!.paper.width, 84);
      expect(sample!.paper.height, 125.5);
      for (final item in PickupElement.values) {
        final placement = sample![item];
        final extent = PickupLayout.extent(item, placement);
        expect(placement.x + extent.width / 2, closeTo(42, 1e-9));
        expect(placement.y, initial[item].y);
        expect(placement.width, initial[item].width);
        expect(placement.height, initial[item].height);
      }
      expect(
        tester
            .widget<TextField>(find.widgetWithText(TextField, '左边距 X'))
            .controller!
            .text,
        '27.9',
      );
      expect(saved, isNull);
      expect(find.text('受控试打'), findsOneWidget);

      final element = find.widgetWithText(ListTile, '条形码');
      await tester.ensureVisible(element);
      await tester.tap(element);
      await tester.pumpAndSettle();
      final height = find.widgetWithText(TextField, '条形码高度');
      await tester.scrollUntilVisible(
        height,
        155,
        scrollable: find
            .descendant(
              of: find.byType(SingleChildScrollView),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      await tester.enterText(height, '15.1');
      await tester.tap(find.byTooltip('减少条形码高度'));
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(height).controller!.text, '15');
      await tester.tap(find.text('应用排版'));
      await tester.pumpAndSettle();
      expect(saved![PickupElement.barcode].height, 15);
      expect(saved!.paper.height, 125.5);
      for (final item in PickupElement.values) {
        expect(saved![item].x, sample![item].x);
      }
      expect(tester.takeException(), isNull);
    });

    testWidgets('更多操作在 ${width.toInt()} px 打开取片码入口', (tester) async {
      setMockWorkstationCredentials({});
      await tester.binding.setSurfaceSize(Size(width, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final bridge = _PickupBridge();
      const scenic = (id: '42', name: '测试景区', code: 'TEST');
      final session = WorkstationSession(bridge, account: _PickupAccount())
        ..scenic = scenic
        ..identity = const WorkstationIdentity('7', '测试人员', 'operator', [
          scenic,
        ]);
      addTearDown(session.dispose);
      addTearDown(bridge.dispose);
      await tester.pumpWidget(
        MaterialApp(home: WorkstationShell(session: session)),
      );
      await tester.tap(find.text('更多'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.text('打印取片码'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(PickupCardsPage), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('打印取片码在 ${width.toInt()} px 按所选景区查询和制卡', (tester) async {
      setMockWorkstationCredentials({});
      await tester.binding.setSurfaceSize(Size(width, 850));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final account = _ScenicPickupAccount();
      final bridge = _PickupBridge();
      const current = (id: '42', name: '张家界·武陵源', code: 'TEST-A');
      const alternate = (id: '43', name: '测试景区乙', code: 'TEST-B');
      final session = WorkstationSession(bridge, account: account)
        ..scenic = current
        ..identity = const WorkstationIdentity('7', '测试人员', 'operator', [
          current,
          alternate,
        ]);
      addTearDown(session.dispose);
      addTearDown(bridge.dispose);
      await tester.pumpWidget(
        MaterialApp(home: WorkstationShell(session: session)),
      );
      await tester.tap(find.text('更多'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('打印取片码'));
      await tester.pumpAndSettle();
      final trigger = find.widgetWithText(OutlinedButton, current.name);
      final batchA = find.text('QR-TEST-42');
      final batchB = find.text('QR-TEST-43');
      final retry = find.text('核对并重试生成 PDF');
      final generate = find.text('生成 PDF');
      expect(batchA, findsOneWidget);
      expect(retry, findsOneWidget);

      final triggerRect = tester.getRect(trigger);
      final titlePosition = tester.getTopLeft(find.text('生成取片卡'));
      await tester.tap(trigger);
      await tester.pumpAndSettle();
      final option = find.widgetWithText(ListTile, alternate.name);
      final search = find.widgetWithText(TextField, '搜索景区名称');
      final menu = find
          .ancestor(of: search, matching: find.byType(ListView))
          .first;
      final menuRect = tester.getRect(menu);
      expect(menuRect.top, greaterThan(triggerRect.bottom));
      expect(menuRect.left, triggerRect.left);
      expect(menuRect.width, triggerRect.width);
      expect(tester.getTopLeft(find.text('生成取片卡')), titlePosition);
      await tester.enterText(search, '景区乙');
      await tester.pumpAndSettle();
      expect(find.widgetWithText(ListTile, current.name), findsNothing);
      await tester.tap(option);
      await tester.pumpAndSettle();
      expect(search, findsNothing);
      expect(session.scenic, current);
      expect(batchA, findsNothing);
      expect(batchB, findsOneWidget);
      expect(retry, findsNothing);
      expect(find.text('90 × 140 mm'), findsOneWidget);

      await tester.tap(generate);
      await tester.pumpAndSettle();
      final (scenicId, body) = account.exports.single;
      expect(scenicId, alternate.id);
      expect(body['export'], containsPair('scenicId', alternate.id));
      expect(body['export'], containsPair('quantity', 2));
      expect(body['layout'], containsPair('widthMm', 90));
      expect(account.pendingByScenic[alternate.id], isNull);

      await tester.tap(find.widgetWithText(OutlinedButton, alternate.name));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ListTile, current.name));
      await tester.pumpAndSettle();
      expect(account.recentScenics, [current.id, alternate.id, current.id]);
      expect(batchA, findsOneWidget);
      expect(batchB, findsNothing);
      expect(retry, findsOneWidget);
      expect(find.text('9'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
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
        await tester.pump();
      }

      await tester.pumpWidget(page(const ValueKey('original')));
      await tester.pumpAndSettle();
      expect(find.text('生成 Excel'), findsNothing);
      final generate = tester.getTopLeft(find.text('生成取片卡'));
      final settings = tester.getTopLeft(find.text('打印配置'));
      if (width < 768) {
        expect(settings.dx, generate.dx);
        expect(settings.dy, greaterThan(generate.dy));
      } else {
        expect(settings.dx, greaterThan(generate.dx));
        expect(settings.dy, lessThan(generate.dy + 36));
      }
      await tapInDialog('配置打印机');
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
      expect(find.text('打开系统打印设置'), findsNothing);
      await tapInDialog('请选择系统打印队列');
      await tapInDialog('柜台标签机');
      expect(bridge.paperArguments, isNull);
      expect(find.text('打开打印首选项'), findsNothing);
      bridge.paperRegistration = 'unsupported';
      expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '保存打印机'))
            .onPressed,
        isNotNull,
      );
      await tester.tap(find.text('保存打印机'));
      await tester.pumpAndSettle();
      expect(account.printer, '柜台标签机');
      expect(find.text('柜台标签机'), findsOneWidget);
      expect(bridge.registrations.single, ['柜台标签机', 63.5, 90]);
      expect(find.textContaining('未接受 63.5 × 90 mm'), findsOneWidget);

      account.ready = true;
      await tester.pumpWidget(page(const ValueKey('reopened')));
      await tester.pumpAndSettle();
      expect(find.text('柜台标签机'), findsOneWidget);
      expect(find.text('已生成'), findsOneWidget);
      expect(find.text('2026-12-14 15:42:08'), findsOneWidget);
      final chip = find.widgetWithText(ChoiceChip, 'A4 批量打印');
      await tester.ensureVisible(chip);
      await tester.pumpAndSettle();
      await tester.tap(chip);
      await tester.pumpAndSettle();
      expect(find.text('暂无符合条件的导出记录。'), findsOneWidget);
      final cards = find.widgetWithText(ChoiceChip, '取片卡打印');
      await tester.ensureVisible(cards);
      await tester.pumpAndSettle();
      await tester.tap(cards);
      await tester.pumpAndSettle();
      expect(find.text('已生成'), findsOneWidget);
      await tester.scrollUntilVisible(
        find.text('下载'),
        140,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pump();
      await tapInDialog('下载');
      expect(savePicker.requests.single, ('QR-TEST-001.pdf', 'pdf'));
      expect(find.text('选择下载文件'), findsNothing);
      bridge.paperAvailable = false;
      await tapInDialog('打印');
      expect(find.text('确认打印取片卡'), findsOneWidget);
      expect(find.text('选择打印分卷'), findsNothing);
      expect(find.text('柜台标签机').hitTestable(), findsOneWidget);
      expect(bridge.paperArguments, ['柜台标签机', 54, 90]);
      await tapInDialog('打开打印首选项');
      expect(bridge.preferencesPrinter, '柜台标签机');
      bridge.paperAvailable = true;
      await tapInDialog('刷新检测');
      expect(find.text('可按 54 × 90 mm 打印。'), findsOneWidget);
      bridge.queues.remove('柜台标签机');
      await tapInDialog('刷新检测');
      expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '送打此卷'))
            .onPressed,
        isNull,
      );
      expect(account.history, isNull);
      final api = PickupCardsApi(account, '7', '42');
      final batch = PickupExport.fromJson(account.response);
      await api.recordPrint(batch, 1, await api.printHistory());
      await tester.pumpWidget(page(const ValueKey('printed')));
      await tester.pumpAndSettle();
      expect(find.text('已打印'), findsOneWidget);
      expect(find.text('重新打印'), findsOneWidget);
      expect(find.text('已生成'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      expect(tester.takeException(), isNull);
    }, skip: !Platform.isWindows);
  }

  testWidgets('应用排版自动配置唯一 Zenpert，拒绝新纸型时保留排版', (tester) async {
    final account = _PickupAccount();
    final bridge = _PickupBridge()
      ..queues = {'标签柜台': 'Zenpert 4T530', '照片机': 'EPSON L8050 Series'};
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

    Future<void> saveWidth(String width) async {
      await tester.tap(find.text('排版设置'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.enterText(find.widgetWithText(TextField, '纸张宽度'), width);
      await tester.tap(find.text('应用排版'));
      await tester.pumpAndSettle();
    }

    await saveWidth('80');
    expect(account.printer, '标签柜台');
    expect(bridge.registrations.single, ['标签柜台', 80, 90]);
    expect(find.textContaining('登记 80 × 90 mm 纸型'), findsOneWidget);
    expect(find.byType(Dialog), findsNothing);

    bridge.queues['标签柜台 2'] = 'Zenpert 4T530';
    bridge.paperRegistration = 'unsupported';
    await saveWidth('125');
    expect(bridge.registrations.last, ['标签柜台', 125, 90]);
    expect(jsonDecode(account.layout!)['widthMm'], 125);
    expect(find.textContaining('未接受 125 × 90 mm'), findsOneWidget);
    expect(find.textContaining('已保存 125 × 90 mm'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  }, skip: !Platform.isWindows);

  testWidgets('待确认时可编辑排版，PDF 重试和送打仍用原请求纸型', (tester) async {
    final account = _PickupAccount()
      ..files = const [
        {'partNo': 0, 'fileName': 'QR-TEST-001.zip', 'sizeBytes': 200},
        {'partNo': 1, 'fileName': 'QR-TEST-001-1.pdf', 'sizeBytes': 100},
        {'partNo': 2, 'fileName': 'QR-TEST-001-2.pdf', 'sizeBytes': 100},
      ];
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
    expect(find.byType(CheckboxListTile), findsNothing);
    await tester.tap(find.text('排版设置'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('卡面预览 · 63.5 × 90 mm'), findsOneWidget);
    final width = find.widgetWithText(TextField, '纸张宽度');
    await tester.enterText(width, '91.5');
    await tester.tap(find.text('应用排版'));
    await tester.pumpAndSettle();
    expect(jsonDecode(account.layout!)['widthMm'], 91.5);
    expect(find.text('91.5 × 90 mm'), findsOneWidget);
    await tester.tap(find.text('生成 PDF'));
    await tester.pumpAndSettle();
    expect(account.pending, isNotNull);
    expect((account.requests.single['export'] as Map)['codesOnly'], isTrue);
    expect(find.text('提交结果待确认'), findsOneWidget);
    final originalPending = account.pending;
    expect(
      tester
          .widget<TextButton>(find.widgetWithText(TextButton, '排版设置'))
          .onPressed,
      isNotNull,
    );
    await tester.tap(find.text('排版设置'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.enterText(width, '88');
    await tester.tap(find.text('应用排版'));
    await tester.pumpAndSettle();
    expect(jsonDecode(account.layout!)['widthMm'], 88);
    expect(account.pending, originalPending);
    expect(find.text('88 × 90 mm'), findsOneWidget);
    expect(find.textContaining('将沿用本次提交的 91.5 × 90 mm 排版'), findsOneWidget);
    await tester.tap(find.text('核对并重试生成 PDF'));
    await tester.pumpAndSettle();
    expect(account.pending, isNull);
    expect(account.requests.last, account.requests.first);
    expect((account.requests.last['layout'] as Map)['widthMm'], 91.5);

    Future<void> tapInDialog(String label) async {
      await tester.tap(find.text(label));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
    }

    await tester.scrollUntilVisible(
      find.text('下载'),
      140,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pump();
    await tapInDialog('下载');
    expect(find.text('选择下载文件'), findsOneWidget);
    expect(find.text('QR-TEST-001-1.pdf'), findsOneWidget);
    expect(find.text('QR-TEST-001-2.pdf'), findsOneWidget);
    await tester.tap(find.text('QR-TEST-001.zip'));
    await tester.pumpAndSettle();
    expect(savePicker.requests.single, ('QR-TEST-001.zip', 'zip'));

    if (Platform.isWindows || Platform.isMacOS) {
      await tapInDialog('打印');
      expect(find.text('选择打印分卷'), findsOneWidget);
      expect(find.text('QR-TEST-001.zip'), findsNothing);
      await tapInDialog('QR-TEST-001-2.pdf');
      expect(find.text('确认打印取片卡'), findsOneWidget);
      expect(find.text('QR-TEST-001-2.pdf'), findsOneWidget);
      expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '送打此卷'))
            .onPressed,
        isNull,
      );
      await tester.tap(find.text('请选择系统打印队列'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      bridge.paperAvailable = false;
      await tester.tap(find.text('卡纸打印机 B'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(bridge.paperArguments, ['卡纸打印机 B', 91.5, 90]);
      expect(find.textContaining('打印机未接受 91.5 × 90 mm'), findsOneWidget);
      expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '送打此卷'))
            .onPressed,
        isNull,
      );
      if (Platform.isMacOS) {
        await tapInDialog('打开系统打印设置');
        expect(bridge.systemSettingsOpens, 1);
      }
      bridge.paperAvailable = true;
      await tapInDialog('刷新检测');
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
