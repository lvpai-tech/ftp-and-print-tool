import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:archive/archive.dart';
// ignore: depend_on_referenced_packages
import 'package:file_selector_platform_interface/file_selector_platform_interface.dart';
import 'package:flutter/gestures.dart'
    show PointerDeviceKind, PointerScrollEvent;
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:lvpai_ftp_client/printing/native/macos_pdf.dart';
import 'package:lvpai_ftp_client/printing/pickup_cards/layout.dart';
import 'package:lvpai_ftp_client/printing/print_bridge.dart';
import 'package:lvpai_ftp_client/stickers/layout.dart';
import 'package:lvpai_ftp_client/stickers/page.dart';
import 'package:lvpai_ftp_client/stickers/preview.dart';
import 'package:lvpai_ftp_client/workstation_account.dart';
import 'package:lvpai_ftp_client/workstation_session.dart';
import 'package:material_ui/material_ui.dart';

class _Picker extends FileSelectorPlatform {
  _Picker(this.path);
  final String path;
  @override
  Future<FileSaveLocation?> getSaveLocation({
    List<XTypeGroup>? acceptedTypeGroups,
    SaveDialogOptions options = const SaveDialogOptions(),
  }) async => FileSaveLocation('$path.zip');

  @override
  Future<List<XFile>> openFiles({
    List<XTypeGroup>? acceptedTypeGroups,
    String? initialDirectory,
    String? confirmButtonText,
  }) async => [XFile(path)];
}

class _Account extends WorkstationAccount {
  _Account() : super(Uri.parse('https://test.invalid'));
  @override
  String get token => 'test';
}

class _Bridge extends PrintBridge {
  final submitted = <List<dynamic>>[];
  final drawings = <String>[];
  String jobId = '42';
  @override
  Future<dynamic> call(String method, [List<dynamic> args = const []]) async {
    if (method == 'listPrinters') {
      return [
        {'Name': '测试队列', 'DriverName': 'Test'},
      ];
    }
    if (method == 'checkPickupCardPaper') {
      return args[1] == 210 && args[2] == 297;
    }
    if (method == 'cupsJobStatus') {
      expect(args, ['测试队列', 42]);
      return '等待打印';
    }
    if (method == 'printPickupCardPdf') {
      final bytes = File(args[1] as String).readAsBytesSync();
      if (ascii.decode(bytes.sublist(0, 5)) != '%PDF-') throw StateError('PDF');
      drawings.add(_pageDrawing(bytes));
      if (Platform.isMacOS &&
          !macPickupPdfMatches(
            args[1] as String,
            const PickupPaper(210, 297),
          )) {
        throw StateError('A4');
      }
      submitted.add(args);
      return {
        'submitted': true,
        'jobId': Platform.isMacOS && jobId.isNotEmpty ? '测试队列-$jobId' : jobId,
        if (Platform.isMacOS) 'cupsId': 42,
      };
    }
    throw StateError(method);
  }
}

// Inspect the single page's drawing commands, excluding the embedded PNGs.
String _pageDrawing(Uint8List bytes) {
  final pdf = latin1.decode(bytes);
  final id = RegExp(r'/Contents\s+(\d+) 0 R').firstMatch(pdf)![1]!;
  final stream = RegExp(
    '\n$id 0 obj'
    r'\s*<<[^>]*?/Length\s+(\d+)\s*>>\s*stream\r?\n',
  ).firstMatch(pdf)!;
  final data = bytes.sublist(stream.end, stream.end + int.parse(stream[1]!));
  return ascii.decode(
    stream[0]!.contains('/FlateDecode') ? zlib.decode(data) : data,
  );
}

Uint8List graphic({bool split = false}) {
  final image = img.Image(width: 140, height: 100, numChannels: 4);
  final blue = img.ColorRgba8(30, 90, 210, 255);
  img.fillRect(image, x1: 20, y1: 20, x2: 119, y2: 79, color: blue);
  img.fillRect(
    image,
    x1: 45,
    y1: 38,
    x2: 65,
    y2: 56,
    color: img.ColorRgba8(0, 0, 0, 0),
    alphaBlend: false,
  );
  if (split) img.fillRect(image, x1: 1, y1: 20, x2: 5, y2: 30, color: blue);
  return img.encodePng(image);
}

Uint8List _portraitGraphic() {
  final image = img.Image(width: 80, height: 102, numChannels: 4);
  img.fillRect(
    image,
    x1: 1,
    y1: 1,
    x2: 78,
    y2: 100,
    color: img.ColorRgba8(30, 90, 210, 255),
  );
  return img.encodePng(image);
}

Future<_Bridge> _openPage(WidgetTester tester, Uint8List png) async {
  tester.view.physicalSize = const Size(540, 620);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final dir = Directory.systemTemp.createTempSync('sticker-test-');
  addTearDown(() => dir.deleteSync(recursive: true));
  final input = File('${dir.path}/图案.png')..writeAsBytesSync(png);
  final old = FileSelectorPlatform.instance;
  FileSelectorPlatform.instance = _Picker(input.path);
  addTearDown(() => FileSelectorPlatform.instance = old);
  final bridge = _Bridge()..connected = true;
  final session = WorkstationSession(bridge, account: _Account());
  addTearDown(bridge.dispose);
  addTearDown(session.dispose);
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(body: StickerPage(session: session)),
    ),
  );
  await tester.tap(find.text('导入 PNG'));
  await tester.pump();
  await _finish(tester);
  return bridge;
}

Future<void> _finish(WidgetTester tester) async {
  for (
    int i = 0;
    i < 100 && find.byType(LinearProgressIndicator).evaluate().isNotEmpty;
    i++
  ) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 30)),
    );
    await tester.pump();
  }
  expect(find.byType(LinearProgressIndicator), findsNothing);
  await tester.pumpAndSettle();
}

void main() {
  test('手动摆放的空位不在网格中心，复制能找到且不挪动已有贴纸', () {
    final image = Sticker.decode(_portraitGraphic());
    final sheet = StickerSheet([image], registration: true);
    final art = sheet.arrange().single.art;
    expect(sheet.capacity, 6);
    expect(sheet.compactCapacity, 12);
    final cells = [
      for (final y in [44.0, 118.0, 192.0])
        for (final x in [43.0, 131.0]) (art: art, x: x, y: y),
    ];
    for (var i = 0; i < sheet.compactCapacity; i++) {
      final candidate = sheet.slot(i, art, compact: true);
      expect(cells.any((c) => sheet.overlaps(c, candidate)), isTrue);
    }
    final next = sheet.findSpace(cells, art)!;
    expect(next.x, inInclusiveRange(86, 88));
    expect(sheet.move(next, 0, 0), next);
    expect(sheet.hasOverlap([...cells, next]), isFalse);
    final full = sheet.arrange(fill: true, compact: true);
    expect(sheet.findSpace(full, art), isNull);
    expect(StickerSnapshot(full).paths, hasLength(12));
    expect(
      StickerSheet(List.filled(7, image), registration: true).arrange(),
      hasLength(7),
    );
  });

  testWidgets('自由排版超过常规格位，保留拖动位置，紧凑排满并校验送打轮廓', (tester) async {
    final bridge = await _openPage(tester, _portraitGraphic());
    StickerPreview preview() =>
        tester.widget<StickerPreview>(find.byType(StickerPreview));
    Future<void> press(Finder target) async {
      await tester.ensureVisible(target);
      await tester.tap(target);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
    }

    final plus = find.byTooltip('增加一枚');
    await press(find.text('重复排满 6 枚'));
    await press(plus);
    expect(preview().cells, hasLength(7));
    await press(find.text('复制'));
    expect(preview().cells, hasLength(8));
    await press(find.text('重复排满 12 枚'));
    expect(preview().cells, hasLength(12));
    await press(find.text('重复排满 12 枚'));
    expect(preview().cells, hasLength(8));
    await press(find.byTooltip('减少一枚'));
    await press(find.byTooltip('减少一枚'));
    await press(find.text('自动排版'));
    preview().onMove!(0, 1, 1);
    await tester.pump();
    final manual = preview().cells;
    await press(plus);
    expect(preview().cells, same(manual));
    await press(find.text('紧凑排版并添加'));
    expect(preview().cells, hasLength(7));
    preview().onMove!(0, .3, .3);
    await tester.pump();
    final adjusted = preview().cells;
    await press(find.text('复制'));
    expect(preview().cells.take(7), adjusted);
    for (int i = 8; i < 12; i++) {
      await press(plus);
    }
    final full = preview().cells;
    expect(full, hasLength(12));
    await press(plus);
    expect(preview().cells, same(full));
    expect(find.textContaining('没有足够的连续空位'), findsOneWidget);
    expect(find.text('紧凑排版并添加'), findsNothing);
    await press(find.text('自动排版'));
    expect(preview().cells, hasLength(12));
    await press(find.text('显示并打印红色刀线'));
    await press(find.text('选择打印机并打印'));
    await press(find.text('请选择系统打印队列'));
    await press(find.text('测试队列'));
    await press(find.text('打印一页'));
    await _finish(tester);
    expect('1 0 0 RG'.allMatches(bridge.drawings.single), hasLength(12));
    expect(preview().lines, isFalse);
    await tester.enterText(find.byType(TextField).first, '60');
    await tester.pump();
    expect(preview().cells, hasLength(12));
    expect(find.textContaining('贴纸或白边有重叠'), findsOneWidget);
    expect(
      tester
          .widget<OutlinedButton>(
            find.widgetWithText(OutlinedButton, '导出 PDF 和 SVG'),
          )
          .onPressed,
      isNull,
    );
    await tester.enterText(find.byType(TextField).first, '50');
    await tester.pump();
    expect(preview().cells, hasLength(12));
    expect(find.textContaining('贴纸或白边有重叠'), findsNothing);
  }, skip: !Platform.isWindows && !Platform.isMacOS);

  testWidgets('点击切换选中轮廓，点空白取消，拖动和缩放保持选中，不勾选打印刀线', (tester) async {
    await _openPage(tester, _portraitGraphic());
    tester.view.physicalSize = const Size(1428, 870);
    await tester.pumpAndSettle();
    StickerPreview preview() =>
        tester.widget<StickerPreview>(find.byType(StickerPreview));
    expect(preview().selected, isNull);
    await tester.tap(find.text('重复排满 6 枚'));
    await tester.pumpAndSettle();
    final cells = preview().cells;
    final first = find.byKey(const ValueKey('sticker-0'));
    bool canDelete() => tester
        .widget<OutlinedButton>(find.widgetWithText(OutlinedButton, '删除'))
        .enabled;
    expect(canDelete(), isFalse);
    await tester.tap(first);
    await tester.pump();
    expect(preview().selected, 0);
    expect(canDelete(), isTrue);
    expect(find.text('已选第 1 枚 · 红线仅预览'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('sticker-1')));
    await tester.pump();
    expect(preview().selected, 1);
    expect(preview().cells, same(cells));
    expect(preview().lines, isFalse);
    await tester.tapAt(
      tester.getTopLeft(find.byType(InteractiveViewer)) + const Offset(8, 8),
    );
    await tester.pump();
    expect(preview().selected, isNull);
    expect(canDelete(), isFalse);
    expect(preview().cells, same(cells));
    await tester.drag(
      first,
      const Offset(18, 10),
      kind: PointerDeviceKind.mouse,
    );
    await tester.pumpAndSettle();
    expect(preview().selected, 0);
    expect(preview().cells.first.x, greaterThan(cells.first.x));
    await tester.tap(find.byTooltip('放大预览'));
    await tester.pumpAndSettle();
    expect(preview().selected, 0);
    expect(preview().lines, isFalse);
  }, skip: !Platform.isWindows && !Platform.isMacOS);

  testWidgets('窄窗口导入 PNG，排满后须确认 A4 队列才提交一页，随后清理文件', (tester) async {
    final bridge = await _openPage(tester, graphic());
    Future<void> tap(String text) async {
      final item = find.text(text);
      await tester.ensureVisible(item);
      await tester.tap(item);
      await tester.pump();
    }

    Future<void> finish() => _finish(tester);
    StickerPreview preview() =>
        tester.widget<StickerPreview>(find.byType(StickerPreview));
    void checkActions({required bool canCut}) {
      Finder button(String label) => find.ancestor(
        of: find.text(label),
        matching: find.bySubtype<ButtonStyleButton>(),
      );
      final print = button(canCut ? '重新打印本页' : '选择打印机并打印');
      final cut = button('切割本页');
      expect(
        tester.widget(print),
        canCut ? isA<OutlinedButton>() : isA<FilledButton>(),
      );
      expect(tester.widget(cut), isA<FilledButton>());
      expect(tester.widget<ButtonStyleButton>(cut).onPressed != null, canCut);
      expect(tester.getSize(cut).width, tester.getSize(print).width);
      expect(find.byIcon(Icons.content_cut_rounded), findsOneWidget);
      expect(find.text('已提交'), canCut ? findsOneWidget : findsNothing);
    }

    checkActions(canCut: false);
    expect(preview().registration, isTrue);
    const lines = '显示并打印红色刀线';
    expect(preview().lines, isFalse);
    await tap(lines);
    expect(preview().lines, isTrue);
    await tap('打印三点定位标记');
    expect(preview().registration, isFalse);
    checkActions(canCut: false);
    expect(preview().lines, isTrue);
    await tap(lines);
    expect(preview().lines, isFalse);
    final plus = find.byTooltip('增加一枚');
    await tester.ensureVisible(plus);
    await tester.tap(plus);
    await tester.pump();
    expect(find.textContaining('本页 2 枚'), findsOneWidget);
    await tap('重复排满 21 枚');
    await tap('重复排满 21 枚');
    expect(find.textContaining('本页 2 枚'), findsOneWidget);
    await tap('自动排版');
    final firstSticker = find.byKey(const ValueKey('sticker-0'));
    await tester.ensureVisible(firstSticker);
    await tester.tap(firstSticker);
    await tester.pump();
    await tap('删除');
    await tap('复制');
    expect(find.textContaining('本页 2 枚'), findsOneWidget);
    await tap('删除');
    expect(find.textContaining('本页 1 枚'), findsOneWidget);
    await tap('重复排满 21 枚');
    expect(find.textContaining('本页 21 枚'), findsOneWidget);
    await tester.enterText(find.byType(TextField).first, '60');
    await tester.pump();
    expect(find.textContaining('本页 12 枚'), findsOneWidget);
    await tester.enterText(find.byType(TextField).last, '0');
    await tester.pump();
    expect(find.textContaining('白边请输入'), findsOneWidget);
    expect(
      tester
          .widget<ButtonStyleButton>(
            find.ancestor(
              of: find.text('选择打印机并打印'),
              matching: find.bySubtype<ButtonStyleButton>(),
            ),
          )
          .onPressed,
      isNull,
    );
    await tester.enterText(find.byType(TextField).last, '3');
    await tester.pump();
    expect(find.textContaining('本页 10 枚'), findsOneWidget);
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    await tap('导出 PDF 和 SVG');
    await finish();
    final picker = FileSelectorPlatform.instance as _Picker;
    final zip = ZipDecoder().decodeBytes(
      File('${picker.path}.zip').readAsBytesSync(),
    );
    expect(
      utf8.decode(zip.findFile('cut.svg')!.content),
      stickerSvg(preview().cells),
    );
    expect(zip.findFile('print.pdf'), isNotNull);
    await tap('打印三点定位标记');
    expect(preview().registration, isTrue);
    await tester.ensureVisible(firstSticker);
    await tester.tap(firstSticker);
    await tester.pump();
    expect(preview().selected, 0);
    await tap('选择打印机并打印');
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.textContaining('枚贴纸 · 不打印红色刀线 · 含定位标记'), findsOneWidget);
    await tap('请选择系统打印队列');
    await tester.pump(const Duration(milliseconds: 400));
    await tap('测试队列');
    await tester.pump(const Duration(milliseconds: 400));
    expect(bridge.submitted, isEmpty);
    await tap('打印一页');
    await finish();
    expect(
      bridge.submitted,
      hasLength(1),
      reason: tester
          .widgetList<Text>(find.byType(Text))
          .map((t) => t.data)
          .join(' '),
    );
    expect(bridge.submitted.single.skip(2), [210, 297]);
    expect(bridge.drawings.single, isNot(contains('1 0 0 RG')));
    expect('0 0 0 rg f'.allMatches(bridge.drawings.single), hasLength(5));
    expect(File(bridge.submitted.single[1] as String).existsSync(), isFalse);
    expect(find.textContaining('任务 42'), findsOneWidget);
    checkActions(canCut: true);
    expect(find.text('切割本页').hitTestable(), findsOneWidget);
    final secondSticker = find.byKey(const ValueKey('sticker-1'));
    await tester.ensureVisible(secondSticker);
    await tester.tap(secondSticker);
    await tester.pump();
    expect(preview().selected, 1);
    checkActions(canCut: true);
    if (Platform.isMacOS) {
      await tap('查询打印状态');
      await finish();
      expect(find.textContaining('等待打印'), findsOneWidget);
      expect(bridge.submitted, hasLength(1));
    }
    await tap('切割本页');
    await tester.pump(const Duration(milliseconds: 400));
    final confirm = find.widgetWithText(FilledButton, '确认开始切割');
    expect(tester.widget<FilledButton>(confirm).onPressed, isNull);
    expect(
      find.text('Portrait 4 · 切割 ${preview().cells.length} 枚'),
      findsOneWidget,
    );
    expect(find.textContaining('切割本页全部贴纸'), findsOneWidget);
    expect(find.text('普通不干胶 · 半切（保留底纸）'), findsOneWidget);
    expect(find.textContaining('8 × 12 英寸切割垫'), findsOneWidget);
    const defaults = '确认自动刀 2 档、刀压 6、速度 3、1 遍，已装垫且手已离开机器';
    await tap(defaults);
    expect(tester.widget<FilledButton>(confirm).onPressed, isNotNull);
    await tester.ensureVisible(find.byTooltip('增大刀压'));
    await tester.tap(find.byTooltip('增大刀压'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(tester.widget<FilledButton>(confirm).onPressed, isNull);
    expect(find.text('自定义参数'), findsOneWidget);
    await tester.ensureVisible(find.byTooltip('减小刀深'));
    await tester.tap(find.byTooltip('减小刀深'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.textContaining('自动刀 1 档、刀压 7'), findsOneWidget);
    await tap('恢复普通不干胶半切');
    expect(find.text(defaults), findsOneWidget);
    expect(tester.widget<FilledButton>(confirm).onPressed, isNull);
    await tap('取消');
    await finish();
    checkActions(canCut: true);
    final cells = preview().cells;
    await tap(lines);
    expect(preview().cells, same(cells));
    expect(preview().registration, isTrue);
    await tap('重新打印本页');
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.textContaining('枚贴纸 · 打印红色刀线 · 含定位标记'), findsOneWidget);
    // The remembered printer starts its A4 paper check as the dialog opens.
    await tester.pump();
    expect(
      tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, '打印一页'))
          .onPressed,
      isNotNull,
    );
    await tap('打印一页');
    await finish();
    expect(bridge.submitted, hasLength(2));
    expect(
      '1 0 0 RG'.allMatches(bridge.drawings.last),
      hasLength(cells.length),
    );
    expect('0 0 0 rg f'.allMatches(bridge.drawings.last), hasLength(5));
    expect(preview().lines, isFalse);
    expect(preview().cells, same(cells));
    checkActions(canCut: true);
    await tap('自动排版');
    checkActions(canCut: false);
    Future<void> submitAgain() async {
      await tap('选择打印机并打印');
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
      await tap('打印一页');
      await finish();
    }

    bridge.jobId = '';
    await submitAgain();
    expect(find.textContaining('送打结果未确认'), findsOneWidget);
    checkActions(canCut: false);
    bridge.jobId = '42';
    await tap('打印三点定位标记');
    await submitAgain();
    expect(bridge.submitted, hasLength(4));
    expect(bridge.drawings.last, isNot(contains('0 0 0 rg f')));
    checkActions(canCut: false);
  }, skip: !Platform.isWindows && !Platform.isMacOS);
  test('透明边裁剪，2 mm 外扩，内部镂空不生成内刀线', () {
    final sticker = StickerSheet([Sticker.decode(graphic())])
        .arrange()
        .single
        .art;
    expect(sticker.width, 50);
    expect(sticker.height, 30);
    final xs = sticker.outline.map((p) => p.x);
    final ys = sticker.outline.map((p) => p.y);
    expect(xs.reduce(min), closeTo(-2, .2));
    expect(xs.reduce(max), closeTo(52, .2));
    expect(ys.reduce(min), closeTo(-2, .2));
    expect(ys.reduce(max), closeTo(32, .2));
    expect(
      sticker.outline.every(
        (p) => p.x <= 0 || p.x >= 50 || p.y <= 0 || p.y >= 30,
      ),
      isTrue,
    );
  });
  test('非透明、空白、分离图案和超量输入均拒绝', () {
    for (final channels in [3, 4]) {
      expect(
        () => Sticker.decode(
          img.encodePng(img.Image(width: 8, height: 8, numChannels: channels)),
        ),
        throwsFormatException,
      );
    }
    expect(
      () => StickerSheet([Sticker.decode(graphic(split: true))]),
      throwsFormatException,
    );
    expect(
      () => readStickers(List.filled(13, 'missing')),
      throwsFormatException,
    );
  });
  test('圆形保留曲线，重复排满 A4 的刀线均留在各自格内', () {
    final circle = img.Image(width: 220, height: 220, numChannels: 4);
    img.fillCircle(
      circle,
      x: 110,
      y: 110,
      radius: 100,
      color: img.ColorRgba8(0, 120, 230, 255),
    );
    final art = Sticker.decode(img.encodePng(circle));
    final cells = StickerSheet([art, Sticker.decode(graphic())])
        .arrange(fill: true);
    for (final p in cells.first.art.outline) {
      expect(p.distanceTo(const Point(25.0, 25.0)), closeTo(27, .6));
    }
    expect(cells, hasLength(12));
    final marked = StickerSheet([art], registration: true);
    expect((marked.columns, marked.rows), (2, 3));
    final markedCells = marked.arrange(fill: true);
    expect(markedCells, hasLength(6));
    final corner = marked.move(markedCells.first, -200, -300);
    expect((corner.x, corner.y), (39.875, 39.875));
    for (final path in StickerSnapshot(markedCells).paths) {
      for (final p in path) {
        expect(p.x, inInclusiveRange(37.875, 172.125));
        expect(p.y, inInclusiveRange(37.875, 259.125));
      }
    }
    for (final (i, c) in cells.indexed) {
      expect(c.art.png == art.png, i.isEven);
      for (final p in c.art.outline) {
        expect(c.x + p.x, closeTo(45 + 60 * (i % 3), 27.2));
        expect(c.y + p.y, closeTo(48.375 + 66.75 * (i ~/ 3), 27.2));
      }
    }
  });
  test('长边保持比例，白边按毫米外扩，调大后不丢图', () {
    final art = Sticker.decode(graphic());
    for (final length in [10.0, 32.5, 90.0, 150.0]) {
      for (final border in [.5, 1.5, 2.0, 6.5, 10.0]) {
        final sheet = StickerSheet([art], length: length, border: border);
        final cells = sheet.arrange(fill: true);
        expect(cells.length, sheet.capacity);
        final item = cells.first.art;
        expect(item.width, length);
        expect(item.height, closeTo(.6 * length, .01));
        expect(item.outline.map((p) => p.x).reduce(min), closeTo(-border, .2));
        expect(
          item.outline.map((p) => p.x).reduce(max),
          closeTo(length + border, .2),
        );
        expect(cells.first.x - border, greaterThanOrEqualTo(15));
        expect(cells.first.y - border, greaterThanOrEqualTo(15));
        expect(cells.last.x + item.width + border, lessThanOrEqualTo(195));
        expect(cells.last.y + item.height + border, lessThanOrEqualTo(282));
      }
    }
    expect(
      () => StickerSheet([art, art, art], length: 150),
      throwsFormatException,
    );
    expect(
      () => StickerSheet([art], length: double.nan),
      throwsFormatException,
    );
    expect(
      () => StickerSheet([art], border: double.infinity),
      throwsFormatException,
    );
    expect(() => StickerSheet([art], border: 0), throwsFormatException);
  });

  testWidgets('工作台各档缩放下可见尺寸设置，短窗口仍可滚动到预览', (tester) async {
    final bridge = _Bridge();
    final session = WorkstationSession(bridge, account: _Account());
    addTearDown(bridge.dispose);
    addTearDown(session.dispose);
    addTearDown(tester.view.reset);
    for (final (width, height, dpi) in [
      (1280.0, 720.0, 1.0),
      (1440.0, 900.0, 1.25),
      (1920.0, 1080.0, 1.5),
      (1280.0, 720.0, 1.75),
      (420.0, 600.0, 1.0),
    ]) {
      tester.view.physicalSize = Size(width, height);
      tester.view.devicePixelRatio = dpi;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MediaQuery(
              data: MediaQueryData.fromView(tester.view)
                  .copyWith(textScaler: TextScaler.linear(1.2)),
              child: StickerPage(session: session),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('图案长边'), findsOneWidget);
      if ((Platform.isWindows || Platform.isMacOS) && width / dpi >= 1120) {
        final cut = tester.getRect(find.text('切割本页'));
        expect(
          cut.left,
          greaterThan(tester.getRect(find.byType(StickerPreview)).right),
        );
        expect(cut.bottom, lessThan(height / dpi));
      }
      await tester.ensureVisible(find.text('整页'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('预览可放大、拖动和恢复整页，缩放不改刀线和图案尺寸', (tester) async {
    final cells = StickerSheet(
      [Sticker.decode(graphic())],
      length: 45,
      border: 1.5,
    ).arrange(fill: true);
    final before = stickerSvg(cells);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: StickerPreview(cells: cells, lines: true)),
      ),
    );
    final viewer = find.byType(InteractiveViewer);
    final transform = tester
        .widget<InteractiveViewer>(viewer)
        .transformationController!;
    await tester.tap(find.byTooltip('放大预览'));
    await tester.pumpAndSettle();
    expect(find.text('150%'), findsOneWidget);
    final previous = transform.value.clone();
    await tester.drag(viewer, const Offset(-40, -40));
    await tester.pumpAndSettle();
    expect(transform.value, isNot(previous));
    await tester.tap(find.text('整页'));
    await tester.pumpAndSettle();
    expect(transform.value, Matrix4.identity());
    expect(stickerSvg(cells), before);
  });
  testWidgets('拖动单枚改变纸面坐标，缩放后位移按毫米换算', (tester) async {
    final sheet = StickerSheet([Sticker.decode(graphic())]);
    final cells = sheet.arrange();
    final first = cells.first;
    final before = stickerSvg(cells);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StickerPreview(
            cells: cells,
            lines: true,
            onMove: (i, dx, dy) => cells[i] = sheet.move(cells[i], dx, dy),
          ),
        ),
      ),
    );
    final item = find.byKey(const ValueKey('sticker-0'));
    final scale = tester.getSize(find.byType(InteractiveViewer)).width / 210;
    await tester.drag(item, const Offset(50, 40));
    await tester.pumpAndSettle();
    expect(cells.first.x - first.x, closeTo(50 / scale, 0.1));
    expect(stickerSvg(cells), isNot(before));
    await tester.tap(find.byTooltip('放大预览'));
    await tester.pumpAndSettle();
    final start = cells.first;
    await tester.drag(item, const Offset(45, 30));
    expect(cells.first.x - start.x, closeTo(30 / scale, 0.1));
    final edge = sheet.move(first, -500, 500);
    expect(edge.x, 17);
    expect(edge.y + edge.art.height, closeTo(280, 0.001));
    expect(sheet.hasOverlap([first, first]), isTrue);
    expect(sheet.hasOverlap(sheet.arrange(fill: true)), isFalse);
  });

  testWidgets('贴纸上滚轮缩放和触控板双指缩放平移不移动单枚', (tester) async {
    final sheet = StickerSheet(
      [Sticker.decode(graphic())],
      length: 55,
      border: 2,
    );
    final first = sheet.arrange().single;
    final cells = [first, sheet.slot(1, first.art)];
    final before = stickerSvg(cells);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StickerPreview(
            cells: cells,
            lines: true,
            onMove: (i, x, y) => cells[i] = sheet.move(cells[i], x, y),
          ),
        ),
      ),
    );
    final item = find.byKey(const ValueKey('sticker-0'));
    final transform = tester
        .widget<InteractiveViewer>(find.byType(InteractiveViewer))
        .transformationController!;
    await tester.sendEventToBinding(
      PointerScrollEvent(
        position: tester.getCenter(item),
        scrollDelta: const Offset(0, -80),
      ),
    );
    await tester.pumpAndSettle();
    final zoom = transform.value.getMaxScaleOnAxis();
    expect(zoom, greaterThan(1));
    final pad = await tester.createGesture(kind: PointerDeviceKind.trackpad);
    final focus = tester.getCenter(item);
    await pad.panZoomStart(focus);
    await pad.panZoomUpdate(focus, scale: 1.1);
    await pad.panZoomUpdate(focus, scale: 1.5);
    await pad.panZoomEnd();
    await tester.pumpAndSettle();
    expect(transform.value.getMaxScaleOnAxis(), greaterThan(zoom));
    final old = transform.value.clone();
    final center = tester.getCenter(item);
    await pad.panZoomStart(center);
    await pad.panZoomUpdate(center, pan: const Offset(-12, -12));
    await pad.panZoomUpdate(center, pan: const Offset(-36, -36));
    await pad.panZoomEnd();
    await tester.pumpAndSettle();
    expect(transform.value, isNot(old));
    expect(stickerSvg(cells), before);
  });

  test('ZIP 包含一份 A4 PDF 及同一布局的闭合 SVG', () async {
    final cells = StickerSheet(
      [Sticker.decode(graphic())],
      length: 60,
      border: 3,
    ).arrange(fill: true);
    final zip = ZipDecoder().decodeBytes(await stickerArchive(cells));
    final pdf = zip.findFile('print.pdf')!.content;
    expect(ascii.decode(pdf.take(5).toList()), '%PDF-');
    final svg = utf8.decode(zip.findFile('cut.svg')!.content);
    expect(svg, contains('viewBox="0 0 210 297"'));
    expect('<path'.allMatches(svg), hasLength(10));
    expect(svg, contains(' Z"'));
    expect(svg, stickerSvg(cells));
  });
}
