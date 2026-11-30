import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../pickup_cards/layout.dart';
import 'cups.dart';
import 'print_api.dart';

final class PrintSubmissionError extends StateError {
  PrintSubmissionError(super.message, {this.beforeSubmission = false});
  final bool beforeSubmission;
}

class NativePrintDevices {
  NativePrintDevices(this.root, this.windowsHelper);
  final String root;
  final String windowsHelper;
  final cups = PrintCups();

  static const windowsPrint = [
    '{winPrint}',
    'print',
    '{printer}',
    '{file}',
    '{documentName}',
    '{copies}',
    '{dpi}',
    '{highQuality}',
  ];
  static const windowsStatus = ['{winPrint}', 'status', '{printer}'];
  static const macPrint = [
    '/bin/bash',
    '{scriptDir}/print-image-mac.sh',
    '-File',
    '{file}',
    '-Printer',
    '{printer}',
    '-Copies',
    '{copies}',
    '-Kind',
    '{kind}',
  ];
  static const macStatus = [
    '{node}',
    '{scriptDir}/../src/mac-printer.js',
    '{printer}',
    '{jobId}',
  ];

  static const faults = {
    'PaperOut': '缺纸',
    'PaperJam': '卡纸',
    'PaperProblem': '纸张异常',
    'ManualFeed': '等待手动进纸',
    'Offline': '离线',
    'Error': '故障',
    'Paused': '已暂停',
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
        'reasonCode': current.contains('Offline') ? 'Offline' : blocked.first,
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
      return {'status': 'ready', 'reasonCode': null, 'reason': ''};
    }
    return {
      'status': 'unavailable',
      'reasonCode': 'UnknownState',
      'reason': '系统队列未报告可识别的状态',
    };
  }

  Future<ProcessResult> _run(
    String exe,
    List<String> args, {
    Duration timeout = const Duration(seconds: 20),
    Map<String, String>? environment,
  }) async {
    final executable = p.basename(exe.replaceAll('\\', '/')).toLowerCase();
    if (executable == 'node' || executable == 'node.exe') {
      throw StateError('自定义打印命令依赖 Node，请调整打印设置');
    }
    final process = await Process.start(exe, args, environment: environment);
    try {
      final output = await Future.wait<Object>([
        process.exitCode,
        process.stdout
            .transform(const Utf8Decoder(allowMalformed: true))
            .join(),
        process.stderr
            .transform(const Utf8Decoder(allowMalformed: true))
            .join(),
      ]).timeout(timeout);
      return ProcessResult(process.pid, output[0] as int, output[1], output[2]);
    } catch (_) {
      process.kill();
      await process.exitCode;
      rethrow;
    }
  }

  String _stdout(ProcessResult result, String operation) {
    if (result.exitCode != 0) {
      throw StateError(
        '$operation失败（退出码 ${result.exitCode}）：${(result.stderr as String).trim()}',
      );
    }
    return result.stdout as String;
  }

  Future<dynamic> _windows(List<String> args) async =>
      jsonDecode(_stdout(await _run(windowsHelper, args), '读取 Windows 打印服务'));

  Future<List<dynamic>> list(bool drivers) async {
    if (Platform.isWindows) {
      final printers = (await _windows(['list']) as List).cast<PrintJson>();
      return drivers
          ? printers
          : printers.map((row) => row['Name'] as String).toList();
    }
    if (Platform.isMacOS) {
      final result = await _run('/usr/bin/lpstat', [
        '-e',
      ], environment: PrintCups.environment);
      return _stdout(result, '读取系统打印队列')
          .split('\n')
          .map((name) => name.trim())
          .where((name) => name.isNotEmpty)
          .toList();
    }
    throw StateError('当前平台不支持桌面打印');
  }

  Future<List<String>> listDrivers() async {
    if (!Platform.isWindows) throw StateError('当前平台不支持读取 Windows 打印驱动');
    return (await _windows(['drivers']) as List).cast<String>();
  }

  Future<PrintJson> preferences(String printer) async {
    if (!Platform.isWindows) throw StateError('请在系统打印设置中调整打印机偏好');
    if (!(await list(false)).contains(printer)) throw StateError('打印机未安装');
    await Process.start('rundll32.exe', [
      'printui.dll,PrintUIEntry',
      '/e',
      '/n',
      printer,
    ], mode: ProcessStartMode.detached);
    return {'opened': true};
  }

  bool _uses(List<String> command, String file) =>
      command.any((part) => part.replaceAll('\\', '/').split('/').last == file);

  List<String> _expand(List<String> command, Map<String, String> values) =>
      command
          .map(
            (part) =>
                part.replaceAllMapped(RegExp(r'\{([A-Za-z]+)\}'), (match) {
                  final key = match[1]!;
                  if (key == 'node') throw StateError('自定义打印命令依赖 Node，请调整打印设置');
                  return values[key] ?? match[0]!;
                }),
          )
          .toList();

  Future<PrintJson> probe(
    PrintJson config,
    String printer, {
    int? id,
    bool capabilities = false,
  }) async {
    final command = (config['statusCommand'] as List?)?.cast<String>();
    if (command == null) throw StateError('当前未配置打印机状态观察');
    final PrintJson status;
    if (_uses(command, 'mac-printer.js') && command.first == '{node}') {
      status = await cups.probe(printer, id);
    } else {
      final args = _expand(command, {
        'printer': printer,
        'jobId': id?.toString() ?? '',
        'winPrint': windowsHelper,
        'scriptDir': p.join(root, 'scripts'),
      });
      final result = await _run(
        args.first,
        args.skip(1).toList(),
        timeout: const Duration(seconds: 15),
      );
      status = printObject(jsonDecode(_stdout(result, '读取打印机状态')), '打印机状态输出无效');
    }
    if (status['printerStatus'] is! String ||
        (status['printerStatus'] as String).isEmpty ||
        status['jobs'] is! List ||
        (status['jobs'] as List).any(
          (job) => job is! PrintJson || job['status'] is! String,
        )) {
      throw StateError('打印机状态输出缺少 printerStatus 或 jobs');
    }
    if (capabilities && Platform.isWindows) {
      return {
        ...status,
        'capabilities': await _windows(['capabilities', printer]),
      };
    }
    return status;
  }

  Future<int?> submit(
    PrintJson config,
    PrintJson sheet,
    File file,
    String printer,
    String name,
  ) async {
    final command = (config['command'] as List).cast<String>();
    final windows =
        command.first == '{winPrint}' && command.elementAtOrNull(1) == 'print';
    final mac = _uses(command, 'print-image-mac.sh');
    final dpi = '${config['printDpi']}';
    final quality = config['highPrintQuality'] == true ? '1' : '0';
    final args = _expand(command, {
      'file': file.path,
      'printer': printer,
      'documentName': name,
      'copies': '1',
      'kind': '${sheet['kind']}',
      'label': '${sheet['label'] ?? sheet['kind']}',
      'scriptDir': p.join(root, 'scripts'),
      'winPrint': windowsHelper,
      'dpi': dpi,
      'highQuality': quality,
    });
    final environment = {
      'LVPAI_PRINT_DPI': dpi,
      'LVPAI_PRINT_HIGH_QUALITY': quality,
      'LVPAI_PRINT_DOCUMENT_NAME': name,
      if (mac) 'LVPAI_PRINT_NODE': '',
      if (mac) 'LVPAI_PRINT_IPP_MEDIA': '',
    };
    final timeout = Duration(milliseconds: config['printerWatchMaxMs'] as int);
    var result = await _run(
      args.first,
      args.skip(1).toList(),
      environment: environment,
      timeout: timeout,
    );
    if (mac &&
        result.exitCode == 2 &&
        (result.stderr as String).contains('选择 6 寸纸')) {
      final String media;
      try {
        media = await cups.media(printer);
      } catch (error) {
        throw PrintSubmissionError('$error', beforeSubmission: true);
      }
      result = await _run(
        args.first,
        args.skip(1).toList(),
        environment: {...environment, 'LVPAI_PRINT_IPP_MEDIA': media},
        timeout: timeout,
      );
    }
    if (result.exitCode != 0) {
      throw PrintSubmissionError(
        '打印命令退出码 ${result.exitCode}：${(result.stderr as String).trim()}',
        beforeSubmission: (windows || mac) && result.exitCode == 2,
      );
    }
    if (mac) return PrintCups.jobId(result.stdout as String, printer);
    if (!windows) return null;
    final id = printObject(
      jsonDecode(result.stdout as String),
      'Win32 未返回系统作业编号',
    )['jobId'];
    if (id is! int || id < 1) throw StateError('Win32 未返回可核对的系统作业编号');
    return id;
  }

  Future<void> cancel(
    PrintJson config,
    String printer,
    String document,
    int? id,
  ) async {
    if (id == null) return;
    final command = (config['command'] as List).cast<String>();
    if (_uses(command, 'print-image-mac.sh')) {
      await cups.cancel(printer, id);
    } else if (command.first == '{winPrint}') {
      await _windows(['cancel', printer, '$id', document]);
    }
  }

  Future<ProcessResult> _runWindowsPickup(
    String printer,
    PickupPaper paper, {
    String? filename,
    bool register = false,
  }) => _run(
    'powershell.exe',
    [
      '-NoProfile',
      '-NonInteractive',
      '-ExecutionPolicy',
      'Bypass',
      '-File',
      p.join(root, 'scripts', 'print-pickup-card.ps1'),
      if (filename == null) register ? '-RegisterPaper' : '-CheckPaper',
    ],
    environment: {
      'LVPAI_PICKUP_PRINTER': printer,
      'LVPAI_PICKUP_PDF': filename ?? '',
      'LVPAI_PICKUP_WIDTH_MM': '${paper.width}',
      'LVPAI_PICKUP_HEIGHT_MM': '${paper.height}',
    },
    timeout: filename == null
        ? const Duration(seconds: 20)
        : const Duration(minutes: 15),
  );

  Future<bool> checkPickupCardPaper(String printer, PickupPaper paper) async {
    if (!Platform.isWindows) throw StateError('当前平台不支持读取 Windows 纸型');
    if (printer.isEmpty) throw StateError('请选择取片卡打印机');
    final result = await _runWindowsPickup(printer, paper);
    return switch (result.exitCode) {
      0 => true,
      21 => false,
      _ => throw StateError('无法读取所选打印机的纸型，请检查系统队列后刷新'),
    };
  }

  Future<String> registerPickupCardPaper(
    String printer,
    PickupPaper paper,
  ) async {
    if (!Platform.isWindows) throw StateError('当前平台不支持登记 Windows 纸型');
    if (!(await list(false)).contains(printer)) {
      throw StateError('所选打印机已移除，请刷新并重新选择');
    }
    final result = await _runWindowsPickup(printer, paper, register: true);
    return switch ((result.exitCode, (result.stdout as String).trim())) {
      (0, final status)
          when const {'listed', 'registered', 'custom'}.contains(status) =>
        status,
      (21, _) => 'unsupported',
      _ => throw StateError('无法配置所选打印机的纸型，请检查系统队列后重试'),
    };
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
    if (!(await list(false)).contains(printer)) {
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
      final result = await _runWindowsPickup(
        printer,
        paper,
        filename: filename,
      );
      if (result.exitCode == 21) throw StateError('所选打印机未提供 ${paper.label} 纸型');
      if (result.exitCode == 22) {
        throw StateError('无法读取取片卡 PDF，或页面尺寸不是 ${paper.label}');
      }
      if (result.exitCode != 0) throw StateError(unknown);
      return {'submitted': true};
    }
    final options = _stdout(
      await _run('/usr/bin/lpoptions', [
        '-p',
        printer,
        '-l',
      ], environment: PrintCups.environment),
      '读取取片卡纸型',
    );
    final line =
        options
            .split('\n')
            .where((line) => line.startsWith('PageSize/'))
            .firstOrNull ??
        '';
    final sizes = line
        .split(': ')
        .last
        .trim()
        .split(RegExp(r'\s+'))
        .map((value) => value.replaceFirst(RegExp(r'^\*'), ''));
    final dimensions = RegExp(
      r'(?:^|_)(\d+(?:\.\d+)?)x(\d+(?:\.\d+)?)(?:mm)?$',
      caseSensitive: false,
    );
    final media =
        sizes.where((size) {
          final match = dimensions.firstMatch(size);
          return match != null &&
              (double.parse(match[1]!) - paper.width).abs() < .1 &&
              (double.parse(match[2]!) - paper.height).abs() < .1;
        }).firstOrNull ??
        (sizes.contains('Custom')
            ? 'Custom.${paper.width}x${paper.height}mm'
            : null);
    if (media == null) throw StateError('所选打印机未提供 ${paper.label} 或自定义纸型');
    final result = await _run('/usr/bin/lp', [
      '-d',
      printer,
      '-n',
      '1',
      '-t',
      p.basename(filename),
      '-o',
      'media=$media',
      '-o',
      'sides=one-sided',
      '-o',
      'print-scaling=none',
      '-o',
      'ipp-attribute-fidelity=true',
      '--',
      filename,
    ], environment: PrintCups.environment);
    if (result.exitCode != 0) throw StateError(unknown);
    final jobId = PrintCups.jobId(result.stdout as String, printer);
    return {'submitted': true, 'jobId': '$printer-$jobId'};
  }
}
