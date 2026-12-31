import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;

import '../pickup_cards/layout.dart';
import 'cups.dart';
import 'epson_net_status.dart';
import 'macos_pdf.dart';
import 'macos_photo.dart';
import 'macos_zenpert.dart';
import 'print_api.dart';
import 'windows_printing.dart' as win;
import 'windows_spooler.dart' show epsonNetTarget;

final class PrintSubmissionError extends StateError {
  PrintSubmissionError(super.message, {this.beforeSubmission = false});
  final bool beforeSubmission;
}

class NativePrintDevices {
  final cups = PrintCups();

  static const legacyCommandError = '请在打印设置中将旧版自定义命令切换到系统打印';

  static const faults = {
    'PaperOut': '缺纸',
    'PaperJam': '卡纸',
    'PaperProblem': '纸张异常',
    'ManualFeed': '等待手动进纸',
    'Offline': '离线',
    'Error': '故障',
    'EpsonCommunication': '通信异常',
    'Paused': '已暂停',
    'RejectingJobs': '拒收作业',
    'DoorOpen': '盖板打开',
    'NoToner': '缺墨',
    'OutputBinFull': '出纸托盘已满',
    'NotAvailable': '不可用',
    'UserIntervention': '需要人工处理',
    'OutOfMemory': '内存不足',
    'ServerUnknown': '状态未知',
  };
  static const busy = {
    'Printing',
    'Busy',
    'Processing',
    'IOActive',
    'WarmingUp',
    'Initializing',
    'Waiting',
  };
  static const done = {'Complete', 'Completed', 'Printed'};
  static const inProgress = {'Spooling', 'Printing', 'Paused', 'Deleting'};
  static const jobFaults = {
    ...faults,
    'Blocked': '被阻塞',
    'Deleting': '已被取消',
    'Aborted': '异常终止',
    'Deleted': '已被取消',
    'Unconfirmed': '已转交设备，无法确认出纸',
  };

  static Set<String> flags(Object? value) => (value as String? ?? '')
      .split(',')
      .map((part) => part.trim())
      .where((part) => part.isNotEmpty)
      .toSet();

  static List<PrintJson> jobs(PrintJson status) =>
      (status['jobs'] as List).cast<PrintJson>();

  static List<String> deviceFaults(
    PrintJson status, {
    bool ignorePaper = false,
  }) => [
    for (final flag in flags(status['printerStatus']))
      if (faults[flag] case final reason?)
        if (!ignorePaper || flag != 'PaperOut') reason,
  ];

  static PrintJson describe(PrintJson? status) {
    if (status == null) {
      return {
        'status': 'unavailable',
        'reasonCode': 'ReadFailed',
        'reason': '无法读取系统队列状态',
      };
    }
    final current = flags(status['printerStatus']);
    final blocked = current.where(faults.containsKey).toList();
    if (blocked.isNotEmpty) {
      return {
        'status': current.contains('Offline') ? 'offline' : 'fault',
        'reasonCode':
            status['communicationCode'] ??
            (current.contains('Offline') ? 'Offline' : blocked.first),
        'reason': blocked.map((flag) => faults[flag]).join('、'),
      };
    }
    if (current.any(busy.contains) ||
        jobs(status).any((job) {
          final state = flags(job['status']);
          return state.any(inProgress.contains) ||
              !state.any({...done, 'Deleted', 'Transferred'}.contains);
        })) {
      return {
        'status': 'busy',
        'reasonCode': 'QueueBusy',
        'reason': '系统队列忙碌或正在准备',
      };
    }
    if (current.any(const {'Normal', 'Idle', 'Ready'}.contains)) {
      return {
        'status': 'ready',
        'reasonCode': status['communicationCode'],
        'reason': status['communicationCode'] == null ? '' : '通信警告',
      };
    }
    return {
      'status': 'unavailable',
      'reasonCode': 'UnknownState',
      'reason': '系统队列未报告可识别的状态',
    };
  }

  Future<List<dynamic>> list(bool drivers, {bool pickupUsb = false}) async {
    if (Platform.isWindows) {
      final printers = (await win.windowsPrint(
        win.WindowsPrintOperation.list,
      ) as List).cast<PrintJson>();
      return drivers
          ? printers
          : printers.map((row) => row['Name'] as String).toList();
    }
    if (Platform.isMacOS) {
      if (drivers && pickupUsb) {
        return [
          ...await cups.listDetailed(),
          for (final name in (await macZenpertDevices()).keys)
            {'Name': name, 'DriverName': 'Zenpert 4T530 USB'},
        ];
      }
      if (drivers) return cups.listDetailed();
      return cups.list();
    }
    throw StateError('当前平台不支持桌面打印');
  }

  Future<List<String>> listDrivers() async {
    if (!Platform.isWindows) throw StateError('当前平台不支持读取 Windows 打印驱动');
    return (await win.windowsPrint(win.WindowsPrintOperation.drivers) as List)
        .cast<String>();
  }

  Future<PrintJson> preferences(String printer) async {
    if (Platform.isMacOS) {
      await openMacPrinterSettings();
      return {'ok': true, 'printer': printer};
    }
    if (!Platform.isWindows) {
      throw StateError('请在系统打印设置中调整打印机偏好');
    }
    if (!(await list(false)).contains(printer)) throw StateError('打印机未安装');
    return printObject(
      await win.windowsPrint(win.WindowsPrintOperation.preferences, [printer]),
      'Windows 未返回打印首选项状态',
    );
  }

  Future<PrintJson> photoResolution(String printer, bool high) async {
    if (!Platform.isWindows) throw StateError('当前平台不支持读取照片驱动分辨率');
    return printObject(
      await win.windowsPrint(win.WindowsPrintOperation.photoResolution, [
        printer,
        high ? '1' : '0',
      ]),
      'Windows 未返回照片打印分辨率',
    );
  }

  Future<PrintJson> probe(
    PrintJson config,
    String printer, {
    int? id,
    bool capabilities = false,
  }) async {
    if (config['printerStatusAvailable'] != true) {
      throw StateError(legacyCommandError);
    }
    final PrintJson status;
    if (Platform.isMacOS) {
      status = await cups.probe(printer, id);
    } else if (Platform.isWindows) {
      status = printObject(
        await win.windowsPrint(win.WindowsPrintOperation.status, [printer]),
        '打印机状态输出无效',
      );
    } else {
      throw StateError('当前平台不支持桌面打印');
    }
    if (status['printerStatus'] is! String ||
        (status['printerStatus'] as String).isEmpty ||
        status['jobs'] is! List ||
        (status['jobs'] as List).any(
          (job) => job is! PrintJson || job['status'] is! String,
        )) {
      throw StateError('打印机状态输出缺少 printerStatus 或 jobs');
    }
    if (capabilities) {
      return {...status, 'capabilities': await photoCapabilities(printer)};
    }
    return status;
  }

  Future<String> epsonResumeStatus(String printer,
      {void Function(String)? diagnostic}) async {
    var resolved = false;
    try {
      final target = await Isolate.run(() => epsonNetTarget(printer))
          .timeout(const Duration(seconds: 2));
      resolved = true;
      return await readEpsonStatus(target.ip, target.mac, diagnostic: diagnostic);
    } catch (_) {
      diagnostic?.call(resolved ? 'socket_error' : 'port_error');
      // A missing port or unreachable printer cannot confirm readiness.
      return 'NOT_READY';
    }
  }

  Future<PrintJson> photoCapabilities(String printer) async {
    if (Platform.isMacOS) return cups.photoCapabilities(printer);
    if (!Platform.isWindows) throw StateError('当前平台不支持读取照片打印能力');
    return printObject(
      await win.windowsPrint(win.WindowsPrintOperation.capabilities, [printer]),
      'Windows 未返回打印机能力',
    );
  }

  static List<String> _windowsPhotoArguments(Object? options) {
    final values = options as Map<String, String>? ?? const {};
    return [
      values['media'] ?? '',
      values['quality'] ?? '',
      values['resolution'] ?? '',
    ];
  }

  Future<PrintJson> windowsPhotoSettings(
    String printer,
    bool legacyHigh,
    Map<String, String>? options, {
    bool validateOnly = false,
  }) async {
    if (!Platform.isWindows) throw StateError('当前平台不支持 Windows 打印机参数');
    return printObject(
      await win.windowsPrint(
        validateOnly
            ? win.WindowsPrintOperation.photoValidate
            : win.WindowsPrintOperation.photoSettings,
        [printer, legacyHigh ? '1' : '0', ..._windowsPhotoArguments(options)],
      ),
      'Windows 未返回照片打印参数',
    );
  }

  Future<bool> photoQueueReady(PrintJson config, String printer) async {
    final raw = await probe(config, printer);
    if (describe(raw)['status'] != 'ready') return false;
    if (Platform.isMacOS) await cups.media(printer);
    return true;
  }

  Future<int?> submit(
    PrintJson config,
    PrintJson sheet,
    File file,
    String printer,
    String name,
  ) async {
    if (config['legacyExternalCommands'] == true) {
      throw PrintSubmissionError(legacyCommandError, beforeSubmission: true);
    }
    if (Platform.isMacOS) {
      final String media;
      final MacPrintPhoto photo;
      final options = Map<String, String>.from(
        config['macPhotoOptions'] as Map? ?? const {},
      );
      final epsonPreset =
          config['macPhotoOptions'] == null &&
          config['epsonPhotoPreset'] == true;
      var epsonDriver = false;
      try {
        if (epsonPreset || options.isNotEmpty) {
          final capabilities = await cups.photoCapabilities(printer);
          epsonDriver = capabilities['driverName'] == 'EPSON L8050 Series';
          if (epsonPreset && capabilities['epsonPhotoPreset'] != true) {
            throw StateError('当前驱动不支持 Epson 高光泽相纸预设，请检查驱动或关闭预设');
          }
          final supported = capabilities['photoOptions'] as Map;
          if (options.entries.any(
            (entry) => !(supported[entry.key] as List? ?? const []).contains(
              entry.value,
            ),
          )) {
            throw StateError('当前队列不支持已保存的照片参数，请在打印设置中重新选择');
          }
        }
        media = await cups.media(printer);
        photo = await prepareMacPrintPhoto(file);
      } catch (error) {
        throw PrintSubmissionError('$error', beforeSubmission: true);
      }
      try {
        return await cups.submit(
          printer,
          photo.file,
          name,
          media: media,
          format: 'image/png',
          orientation: photo.orientation,
          epsonPhotoPreset: epsonPreset,
          photoOptions: options,
          epsonDriver: epsonDriver,
        );
      } on CupsPrintRejected catch (error) {
        throw PrintSubmissionError(error.message, beforeSubmission: true);
      }
    }
    if (!Platform.isWindows) {
      throw PrintSubmissionError('当前平台不支持桌面打印', beforeSubmission: true);
    }
    final PrintJson response;
    try {
      response = printObject(
        await win.windowsPrint(win.WindowsPrintOperation.print, [
          printer,
          file.path,
          name,
          '1',
          config['highPrintQuality'] == true ? '1' : '0',
          ..._windowsPhotoArguments(config['windowsPhotoOptions']),
        ]),
        'Win32 未返回系统作业编号',
      );
    } on win.WindowsPrintFailure catch (error) {
      throw PrintSubmissionError(
        error.message,
        beforeSubmission: !error.submissionAttempted,
      );
    }
    final id = response['jobId'];
    if (id is! int || id < 1) throw StateError('Win32 未返回可核对的系统作业编号');
    return id;
  }

  Future<void> cancel(String printer, String document, int? id) async {
    if (id == null) return;
    if (Platform.isMacOS) {
      final status = await cups.probe(printer, id);
      if (jobs(status)
          .any((job) => job['id'] == id && job['documentName'] == document)) {
        await cups.cancel(printer, id);
      }
    } else if (Platform.isWindows) {
      await win.windowsPrint(win.WindowsPrintOperation.cancel, [
        printer,
        '$id',
        document,
      ]);
    }
  }

  Future<PrintJson> _windowsPickup(
    win.WindowsPrintOperation operation,
    String printer,
    PickupPaper paper, [
    List<String> arguments = const [],
  ]) async => printObject(
    await win.windowsPrint(operation, [
      printer,
      '${(paper.width * 1000).round()}',
      '${(paper.height * 1000).round()}',
      ...arguments,
    ]),
    'Windows 未返回取片卡打印状态',
  );

  Future<bool> checkPickupCardPaper(String printer, PickupPaper paper) async {
    if (printer.isEmpty) throw StateError('请选择取片卡打印机');
    if (Platform.isMacOS) {
      if (isMacZenpert(printer)) {
        return macZenpertSupports(paper) &&
            (await macZenpertDevices()).containsKey(printer);
      }
      return await cups.pickupMedia(printer, paper.width, paper.height) != null;
    }
    if (!Platform.isWindows) throw StateError('当前平台不支持读取取片卡纸型');
    final result = await _windowsPickup(
      win.WindowsPrintOperation.pickupCheck,
      printer,
      paper,
    );
    return result['paper'] != 'unsupported';
  }

  Future<String> registerPickupCardPaper(
    String printer,
    PickupPaper paper,
  ) async {
    if (!Platform.isWindows) throw StateError('当前平台不支持登记 Windows 纸型');
    final result = await _windowsPickup(
      win.WindowsPrintOperation.pickupRegister,
      printer,
      paper,
      ['Zhenji ${paper.width}x${paper.height}mm'],
    );
    return result['paper'] as String;
  }

  Future<PrintJson> pickup(
    String printer,
    String filename,
    PickupPaper paper,
  ) async {
    if (!p.isAbsolute(filename) ||
        p.extension(filename).toLowerCase() != '.pdf') {
      throw StateError('缺少本次下载的取片卡 PDF');
    }
    final zenpertUsb = Platform.isMacOS && isMacZenpert(printer);
    if (!zenpertUsb && !(await list(false)).contains(printer)) {
      throw StateError('所选打印机已移除，请刷新并重新选择');
    }
    final pdf = await File(filename).open();
    try {
      if (ascii.decode(await pdf.read(5), allowInvalid: true) != '%PDF-') {
        throw StateError('取片卡文件不是有效的 PDF');
      }
    } finally {
      await pdf.close();
    }
    const unknown = '送打结果无法确认，请核对系统队列和已出卡片后再决定是否补打';
    if (Platform.isWindows) {
      final PrintJson result;
      try {
        result = await _windowsPickup(
          win.WindowsPrintOperation.pickupPrint,
          printer,
          paper,
          [filename, p.basename(filename)],
        );
      } on win.WindowsPrintFailure catch (error) {
        if (error.submissionAttempted) throw StateError(unknown);
        rethrow;
      }
      if (result['paper'] == 'unsupported') {
        throw StateError('所选打印机未提供 ${paper.label} 纸型');
      }
      if (result['invalidPdf'] == true) {
        throw StateError('无法读取取片卡 PDF，或页面尺寸不是 ${paper.label}');
      }
      final id = result['jobId'];
      if (id is! int || id < 1) throw StateError(unknown);
      return {'submitted': true, 'jobId': '$id'};
    }
    if (!Platform.isMacOS) throw StateError('当前平台不支持桌面打印');
    if (zenpertUsb) {
      await sendMacZenpert(printer, filename, paper);
      return {'submitted': true};
    }
    if (!await Isolate.run(() => macPickupPdfMatches(filename, paper))) {
      throw StateError('无法读取取片卡 PDF，或页面尺寸不是 ${paper.label}');
    }
    final media = await cups.pickupMedia(printer, paper.width, paper.height);
    if (media == null) throw StateError('所选打印机未提供 ${paper.label} 纸型');
    final int jobId;
    try {
      jobId = await cups.submit(
        printer,
        File(filename),
        p.basename(filename),
        media: media,
        format: 'application/pdf',
      );
    } on CupsPrintRejected {
      rethrow;
    } catch (_) {
      throw StateError(unknown);
    }
    return {'submitted': true, 'jobId': '$printer-$jobId', 'cupsId': jobId};
  }

  Future<String> cupsJobStatus(String printer, int id) async {
    final status = await cups.probe(printer, id);
    final job = jobs(status).where((j) => j['id'] == id).firstOrNull;
    if (job == null) return '队列中已查不到该任务，请核对出纸';
    final states = flags(job['status']);
    final issues = {
      for (final state in states) ?jobFaults[state],
      ...deviceFaults(status),
    };
    if (issues.isNotEmpty) return issues.join('、');
    if (states.contains('Complete')) return '系统队列已完成，请核对出纸';
    if (states.contains('Pending')) return '等待打印';
    if (states.contains('Processing')) return '正在打印';
    return '状态未确认，请核对系统队列';
  }
}

const _macPrinterSettingsUrls = [
  'x-apple.systempreferences:com.apple.Print-Scan-Settings.extension',
  'x-apple.systempreferences:com.apple.preference.printfax',
];

Future<void> openMacPrinterSettings({
  Future<ProcessResult> Function(String executable, List<String> arguments)?
  run,
}) async {
  final launch = run ?? Process.run;
  Object? detail;
  for (final url in _macPrinterSettingsUrls) {
    final result = await launch('open', [url]);
    if (result.exitCode == 0) return;
    final stderr = '${result.stderr}'.trim();
    if (stderr.isNotEmpty) detail = stderr;
  }
  throw StateError(detail == null ? '无法打开系统打印机设置' : '无法打开系统打印机设置：$detail');
}
