import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:archive/archive.dart';
// ignore: depend_on_referenced_packages
import 'package:file_selector_platform_interface/file_selector_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:lvpai_ftp_client/stickers/layout.dart';
import 'package:lvpai_ftp_client/stickers/page.dart';
import 'package:lvpai_ftp_client/stickers/preview.dart';
import 'package:lvpai_ftp_client/printing/print_bridge.dart';
import 'package:lvpai_ftp_client/workstation_account.dart';
import 'package:lvpai_ftp_client/workstation_session.dart';
import 'package:material_ui/material_ui.dart';

class _Picker extends FileSelectorPlatform {
  _Picker(this.path);
  final String path;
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
    if (method == 'printPickupCardPdf') {
      final bytes = File(args[1] as String).readAsBytesSync();
      if (ascii.decode(bytes.sublist(0, 5)) != '%PDF-') throw StateError('PDF');
      submitted.add(args);
      return {'submitted': true, 'jobId': '42'};
    }
    throw StateError(method);
  }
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

void main() {
  testWidgets('窄窗口导入 PNG，排满后须确认 A4 队列才提交一页，随后清理文件', (tester) async {
    tester.view.physicalSize = const Size(540, 620);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final dir = Directory.systemTemp.createTempSync('sticker-test-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final input = File('${dir.path}/图案.png')..writeAsBytesSync(graphic());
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
    Future<void> tap(String text) async {
      final item = find.text(text);
      await tester.ensureVisible(item);
      await tester.tap(item);
      await tester.pump();
    }

    Future<void> finish() async {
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

    await tap('导入 PNG');
    await finish();
    StickerPreview preview() =>
        tester.widget<StickerPreview>(find.byType(StickerPreview));
    expect(preview().registration, isTrue);
    expect(find.text('显示并打印红色刀线'), findsNothing);
    expect(preview().lines, isTrue);
    await tap('打印三点定位标记');
    expect(preview().registration, isFalse);
    expect(preview().lines, isTrue);
    final plus = find.byTooltip('增加一枚');
    await tester.ensureVisible(plus);
    await tester.tap(plus);
    await tester.pump();
    expect(find.textContaining('本页 2 枚'), findsOneWidget);
    await tap('重复排满 21 枚');
    await tap('重复排满 21 枚');
    expect(find.textContaining('本页 2 枚'), findsOneWidget);
    await tap('自动排版');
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
    await tap('打印三点定位标记');
    expect(
      tester.widget<StickerPreview>(find.byType(StickerPreview)).registration,
      isTrue,
    );
    await tap('选择打印机并打印');
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.textContaining('枚贴纸 · 打印红色刀线 · 含定位标记'), findsOneWidget);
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
    expect(File(bridge.submitted.single[1] as String).existsSync(), isFalse);
    expect(find.textContaining('任务 42'), findsOneWidget);
    await tap('切割本页');
    await tester.pump(const Duration(milliseconds: 400));
    final confirm = find.widgetWithText(FilledButton, '确认开始切割');
    expect(tester.widget<FilledButton>(confirm).onPressed, isNull);
    expect(find.text('普通不干胶 · 半切（保留底纸）'), findsOneWidget);
    expect(find.textContaining('8 × 12 英寸切割垫'), findsOneWidget);
    const defaults = '确认自动刀 1 档、刀压 6、速度 3、1 遍，已装垫且手已离开机器';
    await tap(defaults);
    expect(tester.widget<FilledButton>(confirm).onPressed, isNotNull);
    await tester.ensureVisible(find.byTooltip('增大刀压'));
    await tester.tap(find.byTooltip('增大刀压'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(tester.widget<FilledButton>(confirm).onPressed, isNull);
    expect(find.text('自定义参数'), findsOneWidget);
    await tap('恢复普通不干胶半切');
    expect(find.text(defaults), findsOneWidget);
    expect(tester.widget<FilledButton>(confirm).onPressed, isNull);
    await tap('取消');
    await finish();
    await tap('自动排版');
    expect(
      tester
          .widget<OutlinedButton>(find.widgetWithText(OutlinedButton, '切割本页'))
          .onPressed,
      isNull,
    );
  }, skip: !Platform.isWindows);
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
