import 'dart:async';
import 'dart:ui' as ui;

// The platform interface lets the test exercise the real save-picker call.
// ignore: depend_on_referenced_packages
import 'package:file_selector_platform_interface/file_selector_platform_interface.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:lvpai_ftp_client/printing/print_bridge.dart';
import 'package:lvpai_ftp_client/printing/ui/preview_dialog.dart';

class _SavePicker extends FileSelectorPlatform {
  FileSaveLocation? location = const FileSaveLocation('print-599.zip');

  @override
  Future<FileSaveLocation?> getSaveLocation({
    List<XTypeGroup>? acceptedTypeGroups,
    SaveDialogOptions options = const SaveDialogOptions(),
  }) async => location;
}

class _PreviewBridge extends PrintBridge {
  static const thumbnailUrl = 'https://preview.example.test/small.jpg';
  static const detailUrl = 'https://preview.example.test/test.jpg';
  _PreviewBridge() {
    connected = true;
  }

  final downloads = <Completer<Json>>[];
  final trials = <Completer<Json>>[];
  final trialPreparations = <String?>[];
  final previewRequests = <String>[];
  Completer<Json>? details;
  @override
  ZipExportProgress? zipProgress;

  void reportZipProgress(ZipExportProgress progress) {
    zipProgress = progress;
    notifyListeners();
  }

  @override
  Future<dynamic> call(String method, [List<dynamic> args = const []]) async {
    switch (method) {
      case 'previewJob':
        return {
          'items': [
            for (final index in [1, 2])
              {
                'kind': 'ORIGINAL',
                'label': '原片',
                'copies': 1,
                'fileUrl': '/preview-files/PHOTO/$index',
              },
          ],
        };
      case 'previewJobImage':
        final url = args.single as String;
        previewRequests.add(url);
        if (!url.contains('thumbnail=true') && details != null) {
          return details!.future;
        }
        return {
          'url': url.contains('thumbnail=true') ? thumbnailUrl : detailUrl,
          'expiresAt': DateTime.now()
              .add(const Duration(minutes: 2))
              .toIso8601String(),
        };
      case 'prepareTrialPrintItem':
        trialPreparations.add(args.firstOrNull as String?);
        return null;
      case 'trialPrintItem':
        expect((args.single as Json)['fileUrl'], '/preview-files/PHOTO/1');
        final trial = Completer<Json>();
        trials.add(trial);
        return trial.future;
      case 'downloadJobZip':
        expect(args, ['599', 'print-599.zip']);
        final download = Completer<Json>();
        downloads.add(download);
        return download.future;
      default:
        throw StateError('Unexpected operation: $method');
    }
  }
}

void main() {
  late _SavePicker picker;
  late _PreviewBridge bridge;

  setUp(() {
    final original = FileSelectorPlatform.instance;
    picker = _SavePicker();
    FileSelectorPlatform.instance = picker;
    bridge = _PreviewBridge();
    addTearDown(bridge.dispose);
    addTearDown(() => FileSelectorPlatform.instance = original);
  });

  void cachePhoto(String url, int width, int height) {
    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder)
        .drawPaint(ui.Paint()..color = const ui.Color(0xff3650aa));
    final picture = recorder.endRecording();
    final image = picture.toImageSync(width, height);
    picture.dispose();
    final provider = NetworkImage(url);
    final cache = PaintingBinding.instance.imageCache;
    cache.putIfAbsent(
      provider,
      () => OneFrameImageStreamCompleter(Future.value(ImageInfo(image: image))),
    );
    addTearDown(() => cache.evict(provider, includeLive: true));
  }

  Future<void> openPreview(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => showDialog<void>(
                context: context,
                builder: (_) => PreviewDialog(
                  bridge: bridge,
                  jobId: '599',
                  cardTail: '3094',
                  perform: (method, [args = const []]) async {
                    await bridge.run(method, args);
                    return true;
                  },
                ),
              ),
              child: const Text('打开预览'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开预览'));
    await tester.pumpAndSettle();
  }

  testWidgets('放大查看占满窗口，返回时保留当前照片和已加载的图片链接', (tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    cachePhoto(_PreviewBridge.detailUrl, 800, 1200);
    await openPreview(tester);
    await tester.tap(find.byTooltip('下一张'));
    await tester.pumpAndSettle();
    final requests = List.of(bridge.previewRequests);
    final viewer = find.byType(InteractiveViewer);
    final photo = find.descendant(of: viewer, matching: find.byType(RawImage));
    final originalSize = tester.getSize(viewer);
    final photoSize = tester.getSize(photo);

    await tester.tap(find.text('放大查看'));
    await tester.pumpAndSettle();
    expect(tester.getSize(viewer).width, greaterThan(originalSize.width));
    expect(tester.getSize(viewer).height, greaterThan(originalSize.height));
    expect(tester.getSize(photo).height, greaterThan(photoSize.height));
    expect(find.text('2 / 2'), findsOneWidget);
    expect(find.text('退出放大'), findsOneWidget);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(tester.getSize(viewer), originalSize);
    expect(find.text('2 / 2'), findsOneWidget);

    await tester.tap(photo);
    await tester.pump(const Duration(milliseconds: 60));
    await tester.tap(photo);
    await tester.pumpAndSettle();
    expect(find.text('退出放大'), findsOneWidget);
    await tester.tap(find.text('退出放大'));
    await tester.pumpAndSettle();
    expect(tester.getSize(photo), photoSize);
    expect(bridge.previewRequests, requests);
  });

  testWidgets('下载响应未返回时仍可翻页并关闭预览', (tester) async {
    await openPreview(tester);
    await tester.tap(find.text('下载本单 ZIP'));
    await tester.pump();

    expect(bridge.downloads, hasLength(1));
    expect(
      tester
          .widget<IconButton>(
            find.byWidgetPredicate(
              (widget) => widget is IconButton && widget.tooltip == '关闭预览',
            ),
          )
          .onPressed,
      isNotNull,
    );
    final progress = find.widgetWithText(FilledButton, '正在导出 ZIP…');
    expect(tester.widget<FilledButton>(progress).onPressed, isNull);
    bridge.reportZipProgress((completed: 1, total: 2, saving: false));
    await tester.pump();
    expect(find.text('已下载 1 / 2 张'), findsOneWidget);
    bridge.reportZipProgress((completed: 2, total: 2, saving: true));
    await tester.pump();
    expect(find.text('正在保存 ZIP…'), findsOneWidget);
    await tester.tap(find.byTooltip('下一张'));
    await tester.pumpAndSettle();
    expect(find.text('2 / 2'), findsOneWidget);
    await tester.tap(find.byTooltip('上一张'));
    await tester.pumpAndSettle();
    expect(
      bridge.previewRequests.where((url) => url.contains('/PHOTO/1?')),
      hasLength(2),
    );
    await tester.tap(find.byTooltip('关闭预览'));
    await tester.pumpAndSettle();
    expect(find.byType(PreviewDialog), findsNothing);

    bridge.downloads.single.completeError(StateError('连接已断开'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('试印期间保留翻页和关闭，并防止重复提交', (tester) async {
    await openPreview(tester);
    await tester.tap(find.text('试打印当前张（实际出纸）'));
    await tester.pump();
    expect(bridge.trials, hasLength(1));
    final progress = find.widgetWithText(OutlinedButton, '正在试打印…');
    expect(tester.widget<OutlinedButton>(progress).onPressed, isNull);

    await tester.tap(find.byTooltip('下一张'));
    await tester.pumpAndSettle();
    expect(find.text('2 / 2'), findsOneWidget);
    await tester.tap(find.byTooltip('关闭预览'));
    await tester.pumpAndSettle();
    expect(find.byType(PreviewDialog), findsNothing);
    expect(bridge.busy, isTrue);

    bridge.trials.single.complete({'label': '原片'});
    await tester.pumpAndSettle();
    expect(bridge.busy, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('停留后只准备当前张，翻页和关闭清理准备项', (tester) async {
    await openPreview(tester);
    await tester.tap(find.byTooltip('下一张'));
    await tester.pump(const Duration(milliseconds: 800));
    expect(bridge.trialPreparations.whereType<String>(), [
      '/preview-files/PHOTO/2',
    ]);

    await tester.tap(find.byTooltip('上一张'));
    await tester.pump();
    expect(bridge.trialPreparations.last, isNull);
    await tester.tap(find.byTooltip('关闭预览'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 800));
    expect(bridge.trialPreparations.whereType<String>(), [
      '/preview-files/PHOTO/2',
    ]);
    expect(bridge.trialPreparations.last, isNull);
  });

  testWidgets('清晰图链路未返回时先请求当前照片的缩略图', (tester) async {
    bridge.details = Completer<Json>();
    cachePhoto(_PreviewBridge.thumbnailUrl, 2, 2);
    await openPreview(tester);
    expect(bridge.previewRequests, [
      '/preview-files/PHOTO/1?thumbnail=true',
      '/preview-files/PHOTO/1?preview=true',
    ]);
    expect(bridge.details!.isCompleted, isFalse);
    final thumbnailPixels = find.byWidgetPredicate(
      (widget) => widget is RawImage && widget.image?.width == 2,
    );
    expect(thumbnailPixels, findsOneWidget);
    bridge.details!.completeError(StateError('清晰图暂不可用'));
    await tester.pumpAndSettle();
    expect(thumbnailPixels, findsOneWidget);
    expect(find.text('重试图片'), findsOneWidget);
  });

  testWidgets('取消保存和下载超时后都可重新下载', (tester) async {
    await openPreview(tester);
    final download = find.text('下载本单 ZIP');
    picker.location = null;
    await tester.tap(download);
    await tester.pumpAndSettle();
    expect(bridge.downloads, isEmpty);

    picker.location = const FileSaveLocation('print-599.zip');
    await tester.tap(download);
    await tester.pump();
    bridge.downloads.single.completeError(StateError('下载 ZIP 超时，请重试'));
    await tester.pumpAndSettle();
    expect(find.text('下载 ZIP 超时，请重试'), findsOneWidget);
    await tester.tap(find.text('知道了'));
    await tester.pumpAndSettle();

    await tester.tap(download);
    await tester.pump();
    expect(bridge.downloads, hasLength(2));
    bridge.downloads.last.complete({'path': 'print-599.zip'});
    await tester.pumpAndSettle();
    expect(find.text('ZIP 已保存：print-599.zip'), findsOneWidget);
  });
}
