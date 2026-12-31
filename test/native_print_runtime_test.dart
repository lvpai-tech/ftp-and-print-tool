import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lvpai_ftp_client/auto_upload/cos_upload.dart';
import 'package:lvpai_ftp_client/diagnostics/print_trace.dart';
import 'package:lvpai_ftp_client/printing/native/print_api.dart';
import 'package:lvpai_ftp_client/printing/native/print_devices.dart';
import 'package:lvpai_ftp_client/printing/native/print_runtime.dart';
import 'package:lvpai_ftp_client/printing/native/print_store.dart';
import 'package:lvpai_ftp_client/printing/native/simulated_printers.dart';
import 'package:lvpai_ftp_client/printing/native/windows_spooler.dart';
import 'package:lvpai_ftp_client/printing/pickup_cards/layout.dart';
import 'package:lvpai_ftp_client/printing/print_bridge.dart' show PrintBridge;
import 'package:lvpai_ftp_client/workstation_account.dart';
import 'package:lvpai_ftp_client/workstation_channel.dart';
import 'package:path/path.dart' as p;

const profile = '00000000-0000-4000-8000-000000000001';
final token = 'a' * 64;

class _SystemHttpClient extends HttpOverrides {}

class _CosTestClient implements HttpClient {
  _CosTestClient(this.client, this.gateway);
  final HttpClient client;
  final Uri gateway;

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) {
    if (url.host == 'test-print-cos.example') {
      expect(url.scheme, 'https');
      return client.openUrl(
        method,
        gateway.replace(path: url.path, query: url.query),
      );
    }
    return client.openUrl(method, url);
  }

  @override
  void close({bool force = false}) => client.close(force: force);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _RuntimeBridge extends PrintBridge {
  _RuntimeBridge(this.runtime);
  final NativePrintRuntime runtime;

  @override
  Future<dynamic> call(String method, [List<dynamic> args = const []]) =>
      runtime.call(method, args);
}

class TestPrinter extends NativePrintDevices {
  final cards = <String>[];

  @override
  Future<PrintJson> pickup(String printer, String file, PickupPaper paper) async {
    if (file == 'bad.pdf') throw StateError('送打失败');
    cards.add(printer);
    await blocking[printer]?.future;
    return {'submitted': true};
  }

  @override
  Future<String> registerPickupCardPaper(String printer, PickupPaper paper) async =>
      'listed';

  final submitted = <String>[];
  final cancelled = <(String, String, int?)>[];
  final submittedKinds = <String>[];
  final submittedMacOptions = <Object?>[];
  final submittedWindowsOptions = <Object?>[];
  final submittedLegacyHigh = <bool>[];
  final jobs = <String, PrintJson>{};
  final blocking = <String, Completer<void>>{};
  final states = <String, String>{};
  final windows = <String, PrintJson>{};
  String? epsonStatus;
  final epsonReadings = <String>[];

  @override
  Future<String> epsonResumeStatus(String printer,
      {void Function(String)? diagnostic}) async {
    expect(printer, 'A');
    if (epsonReadings.isNotEmpty) {
      final value = epsonReadings.removeAt(0);
      if (value == 'NOT_READY') diagnostic?.call('no_reply');
      return value;
    }
    return epsonStatus!;
  }
  Object? probeError;
  final queues = ['A', 'B'];
  bool clearOnCancel = false;
  Object? cancelError;
  bool failFirstProbeAfterCancel = false;
  Future<void> Function()? firstObservation;
  int? stopAtSubmission;

  @override
  Future<List<dynamic>> list(bool drivers, {bool pickupUsb = false}) async => drivers
      ? [
          for (final queue in queues) {'Name': queue, 'DriverName': '测试驱动'},
        ]
      : queues;

  @override
  Future<bool> photoQueueReady(PrintJson config, String printer) async =>
      NativePrintDevices.describe(await probe(config, printer))['status'] ==
      'ready';

  @override
  Future<PrintJson> windowsPhotoSettings(
    String printer,
    bool legacyHigh,
    Map<String, String>? options, {
    bool validateOnly = false,
  }) async {
    if (options?['media'] == 'invalid') {
      throw StateError('驱动拒绝相纸');
    }
    return {'dpiX': 720, 'dpiY': 720};
  }

  @override
  Future<PrintJson> probe(
    PrintJson config,
    String printer, {
    int? id,
    bool capabilities = false,
  }) async {
    if (probeError case final error?) throw error;
    if (failFirstProbeAfterCancel && cancelled.isNotEmpty) {
      failFirstProbeAfterCancel = false;
      throw StateError('暂时无法读取系统队列');
    }
    if (submitted.length == 1) {
      final observe = firstObservation;
      firstObservation = null;
      await observe?.call();
    }
    return {
      'printer': printer,
      'printerStatus': states[printer] ?? 'Normal',
      ...?windows[printer],
      'jobs': [
        // Get-Jobs excludes terminal history, Get-Job-Attributes retains it.
        if (id != null ||
            !const {'Unconfirmed', 'Aborted, Error'}.contains(jobs[printer]?['status']))
          ?jobs[printer],
      ],
    };
  }

  @override
  Future<int?> submit(
    PrintJson config,
    PrintJson sheet,
    File file,
    String printer,
    String name,
  ) async {
    expect(await file.exists(), isTrue);
    submitted.add(printer);
    submittedKinds.add(sheet['kind'] as String);
    submittedMacOptions.add(config['macPhotoOptions']);
    submittedWindowsOptions.add(config['windowsPhotoOptions']);
    submittedLegacyHigh.add(config['highPrintQuality'] == true);
    final id = submitted.length;
    final interrupted = id == stopAtSubmission;
    jobs[printer] = {
      'id': id,
      'documentName': name,
      'status': interrupted ? 'Printing' : 'Complete',
    };
    await blocking[printer]?.future;
    if (interrupted) throw StateError('中断发生在设备已受理后');
    return id;
  }

  @override
  Future<void> cancel(String printer, String document, int? id) async {
    cancelled.add((printer, document, id));
    if (cancelError case final error?) throw error;
    if (clearOnCancel) jobs.remove(printer);
  }
}

class _ProgressAccount extends WorkstationAccount {
  _ProgressAccount(super.origin);
  @override
  String get token => 'staff-token';
  @override
  Future<String?> readPrintReceipt(String scope) async => null;
}

class TestPrintServer {
  TestPrintServer(this.server) {
    server.listen(handle);
  }
  final HttpServer server;
  void Function(WebSocket)? onSocket;
  final attempts = <String, int>{'1': 1, '2': 1, '3': 1};
  final status = <String, String>{'1': 'QUEUED', '2': 'QUEUED', '3': 'QUEUED'};
  final completed = <String, int>{};
  final calls = <String>[];
  String? secondToken;
  final reported = <PrintJson>[];
  final progressCounts = <int>[];
  bool rejectProgress = false;
  final selections = <PrintJson>[];
  final previewQueries = <Map<String, String>>[];
  Object? confirmedCounts;
  bool distinctPhotos = false;
  bool includeCover = false;
  String? pauseJob;
  final extraSingles = <String>{};
  bool isSingle(String id) => pauseJob == id || extraSingles.contains(id);
  int photoCount = 2;
  bool useCosDownloads = false;
  int cosStatus = HttpStatus.ok;
  void Function()? onSecondDownload;
  List<int> zipPhotoIds = [];
  Future<void> Function(int)? beforeZipPhoto;
  int? rejectFirstZipPhoto;
  bool rejectResult = false;
  PrintJson? resultOverride;
  Future<void> Function()? beforePrintLink;
  void Function()? onClaim;
  Future<void> Function()? beforeClaimResponse;
  String get base => 'http://127.0.0.1:${server.port}/api/operation';

  PrintJson job(String id, {bool preview = false}) => {
    'id': id,
    'attempt': attempts[id],
    if (isSingle(id)) 'pauseAfterPrint': true,
    'status': status[id],
    'completedSheets': completed[id] ?? 0,
    'totalSheets': id == '1' ? photoCount + (includeCover ? 1 : 0) : 1,
    'createdAt': '2026-11-27T02:00:00Z',
    'cardTail': 'ABC001',
    'items': [
      if (id == '1' && includeCover)
        {
          'kind': 'COVER',
          'fileUrl':
              '/print-agents/jobs/$id/${preview ? 'preview-files' : 'files'}/COVER/1',
        },
      {
        'kind': 'ORIGINAL',
        'copies': id == '1' && !distinctPhotos ? photoCount : 1,
        'fileUrl':
            '/print-agents/jobs/$id/${preview ? 'preview-files' : 'files'}/PHOTO/$id',
      },
      if (id == '1' && distinctPhotos)
        {
          'kind': 'CREATIVE',
          'fileUrl':
              '/print-agents/jobs/$id/${preview ? 'preview-files' : 'files'}/PHOTO/4',
        },
    ],
  };

  Future<void> handle(HttpRequest request) async {
    if (WebSocketTransformer.isUpgradeRequest(request)) {
      onSocket!(await WebSocketTransformer.upgrade(
        request,
        protocolSelector: (protocols) => protocols.single,
      ));
      return;
    }
    final response = request.response;
    if (request.uri.path.startsWith('/cos-original/')) {
      calls.add(request.uri.path);
      expect(request.method, 'GET');
      expect(request.uri.queryParameters, {'sign': 'fixture'});
      expect(request.headers.value('X-Print-Agent-Token'), isNull);
      expect(request.headers.value('Authorization'), isNull);
      response.statusCode = cosStatus;
      response.headers.contentType = ContentType('image', 'jpeg');
      response.add([255, 216, 255, 0, 255, 217]);
      await response.close();
      return;
    }
    final path = request.uri.path.replaceFirst(
      '/api/operation/print-agents',
      '',
    );
    calls.add(path);
    final agentToken = request.headers.value('X-Print-Agent-Token');
    if (agentToken == null || (agentToken != token && agentToken != secondToken)) {
      response.statusCode = 401;
      await response.close();
      return;
    }
    if (path.endsWith('/url') &&
        (path.contains('/files/') || path.contains('/preview-files/'))) {
      final route = path.substring(0, path.length - '/url'.length);
      final trial = route.contains('/preview-files/');
      if (!trial) await beforePrintLink?.call();
      expect(
        request.headers.value('Authorization'),
        trial ? 'Bearer staff-token' : isNull,
      );
      response.headers.contentType = ContentType.json;
      response.write(
        jsonEncode({
          'code': 200,
          'data': useCosDownloads
              ? {
                  'source': 'COS',
                  'url':
                      'https://test-print-cos.example/cos-original$route?sign=fixture',
                  'expiresAt': DateTime.now()
                      .add(const Duration(minutes: 5))
                      .toIso8601String(),
                }
              : {'source': 'GATEWAY', 'url': '/print-agents$route'},
        }),
      );
      await response.close();
      return;
    }
    if (path.contains('/files/') || path.contains('/preview-files/')) {
      final photoId = int.parse(path.split('/').last);
      if (path.contains('/preview-files/') && zipPhotoIds.contains(photoId)) {
        await beforeZipPhoto?.call(photoId);
        if (rejectFirstZipPhoto == photoId) {
          rejectFirstZipPhoto = null;
          response.statusCode = 503;
          await response.close();
          return;
        }
        response.headers.contentType = ContentType('image', 'jpeg');
        response.add([255, 216, 255, photoId, 255, 217]);
        await response.close();
        return;
      }
      if (path.endsWith('/PHOTO/4')) {
        onSecondDownload?.call();
        response.statusCode = 503;
        await response.close();
        return;
      }
      response.headers.contentType = ContentType('image', 'jpeg');
      response.add([255, 216, 255, 0, 255, 217]);
      await response.close();
      return;
    }
    Object? data;
    if (path == '/me') {
      expect(request.headers.value('Authorization'), 'Bearer staff-token');
      data = {'scenicId': '1', 'scenicName': '测试景区', 'scenicCode': 'test'};
    } else if (path == '/binding') {
      expect(request.headers.value('Authorization'), 'Bearer staff-token');
      data = {
        'id': agentToken == token ? '1' : '2',
        'location': agentToken == token ? '东厅' : '西厅',
        'stations': [],
      };
    } else if (path == '/jobs') {
      final filter = request.uri.queryParameters['printStatus'];
      final list = [
        for (final id in status.keys)
          if (filter == 'ALL' ||
              filter == 'UNPRINTED' && status[id] == 'QUEUED' ||
              filter == 'PRINTED' && status[id] == 'PRINTED')
            job(id),
      ];
      data = {'list': list, 'pageNum': 1, 'pageSize': 20, 'total': list.length};
    } else if (path == '/jobs/requeue') {
      final body =
          jsonDecode(await utf8.decoder.bind(request).join()) as PrintJson;
      expect(body['ids'], [1]);
      expect(body['attempts'], {'1': attempts['1']});
      expect(body['statuses'], {'1': status['1']});
      status['1'] = 'QUEUED';
      data = [job('1')];
    } else if (path == '/jobs/confirm-printed') {
      final body =
          jsonDecode(await utf8.decoder.bind(request).join()) as PrintJson;
      expect(body['ids'], [1]);
      if (status['1'] == 'QUEUED') {
        expect(body['attempts'], {'1': 0});
        expect(body['queuedCounts'], {'1': 2});
      } else {
        expect(body['attempts'], {'1': 2});
      }
      confirmedCounts = body['paperCounts'];
      status['1'] = 'PRINTED';
      data = [job('1')];
    } else if (path == '/jobs/claim' || path == '/jobs/claim-priority') {
      onClaim?.call();
      final options = jsonDecode(await utf8.decoder.bind(request).join());
      final queued = status.keys.where((id) => status[id] == 'QUEUED');
      final single = options['supportsPauseAfterPrint'] == true
          ? queued.where(isSingle).firstOrNull
          : null;
      final id = single ?? (path == '/jobs/claim-priority'
          ? null
          : queued.where((id) => !isSingle(id)).firstOrNull);
      if (id != null) {
        status[id] = 'CLAIMED';
        data = job(id);
      }
      await beforeClaimResponse?.call();
    } else if (RegExp(r'^/jobs/\d+/begin$').hasMatch(path)) {
      final id = path.split('/')[2];
      expect(status[id], 'QUEUED');
      status[id] = 'CLAIMED';
      data = job(id);
    } else if (path == '/jobs/1/continue') {
      final body =
          jsonDecode(await utf8.decoder.bind(request).join()) as PrintJson;
      expect(body, {
        'attempt': attempts['1'],
        'completedSheets': completed['1'],
      });
      expect(status['1'], 'FAILED');
      status['1'] = 'CLAIMED';
      attempts['1'] = attempts['1']! + 1;
      data = job('1');
    } else if (path == '/jobs/1/begin-selection') {
      final selection =
          jsonDecode(await utf8.decoder.bind(request).join()) as PrintJson;
      selections.add(selection);
      final reprint = selection.containsKey('reprintRequestId');
      expect(status['1'], reprint ? 'PRINTED' : 'QUEUED');
      final id = reprint ? '9' : '1';
      status[id] = 'CLAIMED';
      attempts[id] = 2;
      final indexes = selection['indexes'] as List;
      data = {
        ...job(id),
        'totalSheets': indexes.length,
        'items': [
          {
            'kind': 'ORIGINAL',
            'copies': indexes.length,
            'fileUrl': '/print-agents/jobs/$id/files/PHOTO/5',
          },
        ],
      };
    } else if (path.endsWith('/zip-manifest')) {
      final id = path.split('/')[2];
      data = {
        'id': id,
        'items': [
          for (final photoId in zipPhotoIds.isEmpty ? [1] : zipPhotoIds)
            {
              'kind': 'ORIGINAL',
              'source': 'GATEWAY',
              'url': '/print-agents/jobs/$id/preview-files/PHOTO/$photoId',
            },
        ],
      };
    } else if (path.contains('/preview-thumbnails/')) {
      previewQueries.add(request.uri.queryParameters);
      data = {
        'status': 'READY',
        'url': 'https://example.invalid/preview.jpg',
        'expiresAt': DateTime.now()
            .add(const Duration(minutes: 2))
            .toIso8601String(),
      };
    } else if (path.endsWith('/preview')) {
      if (request.uri.queryParameters['reprint'] == 'true') {
        expect(request.uri.queryParameters['versioned'], 'true');
      }
      final id = path.split('/')[2];
      data = {...job(id, preview: true), 'selectionRevision': 'a' * 64};
    } else if (path.endsWith('/recover')) {
      final id = path.split('/')[2];
      final body =
          jsonDecode(await utf8.decoder.bind(request).join()) as PrintJson;
      expect(body['attempt'], attempts[id]);
      status[id] = 'CLAIMED';
      data = job(id);
    } else if (path.endsWith('/progress')) {
      final id = path.split('/')[2];
      final body =
          jsonDecode(await utf8.decoder.bind(request).join()) as PrintJson;
      expect(body['attempt'], attempts[id]);
      final count = body['completedSheets'] as int;
      progressCounts.add(count);
      if (rejectProgress) {
        response.statusCode = 503;
        await response.close();
        return;
      }
      completed[id] = count;
      data = count;
    } else if (path.endsWith('/result')) {
      final id = path.split('/')[2];
      final body =
          jsonDecode(await utf8.decoder.bind(request).join()) as PrintJson;
      expect(body['attempt'], attempts[id]);
      if (rejectResult) {
        response.statusCode = 503;
        response.write(
          jsonEncode({'code': 503, 'message': 'retry', 'data': null}),
        );
        await response.close();
        return;
      }
      reported.add({'id': id, ...body});
      status[id] = body['status'] as String;
      completed[id] = body['completedSheets'] as int;
      data = {'id': id, ...body, ...?resultOverride};
    } else {
      response.statusCode = 404;
    }
    response.headers.contentType = ContentType.json;
    response.write(jsonEncode({'code': response.statusCode, 'data': data}));
    await response.close();
  }
}

void main() {
  test('模拟打印仅为本机调试网关开放 HTTP', () {
    if (simulatePrinters) {
      expect(workstationUploadApiBase, localPrintGateway);
    }
    expect(CosUploadProfile.tryParseApiBase(localPrintGateway)?.origin,
        simulatePrinters ? localPrintGateway : null);
    expect(CosUploadProfile.tryParseApiBase('http://192.168.1.1:30400'), isNull);
    expect(CosUploadProfile.tryParseApiBase('http://127.0.0.1:30401'), isNull);
  });

  late Directory directory;
  late File config;
  late TestPrintServer backend;
  late TestPrinter device;
  late NativePrintRuntime runtime;
  late PrintJson snapshot;
  NativePrintRuntime create([NativePrintDevices? printers]) => NativePrintRuntime(
    trace: PrintTrace(directory),
    configFile: config,
    base: backend.base,
    devices: printers ?? device,
    onSnapshot: (value) => snapshot = value,
    onZipProgress: (_, _, _) {},
  );
  Future<void> start() => runtime.start(
    {profile: token},
    {'token': 'staff-token', 'scenicId': '1'},
  );
  PrintJson state() => snapshot['state'] as PrintJson;
  Future<void> waitFor(bool Function() condition) async {
    final deadline = Stopwatch()..start();
    while (!condition()) {
      if (deadline.elapsed > const Duration(seconds: 8)) {
        final current = state();
        fail(
          '打印运行状态未在时限内更新，工单 ${backend.status}，'
          '占用 ${current['occupiedPrinters']}，自动打印 ${current['autoPrinters']}，'
          '单张 ${current['singleOnlyPrinter']}，异常 ${current['printerErrors']}',
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  Future<void> clearRuntime() async {
    for (final blocker in device.blocking.values.where(
      (blocker) => !blocker.isCompleted,
    )) {
      blocker.complete();
    }
    await runtime.call('lockPersonnel', []);
    await waitFor(() => state()['printBusy'] != true);
    await runtime.close();
  }

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('lvpai-dart-print-test-');
    backend = TestPrintServer(
      await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
    );
    config = File(p.join(directory.path, 'config.json'));
    device = TestPrinter();
    snapshot = {'state': <String, dynamic>{}};
    await savePrintJson(config, {
      'printer': 'A',
      'scenicProfiles': [
        {
          'id': profile,
          'scenicIds': ['1'],
          'scenicName': '景区',
        },
      ],
      'activeScenicProfileId': profile,
      'resultRetries': 1,
      'listRefreshMs': 100,
      'printerPollMs': 1,
      'printerSheetSettleMs': 1,
      'printerWatchMaxMs': 90,
      'printerSettleMs': 1,
      'photoPrinters': [
        for (final name in ['A', 'B'])
          {
            'printer': name,
            'location': '$name 取片',
            'printDpi': 300,
            'highPrintQuality': false,
            'autoPrint': true,
          },
      ],
    });
    runtime = create();
  });

  tearDown(() async {
    try {
      await clearRuntime();
    } finally {
      await backend.server.close(force: true);
      await directory.delete(recursive: true);
    }
  });

  for (final entry in const <int?, int>{
    null: 5000,
    300000: 5000,
    12000: 12000,
  }.entries) {
    test('自动领单间隔 ${entry.key} 加载为 ${entry.value} 毫秒', () async {
      final raw = jsonDecode(await config.readAsString()) as PrintJson;
      if (entry.key != null) raw['autoPrintMs'] = entry.key;
      await savePrintJson(config, raw);
      await start();
      expect(snapshot['config']['autoPrintMs'], entry.value);
      expect(snapshot['config']['listRefreshMs'], 100);
    });
  }

  test('空领单保留互斥且不额外查询列表', () async {
    final raw = jsonDecode(await config.readAsString()) as PrintJson;
    await savePrintJson(config, {...raw, 'listRefreshMs': 30000});
    backend.status.updateAll((_, _) => 'PRINTED');
    await start();
    await waitFor(() => state()['listBusy'] == false);
    backend.calls.clear();
    backend.onClaim = () {
      expect(state()['pollingForJobs'], isTrue);
      expect(state()['printBusy'], isTrue);
    };
    await runtime.call('autoPrint', [true]);
    await waitFor(() => backend.calls.contains('/jobs/claim'));
    await waitFor(() => state()['printBusy'] == false);
    expect(state()['pollingForJobs'], isFalse);
    expect(state()['listBusy'], isFalse);
    expect(backend.calls, contains('/jobs/claim'));
    expect(backend.calls, isNot(contains('/jobs')));
  });

  test('推送期间降低空查频率，重复通知只打印一次，断线自动恢复补查', () async {
    final raw = jsonDecode(await config.readAsString()) as PrintJson;
    await savePrintJson(config, {...raw, 'autoPrintMs': 100});
    backend.status.updateAll((_, _) => 'PRINTED');
    await start();
    runtime.setJobPush(true);
    runtime.jobsChanged();
    expect(backend.calls, isNot(contains('/jobs/claim')));
    await runtime.call('autoPrint', [true]);
    await waitFor(() => backend.calls.contains('/jobs/claim') && state()['printBusy'] == false);
    await Future<void>.delayed(const Duration(milliseconds: 450));
    // A、B 各空查一次，随后等待推送。
    expect(backend.calls.where((path) => path == '/jobs/claim'), hasLength(2));
    backend.status['1'] = 'QUEUED';
    runtime.jobsChanged();
    runtime.jobsChanged();
    await waitFor(() => backend.reported.isNotEmpty && state()['printBusy'] == false);
    expect(backend.reported.single['id'], '1');
    runtime.setJobPush(false);
    backend.status['2'] = 'QUEUED';
    await waitFor(() => backend.reported.length >= 2);
    await runtime.call('autoPrint', [false]);
    expect(backend.reported.map((row) => row['id']), ['1','2']);
  });

  test('两台自动打印期间可在第三台登记纸型和送打取片卡，失败后释放占用', () async {
    device.blocking['A'] = Completer<void>();
    device.blocking['B'] = Completer<void>();
    await start();
    await runtime.call('autoPrint', [true]);
    await waitFor(() => device.submitted.toSet().length == 2);
    final bridge = _RuntimeBridge(runtime)..snapshot = snapshot;
    expect(bridge.printing, isTrue);
    Future<dynamic> card(String name, [String file = 'card.pdf']) =>
        bridge.run('printPickupCardPdf', [name, file]);
    await expectLater(card('A'), throwsStateError);
    expect(await bridge.run('registerPickupCardPaper', ['C', 63.5, 90]), 'listed');
    await expectLater(card('C', 'bad.pdf'), throwsStateError);
    final release = device.blocking['C'] = Completer<void>();
    final pending = card('C');
    await waitFor(() => device.cards.isNotEmpty);
    device.blocking['A']!.complete();
    await waitFor(() => device.submitted.length == 3);
    expect(device.submitted.last, 'A');
    release.complete();
    expect((await pending)['submitted'], isTrue);
    expect(state()['occupiedPrinters'], isNot(contains('C')));
    expect(device.cards, ['C']);
    expect(state()['autoPrinters'], unorderedEquals(['A', 'B']));
    expect(device.submitted, unorderedEquals(['A', 'B', 'A']));
    await runtime.call('autoPrint', [false]);
    bridge.dispose();
  });

  test('独立调度：A 空查后收到新单，B 未结束也立即派给 A', () async {
    final raw = jsonDecode(await config.readAsString()) as PrintJson;
    await savePrintJson(config, {...raw, 'autoPrintMs': 60000});
    backend.status['3'] = 'PRINTED';
    final a = device.blocking['A'] = Completer<void>();
    final b = device.blocking['B'] = Completer<void>();
    await start();
    runtime.setJobPush(true);
    await runtime.call('autoPrint', [true]);
    await waitFor(() => device.submitted.toSet().length == 2);
    a.complete();
    await waitFor(
      () => backend.calls.where((p) => p == '/jobs/claim').length == 3 &&
          !(state()['occupiedPrinters'] as List).contains('A'),
    );
    final sent = device.submitted.length;
    backend.status['3'] = 'QUEUED';
    runtime.jobsChanged();
    runtime.jobsChanged();
    await waitFor(() => backend.reported.length == 2);
    expect(device.submitted.skip(sent), ['A']);
    expect(backend.reported.last['id'], '3');
    expect(state()['occupiedPrinters'], contains('B'));
    await runtime.call('autoPrint', [false]);
    b.complete();
  });

  test('独立调度：在途空响应不吞通知，同时唤醒仍串行领取且不重复送印', () async {
    final raw = jsonDecode(await config.readAsString()) as PrintJson;
    await savePrintJson(config, {...raw, 'autoPrintMs': 60000});
    backend.status.updateAll((_, _) => 'PRINTED');
    await start();
    runtime.setJobPush(true);
    final release = Completer<void>();
    var inFlight = 0;
    var peak = 0;
    backend.beforeClaimResponse = () async {
      inFlight++;
      if (inFlight > peak) peak = inFlight;
      await release.future;
      inFlight--;
    };
    await runtime.call('autoPrint', [true, 'A']);
    try {
      await waitFor(() => inFlight == 1);
      await runtime.call('autoPrint', [true, 'B']);
      backend.status['2'] = 'QUEUED';
      backend.status['3'] = 'QUEUED';
      for (var i = 0; i < 10; i++) {
        runtime.jobsChanged();
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(peak, 1);
    } finally {
      release.complete();
    }
    await waitFor(() => backend.reported.length == 2 && state()['printBusy'] == false);
    expect(peak, 1);
    expect(device.submitted, unorderedEquals(['A', 'B']));
    expect(backend.reported.map((r) => r['id']), unorderedEquals(['2', '3']));
    // 一次在途空查、两次成功、两台打完各空查一次。
    expect(backend.calls.where((p) => p == '/jobs/claim'), hasLength(5));
  });

  test('独立调度：排队等领单时暂停，前一请求放行后不再发出请求', () async {
    backend.status.updateAll((_, _) => 'PRINTED');
    await start();
    final release = Completer<void>();
    backend.beforeClaimResponse = () => release.future;
    await runtime.call('autoPrint', [true, 'A']);
    try {
      await waitFor(() => backend.calls.contains('/jobs/claim'));
      await runtime.call('autoPrint', [true, 'B']);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await runtime.call('autoPrint', [false, 'B']);
    } finally {
      release.complete();
    }
    await waitFor(() => state()['printBusy'] == false);
    expect(backend.calls.where((p) => p == '/jobs/claim'), hasLength(1));
    expect(state()['autoPrinters'], ['A']);
  });

  test('独立调度：推送遗漏时空闲设备自行补查，暂停后不再领取', () async {
    backend.status.updateAll((_, _) => 'PRINTED');
    backend.status['2'] = 'QUEUED';
    final b = device.blocking['B'] = Completer<void>();
    await start();
    runtime.setJobPush(true);
    await runtime.call('autoPrint', [true, 'B']);
    await waitFor(() => device.submitted.isNotEmpty);
    await runtime.call('autoPrint', [true, 'A']);
    await waitFor(() => backend.calls.where((p) => p == '/jobs/claim').length == 2);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    backend.status['3'] = 'QUEUED';
    await waitFor(() => backend.reported.isNotEmpty);
    expect(backend.reported.single['id'], '3');
    expect(device.submitted, ['B', 'A']);
    await runtime.call('autoPrint', [false, 'A']);
    await waitFor(() => !(state()['occupiedPrinters'] as List).contains('A'));
    backend.status['1'] = 'QUEUED';
    runtime.jobsChanged();
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(backend.status['1'], 'QUEUED');
    expect(device.submitted, ['B', 'A']);
    await runtime.call('autoPrint', [false]);
    b.complete();
  });

  test('独立调度：设置中取消参与后，旧的计时器和通知均不能再唤醒', () async {
    final raw = jsonDecode(await config.readAsString()) as PrintJson;
    await savePrintJson(config, {...raw, 'autoPrintMs': 300});
    backend.status.updateAll((_, _) => 'PRINTED');
    await start();
    await runtime.call('autoPrint', [true, 'A']);
    await waitFor(() => backend.calls.contains('/jobs/claim') && state()['printBusy'] == false);
    final devices = (raw['photoPrinters'] as List).cast<PrintJson>();
    devices.first['autoPrint'] = false;
    await runtime.call('saveConfig', [
      {'photoPrinters': devices},
    ]);
    backend.status['2'] = 'QUEUED';
    runtime.jobsChanged();
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(state()['autoPrinters'], isEmpty);
    expect(device.submitted, isEmpty);
    expect(backend.calls.where((p) => p == '/jobs/claim'), hasLength(1));
  });

  test('自动领单空闲后下一轮能领取新任务', () async {
    backend.status.updateAll((_, _) => 'PRINTED');
    await start();
    await runtime.call('autoPrint', [true]);
    await waitFor(
      () => backend.calls.where((path) => path == '/jobs/claim').length >= 2,
    );
    backend.status['1'] = 'QUEUED';
    await waitFor(() => backend.reported.isNotEmpty);
    await runtime.call('autoPrint', [false]);
    expect(backend.reported.single['id'], '1');
    final file = PrintTrace(directory).file;
    await waitFor(() => file.readAsStringSync().contains(' reported '));
    final lines = file.readAsLinesSync();
    expect(lines.map((line) => line.split(' ')[2]), containsAllInOrder([
      'auto_on', 'claimed', 'loading', 'checking_queue', 'submitting',
      'submitted', 'watching', 'verified', 'reporting_success', 'reported',
    ]));
    expect(lines.join(), contains('submitting run=1 sheet=1'));
    for (final secret in [token, 'staff-token', directory.path, 'fileUrl', '取片']) {
      expect(lines.join(), isNot(contains(secret)));
    }
  });

  test('标记未打印必须提交原状态和打印次数', () async {
    await start();
    backend.status['1'] = 'PRINTED';
    backend.attempts['1'] = 2;
    await runtime.call('refreshJobs', []);
    await expectLater(
      runtime.call('markUnprinted', [
        ['1'],
        {'1': 2},
      ]),
      throwsA(isA<StateError>()),
    );
    expect(backend.calls, isNot(contains('/jobs/requeue')));
    await runtime.call('markUnprinted', [
      ['1'],
      {'1': 2},
      {'1': 'PRINTED'},
    ]);
    expect(backend.status['1'], 'QUEUED');
    expect(device.submitted, isEmpty);
  });

  test('重打缩略图和详情带上同一清单版本，普通回看保持原路径', () async {
    await start();
    final revision = 'a' * 64;
    const url = '/print-agents/jobs/1/preview-files/WORK/71';
    await runtime.call('previewJobImage', [
      '$url?reprintRevision=$revision&thumbnail=true',
    ]);
    await runtime.call('previewJobImage', [
      '$url?reprintRevision=$revision&preview=true',
    ]);
    await runtime.call('previewJobImage', ['$url?thumbnail=true']);
    expect(backend.previewQueries, [
      {'width': '160', 'reprintRevision': revision},
      {'width': '1200', 'reprintRevision': revision},
      {'width': '160'},
    ]);
    await expectLater(
      runtime.call('previewJobImage', ['$url?reprintRevision=bad']),
      throwsStateError,
    );
  });

  test('待打印整单确认允许首次登记且不送纸', () async {
    await start();
    backend.attempts['1'] = 0;
    await runtime.call('refreshJobs', []);
    await runtime.call('confirmPrinted', [
      ['1'],
      {'1': 0},
      null,
      {'1': 2},
    ]);
    expect(backend.status['1'], 'PRINTED');
    expect(device.submitted, isEmpty);
  });

  test('人工确认只传本批旧工单的实际张数', () async {
    await start();
    backend.status['1'] = 'FAILED';
    backend.attempts['1'] = 2;
    await runtime.call('refreshJobs', []);
    await expectLater(
      runtime.call('confirmPrinted', [
        ['1'],
        {'1': 2},
        {'2': 3},
      ]),
      throwsStateError,
    );
    await runtime.call('confirmPrinted', [
      ['1'],
      {'1': 2},
      {'1': 3},
    ]);
    expect(backend.confirmedCounts, {'1': 3});
    expect(device.submitted, isEmpty);
  });

  test('人工确认必须传递核对时的打印次数，缺失时不发送', () async {
    await start();
    backend.status['1'] = 'FAILED';
    backend.attempts['1'] = 2;
    await runtime.call('refreshJobs', []);
    await expectLater(
      runtime.call('confirmPrinted', [
        ['1'],
      ]),
      throwsA(isA<StateError>()),
    );
    expect(backend.calls, isNot(contains('/jobs/confirm-printed')));
    await runtime.call('confirmPrinted', [
      ['1'],
      {'1': 2},
    ]);
    expect(backend.status['1'], 'PRINTED');
    expect(device.submitted, isEmpty);
  });

  test('试印只送一张，缺纸时手动打印等待确认且不领单', () async {
    await start();
    await runtime.call('refreshJobs', []);
    device.states['A'] = 'PaperOut';
    final blocked = await runtime.call('printJobs', [
      ['1'],
    ]) as PrintJson;
    expect(blocked['needConfirm'], isTrue);
    expect(backend.calls, isNot(contains('/jobs/1/begin')));
    device.states.remove('A');
    final preview = await runtime.call('previewJob', ['1']) as PrintJson;
    await runtime.call('trialPrintItem', [(preview['items'] as List).single]);
    expect(backend.calls, contains('/jobs/1/preview-files/PHOTO/1/url'));
    expect(device.submitted, ['A']);
    expect(backend.reported, isEmpty);
    final zip = File(p.join(directory.path, 'photos.zip'));
    await runtime.call('downloadJobZip', ['1', zip.path]);
    expect(await zip.length(), greaterThan(20));
  });

  test('仅列出就绪的备用照片队列，确认时复检，试印仍需手动发起', () async {
    device.queues.add('C');
    device.states['C'] = 'Paused';
    await start();
    final preview = await runtime.call('previewJob', ['1']) as PrintJson;
    final item = (preview['items'] as List).single;
    for (final status in ['Offline', 'Paused', 'RejectingJobs']) {
      device.states['A'] = status;
      final blocked = await runtime.call('trialPrintItem', [item]) as PrintJson;
      expect(blocked['unreadyPrinter'], 'A');
    }
    expect(await runtime.call('listReadyTrialPrinters', ['A']), [
      {'Name': 'B', 'DriverName': '测试驱动'},
    ]);
    device.states['B'] = 'RejectingJobs';
    await expectLater(
      runtime.call('switchTrialPrinter', ['A', 'B']),
      throwsStateError,
    );
    device.states.remove('C');
    final result =
        await runtime.call('switchTrialPrinter', ['A', 'C']) as PrintJson;
    final settings = result['config'] as PrintJson;
    expect(settings['printer'], 'C');
    final queues = (settings['photoPrinters'] as List).cast<PrintJson>();
    expect(queues.map((row) => row['printer']), ['A', 'B', 'C']);
    expect(queues.last['autoPrint'], isFalse);
    expect(device.submitted, isEmpty);
    expect(backend.reported, isEmpty);
    await runtime.call('trialPrintItem', [item]);
    expect(device.submitted, ['C']);
    expect(backend.reported, isEmpty);
  });

  test('macOS 读取旧 DPI 档案，保存无 DPI 队列后试印与整单均可送开头片', () async {
    backend.includeCover = true;
    await start();
    final old = (await runtime.call('snapshot', []))['config'] as PrintJson;
    final devices = (old['photoPrinters'] as List).cast<PrintJson>();
    expect(devices.first['printer'], 'A');
    expect(devices.first, isNot(contains('printDpi')));
    final updated = await runtime.call('saveConfig', [
      {'photoPrinters': devices},
    ]);
    expect(updated['config']['printer'], 'A');
    expect(await config.readAsString(), isNot(contains('printDpi')));

    final preview = await runtime.call('previewJob', ['1']) as PrintJson;
    await runtime.call('trialPrintItem', [(preview['items'] as List).first]);
    expect(device.submittedKinds, ['COVER']);
    expect(backend.calls, isNot(contains('/jobs/1/begin')));
    expect(backend.reported, isEmpty);
    await runtime.call('printJobs', [
      ['1'],
    ]);
    await waitFor(() => backend.reported.isNotEmpty);
    expect(device.submittedKinds, ['COVER', 'COVER', 'ORIGINAL', 'ORIGINAL']);
    expect(backend.reported.single['status'], 'PRINTED');
    expect(backend.reported.single['completedSheets'], 3);
  }, skip: !Platform.isMacOS);

  test('Mac 自定义照片参数只应用于已保存的队列', () async {
    await start();
    final settings =
        (await runtime.call('snapshot', []))['config'] as PrintJson;
    final queues = (settings['photoPrinters'] as List).cast<PrintJson>();
    const options = {'quality': '5', 'resolution': '720 x 720'};
    await runtime.call('saveConfig', [
      {
        'photoPrinters': [
          {...queues.first, 'macPhotoOptions': options},
          queues.last,
        ],
      },
    ]);
    final preview = await runtime.call('previewJob', ['1']) as PrintJson;
    final item = (preview['items'] as List).single;
    await runtime.call('trialPrintItem', [item]);
    await runtime.call('switchTrialPrinter', ['A', 'B']);
    await runtime.call('trialPrintItem', [item]);
    expect(device.submitted, ['A', 'B']);
    expect(device.submittedMacOptions, [options, null]);
  }, skip: !Platform.isMacOS);

  test('Windows 兼容旧配置，重启后试印、手动、续打及自动派单按队列取参数', () async {
    final old = jsonDecode(await config.readAsString()) as PrintJson;
    final oldRows = (old['photoPrinters'] as List).cast<PrintJson>();
    oldRows.first['highPrintQuality'] = true;
    oldRows.first['printDpi'] = 1200;
    await savePrintJson(config, old);
    await start();
    final preview = await runtime.call('previewJob', ['1']) as PrintJson;
    final item = (preview['items'] as List).single;
    await runtime.call('trialPrintItem', [item]);
    expect(device.submittedWindowsOptions, [null]);
    expect(device.submittedLegacyHigh, [true]);

    final a = {
      ...oldRows.first,
      'windowsPhotoOptions': {'media': '325'},
      'autoPrint': false,
    };
    final b = {
      ...oldRows.last,
      'windowsPhotoOptions': {'quality': 'HighQuality'},
    };
    await runtime.call('saveConfig', [
      {
        'photoPrinters': [a, b],
      },
    ]);
    final saved = await config.readAsString();
    await expectLater(
      runtime.call('saveConfig', [
        {
          'photoPrinters': [
            a,
            {
              ...b,
              'windowsPhotoOptions': {'media': 'invalid'},
            },
          ],
        },
      ]),
      throwsStateError,
    );
    expect(await config.readAsString(), saved);
    await clearRuntime();
    runtime = create();
    await start();
    final settings =
        (await runtime.call('snapshot', []))['config'] as PrintJson;
    final rows = (settings['photoPrinters'] as List).cast<PrintJson>();
    expect(rows.map((row) => row['windowsPhotoOptions']), [
      {'media': '325'},
      {'quality': 'HighQuality'},
    ]);
    expect(rows.first['printDpi'], 1200);
    await runtime.call('trialPrintItem', [item]);
    await runtime.call('printJobs', [
      ['2'],
    ]);
    expect(device.submittedWindowsOptions, [
      null,
      {'media': '325'},
      {'media': '325'},
    ]);

    await runtime.call('saveConfig', [
      {'printer': 'B'},
    ]);
    backend.status['1'] = 'FAILED';
    backend.completed['1'] = 1;
    await runtime.call('queryJobs', [
      {'printStatus': 'ALL'},
    ]);
    for (final progress in [
      <String, int>{},
      {'attempt': 2, 'completedSheets': 1},
      {'attempt': 1, 'completedSheets': 2},
    ]) {
      await expectLater(
        runtime.call('continueJobs', [
          ['1'],
          {
            'progress': {'1': progress},
          },
        ]),
        throwsA(isA<StateError>()),
      );
    }
    expect(backend.calls, isNot(contains('/jobs/1/continue')));
    await runtime.call('continueJobs', [
      ['1'],
      {
        'progress': {
          '1': {'attempt': 1, 'completedSheets': 1},
        },
      },
    ]);
    expect(backend.reported.last['completedSheets'], 2);
    await runtime.call('autoPrint', [true]);
    await waitFor(() => backend.status['3'] == 'PRINTED');
    await runtime.call('autoPrint', [false]);
    expect(device.submitted, ['A', 'A', 'A', 'B', 'B']);
    expect(device.submittedWindowsOptions.skip(3), [
      {'quality': 'HighQuality'},
      {'quality': 'HighQuality'},
    ]);
  }, skip: !Platform.isWindows);

  test('预览提前读取当前试印原图，点击后复用下载中的请求', () async {
    await start();
    final preview = await runtime.call('previewJob', ['1']) as PrintJson;
    final item = (preview['items'] as List).single as PrintJson;
    const path = '/jobs/1/preview-files/PHOTO/1';
    backend.zipPhotoIds = [1];
    final started = Completer<void>();
    final finish = Completer<void>();
    backend.beforeZipPhoto = (_) async {
      if (!started.isCompleted) started.complete();
      await finish.future;
    };
    Future<dynamic>? trial;
    try {
      await runtime.call('prepareTrialPrintItem', [item['fileUrl']]);
      await started.future.timeout(const Duration(seconds: 2));
      expect(device.submitted, isEmpty);
      trial = runtime.call('trialPrintItem', [item]);
      await runtime.call('prepareTrialPrintItem', []);
      finish.complete();
      await trial;
      expect(backend.calls.where((call) => call == path), [path]);
      expect(device.submitted, ['A']);
      expect(backend.reported, isEmpty);
      final diagnostics =
          await runtime.call('readPrinterDiagnostics', []) as String;
      expect(diagnostics, contains('试打印：已受理（系统作业 1）'));
      expect(diagnostics, contains('等待预取原图'));
      expect(diagnostics, contains('驱动提交'));
    } finally {
      if (!finish.isCompleted) finish.complete();
      await trial;
    }
  });

  test('试印和正式打印从签名地址下载，COS 请求不携带工作台认证', () async {
    backend.useCosDownloads = true;
    final systemHttp = _SystemHttpClient();
    await HttpOverrides.runZoned(
      () async {
        await start();
        final preview = await runtime.call('previewJob', ['1']) as PrintJson;
        final item = (preview['items'] as List).single as PrintJson;
        await runtime.call('trialPrintItem', [item]);
        expect(backend.reported, isEmpty);
        await runtime.call('printJobs', [
          ['1'],
        ]);
      },
      createHttpClient: (context) => _CosTestClient(
        systemHttp.createHttpClient(context),
        Uri.parse(backend.base),
      ),
    );
    expect(
      backend.calls,
      containsAllInOrder([
        '/jobs/1/preview-files/PHOTO/1/url',
        '/cos-original/jobs/1/preview-files/PHOTO/1',
        '/jobs/1/begin',
        '/jobs/1/files/PHOTO/1/url',
        '/cos-original/jobs/1/files/PHOTO/1',
      ]),
    );
    expect(backend.calls, isNot(contains('/jobs/1/preview-files/PHOTO/1')));
    expect(backend.calls, isNot(contains('/jobs/1/files/PHOTO/1')));
    expect(device.submitted, ['A', 'A', 'A']);
    expect(backend.reported.single, containsPair('status', 'PRINTED'));
  });

  test('COS 访问失败时试印报错并且不再走网关下载', () async {
    backend.useCosDownloads = true;
    backend.cosStatus = HttpStatus.forbidden;
    final systemHttp = _SystemHttpClient();
    await HttpOverrides.runZoned(
      () async {
        await start();
        final preview = await runtime.call('previewJob', ['1']) as PrintJson;
        await expectLater(
          runtime.call('trialPrintItem', [(preview['items'] as List).single]),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              '从 COS 下载打印原图失败',
            ),
          ),
        );
      },
      createHttpClient: (context) => _CosTestClient(
        systemHttp.createHttpClient(context),
        Uri.parse(backend.base),
      ),
    );
    expect(
      backend.calls,
      contains('/cos-original/jobs/1/preview-files/PHOTO/1'),
    );
    expect(backend.calls, isNot(contains('/jobs/1/preview-files/PHOTO/1')));
    expect(device.submitted, isEmpty);
  });

  test('Dart 内核并发下载六张，一张完成就补位并按工单顺序保存 ZIP', () async {
    await start();
    backend.zipPhotoIds = [10, 11, 12, 13, 14, 15, 16];
    backend.rejectFirstZipPhoto = 11;
    final firstSix = Completer<void>();
    final seventh = Completer<void>();
    final requested = <int>[];
    backend.beforeZipPhoto = (id) async {
      requested.add(id);
      if (requested.length == 6) firstSix.complete();
      if (id == 16) seventh.complete();
      await (id == 11 ? firstSix : seventh).future;
    };

    final zip = File(p.join(directory.path, 'parallel.zip'));
    try {
      await runtime
          .call('downloadJobZip', ['1', zip.path])
          .timeout(const Duration(seconds: 5));
      expect(requested, unorderedEquals([...backend.zipPhotoIds, 11]));
      final archive = ZipDecoder().decodeBytes(await zip.readAsBytes());
      expect(archive.files.map((entry) => entry.name), [
        for (var index = 1; index <= 7; index++) '0$index-ORIGINAL.jpg',
      ]);
      expect(
        archive.files.map((entry) => entry.content[3]),
        backend.zipPhotoIds,
      );
      expect(device.submitted, isEmpty);
    } finally {
      if (!firstSix.isCompleted) firstSix.complete();
      if (!seventh.isCompleted) seventh.complete();
    }
  });

  test('Dart 内核按选片领取，重打新单只下载和送打选中张', () async {
    backend.status['1'] = 'PRINTED';
    await start();
    final preview = await runtime.call('previewJob', ['1', true]) as PrintJson;
    expect(preview['selectionRevision'], 'a' * 64);
    final selection = {
      'revision': preview['selectionRevision'],
      'indexes': [1],
      'reprintRequestId': '00000000-0000-4000-8000-000000000001',
    };
    final blocker = device.blocking['A'] = Completer<void>();
    await runtime.call('startSelectedPrintJob', [
      ['1'],
      {'selection': selection},
    ]);
    expect(state()['backgroundPrintBusy'], isTrue);
    expect(state()['activePrintJob'], containsPair('id', '9'));
    expect(state()['activePrintJob'], containsPair('canCancel', true));
    expect(backend.reported, isEmpty);
    blocker.complete();
    await waitFor(() => state()['backgroundPrintBusy'] != true);
    expect(backend.selections.single, selection);
    expect(backend.calls.where((path) => path.contains('/files/')), [
      '/jobs/9/files/PHOTO/5/url',
      '/jobs/9/files/PHOTO/5',
    ]);
    expect(backend.reported.single, containsPair('id', '9'));
    expect(backend.reported.single, containsPair('status', 'PRINTED'));
    expect(device.submitted, ['A']);
    expect(backend.status['1'], 'PRINTED');
  });

  test('后台选片打印可查单并只取消本单，保留在途照片核对记录', () async {
    final blocker = device.blocking['A'] = Completer<void>();
    await start();
    await runtime.call('refreshJobs', []);
    final args = [
      ['1'],
      {'selection': {'revision': 'a' * 64, 'indexes': [0, 1]}},
    ];
    await runtime.call('startSelectedPrintJob', args);
    await waitFor(() => device.submitted.isNotEmpty);
    expect(backend.reported, isEmpty);
    await runtime.call('queryJobs', [{'printStatus': 'PRINTED'}]);
    expect(state()['jobQuery']['printStatus'], 'PRINTED');
    await runtime.call('autoPrint', [true]);
    await runtime.call('autoPrint', [false]);
    await expectLater(runtime.call('startSelectedPrintJob', args), throwsStateError);
    await expectLater(runtime.call('cancelPrintJob', ['2']), throwsStateError);
    await runtime.call('queryJobs', [{'printStatus': 'UNPRINTED'}]);
    await runtime.call('cancelPrintJob', ['1']);
    await runtime.call('cancelPrintJob', ['1']);
    expect(state()['activePrintJob'], containsPair('printStage', 'CANCELLING'));
    expect(state()['activePrintJob'], containsPair('canCancel', false));
    blocker.complete();
    await waitFor(() => state()['backgroundPrintBusy'] != true);
    expect(device.submitted, ['A']);
    expect(device.cancelled, [('A', device.jobs['A']!['documentName'], 1)]);
    expect(backend.reported, isEmpty);
    expect((state()['recoveryJobs'] as List).single['errorReason'], contains('操作员取消本单'));
    await waitFor(() => state()['printBusy'] == false);
    device.jobs.clear();
    device.states['B'] = 'Offline';
    backend.status['3'] = 'PRINTED';
    await runtime.call('autoPrint', [true]);
    await waitFor(() => backend.reported.isNotEmpty);
    await runtime.call('autoPrint', [false]);
    await waitFor(() => state()['printBusy'] == false);
    expect(backend.reported.single['id'], '2');
    expect(backend.calls, isNot(contains('/jobs/1/recover')));
    expect(state()['recoveryJobs'], hasLength(1));
  });

  test('准备阶段取消正在下载的本单，不向系统提交照片', () async {
    final requested = Completer<void>();
    final release = Completer<void>();
    backend.beforePrintLink = () async {
      requested.complete();
      await release.future;
    };
    await start();
    try {
      await runtime.call('startSelectedPrintJob', [
        ['1'],
        {'selection': {'revision': 'a' * 64, 'indexes': [0]}},
      ]);
      await requested.future.timeout(const Duration(seconds: 3));
      expect(state()['activePrintJob'], containsPair('printStage', 'PREPARING'));
      await runtime.call('cancelPrintJob', ['1']);
      await waitFor(() => state()['backgroundPrintBusy'] != true);
      expect(device.submitted, isEmpty);
      expect(device.cancelled, isEmpty);
      expect(backend.reported.single, containsPair('status', 'FAILED'));
      expect(backend.reported.single, containsPair('completedSheets', 0));
      expect(backend.reported.single['reason'], '操作员取消本单');
    } finally {
      release.complete();
    }
  });

  for (final mode in ['确认', '断连', '超时', '轮次不符', '旧服务']) {
    test('逐张进度优先 WebSocket，HTTP 兜底：$mode', () async {
      final frames = <Map>[];
      backend.onSocket = (socket) {
        socket.listen((event) {
          final frame = jsonDecode(event as String) as Map;
          final body = frame['body'] as Map;
          void reply(Map data) =>
              socket.add(jsonEncode({'id': frame['id'], 'data': data}));
          if (frame['type'] == 'pulse') {
            reply({
              'items': [],
              'renewed': [],
              'version': 'v1',
              if (mode != '旧服务') 'printProgress': true,
            });
          } else if (frame['type'] == 'report') {
            reply({'accepted': 1, 'rejected': 0});
          } else {
            expect(frame['type'], 'printProgress');
            frames.add(body);
            if (mode == '断连') {
              unawaited(socket.close());
              return;
            }
            if (mode == '超时') return;
            reply({
              'accepted': true,
              'jobId': body['jobId'],
              'attempt': mode == '轮次不符' ? 99 : body['attempt'],
              'completedSheets': body['completedSheets'],
            });
          }
        });
      };
      final channel = WorkstationChannel(
        _ProgressAccount(Uri.parse(backend.base)),
        '1',
        () {},
        (_) {},
        onResume: (_, _, _) async => 'FAILED',
      );
      addTearDown(channel.dispose);
      await channel.start();
      await channel.pulse([]);
      await channel.report({
        'print': {'token': token},
      });
      runtime.sendProgress = channel.printProgress;
      await start();
      await runtime.call('printJobs', [
        ['1'],
      ]);
      await waitFor(() => backend.reported.isNotEmpty);
      expect(frames, hasLength(mode == '旧服务' ? 0 : 1));
      if (frames.isNotEmpty) {
        expect(frames.single['jobId'], '1');
        expect(frames.single['attempt'], backend.attempts['1']);
        expect(frames.single['completedSheets'], 1);
      }
      expect(backend.progressCounts, mode == '确认' ? [] : [1]);
      expect(backend.reported.single['completedSheets'], 2);
      expect(device.submittedKinds, hasLength(2));
      if (mode == '超时') expect(channel.ready, isTrue);
    });
  }

  for (final offline in [false, true]) {
    test('逐张同步累计进度，最后一张随结果回写，进度接口离线=$offline', () async {
      backend.includeCover = true;
      backend.rejectProgress = offline;
      await start();
      await runtime.call('printJobs', [
        ['1'],
      ]);
      await waitFor(() => backend.reported.isNotEmpty);
      expect(backend.progressCounts, offline ? [1, 1, 2, 2] : [1, 2]);
      expect(device.submittedKinds, ['COVER', 'ORIGINAL', 'ORIGINAL']);
      expect(backend.reported.single['completedSheets'], 3);
      expect(backend.reported.single['status'], 'PRINTED');
    });
  }

  for (final (betweenSheets, jam) in [
    (false, false),
    (true, false),
    (false, true),
    (true, true),
  ]) {
    final reason = jam ? '卡纸' : '缺纸';
    test('${betweenSheets ? "两张之间" : "作业在途"}$reason，恢复后自动继续且不重送', () async {
      await savePrintJson(config, {
        ...jsonDecode(await config.readAsString()) as PrintJson,
        'printerWatchMaxMs': 9000,
        'printerPollMs': 20,
      });
      await start();
      await runtime.call('refreshJobs', []);
      var probes = 0;
      final recovery = Stopwatch();
      Future<void> observe() async {
        probes++;
        if (betweenSheets && probes <= 2) {
          // The first two observations finish the first sheet.
          device.firstObservation = observe;
          return;
        }
        if (probes <= 4) {
          device.states['A'] = probes == 4
              ? (jam ? 'DoorOpen, Offline' : 'Error, Busy')
              : (jam ? 'PaperJam, Offline' : 'PaperOut, Offline, Error');
          if (!betweenSheets) {
            device.jobs['A']!['status'] = probes == 4
                ? 'Printing'
                : (jam ? 'Printing,Error' : 'Printing,PaperOut,UserIntervention');
          }
          device.firstObservation = observe;
        } else {
          expect(
            state()['activePrintJob']['printStage'],
            jam ? 'WAITING_JAM' : 'WAITING_PAPER',
          );
          expect(state()['activePrintJob']['completedSheets'], betweenSheets ? 1 : 0);
          expect(backend.completed['1'] ?? 0, betweenSheets ? 1 : 0);
          expect((state()['printerStates'] as List).first['reason'], reason);
          recovery.start();
          device.states['A'] = 'Normal';
          if (Platform.isWindows) {
            device.jobs.remove('A');
          } else {
            device.jobs['A']!['status'] = 'Complete';
          }
        }
      }
      device.firstObservation = observe;
      await runtime.call('printJobs', [
        ['1'],
      ]);
      expect(probes, 5);
      expect((state()['printerStates'] as List).first['reason'], isNot(reason));
      expect(recovery.elapsedMilliseconds, inInclusiveRange(5000, 8000));
      expect(device.cancelled, isEmpty);
      expect(device.submitted, ['A', 'A']);
      expect(backend.reported.single['status'], 'PRINTED');
      expect(backend.reported.single['completedSheets'], 2);
      expect(state()['recoveryJobs'], isEmpty);
    });
  }

  test('卡纸期间明确删除未出纸作业，队列恢复后只补当前张一次', () async {
    await savePrintJson(config, {
      ...jsonDecode(await config.readAsString()) as PrintJson,
      'printerWatchMaxMs': 9000,
      'printerPollMs': 20,
    });
    await start();
    await runtime.call('refreshJobs', []);
    device.firstObservation = () async {
      device.states['A'] = 'PaperJam, Offline';
      device.jobs['A']!.addAll({
        'status': 'Deleted',
        'pagesPrinted': 0,
        'totalPages': 1,
      });
      device.firstObservation = () async {
        device.jobs.remove('A');
        device.states['A'] = 'Normal';
      };
    };
    await runtime.call('printJobs', [
      ['1'],
    ]);
    expect(device.submitted, ['A', 'A', 'A']);
    expect(device.submittedKinds.first, device.submittedKinds[1]);
    expect(device.cancelled, isEmpty);
    expect(backend.reported.single['completedSheets'], 2);
    expect(state()['recoveryJobs'], isEmpty);
  }, skip: !Platform.isWindows);

  test('卡纸后正在删除的作业离队，出纸不明时不重发也不阻塞下一张', () async {
    await savePrintJson(config, {
      ...jsonDecode(await config.readAsString()) as PrintJson,
      'printerWatchMaxMs': 9000,
      'printerPollMs': 20,
    });
    await start();
    await runtime.call('refreshJobs', []);
    device.firstObservation = () async {
      device.states['A'] = 'PaperJam, Offline';
      device.jobs['A']!['status'] = 'Deleting, Printing';
      device.firstObservation = () async {
        device.jobs.remove('A');
        device.states['A'] = 'Normal';
      };
    };
    await runtime.call('printJobs', [
      ['1'],
    ]);
    expect(device.submitted, ['A', 'A']);
    expect(device.cancelled, isEmpty);
    expect(backend.reported.single['status'], 'PRINTED');
    expect(state()['recoveryJobs'], isEmpty);
  }, skip: !Platform.isWindows);

  for (final history in [null, 'Unconfirmed', 'Deleted', 'Aborted, Error']) {
    test('macOS 卡纸暂停后原作业 $history，稳定五秒只送下一张', () async {
      await savePrintJson(config, {
        ...jsonDecode(await config.readAsString()) as PrintJson,
        'printerWatchMaxMs': 9000,
        'printerPollMs': 20,
      });
      backend.includeCover = true;
      await start();
      await runtime.call('refreshJobs', []);
      final stable = Stopwatch();
      device.firstObservation = () async {
        device.states['A'] = 'PaperJam, Offline, Error, DoorOpen, Paused';
        device.jobs['A']!['status'] = 'Paused';
        device.firstObservation = () async {
          expect(state()['activePrintJob']['printStage'], 'WAITING_JAM');
          device.states['A'] = 'Idle';
          if (history == null) {
            device.jobs.remove('A');
          } else {
            device.jobs['A']!['status'] = history;
          }
          stable.start();
        };
      };
      await runtime.call('printJobs', [
        ['1'],
      ]);
      expect(stable.elapsedMilliseconds, greaterThanOrEqualTo(5000));
      expect(device.submittedKinds, ['COVER', 'ORIGINAL', 'ORIGINAL']);
      expect(device.cancelled, isEmpty);
      expect(backend.reported.single['completedSheets'], 3);
    }, skip: !Platform.isMacOS);
  }

  test('macOS 缺纸等待超时保留原作业', () async {
    await start();
    await runtime.call('refreshJobs', []);
    device.firstObservation = () async {
      device.states['A'] = 'PaperOut, Paused';
      device.jobs['A']!['status'] = 'Blocked';
    };
    await expectLater(runtime.call('printJobs', [
      ['1'],
    ]), throwsStateError);
    expect(device.cancelled, isEmpty);
    expect(device.submitted, ['A']);
    expect(state()['recoveryJobs'], hasLength(1));
  }, skip: !Platform.isMacOS);

  test('原作业退出后可逐张核对未完成的标记，只续打缺少的照片', () async {
    await savePrintJson(config, {
      ...jsonDecode(await config.readAsString()) as PrintJson,
      'printerWatchMaxMs': 5000,
    });
    device.clearOnCancel = false;
    device.firstObservation = () async {
      device.jobs['A']!['status'] = 'PaperOut';
    };
    await start();
    await runtime.call('autoPrint', [true, 'A']);
    await waitFor(() => state()['activePrintJob']?['printStage'] == 'WAITING_PAPER');
    await runtime.call('pausePrintJob', ['1', 1]);
    await expectLater(runtime.call('markWaitingJob', ['1', 1, false]), throwsStateError);
    await waitFor(() => state()['printBusy'] == false);
    final pending = state()['recoveryJobs'].single;
    expect(pending['markPending'], isTrue);
    expect(pending['needsCorrection'], isTrue);
    final args = ['1', [1], 'A', pending['progressRevision']];
    await expectLater(runtime.call('savePrintProgress', args), throwsStateError);
    expect(state()['recoveryJobs'].single['markPending'], isTrue);
    device.jobs.clear();
    await runtime.call('savePrintProgress', args);
    final checked = state()['recoveryJobs'].single;
    expect(checked['markPending'], isNull);
    expect(checked['needsCorrection'], isFalse);
    expect(device.submitted, ['A']);
    await runtime.call('resumePrintJob', ['1', checked['progressRevision']]);
    expect(device.submitted, ['A', 'A']);
    expect(backend.reported.single['completedSheets'], 2);
    expect(state()['autoPrinters'], isEmpty);
  });

  for (final result in ['延迟释放', '取消失败', '超时']) {
    test('缺纸标记已打印，原作业$result', () async {
      await savePrintJson(config, {
        ...jsonDecode(await config.readAsString()) as PrintJson,
        'printerWatchMaxMs': 5000,
      });
      device.firstObservation = () async {
        device.jobs['A']!['status'] = 'PaperOut';
      };
      await start();
      await runtime.call('autoPrint', [true, 'A']);
      await waitFor(() => state()['activePrintJob']?['printStage'] == 'WAITING_PAPER');
      await runtime.call('autoPrint', [false]);
      if (result == '取消失败') device.cancelError = StateError('驱动拒绝');
      device.failFirstProbeAfterCancel = result == '延迟释放';
      final mark = runtime.call('markWaitingJob', ['1', 1, true]);
      if (result == '延迟释放') {
        await waitFor(() => device.cancelled.isNotEmpty);
        device.jobs['A']!['status'] = 'Deleting';
        await Future<void>.delayed(const Duration(milliseconds: 500));
        expect(backend.reported, isEmpty);
        expect(device.failFirstProbeAfterCancel, isFalse);
        device.jobs['A'] = {'id': 99, 'documentName': '其他工单', 'status': 'Printing'};
        await mark;
      } else {
        await expectLater(mark, throwsA(isA<StateError>().having(
          (e) => e.message, '原因', contains(result == '超时' ? '超时' : '驱动拒绝'),
        )));
        await waitFor(() => state()['printBusy'] == false);
        expect(backend.reported, isEmpty);
        expect(state()['recoveryJobs'].single['markPending'], isTrue);
        device.cancelError = null;
        device.clearOnCancel = true;
        await runtime.call('retryWaitingMark', ['1', 1, true]);
      }
      expect(device.cancelled, hasLength(result == '延迟释放' ? 1 : 2));
      expect(device.submitted, ['A']);
      expect(backend.status['1'], 'PRINTED');
      expect(backend.reported.single['completedSheets'], 2);
    });
  }

  for (final printed in [true, false, null]) {
    test('自动单缺纸时人工标记 $printed，原作业未退出时保留核对记录', () async {
      await savePrintJson(config, {
        ...jsonDecode(await config.readAsString()) as PrintJson,
        'printerWatchMaxMs': 5000,
      });
      device.states['B'] = 'Offline';
      device.clearOnCancel = printed != null;
      device.firstObservation = () async {
        device.jobs['A']!['status'] = 'PaperOut';
      };
      await start();
      await runtime.call('autoPrint', [true]);
      await waitFor(() => state()['activePrintJob']?['printStage'] == 'WAITING_PAPER');
      await expectLater(runtime.call('markWaitingJob', ['1', 1, false]), throwsStateError);
      await runtime.call('autoPrint', [false]);
      await expectLater(runtime.call('markWaitingJob', ['1', 2, true]), throwsStateError);
      expect(device.cancelled, isEmpty);
      final mark = runtime.call('markWaitingJob', ['1', 1, printed ?? false]);
      if (printed == null) {
        await expectLater(mark, throwsStateError);
        await waitFor(() => state()['printBusy'] == false);
        expect(state()['recoveryJobs'], hasLength(1));
        expect(backend.reported, isEmpty);
        expect(backend.calls, isNot(contains('/jobs/requeue')));
        expect(state()['recoveryJobs'].single['markPending'], isTrue);
        device.jobs.clear();
        await runtime.call('retryWaitingMark', ['1', 1, false]);
        expect(backend.status['1'], 'QUEUED');
      } else {
        await mark;
        expect(backend.status['1'], printed ? 'PRINTED' : 'QUEUED');
        expect(backend.reported.single['completedSheets'], printed ? 2 : 0);
      }
      expect(device.submitted, ['A']);
      expect(device.cancelled, hasLength(1));
    });
  }

  test('缺纸等待时可取消本单，不再发送下一张', () async {
    await start();
    await runtime.call('refreshJobs', []);
    final waiting = Completer<void>();
    device.firstObservation = () async {
      device.jobs['A']!['status'] = 'PaperOut';
      device.firstObservation = () async => waiting.complete();
    };
    await runtime.call('startSelectedPrintJob', [
      ['1'],
      {'selection': {'revision': 'a' * 64, 'indexes': [0, 1]}},
    ]);
    await waiting.future.timeout(const Duration(seconds: 2));
    await runtime.call('cancelPrintJob', ['1']);
    await waitFor(() => state()['backgroundPrintBusy'] != true);
    expect(device.cancelled, [('A', device.jobs['A']!['documentName'], 1)]);
    expect(device.submitted, ['A']);
    expect(state()['recoveryJobs'], hasLength(1));
  });

  test('缺纸期间作业被删除，停止送打并保留核对记录', () async {
    await start();
    await runtime.call('refreshJobs', []);
    device.firstObservation = () async {
      device.states['A'] = 'PaperOut';
      device.jobs['A']!['status'] = 'Deleted';
    };
    await expectLater(runtime.call('printJobs', [
      ['1'],
    ]), throwsStateError);
    expect(device.submitted, ['A']);
    expect(state()['recoveryJobs'], hasLength(1));
  });

  test('观察当前张时预取下一张，失败时保留当前张进度', () async {
    await savePrintJson(config, {
      ...jsonDecode(await config.readAsString()) as PrintJson,
      'printerWatchMaxMs': 3000,
    });
    backend.distinctPhotos = true;
    final downloadStarted = Completer<List<String>>();
    backend.onSecondDownload = () {
      if (!downloadStarted.isCompleted) {
        downloadStarted.complete(List.of(device.submitted));
      }
    };
    List<String>? duringWatch;
    device.firstObservation = () async {
      duringWatch = await downloadStarted.future.timeout(
        const Duration(milliseconds: 500),
        onTimeout: () => [],
      );
    };
    await start();
    await runtime.call('refreshJobs', []);
    await runtime.call('printJobs', [
      ['1'],
    ]);
    expect(duringWatch, ['A']);
    expect(device.submitted, ['A']);
    expect(
      backend.calls.where((path) => path.endsWith('/files/PHOTO/4')),
      hasLength(2),
    );
    expect(backend.reported.single, containsPair('completedSheets', 1));
    expect(backend.reported.single, containsPair('status', 'FAILED'));
    expect(backend.reported.single['reason'], contains('HTTP 503'));
  });

  test('监控只向同源当前景区提交多队列状态，凭据不会进入 UI 快照', () async {
    await start();
    final origin = Uri.parse(backend.base).origin;
    expect(runtime.monitorReport('2', origin), isNull);
    expect(runtime.monitorReport('1', 'https://other.invalid'), isNull);
    device.states['A'] = 'PaperOut';
    await runtime.call('refreshPrinterStatus', ['A']);
    final report = runtime.monitorReport('1', origin)!;
    final printers = report['state']['printers'] as List;
    expect(printers.length, greaterThanOrEqualTo(2));
    expect(printers.firstWhere((p) => p['name'] == 'A')['reason'], 'PaperOut');
    expect(printers.map((p) => p['id']).toSet(), hasLength(printers.length));
    expect(printers.first['id'], matches(RegExp(r'^[a-f0-9]{32}$')));
    expect(report['token'], token);
    expect(snapshot.toString(), isNot(contains(token)));
  });

  test('诊断记录按档案和队列隔离，重启仍可查看，读取失败不记录异常原文', () async {
    await start();
    Future<PrintJson> check(String name) async =>
        await runtime.call('refreshPrinterStatus', [name]) as PrintJson;
    Future<List<PrintJson>> events() async =>
        await runtime.call('printerDiagnosticEvents', ['A', profile])
            as List<PrintJson>;
    device.states['A'] = 'PaperJam';
    final first = await check('A');
    final again = await check('A');
    expect(again['since'], first['since']);
    expect(again['occurrences'], 2);
    await check('B');
    device.probeError = StateError('OpenPrinterW (Win32 5) private-file-path');
    final failed = await check('A');
    expect(failed['failure'], 'Win32 5');
    expect(failed['lastReadAt'], again['lastReadAt']);
    device.probeError = null;
    device.states['A'] = 'Normal';
    await check('A');
    await expectLater(runtime.call('printerDiagnosticEvents', ['A', 'other']),
        throwsStateError);
    await clearRuntime();
    runtime = create();
    await start();
    final stored = await events();
    expect(stored.first['action'], '手动重检恢复');
    expect(stored.every((row) => row['printer'] == 'A'), isTrue);
    expect(stored.toString(), contains('Win32 5'));
    expect(stored.toString(), isNot(contains('private-file-path')));
    await clearRuntime();
    const other = '00000000-0000-4000-8000-000000000002';
    await config.writeAsString((await config.readAsString()).replaceAll(profile, other));
    runtime = create();
    await runtime.start(
      {other: token},
      {'token': 'staff-token', 'scenicId': '1'},
    );
    expect(await runtime.call('printerDiagnosticEvents', ['A', other]), isEmpty);
    expect(device.submitted, isEmpty);
  });

  test('Windows 只公开连接类别，原始脱机设置与设备离线分别保留', () {
    for (final (port, type) in [
      ('EPEF1:private', 'EpsonNet'),
      ('WSD-private', 'WSD'),
      ('USB001', 'USB'),
      ('192.0.2.10', 'TCP/IP'),
      ('IP_192.0.2.10', 'TCP/IP'),
      ('private-port', ''),
    ]) {
      final fields = windowsQueueFields(0, 0x400, port);
      expect(fields['portType'], type);
      expect(fields.toString(), isNot(contains(port)));
      expect(fields['printerStatus'], 'Offline');
      expect(fields['windowsStatus'], 0);
      expect(fields['workOffline'], isTrue);
    }
    expect(windowsQueueFields(0x80, 0, 'USB001')['workOffline'], isFalse);
    expect(windowsQueueFields(0, 0, 'USB001')['printerStatus'], 'Normal');
  });

  test('Windows 空闲设备短暂报错自动复查并唤醒派单，另一台仍脱机', () async {
    final raw = jsonDecode(await config.readAsString()) as PrintJson;
    await savePrintJson(config, {...raw, 'autoPrintMs': 30000});
    device.windows['A'] = windowsQueueFields(2, 0, 'WSD-private');
    device.windows['B'] = windowsQueueFields(0, 0x400, 'USB001');
    backend.status.updateAll((_, _) => 'PRINTED');
    backend.status['1'] = 'QUEUED';
    await start();
    await runtime.call('autoPrint', [true]);
    await waitFor(() => (state()['printerErrors'] as Map).length == 2);
    expect(state()['printerErrors'], {'A': '故障', 'B': '离线'});
    expect(backend.calls, isNot(contains('/jobs/claim')));
    final queue = await runtime.call('readSystemPrintQueue', ['A', profile]);
    expect(queue['windowsStatus'], 2);
    expect(queue['portType'], 'WSD');
    expect(queue.toString(), isNot(contains('private')));
    device.windows['A'] = windowsQueueFields(0, 0, 'WSD-private');
    await waitFor(() => backend.reported.isNotEmpty);
    expect(state()['autoPrint'], isTrue);
    expect(backend.reported.single['id'], '1');
    expect(device.submitted.toSet(), {'A'});
    final events = await runtime.call('printerDiagnosticEvents', ['A', profile])
        as List<PrintJson>;
    expect(events.any((e) => e['windowsStatus'] == 2), isTrue);
    expect(events.any((e) => e['action'] == '恢复派单检查'), isTrue);
    expect(events.toString(), isNot(contains('private')));
    await runtime.call('autoPrint', [false]);
  });

  test('Windows 复查仍异常不派单，混合缺纸不加速复查', () async {
    device.windows['A'] = windowsQueueFields(0x82, 0, 'IP_192.0.2.1');
    device.windows['B'] = windowsQueueFields(0x92, 0, 'USB002');
    await start();
    await runtime.call('autoPrint', [true]);
    List<PrintJson> readings() => (state()['printerStates'] as List).cast<PrintJson>();
    await waitFor(() => (state()['printerErrors'] as Map).length == 2);
    final counts = [for (final r in readings()) r['occurrences'] as int];
    await waitFor(() => readings().first['occurrences'] > counts.first);
    expect(readings().last['occurrences'], counts.last);
    expect(readings().last['reason'], contains('缺纸'));
    expect(backend.calls, isNot(contains('/jobs/claim')));
    expect(device.submitted, isEmpty);
    expect(state()['autoPrint'], isTrue);
    await runtime.call('autoPrint', [false]);
  });

  test('通信异常暂停领取，设备恢复后保持开关并只向恢复的设备派单', () async {
    device.states.addAll({'A': 'EpsonCommunication', 'B': 'Offline'});
    backend.status.updateAll((_, _) => 'PRINTED');
    backend.status['1'] = 'QUEUED';
    await start();
    await runtime.call('autoPrint', [true]);
    await waitFor(() => (state()['printerErrors'] as Map).length == 2);
    expect(state()['printerErrors'], {'A': '通信异常', 'B': '离线'});
    expect(backend.calls, isNot(contains('/jobs/claim')));
    expect(state()['autoPrint'], isTrue);
    device.states['A'] = 'Idle';
    await runtime.call('refreshPrinterStatus', ['A']);
    await waitFor(() => backend.reported.isNotEmpty);
    expect(state()['autoPrint'], isTrue);
    await runtime.call('autoPrint', [false]);
    expect(backend.reported.single['id'], '1');
    expect(device.submitted.toSet(), {'A'});
  });

  test('自动派单只展示故障原因，恢复时逐台清除提示', () async {
    await start();
    device.states['A'] = 'Error';
    device.states['B'] = 'PaperOut';
    await runtime.call('autoPrint', [true]);
    await waitFor(() => (state()['printerErrors'] as Map).length == 2);
    expect(state()['printerErrors'], {'A': '故障', 'B': '缺纸'});
    await runtime.call('autoPrint', [false]);
    device.states['A'] = 'Normal';
    await runtime.call('refreshPrinterStatus', ['A']);
    expect(state()['printerErrors'], {'B': '缺纸'});
    expect(device.submitted, isEmpty);
  });

  test('系统队列只返回当前档案匹配的作业，不传文档名或触发派单', () async {
    await start();
    Future<List> queue(String printer) async {
      final value = await runtime.call('readSystemPrintQueue', [printer, profile]) as PrintJson;
      return value['jobs'] as List;
    }
    device.jobs['A'] = {'id': 12, 'status': 'Paused', 'documentName': 'private.jpg'};
    final foreign = (await queue('A')).single as PrintJson;
    expect(foreign, containsPair('status', '已暂停'));
    expect(foreign.containsKey('order'), isFalse);
    expect(foreign.toString(), isNot(contains('private.jpg')));
    expect(await queue('B'), isEmpty);
    await expectLater(queue('unknown'), throwsStateError);
    await expectLater(runtime.call('readSystemPrintQueue', ['A', 'wrong']), throwsStateError);
    expect(device.submitted, isEmpty);
    device.jobs.clear();
    device.blocking['A'] = Completer<void>();
    await runtime.call('refreshJobs', []);
    final printing = runtime.call('printJobs', [['1']]);
    await waitFor(() => device.jobs['A'] != null);
    try {
      await runtime.call('queryJobs', [
        {'printStatus': 'PRINTED'},
      ]);
      expect(state()['manualPrintBusy'], isTrue);
      expect(state()['jobQuery']['printStatus'], 'PRINTED');
      final job = device.jobs['A']!;
      job['status'] = 'Printing';
      final own = (await queue('A')).single as PrintJson;
      expect(own, containsPair('order', '1'));
      expect(own, containsPair('sheet', 1));
      expect(own.containsKey('documentName'), isFalse);
      device.jobs['B'] = {...job};
      expect((await queue('B')).single, isNot(contains('order')));
      job['status'] = 'Complete';
      expect(await queue('A'), isEmpty);
    } finally {
      device.jobs['A']!['status'] = 'Complete';
      device.blocking['A']!.complete();
      await printing;
    }
  });

  test('领取响应返回前暂停，不送首张，仍可手动打印其他工单', () async {
    await start();
    backend.onClaim = () {
      unawaited(runtime.call('autoPrint', [false]));
    };
    await runtime.call('autoPrint', [true]);
    await waitFor(
      () => state()['autoPrintPaused'] == true && state()['printBusy'] == false,
    );
    expect(device.submitted, isEmpty);
    expect(backend.reported, isEmpty);
    expect(backend.status['1'], 'CLAIMED');
    await runtime.call('refreshJobs', []);
    await waitFor(() => state()['printBusy'] == false);
    await runtime.call('printJobs', [
      ['2'],
    ]);
    expect(device.submitted, hasLength(1));
    expect(backend.reported.single['id'], '2');
  });

  test('三台模拟打印机：离线跳过，单张只送一次并只暂停执行机', () async {
    final printers = SimulatedPrinters(directory, delay: const Duration(milliseconds: 30));
    final [a, b, c] = SimulatedPrinters.names;
    expect(await printers.list(false), [a, b, c]);
    await expectLater(printers.probe({}, '实体打印机'), throwsStateError);
    final offline = File(p.join(directory.path, a, 'offline.txt'));
    await offline.create(recursive: true);
    expect(await printers.photoQueueReady({}, a), isFalse);
    expect(await printers.photoQueueReady({}, b), isTrue);
    final settings = jsonDecode(await config.readAsString()) as PrintJson;
    settings['printer'] = a;
    settings['printerWatchMaxMs'] = 3000;
    settings['photoPrinters'] = [
      for (final name in [a, b, c])
        {...settings['photoPrinters'][0] as PrintJson, 'printer': name, 'location': name},
    ];
    await savePrintJson(config, settings);
    runtime = create(printers);
    backend.pauseJob = '1';
    backend.photoCount = 1;
    await start();
    await runtime.call('autoPrint', [true]);
    await waitFor(() => backend.reported.length == 3 && state()['printBusy'] == false);
    expect(backend.reported.map((row) => row['status']), everyElement('PRINTED'));
    final files = directory.listSync(recursive: true).whereType<File>()
        .where((file) => p.basename(file.path).startsWith('job-') && file.path.endsWith('.jpg')).toList();
    expect(files.map((file) => p.basename(file.path).split('-')[1]), unorderedEquals(['1', '2', '3']));
    final single = files.singleWhere((file) => p.basename(file.path).startsWith('job-1-'));
    final paused = p.basename(single.parent.path);
    expect([b, c], contains(paused));
    expect(state()['autoPrinters'], unorderedEquals([a, paused == b ? c : b]));
    expect(files.where((file) => file.parent.path == single.parent.path), hasLength(1));
    expect(files.any((file) => file.parent.path == offline.parent.path), isFalse);
    await offline.delete();
    expect(await printers.photoQueueReady({}, a), isTrue);
  });

  test('暂停普通单后推送单张，重启保留暂停标记也能补查下一张', () async {
    final raw = jsonDecode(await config.readAsString()) as PrintJson;
    await savePrintJson(config, {...raw, 'autoPrintMs': 300});
    backend.status.updateAll((_, _) => 'PRINTED');
    await start();
    await runtime.call('autoPrint', [true, 'A']);
    await waitFor(() => backend.calls.contains('/jobs/claim') && state()['printBusy'] == false);
    await runtime.call('autoPrint', [false]);
    backend.calls.clear();
    backend.status['1'] = 'QUEUED';
    backend.pauseJob = '2';
    backend.status['2'] = 'QUEUED';
    runtime.jobsChanged();
    runtime.jobsChanged();
    await waitFor(() => backend.reported.length == 1 && state()['printBusy'] == false);
    expect(state()['autoPrint'], isFalse);
    await clearRuntime();
    runtime = create();
    backend.extraSingles.add('3');
    backend.status['3'] = 'QUEUED';
    await start();
    await waitFor(() => backend.reported.length == 2 && state()['printBusy'] == false);
    expect(backend.reported.map((row) => row['id']), ['2', '3']);
    expect(backend.calls, isNot(contains('/jobs/claim')));
    expect(backend.status['1'], 'QUEUED');
    expect(state()['autoPrint'], isFalse);
    expect(device.submitted, hasLength(2));
  });

  test('单张连续打完才暂停，新单张仍交给暂停机，普通单留给另一台', () async {
    backend.pauseJob = '1';
    backend.extraSingles.add('2');
    backend.photoCount = 1;
    await start();
    final first = device.blocking['A'] = Completer<void>();
    await runtime.call('autoPrint', [true, 'A']);
    await waitFor(() => device.submitted.isNotEmpty);
    await runtime.call('autoPrint', [true, 'B']);
    await waitFor(() => backend.reported.isNotEmpty);
    expect(backend.reported.single['id'], '3');
    expect(backend.status['2'], 'QUEUED');
    first.complete();
    await waitFor(() => backend.reported.length == 3 && state()['printBusy'] == false);
    expect(device.submitted, ['A', 'B', 'A']);
    expect(state()['autoPrinters'], ['B']);
    backend.extraSingles.add('6');
    backend.attempts['6'] = 1;
    backend.status['6'] = 'QUEUED';
    runtime.jobsChanged();
    await waitFor(() => backend.reported.length == 4 && state()['printBusy'] == false);
    expect(device.submitted, ['A', 'B', 'A', 'A']);
    expect(state()['autoPrinters'], ['B']);
    await runtime.call('autoPrint', [false, 'A']);
    backend.extraSingles.add('5');
    backend.attempts['5'] = 1;
    backend.status['5'] = 'QUEUED';
    runtime.jobsChanged();
    await waitFor(() => backend.reported.length == 5 && state()['printBusy'] == false);
    expect(device.submitted.last, 'B');
  });

  test('单张下载失败后停止连打，不能被通知重新唤醒', () async {
    backend.status['1'] = 'PRINTED';
    backend.status['2'] = 'PRINTED';
    backend.pauseJob = '3';
    for (final id in ['4', '5']) {
      backend.extraSingles.add(id);
      backend.status[id] = 'QUEUED';
      backend.attempts[id] = 1;
    }
    await start();
    await runtime.call('autoPrint', [true, 'A']);
    await waitFor(() => backend.reported.length == 2 && state()['printBusy'] == false);
    expect(backend.reported.last['status'], 'FAILED');
    expect(state()['singleOnlyPrinter'], isNull);
    expect(state()['autoPrinters'], isEmpty);
    runtime.jobsChanged();
    expect(state()['printBusy'], isFalse);
    expect(backend.status['5'], 'QUEUED');
    expect(device.submitted, ['A']);
  });

  test('单机排空后仅接单张，故障时由其他就绪设备接单', () async {
    backend.pauseJob = '2';
    backend.extraSingles.add('3');
    await start();
    await runtime.call('autoPrint', [true, 'A']);
    await waitFor(() => backend.reported.length == 2 && state()['printBusy'] == false);
    expect(backend.reported.map((row) => row['id']), ['2', '3']);
    expect(backend.status['1'], 'QUEUED');
    expect(state()['singleOnlyPrinter'], 'A');
    expect(state()['autoPrinters'], isEmpty);
    backend.extraSingles.add('6');
    backend.attempts['6'] = 1;
    backend.status['6'] = 'QUEUED';
    runtime.jobsChanged();
    await waitFor(() => backend.reported.length == 3 && state()['printBusy'] == false);
    expect(device.submitted, ['A', 'A', 'A']);
    expect(backend.status['1'], 'QUEUED');
    device.states['A'] = 'PaperOut';
    backend.extraSingles.add('5');
    backend.attempts['5'] = 1;
    backend.status['5'] = 'QUEUED';
    runtime.jobsChanged();
    // A 缺纸会自动唤醒 B，两个状态之间不一定能观察到空窗。
    await waitFor(() => backend.reported.length == 4 && state()['printBusy'] == false);
    expect(state()['singleOnlyPrinter'], 'B');
    expect(state()['autoPrinters'], isEmpty);
    expect(backend.reported.last['id'], '5');
    expect(device.submitted.last, 'B');
    expect(backend.status['1'], 'QUEUED');
  });

  test('优先单张仅暂停执行队列，其他设备继续，商户确认后才重新接单', () async {
    backend.pauseJob = '1';
    backend.photoCount = 1;
    await start();
    final a = device.blocking['A'] = Completer<void>();
    await runtime.call('autoPrint', [true, 'A']);
    await waitFor(() => device.submitted.isNotEmpty);
    await runtime.call('autoPrint', [true, 'B']);
    a.complete();
    await waitFor(() => backend.reported.length == 3 && state()['printBusy'] == false);
    expect(device.submitted, ['A','B','B']);
    expect(state()['autoPrinters'], ['B']);
    await expectLater(runtime.call('autoPrint', [true, 'A']), throwsStateError);
    await runtime.call('autoPrint', [false]);
    final origin = Uri.parse(backend.base).origin;
    PrintJson monitor() => runtime.monitorReport('1', origin)!['state'];
    expect(monitor()['autoPrint'], isFalse);
    final rows = monitor()['printers'] as List;
    expect(rows.every((p) => p['participating'] == false), isTrue);
    final id = rows.first['id'] as String;
    final pause = rows.first['pauseId'] as String;
    expect(await runtime.resumeQueue('2', id, pause, () => true), 'STALE');
    expect(await runtime.resumeQueue('1', rows.last['id'], pause, () => true), 'STALE');
    device.states['A'] = 'PaperOut';
    expect(await runtime.resumeQueue('1', id, pause, () => true), 'PAPER_OUT');
    expect(state()['autoPrint'], isFalse);
    device.states['A'] = 'Idle';
    var checks = 0;
    expect(await runtime.resumeQueue('1', id, pause, () => ++checks == 1), 'STALE');
    expect(state()['autoPrint'], isFalse);
    device.windows['A'] = {'portType': 'EpsonNet', 'driver': 'EPSON L8050 Series'};
    for (final fault in ['PAPER_OUT', 'NOT_READY', 'PAPER_JAM', 'OFFLINE']) {
      device.epsonStatus = fault;
      expect(await runtime.resumeQueue('1', id, pause, () => true), fault);
      expect(state()['autoPrint'], isFalse);
      expect(monitor()['printers'].first['pauseId'], pause);
    }
    device.epsonStatus = 'READY';
    checks = 0;
    expect(await runtime.resumeQueue('1', id, pause, () => ++checks < 3), 'STALE');
    expect(state()['autoPrint'], isFalse);
    backend.status['5'] = 'QUEUED';
    backend.attempts['5'] = 1;
    expect(await runtime.resumeQueue('1', id, pause, () => true), 'SUCCESS');
    expect(await runtime.resumeQueue('1', id, pause, () => true), 'STALE');
    await waitFor(() => backend.reported.length == 4 && state()['printBusy'] == false);
    expect(state()['autoPrinters'], ['A']);
    expect(backend.reported.last['status'], 'PRINTED', reason: backend.reported.last.toString());
    expect(device.submitted, ['A','B','B','A']);
    expect(monitor()['printers'].first['participating'], isTrue);
    await runtime.call('autoPrint', [false]);
    expect(monitor()['printers'].first['pauseId'], isNot(pause));
  });

  test('单机暂停保留下一张，另一台继续领单，恢复后只补剩余张数', () async {
    await start();
    final a = device.blocking['A'] = Completer<void>();
    await runtime.call('autoPrint', [true, 'A']);
    await waitFor(() => device.submitted.isNotEmpty);
    expect(device.submitted, ['A']);
    await runtime.call('autoPrint', [true, 'B']);
    await runtime.call('autoPrint', [false, 'A']);
    a.complete();
    await waitFor(() => backend.reported.length == 2 && state()['printBusy'] == false);
    expect(state()['autoPrint'], isTrue);
    expect(state()['autoPrinters'], ['B']);
    expect((state()['recoveryJobs'] as List).single['autoPaused'], isTrue);
    expect(device.submitted, ['A', 'B', 'B']);
    await runtime.call('autoPrint', [true, 'A']);
    await waitFor(() => backend.reported.length == 3);
    await runtime.call('autoPrint', [false]);
    expect(device.submitted, ['A', 'B', 'B', 'A']);
    expect(backend.calls.where((path) => path == '/jobs/1/recover'), hasLength(1));
  });

  test('全部开始排除设置中停用的打印机，指定停用设备时拒绝', () async {
    final raw = jsonDecode(await config.readAsString()) as PrintJson;
    raw['photoPrinters'][1]['autoPrint'] = false;
    await savePrintJson(config, raw);
    await start();
    await expectLater(runtime.call('autoPrint', [true, 'B']), throwsStateError);
    await runtime.call('autoPrint', [true]);
    await waitFor(() => backend.reported.length == 3);
    expect(state()['autoPrinters'], ['A']);
    expect(device.submitted.toSet(), {'A'});
    await runtime.call('autoPrint', [false]);
  });

  test('手动暂停跨重启保留，自动打印跳过该单，出齐只回写', () async {
    await start();
    final blocker = device.blocking['A'] = Completer<void>();
    await runtime.call('autoPrint', [true, 'A']);
    await waitFor(() => device.submitted.isNotEmpty);
    final active = state()['activePrintJob'];
    await runtime.call('pausePrintJob', ['1', active['attempt']]);
    expect(state()['autoPrinters'], isEmpty);
    expect(state()['autoPrintPaused'], isTrue);
    blocker.complete();
    await waitFor(() => state()['printBusy'] == false);
    await clearRuntime();
    runtime = create();
    await start();
    await waitFor(() => state()['printBusy'] == false);
    await runtime.call('autoPrint', [true, 'A']);
    await waitFor(() => backend.reported.length == 2);
    await runtime.call('autoPrint', [false]);
    await waitFor(() => state()['printBusy'] == false);
    expect(backend.calls, isNot(contains('/jobs/1/recover')));
    final paused = state()['recoveryJobs'].single;
    expect(paused['completedSheets'], 1);
    await runtime.call('savePrintProgress', ['1', [], null, paused['progressRevision']]);
    expect(device.submitted, hasLength(3));
    expect(backend.reported.last['completedSheets'], 2);
    expect(state()['recoveryJobs'], isEmpty);
  });

  test('本单暂停保留在途照片，矫正后仅手动播放才送剩余照片', () async {
    await start();
    await runtime.call('refreshJobs', []);
    final blocker = device.blocking['A'] = Completer<void>();
    final printing = runtime.call('printJobs', [['1']]);
    await waitFor(() => device.submitted.isNotEmpty);
    final active = state()['activePrintJob'];
    expect(active['canPause'], isTrue);
    await runtime.call('pausePrintJob', ['1', active['attempt']]);
    expect(state()['activePrintJob']['pausing'], isTrue);
    blocker.complete();
    await printing;
    await waitFor(() => state()['printBusy'] == false);
    final paused = state()['recoveryJobs'].single;
    expect(paused['completedSheets'], 1);
    expect(device.submitted, ['A']);
    final revision = paused['progressRevision'];
    await runtime.call('savePrintProgress', ['1', [0], 'B', revision]);
    expect(backend.reported, isEmpty);
    expect(device.submitted, ['A']);
    final details = await runtime.call('recoveryDetails', ['1']);
    expect((details['sheets'] as List).map((s) => s['state']), ['READY', 'DONE']);
    await expectLater(runtime.call('resumePrintJob', ['1', revision]), throwsStateError);
    await runtime.call('resumePrintJob', ['1', details['progressRevision']]);
    expect(device.submitted, ['A', 'B']);
    expect(backend.reported.single['completedSheets'], 2);
    expect(state()['recoveryJobs'], isEmpty);
  });

  test('暂停本单只停止本机自动接单', () async {
    await start();
    final a = device.blocking['A'] = Completer<void>();
    final b = device.blocking['B'] = Completer<void>();
    await runtime.call('autoPrint', [true]);
    await waitFor(() => device.submitted.toSet().length == 2);
    final job = state()['printerJobs']['A'];
    await runtime.call('pausePrintJob', [job['id'], job['attempt']]);
    expect(state()['autoPrinters'], ['B']);
    expect(state()['autoPrintPaused'], isFalse);
    a.complete();
    b.complete();
    await waitFor(() => backend.reported.length == 2);
    expect(device.submitted.where((p) => p == 'A'), hasLength(1));
    await runtime.call('autoPrint', [false]);
  });

  test('暂停后只完成在途照片，继续时空闲设备可接单', () async {
    await start();
    final a = device.blocking['A'] = Completer<void>();
    final b = device.blocking['B'] = Completer<void>();
    await runtime.call('autoPrint', [true]);
    await waitFor(() => device.submitted.toSet().length == 2);
    await runtime.call('autoPrint', [false]);
    b.complete();
    await waitFor(() => !(state()['occupiedPrinters'] as List).contains('B'));
    expect(backend.reported, hasLength(1));
    expect(state()['autoPrint'], isFalse);
    expect(state()['printBusy'], isTrue);
    await runtime.call('autoPrint', [true]);
    await waitFor(() => backend.reported.length == 2);
    expect(state()['autoPrint'], isTrue);
    await runtime.call('autoPrint', [false]);
    a.complete();
    await waitFor(() => state()['printBusy'] == false);
    expect(device.submitted, hasLength(3));
    expect(backend.reported, hasLength(2));
    expect(backend.status['1'], 'CLAIMED');
    expect(state()['autoPrintPaused'], isTrue);
    final paused = (state()['recoveryJobs'] as List).single;
    expect(paused['autoPaused'], isTrue);
    expect(paused['completedSheets'], 1);
    expect(state()['printerErrors'], isEmpty);
    await runtime.call('autoPrint', [true]);
    await waitFor(() => backend.reported.length == 3);
    await runtime.call('autoPrint', [false]);
    await waitFor(() => state()['printBusy'] == false);
    expect(backend.calls.where((path) => path == '/jobs/1/recover'), hasLength(1));
    expect(backend.reported.map((row) => row['id']), unorderedEquals(['1', '2', '3']));
    expect(device.submitted, hasLength(4));
  });

  test('双设备同时工作，已报告进度和本机取片位置可读', () async {
    await start();
    device.blocking['A'] = Completer<void>();
    device.blocking['B'] = Completer<void>();
    await runtime.call('autoPrint', [true]);
    await waitFor(
      () =>
          device.submitted.toSet().length == 2 ||
          (state()['printerErrors'] as Map).isNotEmpty,
    );
    expect(state()['printerErrors'], isEmpty, reason: '${backend.calls}');
    expect(device.submitted.toSet(), hasLength(2));
    expect(state()['occupiedPrinters'], containsAll(['A', 'B']));
    await runtime.call('queryJobs', [
      {'printStatus': 'PRINTED'},
    ]);
    expect(state()['jobQuery']['printStatus'], 'PRINTED');
    expect(state()['occupiedPrinters'], containsAll(['A', 'B']));
    await expectLater(runtime.call('printJobs', [['1']]), throwsStateError);
    device.blocking['B']!.complete();
    await waitFor(() => backend.reported.length == 2);
    expect(backend.status['1'], 'CLAIMED');
    device.blocking['A']!.complete();
    await waitFor(() => backend.reported.length == 3);
    await runtime.call('autoPrint', [false]);
    await waitFor(() => state()['printBusy'] == false);
    await runtime.call('queryJobs', [
      {'printStatus': 'PRINTED'},
    ]);
    final rows = (state()['jobPage']['list'] as List).cast<PrintJson>();
    expect(rows, hasLength(3));
    expect(rows.firstWhere((row) => row['id'] == '1')['pickupLocations'], [
      containsPair('sheets', 2),
    ]);
    expect(device.submitted, hasLength(4));
  });

  for (final mismatch in <PrintJson>[
    {'id': '2'},
    {'attempt': 2},
    {'completedSheets': 1},
    {'completedSheets': null},
  ]) {
    test('回写响应不符时不认定工单已确认 $mismatch', () async {
      await start();
      await runtime.call('refreshJobs', []);
      backend.resultOverride = mismatch;
      await expectLater(
        runtime.call('printJobs', [
          ['1'],
        ]),
        throwsA(isA<StateError>()),
      );
      expect(device.submitted, ['A', 'A']);
      expect(backend.reported, hasLength(1));
    });
  }

  test('重启后同轮进度冲突保留逐张记录，真实进度确认后清除且不再送打', () async {
    await start();
    await runtime.call('refreshJobs', []);
    backend.rejectResult = true;
    await expectLater(
      runtime.call('printJobs', [
        ['1'],
      ]),
      throwsA(isA<StateError>()),
    );
    await clearRuntime();
    backend.rejectResult = false;
    backend.status['1'] = 'FAILED';
    backend.completed['1'] = 1;
    runtime = create();
    await start();
    await runtime.call('refreshJobs', []);
    await waitFor(() => state()['printBusy'] == false);
    expect(state()['recoveryJobs'], hasLength(1));
    expect(state()['recoveryError'], contains('核对'));
    backend.status['1'] = 'PRINTED';
    backend.completed['1'] = 2;
    await runtime.call('refreshJobs', []);
    await waitFor(() => (state()['recoveryJobs'] as List).isEmpty);
    expect(device.submitted, ['A', 'A']);
    expect(backend.reported, isEmpty);
  });

  test('同轮冲突须核对最新张数才能归档，不改服务端、不补印', () async {
    await start();
    await runtime.call('refreshJobs', []);
    backend.rejectResult = true;
    await expectLater(
      runtime.call('printJobs', [
        ['1'],
      ]),
      throwsA(isA<StateError>()),
    );
    await clearRuntime();
    backend.status['1'] = 'FAILED';
    backend.completed['1'] = 1;
    backend.rejectResult = false;
    runtime = create();
    await start();
    await runtime.call('refreshJobs', []);
    await waitFor(() => state()['printBusy'] == false);
    Future<Map> conflict() async {
      final details = await runtime.call('recoveryDetails', ['1']) as Map;
      return details['resultConflict'] as Map;
    }

    final first = await conflict();
    expect(first['completedSheets'], 1);
    backend.completed['1'] = 0;
    await expectLater(
      runtime.call('recoverPrintJob', ['1', [], null, first]),
      throwsA(isA<StateError>()),
    );
    await waitFor(() => state()['printBusy'] == false);
    final latest = await conflict();
    expect(latest['completedSheets'], 0);
    await runtime.call('recoverPrintJob', ['1', [], null, latest]);
    await waitFor(() => (state()['recoveryJobs'] as List).isEmpty);
    final store = NativePrintStore(
      Directory(p.join(directory.path, '.runtime')),
      backend.base,
      profile,
    );
    await store.load();
    expect(store.records, isEmpty);
    expect(
      store.directory.listSync().where(
        (file) => p.basename(file.path).startsWith('conflict-1-'),
      ),
      hasLength(1),
    );
    expect(backend.status['1'], 'FAILED');
    expect(backend.completed['1'], 0);
    expect(backend.reported, isEmpty);
    expect(device.submitted, ['A', 'A']);
  });

  test('断网后跨重启只回写结果一次，逐张记录沿用 v1', () async {
    await start();
    await runtime.call('refreshJobs', []);
    backend.rejectResult = true;
    await expectLater(
      runtime.call('printJobs', [
        ['1'],
      ]),
      throwsA(isA<StateError>()),
    );
    await waitFor(() => state()['printBusy'] == false);
    final store = NativePrintStore(
      Directory(p.join(directory.path, '.runtime')),
      backend.base,
      profile,
    );
    await store.load();
    expect(store.records['1']?['version'], 1);
    expect(store.records['1']?['result']['status'], 'PRINTED');
    expect(device.submitted, ['A', 'A']);
    await runtime.call('lockPersonnel', []);
    await waitFor(() => state()['printBusy'] == false);
    await runtime.close();
    backend.rejectResult = false;
    runtime = create();
    await start();
    await waitFor(
      () => backend.reported.length == 1 && state()['printBusy'] != true,
    );
    expect(device.submitted, ['A', 'A']);
    expect(backend.status['1'], 'PRINTED');
    expect(state()['recoveryJobs'], isEmpty);
  });

  if (Platform.isWindows) {
    test('L8050 送印前丢包，离队空闲后延迟进入打印仍可确认', () async {
      backend.status['2'] = backend.status['3'] = 'PRINTED';
      device.windows['A'] = {'portType': 'EpsonNet', 'driver': 'EPSON L8050 Series'};
      device.epsonReadings.addAll(['NOT_READY', 'READY', 'READY', 'READY', 'READY', 'PRINTING']);
      device.epsonStatus = 'READY';
      final raw = jsonDecode(await config.readAsString()) as PrintJson;
      raw['printerWatchMaxMs'] = 1500;
      await savePrintJson(config, raw);
      await start();
      device.firstObservation = () async => device.jobs.clear();
      await runtime.call('autoPrint', [true, 'A']);
      await waitFor(() => backend.reported.isNotEmpty);
      expect(backend.reported.single['status'], 'PRINTED');
      expect(device.submitted, ['A', 'A']);
      final trace = await File('${directory.path}/print.log').readAsString();
      expect(trace, contains('epson_before_NOT_READY'));
      expect(trace, contains('epson_PRINTING_absent'));
      expect(trace, contains('epson_probe_no_reply'));
      expect(trace, contains('queue_absent_normal'));
      expect(trace, contains('watch_config pollMs='));
      expect(trace, contains('watch_end decision=device_cycle elapsedMs='));
      expect(trace, contains('notReady=1 noReply=1'));
      expect(trace, contains('watch_end decision=queue_done'));
      expect(trace, isNot(contains('EPSON L8050 Series')));
      expect(trace, isNot(contains('lvpai-ORIGINAL')));
    });

    for (final busy in [true, false]) {
      test('L8050 离队后仅在设备完成打印周期时继续 busy=$busy', () async {
        backend.status['2'] = backend.status['3'] = 'PRINTED';
        device.windows['A'] = {'portType': 'EpsonNet', 'driver': 'EPSON L8050 Series'};
        device.epsonStatus = 'READY';
        if (busy) device.epsonReadings.addAll(['READY', 'PRINTING']);
        await start();
        device.firstObservation = () async => device.jobs.clear();
        await runtime.call('autoPrint', [true, 'A']);
        await waitFor(() => device.submitted.isNotEmpty && state()['printBusy'] == false);
        expect(device.submitted, busy ? ['A', 'A'] : ['A']);
        expect(backend.reported.length, busy ? 1 : 0);
        expect(device.cancelled, isEmpty);
        if (busy) return;
        final trace = await File('${directory.path}/print.log').readAsString();
        expect(trace, contains('watch_end decision=timeout'));
        expect(trace, contains('probeErrors=0'));

        final origin = Uri.parse(backend.base).origin;
        final row = runtime.monitorReport('1', origin)!['state']['printers'].first;
        Future<String> resume() => runtime.resumeQueue('1', row['id'], row['pauseId'], () => true);
        device.epsonStatus = 'PRINTING';
        expect(await resume(), 'NOT_READY');
        device.epsonStatus = 'PAPER_OUT';
        expect(await resume(), 'PAPER_OUT');
        device.epsonStatus = 'READY';
        backend.status['2'] = 'QUEUED';
        expect(await resume(), 'SUCCESS');
        await waitFor(() => backend.reported.isNotEmpty);
        expect(backend.calls, containsAllInOrder(['/jobs/1/recover', '/jobs/claim']));
        expect(backend.reported.single['id'], '2');
        expect(state()['recoveryJobs'].single['completedSheets'], 1);
        expect(state()['recoveryJobs'].single['needsCorrection'], isTrue);
        expect(device.submitted, ['A', 'A', 'A']);
      });
    }

    test('L8050 打印中卡纸后直接空闲，不能将原张视为已出纸', () async {
      device.windows['A'] = {'portType': 'EpsonNet', 'driver': 'EPSON L8050 Series'};
      device.epsonReadings.addAll(['READY', 'PRINTING', 'PAPER_JAM']);
      device.epsonStatus = 'READY';
      await start();
      device.firstObservation = () async => device.jobs.clear();
      await runtime.call('autoPrint', [true, 'A']);
      await waitFor(() => device.submitted.isNotEmpty && state()['printBusy'] == false);
      expect(state()['recoveryJobs'].single['completedSheets'], 0);
      expect(device.submitted, ['A']);
      expect(backend.reported, isEmpty);
    });

    for (final fault in ['Offline, Error', '读取失败']) {
      test('Windows 自动打印短暂$fault，原作业完成后才送下一张', () async {
        backend.status['2'] = backend.status['3'] = 'PRINTED';
        await start();
        device.firstObservation = () async {
          if (fault == '读取失败') throw StateError('probe failed');
          device.states['A'] = fault;
          device.firstObservation = () async {
            expect(device.submitted, ['A']);
            device.states['A'] = 'Normal';
          };
        };
        await runtime.call('autoPrint', [true, 'A']);
        await waitFor(() => backend.reported.isNotEmpty);
        expect(backend.reported.single['status'], 'PRINTED');
        expect(device.submitted, ['A', 'A']);
        expect(device.cancelled, isEmpty);
      });
    }

    for (final fault in ['PaperOut, Offline, Error', 'Offline', '离队', 'Transferred', '读取失败']) {
      test('Windows 自动打印$fault，保留原作业并暂停该队列', () async {
        await start();
        device.firstObservation = () async {
          device.jobs['A']!['status'] = 'Printing';
          if (fault == '离队') {
            device.jobs.clear();
          } else if (fault == 'Transferred') {
            device.jobs['A']!['status'] = fault;
          } else if (fault == '读取失败') {
            device.probeError = StateError('probe failed');
            throw device.probeError!;
          } else {
            device.states['A'] = fault;
          }
        };
        await runtime.call('autoPrint', [true, 'A']);
        await waitFor(() => device.submitted.isNotEmpty &&
            state()['printBusy'] == false && (state()['autoPrinters'] as List).isEmpty);
        expect(state()['recoveryJobs'].single['completedSheets'], 0);
        expect(device.cancelled, isEmpty);
        expect(device.submitted, ['A']);
        expect(backend.reported, isEmpty);
        final trace = await File('${directory.path}/print.log').readAsString();
        if (fault == '读取失败') {
          expect(trace, contains('queue_read_failed'));
          expect(trace, contains(RegExp(r'probeErrors=[1-9]')));
          expect(trace, isNot(contains('probe failed')));
        }
        if (fault == '离队') {
          expect(trace, contains('watch_end decision=unconfirmed'));
          await runtime.call('autoPrint', [true, 'A']);
          await waitFor(() => backend.reported.isNotEmpty);
          expect(state()['autoPrinters'], ['A']);
          expect(device.submitted.skip(1), everyElement('A'));
          expect(state()['recoveryJobs'].single['completedSheets'], 1);
          expect(backend.calls.where((p) => p == '/jobs/1/recover'), hasLength(1));
        }
      });
    }
  }

  Future<void> prepareInterruptedOrder({int stopAt = 1, bool confirmed = false}) async {
    final raw = jsonDecode(await config.readAsString()) as PrintJson;
    (raw['photoPrinters'] as List).removeLast();
    await savePrintJson(config, raw);
    backend.includeCover = true;
    backend.status['3'] = 'PRINTED';
    await start();
    await runtime.call('refreshJobs', []);
    device.stopAtSubmission = stopAt;
    await expectLater(runtime.call('printJobs', [
      ['1'],
    ]), throwsStateError);
    await waitFor(() => state()['printBusy'] == false);
    await clearRuntime();
    if (confirmed) device.jobs['A']!['status'] = 'Complete';
    runtime = create();
    await start();
    if (confirmed) await runtime.call('refreshJobs', []);
    await waitFor(() => state()['printBusy'] == false);
  }

  test('普通单未开启时只领商户单张，不续中断单也不领普通单', () async {
    await prepareInterruptedOrder(confirmed: true);
    device.jobs.clear();
    backend.pauseJob = '3';
    backend.status['3'] = 'QUEUED';
    backend.calls.clear();
    runtime.jobsChanged();
    await waitFor(() => backend.reported.length == 1 && state()['printBusy'] == false);
    expect(backend.reported.single['id'], '3');
    expect(backend.calls, contains('/jobs/claim-priority'));
    expect(backend.calls, isNot(contains('/jobs/1/recover')));
    expect(backend.calls, isNot(contains('/jobs/claim')));
    expect(backend.status['2'], 'QUEUED');
    expect(state()['autoPrint'], isFalse);
  });

  test('商户恢复先打优先单张并暂停，再次恢复先续中断单最后领普通单', () async {
    await prepareInterruptedOrder(confirmed: true);
    device.jobs.clear();
    backend.pauseJob = '3';
    backend.status['3'] = 'QUEUED';
    backend.calls.clear();
    final origin = Uri.parse(backend.base).origin;
    Future<String> resume() {
      final row = runtime.monitorReport('1', origin)!['state']['printers'].first;
      return runtime.resumeQueue('1', row['id'], row['pauseId'], () => true);
    }
    expect(await resume(), 'SUCCESS');
    await waitFor(() => backend.reported.length == 1 && state()['printBusy'] == false);
    expect(backend.reported.single['id'], '3');
    expect(state()['autoPrinters'], isEmpty);
    expect(backend.calls, isNot(contains('/jobs/1/recover')));
    expect(backend.calls, isNot(contains('/jobs/claim')));
    expect(backend.status['2'], 'QUEUED');
    expect(device.submittedKinds, ['COVER', 'ORIGINAL']);
    expect(await resume(), 'SUCCESS');
    await waitFor(() => backend.reported.length == 3);
    expect(backend.reported.map((job) => job['id']), ['3', '1', '2']);
    expect(backend.calls, containsAllInOrder([
      '/jobs/claim-priority', '/jobs/claim-priority', '/jobs/1/recover', '/jobs/claim',
    ]));
  });

  test('历史待核对仅在队列仍忙时拦住其他新单', () async {
    await prepareInterruptedOrder();
    Future<void> printNew() async {
      await runtime.call('printJobs', [
        ['2'],
      ]);
    }

    await expectLater(printNew(), throwsStateError);
    expect(device.submitted, ['A']);
    device.jobs.clear();
    await waitFor(() => state()['printBusy'] == false);
    await printNew();
    expect(backend.reported.single['id'], '2');
    expect(state()['recoveryJobs'], hasLength(1));
  });

  if (Platform.isWindows) {
    test('开启自动打印先续七张再接新单，开头片未确认时不重送也不上报整单完成', () async {
      backend.photoCount = 7;
      await prepareInterruptedOrder();
      device.jobs.clear();
      backend.calls.clear();
      await runtime.call('autoPrint', [true]);
      await waitFor(() => backend.reported.isNotEmpty);
      expect(backend.calls, containsAllInOrder(['/jobs/1/recover', '/jobs/claim']));
      expect(device.submittedKinds, ['COVER', ...List.filled(8, 'ORIGINAL')]);
      expect(backend.reported.single['id'], '2');
      expect(backend.progressCounts, isEmpty);
      expect(state()['recoveryJobs'].single['completedSheets'], 7);
      expect(state()['recoveryJobs'].single['needsCorrection'], isTrue);
      await runtime.call('autoPrint', [false]);
      await waitFor(() => state()['printBusy'] == false);
      backend.calls.clear();
      await runtime.call('autoPrint', [true]);
      await waitFor(() => backend.calls.contains('/jobs/claim'));
      expect(backend.calls, isNot(contains('/jobs/1/recover')));
      expect(device.submitted, hasLength(9));
    });
  }

  test('重启后原队列正常五秒，20 张已送 6 张只续 14 张，再领新单', () async {
    backend.photoCount = 19;
    await prepareInterruptedOrder(stopAt: 6, confirmed: true);
    expect(device.submitted, hasLength(6));
    device.jobs.clear();
    final elapsed = Stopwatch()..start();
    await runtime.call('autoPrint', [true]);
    await waitFor(() => state()['recoveryJobs'].single['autoRecovering'] == true);
    await expectLater(
      runtime.call('recoverPrintJob', ['1', [], null]),
      throwsStateError,
    );
    await waitFor(() => backend.calls.contains('/jobs/1/recover'));
    expect(elapsed.elapsedMilliseconds, greaterThanOrEqualTo(5000));
    await waitFor(() => backend.reported.length == 2);
    await runtime.call('autoPrint', [false]);
    await waitFor(() => state()['printBusy'] == false);
    expect(backend.reported.map((r) => r['id']), ['1', '2']);
    expect(backend.reported.first['completedSheets'], 20);
    expect(device.submittedKinds.skip(6), List.filled(14 + 1, 'ORIGINAL'));
    expect(backend.calls.where((p) => p == '/jobs/1/recover'), hasLength(1));
    expect(state()['recoveryJobs'], isEmpty);
  });

  test('中断作业仍在队列或准备续打时关闭自动打印，不重复送打', () async {
    await prepareInterruptedOrder();
    await runtime.call('autoPrint', [true]);
    await waitFor(() => (state()['printerErrors'] as Map).isNotEmpty);
    await runtime.call('autoPrint', [false]);
    await waitFor(() => state()['printBusy'] == false);
    device.jobs.clear();
    await runtime.call('autoPrint', [true]);
    await waitFor(() => state()['recoveryJobs'].single['autoRecovering'] == true);
    await runtime.call('autoPrint', [false]);
    await waitFor(() => state()['printBusy'] == false);
    expect(backend.calls, isNot(contains('/jobs/1/recover')));
    expect(device.submittedKinds, ['COVER']);
    expect(state()['recoveryJobs'], hasLength(1));
  });

  test('中断单直接标记出齐，包含尚未送打的照片且不追加打印', () async {
    await start();
    await runtime.call('refreshJobs', []);
    device.stopAtSubmission = 1;
    await expectLater(
      runtime.call('printJobs', [
        ['1'],
      ]),
      throwsA(isA<StateError>()),
    );
    await waitFor(
      () => state()['listBusy'] == false && state()['printBusy'] == false,
    );
    // 刷新列表会触发后台核对，此时仍持有写入锁，但不能显示为出纸。
    await runtime.call('refreshJobs', []);
    expect(state()['printBusy'], isTrue);
    expect(state()['pollingForJobs'], isTrue);
    await waitFor(() => state()['printBusy'] == false);
    final attempt = state()['recoveryJobs'].single['attempt'] as int;
    await expectLater(
      runtime.call('confirmInterrupted', [
        {'1': attempt + 1},
      ]),
      throwsA(isA<StateError>()),
    );
    expect(backend.reported, isEmpty);
    await waitFor(() => state()['printBusy'] == false);
    backend.status['1'] = 'UNKNOWN';
    await runtime.call('confirmInterrupted', [
      {'1': attempt},
    ]);
    expect(backend.status['1'], 'PRINTED');
    expect(backend.reported.single['completedSheets'], 2);
    expect(state()['recoveryJobs'], isEmpty);
    expect(device.submitted, ['A']);
  });

  test('中断单人工确认后回写断网，保留整单结果并在刷新时重试', () async {
    await start();
    await runtime.call('refreshJobs', []);
    device.stopAtSubmission = 1;
    await expectLater(
      runtime.call('printJobs', [
        ['1'],
      ]),
      throwsA(isA<StateError>()),
    );
    await waitFor(
      () => state()['listBusy'] == false && state()['printBusy'] == false,
    );
    backend.rejectResult = true;
    await expectLater(
      runtime.call('confirmInterrupted', [
        {'1': state()['recoveryJobs'].single['attempt']},
      ]),
      throwsA(isA<StateError>()),
    );
    await waitFor(() => state()['printBusy'] == false);
    expect(state()['recoveryJobs'].single['completedSheets'], 2);
    expect(backend.reported, isEmpty);
    backend.rejectResult = false;
    await runtime.call('refreshJobs', []);
    await waitFor(() => state()['printBusy'] == false);
    expect(backend.reported.single['status'], 'PRINTED');
    expect(state()['recoveryJobs'], isEmpty);
    expect(device.submitted, ['A']);
  });

  for (final selection in const [<int>[], [0]]) {
    test('取消尚未送打的照片，仅补印 ${selection.length} 张', () async {
      await start();
      await runtime.call('refreshJobs', []);
      device.stopAtSubmission = 1;
      await expectLater(
        runtime.call('printJobs', [
          ['1'],
        ]),
        throwsA(isA<StateError>()),
      );
      await waitFor(
        () => state()['listBusy'] == false && state()['printBusy'] == false,
      );
      final review = await runtime.call('recoveryDetails', ['1']) as PrintJson;
      expect((review['sheets'] as List).last['state'], 'READY');
      device.jobs.remove('A');
      await runtime.call('recoverPrintJob', [
        '1',
        selection,
        selection.isEmpty ? null : 'B',
      ]);
      expect(device.submitted, ['A', if (selection.isNotEmpty) 'B']);
      expect(backend.reported.single['completedSheets'], 2);
    });
  }

  test('跨设备续打保留原队列进度，活动作业阻止重复送打', () async {
    await start();
    await runtime.call('refreshJobs', []);
    device.stopAtSubmission = 2;
    await expectLater(
      runtime.call('printJobs', [
        ['1'],
      ]),
      throwsA(isA<StateError>()),
    );
    await waitFor(
      () => state()['listBusy'] == false && state()['printBusy'] == false,
    );
    final review = await runtime.call('recoveryDetails', ['1']) as PrintJson;
    expect(review['completedSheets'], 1);
    expect((review['sheets'] as List).last['state'], 'UNCERTAIN');
    await expectLater(
      runtime.call('recoverPrintJob', [
        '1',
        [1],
        'B',
      ]),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          contains('系统打印队列'),
        ),
      ),
    );
    await waitFor(
      () => state()['listBusy'] == false && state()['printBusy'] == false,
    );
    expect(device.submitted, ['A', 'A']);
    device.jobs.remove('A');
    await runtime.call('recoverPrintJob', [
      '1',
      [1],
      'B',
    ]);
    expect(device.submitted, ['A', 'A', 'B']);
    expect(backend.reported.single['completedSheets'], 2);
    await runtime.call('queryJobs', [
      {'printStatus': 'PRINTED'},
    ]);
    final locations =
        (state()['jobPage']['list'] as List).single['pickupLocations'];
    expect(locations, [
      {'printer': 'A', 'location': 'A 取片', 'sheets': 1},
      {'printer': 'B', 'location': 'B 取片', 'sheets': 1},
    ]);
  });

  test('读取旧版 Node 的未确认作业、待回写结果和取片位置', () async {
    final root = Directory(p.join(directory.path, '.runtime'));
    const base = 'http://127.0.0.1:9000/api/operation';
    // SHA-256 of the old Node JSON.stringify([base, profile]) scope.
    const scope =
        '7d61ec57b79a189cd1beb1e98e6d6caa42dc12b711f452612b9a86382c31c707';
    final recoveryPath = p.join(root.path, 'print-recovery', scope);
    final pickupLocations = Directory(p.join(recoveryPath, 'pickup-locations'));
    await pickupLocations.create(recursive: true);
    await File(p.join(recoveryPath, '1.json')).writeAsString('''
{"version":1,"id":"1","attempt":1,"assignedPrinter":"A","sheets":[
  {"kind":"ORIGINAL","fileUrl":"/print-agents/jobs/1/files/PHOTO/1",
   "state":"UNCERTAIN","printer":"A","location":"A 取片",
   "documentName":"lvpai-one","spoolId":12}
]}
''');
    await File(p.join(recoveryPath, '2.json')).writeAsString('''
{"version":1,"id":"2","attempt":2,"assignedPrinter":"A","sheets":[
  {"kind":"ORIGINAL","fileUrl":"/print-agents/jobs/2/files/PHOTO/1",
   "state":"DONE","printer":"A","location":"A 取片",
   "documentName":"lvpai-two","spoolId":13}
],"result":{"attempt":2,"status":"PRINTED","completedSheets":1}}
''');
    await File(p.join(pickupLocations.path, '2.json')).writeAsString(
      '{"attempt":2,"locations":[{"printer":"A","location":"A 取片","sheets":1}]}',
    );
    final store = NativePrintStore(root, base, profile);
    await store.load();
    expect(store.error, isNull);
    expect(store.records['1']?['sheets'], [
      {
        'kind': 'ORIGINAL',
        'fileUrl': '/print-agents/jobs/1/files/PHOTO/1',
        'state': 'UNCERTAIN',
        'printer': 'A',
        'location': 'A 取片',
        'documentName': 'lvpai-one',
        'spoolId': 12,
      },
    ]);
    expect(store.records['2']?['result'], {
      'attempt': 2,
      'status': 'PRINTED',
      'completedSheets': 1,
    });
    expect(await store.locations('2', 2), [
      {'printer': 'A', 'location': 'A 取片', 'sheets': 1},
    ]);
    expect(await store.locations('2', 1), isNull);
  });

  test('商户调配后桌面端拒绝旧改名和删除命令，保留本机档案', () async {
    await start();
    await expectLater(runtime.call('renamePrintPoint', [
      {'id': profile, 'location': '南厅'},
    ]), throwsStateError);
    expect(backend.calls, isNot(contains('/point/rename')));
    await expectLater(runtime.call('deletePrintPoint', [
      {'id': 'other', 'pointId': '1'},
    ]), throwsStateError);
    expect(backend.calls, isNot(contains('/point/delete')));
    await expectLater(runtime.call('deletePrintPoint', [
      {'id': profile, 'pointId': '1'},
    ]), throwsStateError);
    expect(backend.calls, isNot(contains('/point/delete')));
    expect(snapshot['configured'], isTrue);
    expect(jsonDecode(await config.readAsString())['scenicProfiles'].single['id'], profile);
  });

  test('绑定清单仅使用本机获准的设备凭据，不切换档案', () async {
    await start();
    final result = await runtime.call('getPointBinding', [profile]);
    expect(result['location'], '东厅');
    await expectLater(runtime.call('getPointBinding', ['other']), throwsStateError);
    expect(snapshot['config']['activeScenicProfileId'], profile);
  });

  test('同一景区可独立激活两个取片点，重复刷新不覆盖其他点', () async {
    const second = '00000000-0000-4000-8000-000000000002';
    final secret = 'b' * 64;
    backend.secondToken = secret;
    await start();
    for (var i = 0; i < 2; i++) {
      await runtime.call('installPrintAuthorization', [
        {'id': second, 'token': secret, 'scenicId': '1'},
      ]);
    }
    expect(snapshot['config']['activeScenicProfileId'], second);
    final text = await config.readAsString();
    expect(text, isNot(contains(secret)));
    final saved = jsonDecode(text) as PrintJson;
    expect((saved['scenicProfiles'] as List).map((p) => p['id']), [
      profile,
      second,
    ]);
    expect((await runtime.call('getPointBinding', [profile]))['id'], '1');
    expect((await runtime.call('getPointBinding', [second]))['id'], '2');
    await runtime.call('activateScenicProfile', [
      {'id': profile},
    ]);
    expect(snapshot['config']['activeScenicProfileId'], profile);
  });

  test('Dart 首次开通授权保存系统打印配置且不落盘凭据', () async {
    await config.delete();
    await start();
    expect(snapshot['configured'], isFalse);
    await runtime.call('installPrintAuthorization', [
      {'id': profile, 'token': token, 'scenicId': '1'},
    ]);
    expect(snapshot['configured'], isTrue);
    final text = await config.readAsString();
    expect(text, isNot(contains(token)));
    final saved = jsonDecode(text) as PrintJson;
    expect(saved['activeScenicProfileId'], profile);
    expect(saved.containsKey('command'), isFalse);
    expect(saved.containsKey('statusCommand'), isFalse);
    expect(saved['autoPrint'], isFalse);
  });

  test('升级时识别旧版内置送打和状态命令', () async {
    final raw = jsonDecode(await config.readAsString()) as PrintJson;
    await savePrintJson(config, {
      ...raw,
      'command': [
        if (Platform.isWindows) ...[
          'powershell.exe',
          '-NoProfile',
          '-ExecutionPolicy',
          'Bypass',
          '-File',
          '{scriptDir}/print-image.ps1',
        ] else ...[
          '/bin/bash',
          '{scriptDir}/print-image-mac.sh',
        ],
        '-File',
        '{file}',
        '-Printer',
        '{printer}',
        '-Copies',
        '{copies}',
        '-Kind',
        '{kind}',
      ],
      'statusCommand': Platform.isWindows
          ? [
              'powershell.exe',
              '-NoProfile',
              '-ExecutionPolicy',
              'Bypass',
              '-File',
              '{scriptDir}/printer-status.ps1',
              '-Printer',
              '{printer}',
            ]
          : [
              '{node}',
              '{scriptDir}/../src/mac-printer.js',
              '{printer}',
              '{jobId}',
            ],
    });
    await start();
    expect(snapshot['config']['legacyExternalCommands'], isFalse);
    expect(snapshot['config']['printer'], 'A');
    await runtime.call('saveConfig', [<String, dynamic>{}]);
    final updated = jsonDecode(await config.readAsString()) as PrintJson;
    expect(updated.containsKey('command'), isFalse);
    expect(updated.containsKey('statusCommand'), isFalse);
  }, skip: !(Platform.isWindows || Platform.isMacOS));

  test('旧版自定义命令报错并可切换到系统队列，保留门店配置', () async {
    final raw = jsonDecode(await config.readAsString()) as PrintJson;
    await savePrintJson(config, {
      ...raw,
      'command': ['custom-external-print'],
      'statusCommand': ['{node}', 'custom-status'],
    });
    await start();
    expect(snapshot['config']['legacyExternalCommands'], isTrue);
    await expectLater(runtime.call('autoPrint', [true]), throwsStateError);
    expect(device.submitted, isEmpty);
    await runtime.call('saveConfig', [
      {'useSystemPrinting': true},
    ]);
    expect(snapshot['config']['legacyExternalCommands'], isFalse);
    final updated = jsonDecode(await config.readAsString()) as PrintJson;
    expect(updated['photoPrinters'], raw['photoPrinters']);
    expect(updated['scenicProfiles'], raw['scenicProfiles']);
    expect(updated.containsKey('command'), isFalse);
    expect(updated.containsKey('statusCommand'), isFalse);
  });

  test('允许接管同 PID 的 Dart 残留锁，保留仍在使用的旧版锁', () async {
    final root = Directory(p.join(directory.path, '.runtime'));
    await root.create();
    final marker = File(p.join(root.path, 'print-desktop.lock'));
    final guard = File(p.join(root.path, 'print-desktop.takeover'));
    const old = '2026-12-07T01:02:03Z';
    await marker.writeAsString('$pid\n$old\nDart\n');
    await guard.writeAsString('$pid\n$old\nDart\n');
    final first = NativePrintLock(root);
    await first.acquire();
    try {
      expect(await guard.exists(), isFalse);
      expect(await marker.readAsString(), isNot(contains(old)));
      await expectLater(
        NativePrintLock(root).acquire(),
        throwsA(isA<PrintLockOccupied>()),
      );
    } finally {
      await first.release();
    }
    await marker.writeAsString('$pid\n$old\n');
    await expectLater(
      NativePrintLock(root).acquire(),
      throwsA(isA<PrintLockOccupied>()),
    );
    expect(await marker.readAsString(), contains(old));
  });

  test('连续竞争打印锁仍识别占用，原实例释放后可以重新取得', () async {
    final root = Directory(p.join(directory.path, '.runtime'));
    final first = NativePrintLock(root);
    final second = NativePrintLock(root);
    await first.acquire();
    try {
      for (var i = 0; i < 64; i++) {
        await expectLater(second.acquire(), throwsA(isA<PrintLockOccupied>()));
      }
    } finally {
      await first.release();
    }
    await second.acquire();
    await second.release();
  });

  test('租约文件路径被目录占用时保留存储错误', () async {
    final root = Directory(p.join(directory.path, '.runtime'));
    await Directory(p.join(root.path, 'dart-print.lease')).create(recursive: true);
    await expectLater(
      NativePrintLock(root).acquire(),
      throwsA(isA<FileSystemException>()),
    );
  });

  test('已有活动锁时拒绝启动第二内核', () async {
    await start();
    final other = create();
    await expectLater(
      other.start({profile: token}, null),
      throwsA(isA<StateError>()),
    );
  });

  test('打印锁被占用时可查单和预览，关闭查看器不会释放原内核的锁', () async {
    await start();
    final root = Directory(p.join(directory.path, '.runtime'));
    final lock = File(p.join(root.path, 'print-desktop.lock'));
    final heldBy = await lock.readAsString();
    final saved = await config.readAsString();
    final viewer = NativePrintRuntime(
      configFile: config,
      base: backend.base,
      devices: device,
      readOnly: true,
      onSnapshot: (_) {},
      onZipProgress: (_, _, _) {},
    );
    await viewer.start(
      {profile: token},
      {'token': 'staff-token', 'scenicId': '1'},
    );
    try {
      final pending = await viewer.call('queryJobs', [
        {'printStatus': 'UNPRINTED'},
      ]);
      expect(pending['state']['jobPage']['total'], 3);
      final preview = await viewer.call('previewJob', ['1']);
      expect(preview['id'], '1');
      backend.status['1'] = 'PRINTED';
      final history = await viewer.call('queryJobs', [
        {'printStatus': 'PRINTED'},
      ]);
      expect(history['state']['jobPage']['total'], 1);
      await expectLater(viewer.call('autoPrint', [true]), throwsStateError);
      await expectLater(
        viewer.call('printJobs', [
          ['2'],
        ]),
        throwsStateError,
      );
      await expectLater(
        viewer.call('recoverPrintJob', ['2', []]),
        throwsStateError,
      );
      expect(device.submitted, isEmpty);
    } finally {
      await viewer.close();
    }
    expect(await lock.readAsString(), heldBy);
    expect(await config.readAsString(), saved);
  });
}
