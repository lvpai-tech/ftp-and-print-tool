import 'dart:io';

import 'package:path/path.dart' as p;

import '../pickup_cards/layout.dart';
import 'print_api.dart';
import 'print_devices.dart';
import 'print_store.dart';

/// Local debug queues. Never forward photo or card submissions to the OS.
class SimulatedPrinters extends NativePrintDevices {
  SimulatedPrinters(this.root, {this.delay = const Duration(seconds: 3)});

  final Directory root;
  final Duration delay;
  static const names = ['模拟打印机 A', '模拟打印机 B', '模拟打印机 C'];
  final _jobs = <String, PrintJson>{};
  final _clocks = <String, Stopwatch>{};
  int _sequence = 0;

  Directory _directory(String printer) {
    if (!names.contains(printer)) throw StateError('不是模拟打印机');
    return Directory(p.join(root.path, printer));
  }

  @override
  Future<List<dynamic>> list(bool drivers, {bool pickupUsb = false}) async {
    if (pickupUsb) return [];
    return [
      for (final name in names)
        drivers ? {'Name': name, 'DriverName': '本地模拟'} : name,
    ];
  }

  @override
  Future<PrintJson> windowsPhotoSettings(
    String printer,
    bool legacyHigh,
    Map<String, String>? options, {
    bool validateOnly = false,
  }) async {
    _directory(printer);
    return {'dpiX': 300, 'dpiY': 300};
  }

  @override
  Future<PrintJson> photoResolution(String printer, bool high) =>
      windowsPhotoSettings(printer, high, null);

  @override
  Future<PrintJson> photoCapabilities(String printer) =>
      photoResolution(printer, false);

  @override
  Future<PrintJson> probe(
    PrintJson config,
    String printer, {
    int? id,
    bool capabilities = false,
  }) async {
    final dir = _directory(printer);
    final job = _jobs[printer];
    final clock = _clocks[printer];
    if (clock != null && clock.elapsed >= delay) {
      job!['status'] = 'Complete';
      _clocks.remove(printer);
    }
    final offline = await File(p.join(dir.path, 'offline.txt')).exists();
    return {
      'printer': printer,
      'printerStatus': offline
          ? 'Offline'
          : _clocks.containsKey(printer)
          ? 'Printing'
          : 'Normal',
      'jobs': [
        if (job != null && (id == null || id == job['id'])) {...job},
      ],
      if (capabilities) 'capabilities': await photoCapabilities(printer),
    };
  }

  // 模拟队列只读取本地状态，不查询 macOS 的实体打印机纸型。
  @override
  Future<bool> photoQueueReady(PrintJson config, String printer) async =>
      NativePrintDevices.describe(await probe(config, printer))['status'] ==
      'ready';

  @override
  Future<int> submit(
    PrintJson config,
    PrintJson sheet,
    File file,
    String printer,
    String name,
  ) async {
    if (!await photoQueueReady(config, printer)) {
      throw PrintSubmissionError('模拟打印机未就绪', beforeSubmission: true);
    }
    final dir = await _directory(printer).create(recursive: true);
    final jobId =
        RegExp(r'^/print-agents/jobs/(\d+)/')
            .firstMatch(sheet['fileUrl'] as String? ?? '')
            ?.group(1) ??
        'trial';
    final ext = p.extension(file.path).toLowerCase();
    if (!['.jpg', '.jpeg', '.png', '.webp'].contains(ext) ||
        await file.length() == 0) {
      throw PrintSubmissionError('模拟送打文件无效', beforeSubmission: true);
    }
    final output = p.join(dir.path, 'job-$jobId-${printUuid()}$ext');
    final temp = await file.copy('$output.part');
    await temp.rename(output);
    final id = ++_sequence;
    _jobs[printer] = {'id': id, 'documentName': name, 'status': 'Printing'};
    _clocks[printer] = Stopwatch()..start();
    return id;
  }

  @override
  Future<void> cancel(String printer, String document, int? id) async {
    final job = _jobs[printer];
    if (job != null &&
        job['documentName'] == document &&
        (id == null || job['id'] == id) &&
        _clocks.remove(printer) != null) {
      _jobs.remove(printer);
    }
  }

  @override
  Future<PrintJson> preferences(String printer) async =>
      throw StateError('模拟打印机没有系统首选项');

  @override
  Future<bool> checkPickupCardPaper(String printer, PickupPaper paper) async =>
      false;

  @override
  Future<String> registerPickupCardPaper(
    String printer,
    PickupPaper paper,
  ) async => throw StateError('模拟打印机只支持照片');

  @override
  Future<PrintJson> pickup(
    String printer,
    String filename,
    PickupPaper paper,
  ) async => throw StateError('模拟打印机只支持照片');
}
