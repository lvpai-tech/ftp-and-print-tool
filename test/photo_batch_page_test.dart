import 'dart:async';
import 'dart:ui' show PictureRecorder, PointerDeviceKind;

import 'package:flutter/foundation.dart' show SynchronousFuture;
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:lvpai_ftp_client/printing/ui/photo_batch_page.dart';
import 'package:lvpai_ftp_client/printing/ui/photo_batch_split_dialog.dart';
import 'package:lvpai_ftp_client/ui/upload_task_list.dart';
import 'package:lvpai_ftp_client/workstation_result_error.dart';
import 'package:material_ui/material_ui.dart';

Widget _printBatchView({
  required Future<dynamic> Function(String, List<dynamic>) call,
  required String scenicName,
  String? initialStationId,
}) => Scaffold(
  body: PhotoBatchTimeline(
    call: call,
    scenicName: scenicName,
    initialStationId: initialStationId,
  ),
);

Future<void> showTimeline(WidgetTester tester) async {
  await tester.tap(find.textContaining('可疑归集').first);
  await tester.pumpAndSettle();
  await tester.tap(find.text('收图时间轴').last);
  await tester.pumpAndSettle();
}

void main() {
  for (final inline in [false, true]) {
    for (final confirm in [false, true]) {
      testWidgets(
        '${inline ? '上传' : '打印'}${confirm ? '确认归集无误' : '批次剪刀分组、补码、留空一次提交'}',
        (tester) async {
          final writes = <Map<String, dynamic>>[];
          Future<dynamic> call(String method, List<dynamic> args) async {
            if (method == 'listBatchStations') {
              return <Map<String, dynamic>>[
                {'id': '17', 'code': 'A', 'name': '大厅'},
              ];
            }
            if (method == 'regroupPhotoBatches') {
              writes.add(args.last as Map<String, dynamic>);
              return <String, dynamic>{
                'photoCount': 3,
                'groupCount': confirm ? 1 : 2,
                'changeId': 'abc',
              };
            }
            expect(method, 'listPhotoBatches');
            return <String, dynamic>{
              'canWrite': true,
              'suspiciousIntervalSec': 180,
              'batches': <Map<String, dynamic>>[
                {
                  'receiptLimitSec': 120,
                  'gapConfirmed': confirm && writes.isNotEmpty,
                  'id': 'card-98',
                  'status': 'CARD',
                  'targetCardId': '98',
                  'cardTail': '001234',
                  'directory': 'aggregated',
                  'receivedAt': '2026-12-14T01:50:46Z',
                  'photos': <Map<String, dynamic>>[
                    for (var i = 1; i <= 3; i++)
                      {
                        'id': '$i',
                        'assignedCardId': '98',
                        'activeGap': false,
                        'ending': false,
                        'revision': 0,
                        'assetRole': 'PHOTO',
                        'receivedAt': [
                          '2026-12-14T01:50:46Z',
                          '2026-12-14T01:53:12Z',
                          '2026-12-14T01:55:12Z',
                        ][i - 1],
                        'shotAt': '2026-12-14 09:50:00',
                      },
                  ],
                },
              ],
            };
          }

          await tester.pumpWidget(
            MaterialApp(
              home: inline
                  ? Scaffold(
                      body: CustomScrollView(
                        slivers: [
                          PhotoBatchTimeline.inline(
                            stationId: '17',
                            scenicName: '大厅',
                            call: call,
                          ),
                        ],
                      ),
                    )
                  : _printBatchView(call: call, scenicName: '大厅'),
            ),
          );
          await tester.pumpAndSettle();
          expect(find.text('AI 成片'), findsNothing);
          expect(find.text('异常间隔'), findsOneWidget);
          expect(find.text('02′26″'), findsOneWidget);
          expect(find.text('02′00″'), findsOneWidget);
          if (confirm) {
            await tester.tap(find.byTooltip('更多批次操作'));
            await tester.pumpAndSettle();
            await tester.tap(find.text('确认归集无误'));
            await tester.pumpAndSettle();
            expect(writes.single['action'], 'CONFIRM');
            expect((writes.single['groups'] as List).single, hasLength(3));
            expect(find.text('处理归集'), findsNothing);
            return;
          }
          await tester.tap(find.text('处理归集'));
          await tester.pumpAndSettle();
          await tester.tap(find.byTooltip('在第 1 张后切分'));
          await tester.pumpAndSettle();
          await tester.enterText(
            find.byKey(const ValueKey('batch-code-1')),
            '223344',
          );
          final lastCode = find.byKey(const ValueKey('batch-code-3'));
          expect(tester.widget<TextField>(lastCode).controller!.text, '001234');
          expect(
            tester.widget<TextField>(lastCode).decoration!.suffixText,
            '原卡',
          );
          await tester.enterText(lastCode, '');
          await tester.tap(find.text('合并这两组'));
          await tester.pumpAndSettle();
          await tester.tap(find.byTooltip('在第 1 张后切分'));
          await tester.pumpAndSettle();
          expect(writes, isEmpty);
          await tester.tap(find.text('确认归集'));
          await tester.pumpAndSettle();
          expect(writes.single['action'], 'RESOLVE');
          expect(writes.single['cardCodes'], ['223344', null]);
          expect((writes.single['groups'] as List).map((g) => g.length), [
            1,
            2,
          ]);
        },
      );
    }
  }

  testWidgets('只读和复核批次只可核对，多卡先选择卡照再手选游客照', (tester) async {
    Future<void> render(bool canWrite, {String status = 'MISSING_END'}) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CustomScrollView(
              slivers: [
                PhotoBatchTimeline.inline(
                  key: ValueKey((canWrite, status)),
                  stationId: '17',
                  scenicName: '测试',
                  call: (method, args) async {
                    expect(method, 'listPhotoBatches');
                    return {
                      'canWrite': canWrite,
                      'batches': [
                        {
                          'id': 'pending-1',
                          'status': status,
                          if (status == 'CARD') 'cardTail': '012345',
                          'directory': 'incoming',
                          'receivedAt': '2026-12-14T01:50:46Z',
                          'photos': [
                            for (final i in [1, 2, 3])
                              {
                                'id': '$i',
                                'ending': false,
                                'assetRole': 'PHOTO',
                                'revision': 0,
                                'detectedCardPhoto': i > 1,
                                'receivedAt': '2026-12-14T01:50:5${i}Z',
                              },
                          ],
                        },
                      ],
                    };
                  },
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await showTimeline(tester);
    }

    for (final status in ['MISSING_END', 'REVIEW', 'CARD']) {
      await render(status != 'MISSING_END', status: status);
      await tester.tap(find.text('重新识别'));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(ListTile).first);
      await tester.pumpAndSettle();
      expect(find.textContaining('不会更改'), findsOneWidget);
      if (status == 'CARD') {
        expect(find.textContaining('当前取片卡 012345'), findsOneWidget);
      }
      expect(find.text('手动输入'), findsNothing);
      expect(find.text('选择游客照'), findsNothing);
      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();
    }
    await render(true);
    await tester.tap(find.text('重新识别'));
    await tester.pumpAndSettle();
    expect(find.text('选择要识别的取片卡照片'), findsOneWidget);
    expect(find.byType(ListTile), findsNWidgets(2));
    await tester.tap(find.byType(ListTile).first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('手动输入'));
    await tester.pumpAndSettle();
    expect(find.text('确认归集'), findsNothing);
    expect(find.text('已选 0 张'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  for (final status in ['MISSING_END', 'INVALID_END', 'AFTER_END']) {
    final invalidEnd = status == 'INVALID_END';
    testWidgets('上传批次重新识别，手填确认前不写入，结束照仅核对 $status', (tester) async {
      await tester.binding.setSurfaceSize(
        invalidEnd ? const Size(375, 600) : const Size(1280, 850),
      );
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final writes = <Map<String, dynamic>>[];
      final batch = <String, dynamic>{
        'id': 'pending-1',
        'directory': 'incoming',
        'status': status,
        'receivedAt': '2026-12-14T01:50:46Z',
        'photos': [
          {
            'id': '1',
            'revision': 2,
            'ending': false,
            'assetRole': 'PHOTO',
            'receivedAt': '2026-12-14T01:50:46Z',
          },
          {
            'id': '2',
            'revision': 3,
            'ending': invalidEnd,
            'detectedCardPhoto': !invalidEnd,
            'assetRole': invalidEnd ? 'CARD' : 'PHOTO',
            'receivedAt': '2026-12-14T01:50:51Z',
          },
        ],
      };
      Future<dynamic> call(String method, List<dynamic> args) async {
        if (method == 'listPhotoBatches') {
          return {
            'canWrite': true,
            'batches': [batch],
          };
        }
        expect(method, 'correctPhotoBatch');
        expect(args.first, '17');
        final request = args.last as Map<String, dynamic>;
        writes.add(request);
        return {
          'requestId': request['requestId'],
          'cardTail': '012345',
          'assignedCount': invalidEnd ? 1 : 2,
          'cardPhotoCount': invalidEnd ? 0 : 1,
        };
      }

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CustomScrollView(
              slivers: [
                PhotoBatchTimeline.inline(
                  call: call,
                  scenicName: '测试',
                  stationId: '17',
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await showTimeline(tester);
      final retry = find.text('重新识别');
      expect(retry, findsOneWidget);
      if (!invalidEnd) {
        final setCode = find.text('设置取片码');
        final delete = find.text('整批删除');
        expect(
          tester.getCenter(retry).dy,
          closeTo(tester.getCenter(setCode).dy, 2),
        );
        expect(
          tester.getTopLeft(setCode).dx - tester.getTopRight(retry).dx,
          inInclusiveRange(0, 90),
        );
        expect(
          tester.getTopLeft(delete).dx - tester.getTopRight(setCode).dx,
          inInclusiveRange(0, 90),
        );
      }
      await tester.tap(retry);
      await tester.pumpAndSettle();
      expect(find.text('重新识别取片码'), findsOneWidget);
      expect(find.text('照片加载失败'), findsOneWidget);
      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();
      expect(writes, isEmpty);
      await tester.tap(retry);
      await tester.pumpAndSettle();
      await tester.tap(find.text('手动输入'));
      await tester.pumpAndSettle();
      expect(
        find.text(invalidEnd ? '1 张游客照 · 0 张卡片照' : '1 张游客照 · 1 张卡片照'),
        findsWidgets,
      );
      final field = find.byType(TextFormField).last;
      await tester.ensureVisible(field);
      await tester.enterText(field, '012345');
      await tester.pumpAndSettle();
      expect(writes, isEmpty);
      await tester.tap(find.text('确认归集'));
      await tester.pumpAndSettle();
      expect(writes.single['cardCode'], '012345');
      expect(writes.single['photos'], [
        {'photoId': '1', 'revision': 2},
        if (!invalidEnd) {'photoId': '2', 'revision': 3, 'touristPhoto': false},
      ]);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('切分预览在宽窗并排，窄窗可滚动且保存按钮固定', (tester) async {
    addTearDown(() => tester.binding.setSurfaceSize(null));
    const parts = [
      {
        'directory': 'incoming',
        'photos': [
          {'id': '1', 'receivedAt': '2026-11-24T15:59:53Z', 'ending': false},
        ],
      },
      {
        'directory': 'aggregated',
        'photos': [
          {'id': '2', 'receivedAt': '2026-11-24T16:00:05Z', 'ending': true},
        ],
      },
    ];
    bool? confirmed;
    await tester.binding.setSurfaceSize(const Size(1120, 800));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () async {
                confirmed = await showDialog<bool>(
                  context: context,
                  builder: (_) => PhotoBatchSplitDialog(
                    before: DateTime(2026, 11, 24, 23, 59, 53),
                    after: DateTime(2026, 11, 25, 0, 0, 5),
                    interval: '间隔 12 秒',
                    parts: parts,
                    cardTail: '394373',
                    managementOnly: true,
                    thumbnail: (_) => const Placeholder(),
                  ),
                );
              },
              child: const Text('打开预览'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开预览'));
    await tester.pumpAndSettle();
    final first = find.text('第 1 组');
    final second = find.text('第 2 组');
    expect(tester.getTopLeft(first).dy, tester.getTopLeft(second).dy);
    expect(find.text('2026-11-24'), findsOneWidget);
    expect(find.text('2026-11-25'), findsOneWidget);
    expect(find.text('23:59:53'), findsNWidgets(2));
    expect(find.text('结束照 · 00:00:05'), findsOneWidget);
    expect(find.text('取片卡 394373'), findsOneWidget);

    await tester.binding.setSurfaceSize(const Size(375, 580));
    await tester.pumpAndSettle();
    final save = find.text('保存切分');
    final initialSave = tester.getCenter(save);
    expect(tester.getTopLeft(first).dy, lessThan(tester.getTopLeft(second).dy));
    await tester.drag(
      find.byType(SingleChildScrollView),
      const Offset(0, -450),
    );
    await tester.pumpAndSettle();
    expect(second.hitTestable(), findsOneWidget);
    expect(tester.getCenter(save), initialSave);

    tester.platformDispatcher.textScaleFactorTestValue = 1.6;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.binding.setSurfaceSize(const Size(667, 390));
    await tester.pumpAndSettle();
    expect(save.hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(confirmed, isTrue);
  });

  testWidgets('上传回执刷新当天归属并保留正在进行的批量选片', (tester) async {
    var queries = 0;
    Future<dynamic> call(String method, List<dynamic> args) async =>
        switch (method) {
          'listBatchStations' => [
            {'id': '17', 'code': 'A17', 'name': '测试拍摄点'},
          ],
          'listPhotoBatches' => {
            'canWrite': true,
            'batches': [
              {
                'id': 'batch-1',
                'receivedAt': '2026-11-24T08:33:58Z',
                'status': 'CARD',
                'directory': 'aggregated',
                'cardTail': ++queries == 1 ? '394373' : '394374',
                'targetPhotoId': '11',
                'targetCardId': '99',
                'photos': [
                  {
                    'id': '10',
                    'ending': false,
                    'revision': 0,
                    'receivedAt': '2026-11-24T08:33:58Z',
                    'detectedCardPhoto': true,
                  },
                ],
              },
            ],
          },
          _ => throw StateError(method),
        };
    Future<void> render(int ingested, int grouped) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CustomScrollView(
              slivers: [
                PhotoBatchTimeline.inline(
                  call: call,
                  scenicName: '测试景区',
                  stationId: '17',
                  uploadProgress: (ingested: ingested, grouped: grouped),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    await render(0, 0);
    await showTimeline(tester);
    expect(find.text('重新识别'), findsOneWidget);
    expect(find.text('取片卡 394373'), findsOneWidget);
    expect(find.text('0 张游客照 · 1 张取片卡照片'), findsOneWidget);
    expect(find.text('取片卡照片 16:33:58'), findsOneWidget);
    await tester.tap(find.text('批量归集'));
    await tester.pumpAndSettle();
    expect(find.text('重新识别'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('select-photo-10')));
    await tester.pumpAndSettle();
    await render(0, 1);
    expect(find.text('已选 1 张'), findsOneWidget);
    expect(queries, 1);

    await tester.tap(find.text('退出批量归集'));
    await tester.pumpAndSettle();
    expect(queries, 2);
    expect(find.text('取片卡 394374'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  for (final inline in [false, true]) {
    testWidgets('${inline ? '上传照片' : '打印查看批次'}按取片码尾号和状态筛选', (tester) async {
      await tester.binding.setSurfaceSize(const Size(530, 740));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final ranges = <Map<String, dynamic>>[];
      Future<dynamic> call(String method, List<dynamic> args) async {
        if (method == 'listBatchStations') {
          return [
            {'id': '17', 'code': 'A17', 'name': '测试拍摄点'},
          ];
        }
        expect(method, 'listPhotoBatches');
        ranges.add(args.single as Map<String, dynamic>);
        return {
          'canWrite': true,
          'batches': [
            for (final (id, cardTail, directory) in [
              ('1', '004577', 'aggregated'),
              ('2', '457720', 'pending_claim'),
              ('3', null, 'incoming'),
            ])
              {
                'id': id,
                'cardTail': cardTail,
                'receivedAt': '2026-11-24T08:33:5${id}Z',
                'directory': directory,
                'status': cardTail == null ? 'MISSING_END' : 'CARD',
                'photos': [
                  {
                    'id': id,
                    'assignedCardId': cardTail,
                    'ending': false,
                    'receivedAt': '2026-11-24T08:33:5${id}Z',
                  },
                ],
              },
          ],
        };
      }

      await tester.pumpWidget(
        MaterialApp(
          home: inline
              ? Scaffold(
                  body: CustomScrollView(
                    slivers: [
                      PhotoBatchTimeline.inline(
                        call: call,
                        scenicName: '测试景区',
                        stationId: '17',
                      ),
                    ],
                  ),
                )
              : _printBatchView(call: call, scenicName: '测试景区'),
        ),
      );
      await tester.pumpAndSettle();
      await showTimeline(tester);

      final search = find.widgetWithText(TextField, '搜索取片码尾号');
      expect(search.hitTestable(), findsOneWidget);
      await tester.enterText(search, ' 0045 ');
      await tester.pumpAndSettle();
      expect(find.text('取片卡 004577'), findsOneWidget);
      expect(find.text('取片卡 457720'), findsNothing);
      expect(find.text('未归批'), findsNothing);

      await tester.tap(find.text('收图时间轴'));
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining('未归集').last);
      await tester.pumpAndSettle();
      expect(search, findsNothing);
      expect(find.text('未归批'), findsOneWidget);
      expect(ranges, hasLength(1));
      await tester.tap(find.byTooltip('刷新批次'));
      await tester.pumpAndSettle();
      expect(ranges, hasLength(2));
      expect(ranges.first, ranges.last);
      await tester.tap(find.textContaining('未归集').first);
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining('已归集').last);
      await tester.pumpAndSettle();
      await tester.enterText(search, '999999');
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('重置筛选'));
      await tester.tap(find.text('重置筛选'));
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(search).controller!.text, isEmpty);
      expect(find.textContaining('可疑归集'), findsOneWidget);
      expect(find.text('重置筛选'), findsNothing);
      expect(ranges, hasLength(2));
      await showTimeline(tester);
      await tester.dragUntilVisible(
        find.text('取片卡 004577'),
        find.byType(CustomScrollView).last,
        const Offset(0, -240),
      );
      expect(find.text('取片卡 004577'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('${inline ? '上传任务列表' : '打印查看批次'}中拖动直接整理，菜单移动和批量归集保持确认', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(1120, 850));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final writes = <Map<String, dynamic>>[];
      final moved = <Map<String, dynamic>>[];
      final regrouped = <List>[];
      final regroupActions = <String>[];
      final removals = <Map<String, dynamic>>[];
      final groupRemovals = <Map<String, dynamic>>[];
      final batches = <Map<String, dynamic>>[
        {
          'id': 'pending-1',
          'receivedAt': '2026-11-22T02:01:00Z',
          'status': 'MISSING_END',
          'directory': 'incoming',
          'photos': <Map<String, dynamic>>[
            {
              'id': '1',
              'ending': false,
              'revision': 0,
              'receivedAt': '2026-11-22T02:01:00Z',
              'assetRole': 'PHOTO',
              'shotAt': '2026-11-22T10:01:00',
              'thumbnailUrl': 'https://example.invalid/pending.jpg',
              'previewUrl': 'https://example.invalid/pending-preview.jpg',
              'removalBlockedReason': '',
            },
            {
              'id': '3',
              'ending': false,
              'revision': 0,
              'blockedReason': '照片已用于打印',
              'receivedAt': '2026-11-22T02:01:05Z',
              'shotAt': '2026-11-22T10:03:05',
              'thumbnailUrl': 'https://example.invalid/blocked.jpg',
            },
          ],
        },
        {
          'id': 'card-2',
          'receivedAt': '2026-11-22T02:04:05Z',
          'status': 'CARD',
          'directory': 'aggregated',
          'cardTail': '123456',
          'targetPhotoId': '2',
          'targetCardId': '99',
          'photos': <Map<String, dynamic>>[
            {
              'id': '2',
              'ending': true,
              'revision': 0,
              'receivedAt': '2026-11-22T02:04:05Z',
              'thumbnailUrl': 'https://example.invalid/ending.jpg',
            },
            {
              'id': '4',
              'ending': false,
              'revision': 0,
              'receivedAt': '2026-11-22T02:02:05Z',
              'thumbnailUrl': 'https://example.invalid/visitor.jpg',
            },
          ],
        },
      ];
      Future<dynamic> call(String method, List<dynamic> args) async =>
          switch (method) {
            'listBatchStations' => <Map<String, dynamic>>[
              {'id': '18', 'code': 'A18', 'name': '其他拍摄点'},
              {'id': '17', 'code': 'A17', 'name': '测试拍摄点'},
            ],
            'listPhotoBatches' => () {
              expect((args.single as Map)['stationId'], '17');
              return <String, dynamic>{
                'batches': batches,
                'canWrite': true,
                'suspiciousIntervalSec': 120,
              };
            }(),
            'correctPhotoBatch' => () {
              expect(args.first, '17');
              final request = args.last as Map<String, dynamic>;
              writes.add(request);
              return <String, dynamic>{
                'requestId': request['requestId'],
                'cardTail': '123456',
                'assignedCount': 1,
                'cardPhotoCount': (request['photos'] as List)
                    .where((photo) => photo['touristPhoto'] == false)
                    .length,
              };
            }(),
            'previewPhotoBatchSplit' => () {
              final point = args.single as Map;
              expect(point['beforePhotoId'], '1');
              expect(point['afterPhotoId'], '3');
              return {
                'snapshot': 'a' * 64,
                'thresholdSec': 120,
                'managementOnly': true,
                'parts': [
                  {
                    'directory': 'incoming',
                    'photos': [(batches.first['photos'] as List).first],
                  },
                  {
                    'directory': 'incoming',
                    'photos': [(batches.first['photos'] as List).last],
                  },
                ],
              };
            }(),
            'savePhotoBatchSplit' => () {
              expect(args.last, {
                'beforePhotoId': '1',
                'afterPhotoId': '3',
                'snapshot': 'a' * 64,
                'thresholdSec': 120,
              });
              return {
                'messages': ['切分已保存'],
              };
            }(),
            'regroupPhotoBatches' => () {
              if (args.last['action'] == 'RESOLVE' &&
                  args.last['confirmRights'] != true) {
                throw WorkstationResultError('已有游客权益', 40903);
              }
              final groups = (args.last as Map)['groups'] as List;
              regrouped.add(groups);
              final body = args.last as Map;
              regroupActions.add(body['action'] as String);
              if (body['action'] == 'UNDO') {
                expect(body['undoId'], '1234567890abcdef1234567890abcdef');
              }
              return <String, dynamic>{
                'photoCount': groups.expand((g) => g as List).length,
                'changeId': '1234567890abcdef1234567890abcdef',
                'groupCount': groups.length,
              };
            }(),
            'movePhotoBatchPhoto' => () {
              moved.add(args.last as Map<String, dynamic>);
              return {'photoId': args.last['photoId'], 'targetPhotoId': '2'};
            }(),
            'removeBatchPhoto' => () {
              expect(args.first, '17');
              expect(args[1], '1');
              final request = args.last as Map<String, dynamic>;
              removals.add(request);
              return {'requestId': request['requestId'], 'photoId': '1'};
            }(),
            'removePhotoBatch' => () {
              expect(args.first, containsPair('stationId', '17'));
              final request = args.last as Map<String, dynamic>;
              groupRemovals.add(request);
              batches.removeWhere((batch) => batch['id'] == 'pending-1');
              return {'requestId': request['requestId'], 'removedCount': 2};
            }(),
            'getBatchPhotoCapture' => () {
              expect(args, ['17', '1']);
              return {
                'collected': true,
                'artist': 'PH-023',
                'cameraMake': 'Canon',
                'cameraModel': 'EOS R6',
                'photographer': '张三',
                'assignmentSource': 'MANUAL',
              };
            }(),
            _ => throw StateError(method),
          };
      await tester.pumpWidget(
        MaterialApp(
          home: inline
              ? Scaffold(
                  body: CustomScrollView(
                    slivers: [
                      UploadTaskList(
                        folder: '',
                        waiting: const {},
                        needingOrder: const [],
                        jobs: const [],
                        onConfirmNext: null,
                        onReview: (_) {},
                        batchTimeline: PhotoBatchTimeline.inline(
                          call: call,
                          scenicName: '测试景区',
                          stationId: '17',
                        ),
                      ),
                    ],
                  ),
                )
              : _printBatchView(
                  scenicName: '测试景区',
                  initialStationId: '17',
                  call: call,
                ),
        ),
      );
      await tester.pumpAndSettle();
      await showTimeline(tester);
      expect(find.text('照片归属'), inline ? findsNothing : findsOneWidget);
      expect(find.text('重新识别'), inline ? findsNWidgets(2) : findsNothing);
      expect(
        find.textContaining('最新批次在前'),
        inline ? findsNothing : findsOneWidget,
      );
      expect(find.text('可接收游客照'), findsNothing);
      if (inline) {
        expect(find.text('照片批次'), findsOneWidget);
        expect(find.text('设置取片批次'), findsNothing);
        expect(find.byTooltip('选择拍摄点'), findsNothing);
        expect(find.textContaining('A17'), findsNothing);
      }
      await tester.tap(find.text('收图时间轴'));
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining('已归集').last);
      await tester.pumpAndSettle();
      expect(find.text('10:01:00'), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.tap(find.textContaining('已归集').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('收图时间轴').last);
      await tester.pumpAndSettle();
      final newer = find.text('10:04:05');
      final older = find.text('10:01:00');
      final gap = find.text('收图间隔 3 分 0 秒');
      expect(find.textContaining(' – '), findsNothing);
      final stamp = find.byTooltip('收图时间 2026-11-22 10:04:05');
      final stampDate = find.descendant(
        of: stamp,
        matching: find.text('2026-11-22'),
      );
      expect(stampDate, findsOneWidget);
      expect(
        tester.getTopLeft(newer).dy,
        lessThan(tester.getTopLeft(find.text('取片卡 123456').first).dy),
      );
      expect(find.text('2026-11-22'), findsAtLeastNWidgets(2));
      for (final size in const [
        Size(1280, 720),
        Size(1440, 900),
        Size(1920, 1080),
        Size(375, 650),
      ]) {
        for (final scale in const [1.0, 1.25, 1.5, 1.75]) {
          if (size.width == 375 && scale > 1) continue;
          await tester.binding.setSurfaceSize(size / scale);
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull, reason: '$size at $scale');
          expect(
            tester.getTopLeft(newer).dx,
            lessThan(tester.getTopLeft(stampDate).dx),
          );
        }
      }
      await tester.binding.setSurfaceSize(const Size(1120, 850));
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      tester.platformDispatcher.textScaleFactorTestValue = 1.6;
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(
        tester.getBottomLeft(stamp).dy,
        lessThan(tester.getTopLeft(find.text('取片卡 123456').first).dy),
      );
      tester.platformDispatcher.clearTextScaleFactorTestValue();
      await tester.pumpAndSettle();
      expect(
        tester.getTopLeft(gap).dy,
        greaterThan(tester.getTopLeft(newer).dy),
      );
      expect(tester.getTopLeft(gap).dy, lessThan(tester.getTopLeft(older).dy));
      expect(
        tester.getCenter(find.text('游客照 10:01:00')).dx,
        lessThan(tester.getCenter(find.text('游客照 10:01:05')).dx),
      );

      expect(find.byKey(const ValueKey('drag-photo-1')), findsOneWidget);
      expect(find.byIcon(Icons.drag_indicator), findsNothing);
      expect(find.byKey(const ValueKey('drag-photo-2')), findsOneWidget);
      expect(find.byKey(const ValueKey('drag-photo-3')), findsOneWidget);
      final interval = find.byKey(const ValueKey('photo-interval-1-3'));
      expect(find.text('00′05″'), findsOneWidget);
      expect(
        tester
            .widget<OutlinedButton>(interval)
            .style!
            .foregroundColor!
            .resolve({}),
        isNot(const Color(0xffbc3067)),
      );
      await tester.tap(interval);
      await tester.pumpAndSettle();
      expect(find.text('按游客分组，填写取片码'), findsOneWidget);
      expect(find.text('合并这两组'), findsOneWidget);
      expect(regrouped, isEmpty);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(regrouped, isEmpty);
      expect(find.text('合并后组'), findsNothing);
      await tester.tap(interval);
      await tester.pumpAndSettle();
      await tester.tap(find.text('保存为待归集'));
      await tester.pumpAndSettle();
      expect(find.text('已有游客权益'), findsOneWidget);
      await tester.tap(find.text('确认纠错'));
      await tester.pumpAndSettle();
      expect(regroupActions.last, 'RESOLVE');
      expect(regrouped.last, hasLength(2));
      await tester.tap(find.textContaining('未归集').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('收图时间轴').last);
      await tester.pumpAndSettle();
      await tester.longPress(interval);
      await tester.pumpAndSettle();
      expect(find.text('切分结果预览'), findsOneWidget);
      await tester.tap(find.text('保存切分'));
      await tester.pumpAndSettle();
      expect(find.text('切分已保存'), findsOneWidget);

      Finder batchTarget(Finder label) => find.ancestor(
        of: label,
        matching: find.byWidgetPredicate((widget) => widget is DragTarget),
      );

      Future<void> dragToBatch(Finder source, Finder batchLabel) async {
        final from = tester.getCenter(source);
        final target = batchTarget(batchLabel);
        final to = Offset(
          tester.getCenter(newer).dx,
          tester.getCenter(target).dy,
        );
        final gesture = await tester.startGesture(
          from,
          kind: PointerDeviceKind.mouse,
        );
        await gesture.moveBy(const Offset(0, -30));
        await tester.pump();
        await gesture.moveTo(to);
        await tester.pump();
        expect(find.text('松开后仅调整分组'), findsOneWidget);
        await gesture.up();
        await tester.pumpAndSettle();
      }

      await dragToBatch(find.byKey(const ValueKey('drag-photo-4')), older);
      expect(find.text('确认移动照片'), findsNothing);
      expect(regrouped.last.last.last['photoId'], '4');
      await tester.tap(find.text('撤销移动'));
      await tester.pumpAndSettle();
      Future<void> moveViaMenu(String id) async {
        await tester.tap(find.byKey(ValueKey('photo-actions-$id')));
        await tester.pumpAndSettle();
        await tester.tap(find.text('移动到其他批次'));
        await tester.pumpAndSettle();
      }

      await moveViaMenu('4');
      expect(find.text('确认移动照片'), findsOneWidget);
      expect(find.text('移动方式'), findsOneWidget);
      final unavailable = find.widgetWithText(RadioListTile<bool>, '归入取片卡');
      expect(tester.widget<RadioListTile<bool>>(unavailable).enabled, isFalse);
      expect(find.text('确认移动'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(moved, isEmpty);

      final sourceBatch = batches.first;
      final sourcePhoto = (sourceBatch['photos'] as List).first as Map;
      final otherCardPhoto = (batches.last['photos'] as List).last as Map;
      otherCardPhoto['assignedCardId'] = '100';
      await moveViaMenu('1');
      expect(find.text('确认移动'), findsOneWidget);
      expect(find.text('移动并归卡'), findsNothing);
      await tester.tap(find.text('归入取片卡 123456'));
      await tester.pump();
      expect(find.text('移动并归卡'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      otherCardPhoto.remove('assignedCardId');

      // A management group can carry the target card's title even when the
      // individual photo has no card.
      sourceBatch['cardTail'] = '123456';
      sourceBatch['targetCardId'] = '99';
      sourcePhoto['assignedCardId'] = '99';
      await moveViaMenu('1');
      final sameCardChoice = find.widgetWithText(
        RadioListTile<bool>,
        '归入取片卡 123456',
      );
      expect(
        tester.widget<RadioListTile<bool>>(sameCardChoice).selected,
        isTrue,
      );
      expect(find.textContaining('这张照片已归入取片卡 123456'), findsOneWidget);
      await tester.tap(find.text('移入目标批次'));
      await tester.pumpAndSettle();
      expect(writes, isEmpty);
      expect(moved.single, {
        'photoId': '1',
        'revision': 0,
        'targetPhotoId': '2',
        'targetRevision': 0,
      });
      sourcePhoto['assignedCardId'] = null;

      await moveViaMenu('1');
      expect(find.text('确认移动照片'), findsOneWidget);
      expect(find.text('仅整理工作台分组'), findsOneWidget);
      expect(find.text('归入取片卡 123456'), findsOneWidget);
      expect(find.text('移动并归卡'), findsOneWidget);
      await tester.tap(find.text('仅整理工作台分组'));
      await tester.pump();
      expect(find.text('确认移动'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(writes, isEmpty);

      sourcePhoto.remove('assignedCardId');
      await moveViaMenu('1');
      await tester.tap(find.text('移动并归卡'));
      await tester.pumpAndSettle();
      expect(writes.single['targetPhotoId'], '2');
      expect(writes.single['targetCardId'], '99');
      sourceBatch.remove('cardTail');
      sourceBatch.remove('targetCardId');
      await moveViaMenu('3');
      await tester.tap(find.text('确认移动'));
      await tester.pumpAndSettle();
      expect(moved, hasLength(2));
      expect(moved.last, {
        'photoId': '3',
        'revision': 0,
        'targetPhotoId': '2',
        'targetRevision': 0,
      });
      expect(find.text('无法确认移动结果'), findsNothing);

      await tester.tap(find.byKey(const ValueKey('photo-actions-1')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('移动到其他批次'));
      await tester.pumpAndSettle();
      if (inline) {
        await tester.binding.setSurfaceSize(const Size(375, 550));
        await tester.pumpAndSettle();
      }
      const targetLabel = '取片卡 123456 · 2026-11-22 10:04:05';
      final targetField = find.widgetWithText(OutlinedButton, targetLabel);
      final moveButton = find.widgetWithText(FilledButton, '移动并归卡');
      final targetBounds = tester.getRect(targetField);
      final moveBounds = tester.getRect(moveButton);
      await tester.tap(targetField);
      await tester.pumpAndSettle();
      expect(tester.getRect(targetField), targetBounds);
      expect(tester.getRect(moveButton), moveBounds);
      await tester.tap(find.widgetWithText(ListTile, targetLabel));
      await tester.pumpAndSettle();
      expect(find.text('确认移动照片'), findsOneWidget);
      if (inline) {
        expect(moveButton.hitTestable(), findsOneWidget);
        expect(tester.takeException(), isNull);
      }
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      if (inline) {
        await tester.binding.setSurfaceSize(const Size(1120, 850));
        await tester.pumpAndSettle();
      }
      expect(writes, hasLength(1));

      await tester.tap(find.text('批量归集'));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '设置取片批次'))
            .onPressed,
        isNull,
      );
      expect(
        tester
            .widget<Checkbox>(find.byKey(const ValueKey('select-photo-2')))
            .onChanged,
        isNull,
      );
      expect(
        tester
            .widget<Checkbox>(find.byKey(const ValueKey('select-photo-3')))
            .onChanged,
        isNull,
      );
      await tester.tap(
        find.descendant(
          of: batchTarget(older),
          matching: find.text('选中本组可处理照片'),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('已选 1 张'), findsOneWidget);
      final assign = find.widgetWithText(FilledButton, '设置取片批次');
      await tester.tap(assign);
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(OutlinedButton, '输入取片码'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ListTile, '选择已有批次'));
      await tester.pumpAndSettle();
      final confirm = find.widgetWithText(FilledButton, '确认归集');
      expect(tester.widget<FilledButton>(confirm).onPressed, isNull);
      await tester.tap(find.widgetWithText(OutlinedButton, '选择目标批次'));
      await tester.pumpAndSettle();
      final targetOption = find.ancestor(
        of: find.textContaining('取片卡 123456 ·'),
        matching: find.byType(ListTile),
      );
      expect(targetOption, findsOneWidget);
      await tester.tap(targetOption);
      await tester.pumpAndSettle();
      expect(tester.widget<FilledButton>(confirm).onPressed, isNotNull);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(writes, hasLength(1));

      await tester.tap(assign);
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).last, '123456');
      await tester.pumpAndSettle();
      final visitor = find.byKey(const ValueKey('assignment-visitor-1'));
      await tester.ensureVisible(visitor);
      await tester.tap(visitor);
      await tester.pumpAndSettle();
      expect(find.text('0 张游客照 · 1 张卡片照'), findsOneWidget);
      await tester.tap(find.text('确认归集'));
      await tester.pumpAndSettle();
      expect(writes.last['cardCode'], '123456');
      expect(writes.last['photos'], [
        {'photoId': '1', 'revision': 0, 'touristPhoto': false},
      ]);
      if (inline) {
        await tester.binding.setSurfaceSize(const Size(375, 650));
        await tester.pumpAndSettle();
        expect(find.text('照片批次'), findsOneWidget);
        expect(find.text('取片卡 123456'), findsOneWidget);
        expect(find.text('批量归集'), findsOneWidget);
        expect(tester.takeException(), isNull);
      }
      await tester.binding.setSurfaceSize(const Size(1120, 850));
      await tester.pumpAndSettle();
      final wholeCode = find.descendant(
        of: batchTarget(older),
        matching: find.widgetWithText(OutlinedButton, '设置取片码'),
      );
      await tester.ensureVisible(wholeCode);
      await tester.tap(wholeCode);
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).last, '654321');
      await tester.pumpAndSettle();
      await tester.tap(find.text('确认归集'));
      await tester.pumpAndSettle();
      expect(writes.last['cardCode'], '654321');
      expect((writes.last['batchScope'] as Map)['members'], hasLength(2));
      expect((writes.last['photos'] as List).single['photoId'], '1');

      Future<void> selectPhotoAction(String id, String action) async {
        await tester.tap(find.byKey(ValueKey('photo-actions-$id')));
        await tester.pumpAndSettle();
        expect(find.text('识别取片码'), findsOneWidget);
        expect(find.text('删除照片'), findsOneWidget);
        expect(find.text('查询拍摄信息'), findsOneWidget);
        expect(find.text('查看图片'), findsOneWidget);
        await tester.tap(find.text(action).hitTestable());
        await tester.pumpAndSettle();
      }

      await selectPhotoAction('1', '查看图片');
      expect(find.text('游客照预览'), findsOneWidget);
      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();
      await selectPhotoAction('1', '查询拍摄信息');
      expect(find.textContaining('Canon EOS R6'), findsNothing);
      expect(find.textContaining('摄影师  张三'), findsOneWidget);
      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();
      await selectPhotoAction('1', '识别取片码');
      expect(find.text('识别取片码'), findsOneWidget);
      expect(find.text('设置取片码').hitTestable(), findsNothing);
      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();
      await selectPhotoAction('1', '设置取片码');
      expect(find.text('设置取片码').hitTestable(), findsOneWidget);
      expect(
        find.byKey(const ValueKey('assignment-visitor-1')),
        findsOneWidget,
      );
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      await selectPhotoAction('2', '识别取片码');
      expect(find.text('当前照片没有可用于识别的大图。'), findsOneWidget);
      await tester.tap(find.text('知道了'));
      await tester.pumpAndSettle();
      await selectPhotoAction('2', '删除照片');
      expect(find.text('删除这张照片？'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      await selectPhotoAction('1', '删除照片');
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(removals, isEmpty);
      await selectPhotoAction('1', '删除照片');
      await tester.tap(find.text('确认删除'));
      await tester.pumpAndSettle();
      expect(removals.single['revision'], 0);
      final deleteGroup = find.widgetWithText(TextButton, '整批删除').last;
      await tester.tap(deleteGroup);
      await tester.pumpAndSettle();
      expect(find.text('整批删除？'), findsOneWidget);
      expect(find.textContaining('共 2 张照片'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(groupRemovals, isEmpty);
      await tester.tap(deleteGroup);
      await tester.pumpAndSettle();
      await tester.tap(find.text('确认删除'));
      await tester.pumpAndSettle();
      expect(groupRemovals.single['photos'], [
        {'photoId': '1', 'revision': 0},
        {'photoId': '3', 'revision': 0},
      ]);
      expect(find.widgetWithText(TextButton, '整批删除'), findsOneWidget);
    });
  }

  testWidgets('弹窗先显示列表缩略图，大图加载成功或失败时状态明确', (tester) async {
    const thumbnailUrl = 'https://example.invalid/batch-thumb.jpg';
    const previewUrl = 'https://example.invalid/batch-preview.jpg';
    const failedPreviewUrl = 'https://example.invalid/batch-preview-failed.jpg';
    final thumbnail = ResizeImage(const NetworkImage(thumbnailUrl), width: 240);
    final thumbnailKey = await thumbnail.obtainKey(ImageConfiguration.empty);
    final ready = Completer<ImageInfo>();
    final failed = Completer<ImageInfo>();
    final cache = PaintingBinding.instance.imageCache;

    ImageInfo pixel(int size) {
      final recorder = PictureRecorder();
      Canvas(recorder).drawColor(const Color(0xff228866), BlendMode.src);
      final picture = recorder.endRecording();
      final image = picture.toImageSync(size, size);
      picture.dispose();
      return ImageInfo(image: image);
    }

    cache.putIfAbsent(
      thumbnailKey,
      () => OneFrameImageStreamCompleter(SynchronousFuture(pixel(1))),
    );
    cache.putIfAbsent(
      const NetworkImage(previewUrl),
      () => OneFrameImageStreamCompleter(ready.future),
    );
    cache.putIfAbsent(
      const NetworkImage(failedPreviewUrl),
      () => OneFrameImageStreamCompleter(failed.future),
    );
    addTearDown(() {
      cache.evict(thumbnailKey);
      cache.evict(const NetworkImage(previewUrl));
      cache.evict(const NetworkImage(failedPreviewUrl));
    });

    await tester.pumpWidget(
      MaterialApp(
        home: _printBatchView(
          scenicName: '测试景区',
          call: (method, args) async => switch (method) {
            'listBatchStations' => [
              {'id': '17', 'code': 'A17', 'name': '测试拍摄点'},
            ],
            'listPhotoBatches' => {
              'batches': [
                {
                  'id': 'pending-1',
                  'receivedAt': '2026-11-22T02:01:00Z',
                  'status': 'MISSING_END',
                  'photos': [
                    for (final (index, url) in [
                      previewUrl,
                      failedPreviewUrl,
                    ].indexed)
                      {
                        'id': '${index + 1}',
                        'ending': false,
                        'receivedAt': '2026-11-22T02:01:00Z',
                        'thumbnailUrl': thumbnailUrl,
                        'previewUrl': url,
                      },
                  ],
                },
              ],
            },
            _ => throw StateError(method),
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    await showTimeline(tester);

    expect(find.byType(Draggable), findsNothing);
    expect(find.byIcon(Icons.lock_outline), findsNothing);
    final photos = find.image(thumbnail);
    expect(photos, findsNWidgets(2));
    final dialog = find.byType(AlertDialog);
    final displayed = find.descendant(
      of: dialog,
      matching: find.byType(RawImage),
    );
    await tester.tap(photos.first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('正在加载大图…'), findsOneWidget);
    expect(tester.widget<RawImage>(displayed).image?.width, 1);

    ready.complete(pixel(2));
    await tester.pumpAndSettle();
    expect(find.text('正在加载大图…'), findsNothing);
    expect(tester.widget<RawImage>(displayed).image?.width, 2);

    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    await tester.tap(photos.last);
    await tester.pump();
    failed.completeError(StateError('预览请求失败'));
    await tester.pumpAndSettle();
    expect(find.text('大图加载失败，请刷新批次后重试'), findsOneWidget);
    expect(tester.widget<RawImage>(displayed).image?.width, 1);
  });

  testWidgets('刷新批次更新拍摄点选项并保留仍可用的选择', (tester) async {
    final queriedStations = <String>[];
    var stationReads = 0;
    var stations = [
      {'id': '1', 'code': 'A01', 'name': '原拍摄点'},
    ];
    await tester.pumpWidget(
      MaterialApp(
        home: _printBatchView(
          scenicName: '测试景区',
          call: (method, args) async {
            if (method == 'listBatchStations') {
              stationReads++;
              return stations;
            }
            expect(method, 'listPhotoBatches');
            queriedStations.add(args.single['stationId'] as String);
            return {'batches': <Map<String, dynamic>>[]};
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    final refresh = find.byTooltip('刷新批次');
    final newer = {'id': '2', 'code': 'A02', 'name': '新拍摄点'};
    stations = [newer, ...stations];
    await tester.tap(refresh);
    await tester.pumpAndSettle();
    expect(queriedStations, ['1', '1']);
    await tester.tap(find.byTooltip('选择拍摄点'));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(ListTile, 'A02 · 新拍摄点'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();

    stations = [newer];
    await tester.tap(refresh);
    await tester.pumpAndSettle();
    expect(queriedStations, ['1', '1', '2']);
    expect(stationReads, 3);
  });

  testWidgets('拍摄点和日期菜单在按钮下方展开，选一天即查询北京时间整日', (tester) async {
    await tester.binding.setSurfaceSize(const Size(820, 600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final queries = <Map<String, dynamic>>[];
    await tester.pumpWidget(
      MaterialApp(
        home: _printBatchView(
          scenicName: '测试景区',
          call: (method, args) async => switch (method) {
            'listBatchStations' => [
              for (var number = 1; number <= 8; number++)
                {'id': '$number', 'code': 'A$number', 'name': '测试拍摄点'},
            ],
            'listPhotoBatches' => () {
              queries.add(args.single as Map<String, dynamic>);
              return {'batches': <Map<String, dynamic>>[]};
            }(),
            _ => throw StateError(method),
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    final defaultFrom = queries.single['from'] as String;
    final defaultDay = DateTime.parse(
      '${defaultFrom.substring(0, 10)}T00:00:00Z',
    );
    expect(defaultFrom, endsWith('T00:00:00+08:00'));
    expect(
      DateTime.parse(queries.single['to'] as String)
          .difference(DateTime.parse(defaultFrom)),
      const Duration(days: 1),
    );

    final stationButton = find.byTooltip('选择拍摄点');
    final dayButton = find.byTooltip('选择收图日期');
    final stationBounds = tester.getRect(stationButton);
    final dayBounds = tester.getRect(dayButton);
    await tester.tap(stationButton);
    await tester.pumpAndSettle();
    final lastStation = find.widgetWithText(ListTile, 'A8 · 测试拍摄点');
    await tester.scrollUntilVisible(
      lastStation,
      60,
      scrollable: find
          .descendant(
            of: find.byType(ListView),
            matching: find.byType(Scrollable),
          )
          .last,
    );
    await tester.pumpAndSettle();
    await tester.tap(lastStation);
    await tester.pumpAndSettle();
    expect(queries.last['stationId'], '8');
    expect(queries.last['from'], defaultFrom);

    await tester.tap(stationButton);
    await tester.pumpAndSettle();
    final stationOption = find.widgetWithText(ListTile, 'A1 · 测试拍摄点');
    final stationOptionBounds = tester.getRect(stationOption);
    expect(stationOptionBounds.top, greaterThanOrEqualTo(stationBounds.bottom));
    expect(stationOptionBounds.right, lessThan(dayBounds.left));

    await tester.tap(dayButton);
    await tester.pumpAndSettle();
    expect(stationOption, findsNothing);
    expect(
      tester.getTopLeft(find.byTooltip('上个月')).dy,
      greaterThanOrEqualTo(dayBounds.bottom),
    );
    expect(find.textContaining(' · 今天'), findsOneWidget);
    await tester.tap(find.byTooltip('上个月'));
    await tester.pumpAndSettle();
    expect(queries, hasLength(2));
    final previousMonthLastDay = DateTime.utc(
      defaultDay.year,
      defaultDay.month,
      0,
    );
    await tester.tap(find.byKey(ValueKey(previousMonthLastDay)));
    await tester.pumpAndSettle();
    expect(queries, hasLength(3));
    expect(queries.last, {
      'stationId': '8',
      'from':
          '${previousMonthLastDay.toIso8601String().substring(0, 10)}T00:00:00+08:00',
      'to': '${defaultDay.toIso8601String().substring(0, 7)}-01T00:00:00+08:00',
    });
  });
}
