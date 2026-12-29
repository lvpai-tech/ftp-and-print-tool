import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:lvpai_ftp_client/printing/native/cups.dart';
import 'package:lvpai_ftp_client/printing/native/print_devices.dart';
import 'package:lvpai_ftp_client/printing/native/macos_pdf.dart';
import 'package:lvpai_ftp_client/printing/native/macos_zenpert.dart';
import 'package:lvpai_ftp_client/printing/pickup_cards/layout.dart';

class _QueueDevices extends NativePrintDevices {
  _QueueDevices(this._queue);
  final PrintCups _queue;
  @override
  PrintCups get cups => _queue;
}

void main() {
  test('仅 L8050 独立通信异常可凭同队列近期成功及连接复查恢复', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    var reachable = false;
    var checks = 0;
    var historyReads = 0;
    final cups = PrintCups(
      connectionFactory: (_, _, _) =>
          Socket.startConnect(server.address, server.port),
      checkPort: (host) async {
        expect(host, 'printer.local');
        checks++;
        return reachable;
      },
    );
    var state = 3;
    var accept = true;
    var reason = PrintCups.communicationCode;
    var model = 'EPSON L8050 Series';
    var uri = 'socket://printer.local:9100';
    var jobState = 9;
    var jobReason = 'job-completed-successfully';
    var active = false;
    var extra = false;
    var absent = false;
    var age = 15;
    var historyError = false;
    var latest = 47;
    var submissions = 0;
    server.listen((request) async {
      final bytes = (await request.fold(
        BytesBuilder(),
        (b, data) => b..add(data),
      )).takeBytes();
      final op = ByteData.sublistView(bytes).getUint16(2);
      final text = utf8.decode(bytes, allowMalformed: true);
      final history = op == 10 && !text.contains('not-completed');
      if (op == 2) {
        submissions++;
        request.response.add(_reply(0, 2, 0x21, 'job-id', [0, 0, 0, 48]));
        await request.response.close();
        return;
      }
      expect(op, isIn([9, 10, 11]));
      expect(request.uri.path, '/printers/epson');
      if (history) {
        historyReads++;
        expect(text, contains('completed'));
        expect(text, contains('limit'));
        expect(text, isNot(contains('job-name')));
      }
      final seconds = DateTime.now().millisecondsSinceEpoch ~/ 1000 - age;
      request.response.add(
        op == 11
            ? _replyAttributes(0, 4, [
                (0x23, 'printer-state', [0, 0, 0, state]),
                (0x44, 'printer-state-reasons', utf8.encode(reason)),
                if (extra) (0x44, '', utf8.encode('media-jam-error')),
                (0x22, 'printer-is-accepting-jobs', [accept ? 1 : 0]),
                (0x41, 'printer-make-and-model', utf8.encode(model)),
                (0x45, 'device-uri', utf8.encode(uri)),
              ])
            : history && historyError
            ? _replyAttributes(0x500, 1, [])
            : absent || (op == 10 && !history && !active)
            ? _replyAttributes(op == 9 ? 0x406 : 0, 1, [])
            : _replyAttributes(0, 2, [
                (0x21, 'job-id', [0, 0, 0, latest]),
                (0x23, 'job-state', [0, 0, 0, jobState]),
                (0x44, 'job-state-reasons', utf8.encode(jobReason)),
                (
                  0x21,
                  'time-at-completed',
                  (ByteData(4)..setInt32(0, seconds)).buffer.asUint8List(),
                ),
              ]),
      );
      await request.response.close();
    });
    Future<String> read([int? id]) async {
      final raw = await cups.probe('epson', id);
      expect(raw.toString(), isNot(contains('printer.local')));
      return raw['printerStatus'] as String;
    }

    reason = 'none';
    expect(await read(), 'Idle');
    reason = 'vendor-error';
    expect(await read(), 'Error');
    reason = PrintCups.communicationCode;
    model = 'Other';
    expect(await read(), 'Error');
    model = 'EPSON L8050 Series';
    extra = true;
    expect(await read(), contains('PaperJam'));
    extra = false;
    accept = false;
    expect(await read(), contains('RejectingJobs'));
    accept = true;
    state = 5;
    expect(await read(), 'Error');
    state = 4;
    expect(await read(), contains('EpsonCommunication'));
    state = 3;
    active = true;
    expect(await read(), 'EpsonCommunication');
    active = false;
    expect(historyReads, 0);
    expect(await read(), 'EpsonCommunication');
    reachable = true;
    final recovered = await cups.probe('epson', null);
    expect(recovered['printerStatus'], 'Idle');
    expect(NativePrintDevices.describe(recovered), {
      'status': 'ready',
      'reasonCode': PrintCups.communicationCode,
      'reason': '通信警告',
    });
    historyError = true;
    expect(await read(), 'EpsonCommunication');
    historyError = false;
    age = 301;
    expect(await read(), 'EpsonCommunication');
    age = 1;
    for (final bad in [
      'queued-in-device',
      'job-completed-with-errors',
      'job-completed-with-warnings',
    ]) {
      jobReason = bad;
      expect(await read(), 'EpsonCommunication');
    }
    jobReason = 'none';
    for (final bad in [7, 8, 5]) {
      jobState = bad;
      expect(await read(), 'EpsonCommunication');
    }
    expect(await read(47), 'Printing');
    jobState = 9;
    expect(await read(47), 'Idle');
    jobReason = 'job-completed-with-warnings';
    expect(await read(47), 'EpsonCommunication');
    jobReason = 'queued-in-device';
    expect(await read(47), 'EpsonCommunication');
    absent = true;
    expect(await read(47), 'EpsonCommunication');
    expect(await read(), 'EpsonCommunication');
    absent = false;
    jobReason = 'none';
    expect(checks, 2);
    uri = 'dnssd://EPSON._pdl-datastream._tcp.local./';
    expect(await read(), 'EpsonCommunication');
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    age = 0;
    expect(await read(), 'Idle');
    expect(checks, 2);
    expect(submissions, 0);
    final scratch = await Directory.systemTemp.createTemp('cups-recovery-');
    addTearDown(() => scratch.delete(recursive: true));
    final page = await File('${scratch.path}/test.pdf')
        .writeAsString('%PDF-test');
    expect(
      await cups.submit(
        'epson',
        page,
        'test',
        media: '4x6',
        format: 'application/pdf',
      ),
      48,
    );
    uri = 'socket://printer.local:9100';
    // History still shows the preceding success. Do not release another sheet.
    expect(await read(), 'EpsonCommunication');
    latest = 48;
    expect(await read(), 'Idle');
    expect(submissions, 1);
  });

  test('CUPS 枚举本机队列，通过 IPP 送打并读取真实响应的作业号', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final scratch = await Directory.systemTemp.createTemp('lvpai-cups-test-');
    addTearDown(() => scratch.delete(recursive: true));
    final file = await File('${scratch.path}/page.pdf')
        .writeAsString('%PDF-fixture');
    final requests = <(String, Uint8List)>[];
    var printStatus = 0;
    var paperName = 'om_card_54x90mm';
    int? rejected;
    var jobState = 9;
    var jobReason = 'none';
    var jobCode = 0;
    var printerState = 3;
    var reasons = 'none';
    var accepting = true;
    var reportJobResolution = true;
    server.listen((request) async {
      final bytes = BytesBuilder();
      await for (final chunk in request) {
        bytes.add(chunk);
      }
      final data = bytes.takeBytes();
      requests.add((request.uri.path, data));
      final operation = ByteData.sublistView(data).getUint16(2);
      final reply = switch (operation) {
        0x4002 => _replyAttributes(0, 4, [
          (0x42, 'printer-name', utf8.encode('cards')),
          (0x41, 'printer-info', utf8.encode('取片卡队列')),
          (0x41, 'printer-location', utf8.encode('前台')),
          (0x41, 'printer-make-and-model', utf8.encode('EPSON L8050 Series')),
        ]),
        0x000b
            when utf8
                .decode(data, allowMalformed: true)
                .contains('printer-resolution-supported') =>
          _replyAttributes(0, 4, [
            (0x41, 'printer-make-and-model', utf8.encode('EPSON L8050 Series')),
            (0x44, 'media-type-supported', utf8.encode('13')),
            (0x23, 'print-quality-supported', [0, 0, 0, 5]),
            (
              0x32,
              'printer-resolution-default',
              [0, 0, 1, 104, 0, 0, 1, 104, 3],
            ),
            (
              0x32,
              'printer-resolution-supported',
              [0, 0, 2, 208, 0, 0, 2, 208, 3],
            ),
          ]),
        0x000b when utf8.decode(data).contains('printer-state') =>
          _replyAttributes(0, 4, [
            (0x23, 'printer-state', [0, 0, 0, printerState]),
            (0x44, 'printer-state-reasons', utf8.encode(reasons)),
            (0x22, 'printer-is-accepting-jobs', [accepting ? 1 : 0]),
          ]),
        0x000b => _reply(0, 4, 0x44, 'media-supported', utf8.encode(paperName)),
        2 when rejected != null => _reply(rejected, 2, 0x21, 'job-id', [
          0,
          0,
          0,
          0,
        ]),
        2 => _reply(printStatus, 2, 0x21, 'job-id', [0, 0, 0, 47]),
        10 => _replyAttributes(0, 1, []),
        9 => _replyAttributes(jobCode, 2, [
          (0x21, 'job-id', [0, 0, 0, 47]),
          (0x23, 'job-state', [0, 0, 0, jobState]),
          (0x44, 'job-state-reasons', utf8.encode(jobReason)),
          if (reportJobResolution)
            (0x32, 'printer-resolution', [0, 0, 2, 208, 0, 0, 1, 104, 3]),
        ]),
        _ => throw StateError('意外 IPP 操作 $operation'),
      };
      request.response.add(reply);
      await request.response.close();
    });
    final cups = PrintCups(
      connectionFactory: (_, _, _) =>
          Socket.startConnect(server.address, server.port),
    );
    expect(await cups.list(), ['cards']);
    expect(await cups.listDetailed(), [
      {
        'Name': 'cards',
        'Description': '取片卡队列',
        'Location': '前台',
        'DriverName': 'EPSON L8050 Series',
      },
    ]);
    final media = await cups.pickupMedia('cards', 54, 90);
    expect(media, 'om_card_54x90mm');
    Future<int> send() => cups.submit(
      'cards',
      file,
      '取片卡样张',
      media: media!,
      format: 'application/pdf',
    );
    expect(await send(), 47);
    expect(requests.map((request) => request.$1), [
      '/',
      '/',
      '/printers/cards',
      '/printers/cards',
    ]);
    final submitted = utf8.decode(requests.last.$2, allowMalformed: true);
    expect(submitted, contains('ipp-attribute-fidelity'));
    expect(submitted, contains('om_card_54x90mm'));
    expect(submitted, contains('取片卡样张'));
    expect(submitted, endsWith('%PDF-fixture'));
    expect(submitted, isNot(contains('EPIJ_Qual')));
    expect(submitted, isNot(contains('printer-resolution')));
    expect(submitted, isNot(contains('orientation-requested')));
    expect(submitted, contains('print-scaling\u0000\u0004none'));
    rejected = 0x040b;
    await expectLater(send(), throwsA(isA<CupsPrintRejected>()));
    expect(requests, hasLength(5));
    rejected = null;
    for (final name in ['A4', 'iso_a4_210x297mm']) {
      paperName = name;
      final a4 = await cups.pickupMedia('cards', 210, 297);
      expect(a4, name);
      expect(
        await cups.submit(
          'cards',
          file,
          '贴纸',
          media: a4!,
          format: 'application/pdf',
        ),
        47,
      );
      final job = utf8.decode(requests.last.$2, allowMalformed: true);
      expect(job, contains(name));
      expect(job, contains('print-scaling\u0000\u0004none'));
      expect(job, contains('ipp-attribute-fidelity'));
    }
    printStatus = 1; // successful-ok-ignored-or-substituted-attributes
    await expectLater(
      cups.submit(
        'cards',
        file,
        '贴纸',
        media: paperName,
        format: 'application/pdf',
      ),
      throwsStateError,
    );
    printStatus = 0;
    paperName = 'iso_a4_borderless_210x297mm';
    expect(await cups.pickupMedia('cards', 210, 297), isNull);
    paperName = 'A4.NMgn';
    expect(await cups.pickupMedia('cards', 210, 297), isNull);
    paperName = 'om_card_54x90mm';
    expect(await cups.pickupMedia('cards', 300, 300), isNull);
    expect(await cups.photoCapabilities('cards'), {
      'defaultResolution': '360 x 360',
      'resolutions': ['720 x 720'],
      'high': true,
      'driverName': 'EPSON L8050 Series',
      'photoOptions': {
        'media': ['13'],
        'quality': ['5'],
        'bidirectional': ['0', '1'],
        'resolution': ['720 x 720'],
      },
      'epsonPhotoPreset': true,
    });
    expect(
      utf8.decode(requests.last.$2),
      contains('printer-resolution-default'),
    );
    expect(
      (await cups.probe('cards', 47))['jobs'].single['resolution'],
      '720 x 360',
    );
    rejected = 0x0506;
    await expectLater(
      send(),
      throwsA(
        isA<CupsPrintRejected>().having(
          (error) => error.message,
          'message',
          'CUPS 队列拒收作业',
        ),
      ),
    );
    rejected = null;
    reportJobResolution = false;
    expect((await cups.probe('cards', 47))['jobs'].single, {
      'id': 47,
      'documentName': '',
      'status': 'Complete',
    });
    expect(
      await cups.submit(
        'cards',
        file,
        '照片样张',
        media: 'na_index-4x6_4x6in',
        format: 'image/jpeg',
        orientation: 3,
        epsonPhotoPreset: true,
      ),
      47,
    );
    final photoJob = utf8.decode(requests.last.$2, allowMalformed: true);
    expect(
      await cups.submit(
        'cards',
        file,
        '自定义参数',
        media: 'na_index-4x6_4x6in',
        format: 'image/jpeg',
        orientation: 3,
        photoOptions: {
          'media': '13',
          'bidirectional': '0',
          'resolution': '720 x 720',
        },
        epsonDriver: true,
      ),
      47,
    );
    final custom = utf8.decode(requests.last.$2, allowMalformed: true);
    expect(custom, contains('EPIJ_Medi\u0000\u000213'));
    expect(custom, contains('EPIJ_OPT_Bi_D\u0000\u00010'));
    expect(custom, contains('Resolution\u0000\u000a720x720dpi'));
    expect(custom, contains('printer-resolution'));
    expect(custom, isNot(contains('print-quality')));
    expect(photoJob, isNot(contains('printer-resolution')));
    expect(photoJob, contains('print-scaling\u0000\u0003fit'));
    for (final option in [
      'print-quality\u0000\u0004\u0000\u0000\u0000\u0005',
      'EPIJ_Medi\u0000\u000213',
      'EPIJ_Qual\u0000\u0003306',
      'EPIJ_OPT_Bi_D\u0000\u00011',
    ]) {
      expect(photoJob, contains(option));
    }
    final devices = _QueueDevices(cups);
    for (final (state, reason, expected) in [
      (3, 'none', 'Pending'),
      (4, 'job-hold-until-specified', 'Paused'),
      (5, 'none', 'Processing'),
      (6, 'printer-stopped', 'Blocked'),
      (7, 'job-canceled-by-user', 'Deleted'),
      (8, 'aborted-by-system', 'Aborted, Error'),
      (9, 'queued-in-device', 'Unconfirmed'),
      (9, 'job-completed-successfully', 'Complete'),
      (9, 'job-completed-with-errors', 'Aborted, Error'),
    ]) {
      jobState = state;
      jobReason = reason;
      final jobs = (await cups.probe('cards', 47))['jobs'] as List;
      expect(jobs.single['status'], expected);
      final feedback = await devices.cupsJobStatus('cards', 47);
      expect(feedback, switch (expected) {
        'Pending' => '等待打印',
        'Processing' => '正在打印',
        'Complete' => '系统队列已完成，请核对出纸',
        'Aborted, Error' => '异常终止、故障',
        _ => NativePrintDevices.jobFaults[expected],
      });
    }
    await expectLater(cups.probe('cards', 48), throwsStateError);
    for (jobCode in [0x406, 0x407]) {
      expect((await cups.probe('cards', 47))['jobs'], isEmpty);
      expect(await devices.cupsJobStatus('cards', 47), contains('查不到该任务'));
    }
    for (final (state, reason, accepts, flags) in [
      (5, 'media-jam-error', true, 'PaperJam'),
      (4, 'media-empty-warning', true, 'PaperOut, Printing'),
      (5, 'media-needed', true, 'PaperOut'),
      (5, 'cover-open-error', true, 'DoorOpen'),
      (3, 'offline-error', true, 'Offline'),
      (5, 'paused', true, 'Paused'),
      (3, 'none', false, 'RejectingJobs'),
      (5, 'paused', false, 'Paused, RejectingJobs'),
    ]) {
      printerState = state;
      reasons = reason;
      accepting = accepts;
      expect((await cups.probe('cards', null))['printerStatus'], flags);
    }
  });

  test('CUPS 活动作业超过 50 条保留时间和连接类型，隐藏设备地址', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final cups = PrintCups(
      connectionFactory: (_, _, _) =>
          Socket.startConnect(server.address, server.port),
    );
    var uri = 'ipps://example.invalid:631/printers/private';
    var queueRequest = '';
    var deviceRequest = '';
    server.listen((request) async {
      final data = await request.fold<BytesBuilder>(
        BytesBuilder(),
        (buf, bytes) => buf..add(bytes),
      );
      final bytes = data.takeBytes();
      if (ByteData.sublistView(bytes).getUint16(2) == 0x0b) {
        deviceRequest = utf8.decode(bytes);
        request.response.add(
          _replyAttributes(0, 4, [
            (0x23, 'printer-state', [0, 0, 0, 4]),
            (0x44, 'printer-state-reasons', utf8.encode('none')),
            (0x22, 'printer-is-accepting-jobs', [1]),
            (0x41, 'printer-make-and-model', utf8.encode('EPSON L8050 Series')),
            (0x45, 'device-uri', utf8.encode(uri)),
          ]),
        );
      } else {
        queueRequest = utf8.decode(bytes);
        final reply = <int>[1, 1, 0, 0, 0, 0, 0, 1];
        for (var id = 1; id <= 61; id++) {
          final group = _replyAttributes(0, 2, [
            (0x21, 'job-id', [0, 0, 0, id]),
            (0x23, 'job-state', [0, 0, 0, 3]),
            (0x44, 'job-state-reasons', utf8.encode('none')),
            if (id != 2)
              (
                0x21,
                'time-at-creation',
                id == 3 ? [0, 0, 0, 0] : [0x65, 0x53, 0xf1, 0],
              ),
          ]);
          reply.addAll(group.sublist(8, group.length - 1));
        }
        request.response.add([...reply, 3]);
      }
      await request.response.close();
    });
    final status = await cups.probe('cards', null);
    expect(queueRequest, isNot(contains('limit')));
    expect(queueRequest, contains('not-completed'));
    expect(queueRequest, contains('time-at-creation'));
    expect(deviceRequest, contains('device-uri'));
    expect(deviceRequest, contains('printer-make-and-model'));
    expect(status['driver'], 'EPSON L8050 Series');
    expect(status['portType'], 'IPPS');
    expect(status.toString(), isNot(contains('example.invalid')));
    final jobs = status['jobs'] as List;
    expect(jobs, hasLength(61));
    expect(jobs.last['submittedAt'], '2023-11-14T22:13:20.000Z');
    expect(jobs[1]['submittedAt'], isNull);
    expect(jobs[2]['submittedAt'], isNull);
    uri = 'usb://EPSON/device?serial=private';
    expect((await cups.probe('cards', null))['portType'], 'USB');
    uri = 'other://unknown';
    expect((await cups.probe('cards', null))['portType'], isNull);
  });

  test('macOS 取片卡核对每一页的纸面和裁切尺寸', () async {
    final scratch = await Directory.systemTemp.createTemp('lvpai-pickup-pdf-');
    addTearDown(() => scratch.delete(recursive: true));
    final path = '${scratch.path}/cards.pdf';
    final file = File(path);
    const card = '/MediaBox [0 0 226.772 340.157]';
    await file.writeAsString(_pdf([card, card]));
    expect(macPickupPdfMatches(path, const PickupPaper(80, 120)), isTrue);
    expect(macPickupPdfMatches(path, PickupPaper.legacy), isFalse);
    await file.writeAsString(_pdf([card, '/MediaBox [0 0 595 842]']));
    expect(macPickupPdfMatches(path, const PickupPaper(80, 120)), isFalse);
    await file.writeAsString(_pdf(['$card /CropBox [0 0 200 310]']));
    expect(macPickupPdfMatches(path, const PickupPaper(80, 120)), isFalse);
    await file.writeAsString(
      _pdf(['/MediaBox [0 0 340.157 226.772] /Rotate 90']),
    );
    expect(macPickupPdfMatches(path, const PickupPaper(80, 120)), isTrue);
  }, skip: !Platform.isMacOS);

  test('Zenpert 位图按纸面坐标渲染，白底黑字', () async {
    final scratch = await Directory.systemTemp.createTemp(
      'lvpai-zenpert-test-',
    );
    addTearDown(() => scratch.delete(recursive: true));
    final pdf = File('${scratch.path}/card.pdf');
    final job = File('${scratch.path}/card.tspl');
    const page = '/MediaBox [0 0 226.772 340.157] /Contents 4 0 R';
    await pdf.writeAsString(_pdf([page], drawing: '0 g 28 280 18 18 re f'));
    writeMacZenpertJob(pdf.path, job.path, const PickupPaper(80, 120));
    final bytes = await job.readAsBytes();
    final header = ascii.encode(
      'SIZE 80.0 mm,120.0 mm\r\nDIRECTION 1,0\r\n'
      'CLS\r\nBITMAP 0,0,120,1440,0,',
    );
    expect(bytes.take(header.length), orderedEquals(header));
    // PDF lower-left coordinates become 118–194 dots from the left
    // and 178–254 dots from the top.
    expect(bytes[header.length + 200 * 120 + 144 ~/ 8], 0);
    expect(bytes[header.length + 100 * 120 + 144 ~/ 8], 255);
    expect(bytes[header.length + 200 * 120 + 24 ~/ 8], 255);
  }, skip: !Platform.isMacOS);
}

String _pdf(List<String> pageAttributes, {String? drawing}) {
  final pages = pageAttributes.indexed.map((entry) => '${entry.$1 + 3} 0 R');
  final objects = [
    '<< /Type /Catalog /Pages 2 0 R >>',
    '<< /Type /Pages /Count ${pageAttributes.length} /Kids [${pages.join(' ')}] >>',
    for (final attr in pageAttributes) '<< /Type /Page /Parent 2 0 R $attr >>',
    if (drawing != null)
      '<< /Length ${drawing.length} >>\nstream\n$drawing\nendstream',
  ];
  final pdf = StringBuffer('%PDF-1.4\n');
  final offsets = <int>[];
  for (final (index, object) in objects.indexed) {
    offsets.add(pdf.length);
    pdf.write('${index + 1} 0 obj\n$object\nendobj\n');
  }
  final xref = pdf.length;
  pdf
    ..writeln('xref\n0 ${objects.length + 1}\n0000000000 65535 f ')
    ..writeAll(
      offsets.map((value) => '${'$value'.padLeft(10, '0')} 00000 n \n'),
    )
    ..write(
      'trailer\n<< /Size ${objects.length + 1} /Root 1 0 R >>\nstartxref\n$xref\n%%EOF\n',
    );
  return pdf.toString();
}

List<int> _reply(
  int code,
  int group,
  int valueTag,
  String name,
  List<int> value,
) => _replyAttributes(code, group, [(valueTag, name, value)]);

List<int> _replyAttributes(
  int code,
  int group,
  List<(int, String, List<int>)> attributes,
) {
  final bytes = BytesBuilder()
    ..add([1, 1, code >> 8, code & 255, 0, 0, 0, 1, group]);
  for (final (valueTag, name, value) in attributes) {
    bytes
      ..addByte(valueTag)
      ..addByte(0)
      ..addByte(name.length)
      ..add(ascii.encode(name))
      ..addByte(0)
      ..addByte(value.length)
      ..add(value);
  }
  bytes.addByte(3);
  return bytes.takeBytes();
}
