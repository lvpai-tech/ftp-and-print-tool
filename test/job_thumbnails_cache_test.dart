import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:lvpai_ftp_client/printing/ui/job_thumbnails.dart';
import 'package:material_ui/material_ui.dart';

import 'printing_workstation_test.dart';

const _jobId = '9007199254740993';
const _summary = '开头片 1 · 原片 2 · 创意 6';
const _requests = ['previewJob', 'previewJobImage', 'previewJobImage'];

class _DelayedThumbnailBridge extends ControlledBridge {
  final firstImage = Completer<void>();
  bool _isFirstImage = true;

  @override
  Future<dynamic> call(String method, [List<dynamic> args = const []]) async {
    final response = await super.call(method, args);
    if (method == 'previewJobImage' && _isFirstImage) {
      _isFirstImage = false;
      await firstImage.future;
    }
    return response;
  }
}

class _ExpiringThumbnailBridge extends ControlledBridge {
  @override
  Future<dynamic> call(String method, [List<dynamic> args = const []]) async {
    final response = await super.call(method, args);
    if (method == 'previewJobImage') {
      return {
        ...response as Map<String, dynamic>,
        'expiresAt': DateTime.now()
            .add(const Duration(seconds: 5))
            .toIso8601String(),
      };
    }
    return response;
  }
}

Widget _queue(ControlledBridge bridge, ScrollController scroll) {
  return MaterialApp(
    home: Scaffold(
      body: ListView.builder(
        controller: scroll,
        itemCount: 20,
        itemExtent: 120,
        itemBuilder: (context, index) {
          if (index != 0) return const SizedBox.shrink();
          return JobThumbnails(
            bridge: bridge,
            jobId: _jobId,
            contentSummary: _summary,
            onOpenPreview: () {},
          );
        },
      ),
    ),
  );
}

void main() {
  testWidgetsWithThumbnailDownloads('签名即将到期时滚回已加载的工单仍直接显示缩略图', (
    tester,
    downloads,
  ) async {
    final bridge = _ExpiringThumbnailBridge();
    final scroll = ScrollController();
    addTearDown(bridge.dispose);
    addTearDown(scroll.dispose);
    await tester.pumpWidget(_queue(bridge, scroll));
    await tester.pumpAndSettle();
    final row = find.byType(JobThumbnails);
    final firstState = tester.state(row);
    expect(find.byType(Image), findsNWidgets(2));
    final before = tester.widget<Image>(find.byType(Image).first).image;
    expect(before, isA<MemoryImage>());
    expect(bridge.calls, _requests);
    expect(downloads, hasLength(2));
    expect(
      JobThumbnails.cachedPhoto(
        bridge,
        _jobId,
        _summary,
        '/print-agents/jobs/$_jobId/preview-files/PHOTO/2',
      ),
      isNull,
    );

    scroll.jumpTo(1200);
    await tester.pump();
    expect(firstState.mounted, isFalse);
    scroll.jumpTo(0);
    await tester.pump();

    expect(find.text('图片加载中'), findsNothing);
    expect(find.byType(Image), findsNWidgets(2));
    expect(tester.widget<Image>(find.byType(Image).first).image, before);
    expect(bridge.calls, _requests);
    expect(downloads, hasLength(2));
  });

  testWidgetsWithThumbnailDownloads('已加载的缩略图滚出再滚回时无需重新请求', (tester, _) async {
    final bridge = ControlledBridge();
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    await tester.pumpWidget(_queue(bridge, scroll));
    await tester.pumpAndSettle();
    final row = find.byType(JobThumbnails);
    final firstState = tester.state(row);
    expect(find.byType(Image), findsNWidgets(2));
    expect(bridge.calls, _requests);

    scroll.jumpTo(1200);
    await tester.pump();
    expect(row, findsNothing);
    expect(firstState.mounted, isFalse);

    scroll.jumpTo(0);
    await tester.pump();
    expect(bridge.calls, _requests);
    expect(find.byType(Image), findsNWidgets(2));
  });

  testWidgetsWithThumbnailDownloads('缩略图下载期间滚回来时复用同一次请求', (tester, _) async {
    final bridge = _DelayedThumbnailBridge();
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    await tester.pumpWidget(_queue(bridge, scroll));
    await tester.pump();
    expect(bridge.calls, ['previewJob', 'previewJobImage']);

    scroll.jumpTo(1200);
    await tester.pump();
    expect(find.byType(JobThumbnails), findsNothing);
    scroll.jumpTo(0);
    await tester.pump();
    expect(bridge.calls, ['previewJob', 'previewJobImage']);

    bridge.firstImage.complete();
    await tester.pumpAndSettle();
    expect(bridge.calls, _requests);
    expect(find.byType(Image), findsNWidgets(2));
  });

  testWidgetsWithThumbnailDownloads('同一档案换绑景区时丢弃旧景区的下载结果', (
    tester,
    downloads,
  ) async {
    final bridge = _DelayedThumbnailBridge();
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    await tester.pumpWidget(_queue(bridge, scroll));
    await tester.pump();
    final firstRequests = ['previewJob', 'previewJobImage'];
    expect(bridge.calls, firstRequests);

    bridge.snapshot['config'] = {
      ...bridge.config,
      'scenicIds': ['2'],
    };
    await tester.pumpWidget(_queue(bridge, scroll));
    await tester.pumpAndSettle();
    expect(bridge.calls, [...firstRequests, ..._requests]);
    expect(find.byType(Image), findsNWidgets(2));

    bridge.firstImage.complete();
    await tester.pumpAndSettle();
    expect(bridge.calls, [...firstRequests, ..._requests]);
    expect(find.byType(Image), findsNWidgets(2));
    expect(downloads, hasLength(2));
  });
}
