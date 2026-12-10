import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'macos_driver_install.dart';

class MacEpsonSetup {
  static const _signer =
      'Developer ID Installer: Seiko Epson Corporation (TXAEAV5RN4)';
  static const _driverUrl =
      'https://download-center.epson.com/f/module/'
      'f0c5831f-6c7c-4036-b70f-59cd378c5120/'
      'ET18100_ET14100_L18050_L11050_L8100_L8050_1345AW_41.dmg';
  static const _maxBytes = 200 * 1024 * 1024;
  static const _queue = 'EPSON_L8050_Series';
  static const _model = 'EPSON L8050 Series';
  static const _modelFile =
      'Library/Printers/PPDs/Contents/Resources/EPSON L8050 Series.gz';

  Future<void> install({String? localPath}) async {
    final folder = await Directory.systemTemp.createTemp('lvpai-epson-');
    final mount = p.join(folder.path, 'driver');
    var mounted = false;
    try {
      final extension = localPath == null
          ? '.dmg'
          : p.extension(localPath).toLowerCase();
      if (extension != '.dmg' && extension != '.pkg') {
        throw StateError('请选择 Epson 官方 DMG 或 PKG 安装包。');
      }
      final file = File(p.join(folder.path, 'epson$extension'));
      if (localPath == null) {
        await _download(file);
      } else {
        await File(localPath).copy(file.path);
      }

      var package = file.path;
      if (extension == '.dmg') {
        await _command('/usr/bin/hdiutil', [
          'attach',
          '-readonly',
          '-nobrowse',
          '-mountpoint',
          mount,
          file.path,
        ], '无法挂载 Epson 安装镜像');
        mounted = true;
        final packages = await Directory(mount)
            .list(followLinks: false)
            .where(
              (entry) => entry is File && p.extension(entry.path) == '.pkg',
            )
            .toList();
        if (packages.length != 1) {
          throw StateError('镜像中未找到唯一的 Epson PKG 安装包。');
        }
        // Stage the package outside the mounted image before Installer opens it.
        package = p.join(folder.path, 'epson.pkg');
        await (packages.single as File).copy(package);
      }

      await openVerifiedMacInstaller(package, _signer);
      if (!await driverInstalled()) {
        throw StateError('尚未检测到 L8050 驱动，请完成系统安装器中的步骤。');
      }
    } finally {
      if (mounted) {
        await _command('/usr/bin/hdiutil', [
          'detach',
          mount,
        ], '无法卸载 Epson 安装镜像');
      }
      await folder.delete(recursive: true);
    }
  }

  Future<void> _download(File file) async {
    const timeout = Duration(seconds: 30);
    final client = HttpClient()..connectionTimeout = timeout;
    try {
      final request = await client
          .getUrl(Uri.parse(_driverUrl))
          .timeout(timeout);
      final response = await request.close().timeout(timeout);
      if (response.statusCode != HttpStatus.ok ||
          response.contentLength > _maxBytes) {
        throw StateError('官网下载失败（HTTP ${response.statusCode}），请选用本地官方安装包。');
      }
      final sink = file.openWrite();
      var bytes = 0;
      try {
        await sink.addStream(
          response.timeout(timeout).map((chunk) {
            bytes += chunk.length;
            if (bytes > _maxBytes) throw StateError('Epson 安装包超出下载限制。');
            return chunk;
          }),
        );
      } finally {
        await sink.close();
      }
    } finally {
      client.close(force: true);
    }
  }

  Future<bool> driverInstalled() async {
    final models = await _command('/usr/sbin/lpinfo', ['-m'], '无法读取系统打印驱动');
    return const LineSplitter().convert(models).contains('$_modelFile $_model');
  }

  Future<List<String>> discover() async {
    final output = await _command('/usr/sbin/lpinfo', [
      '--timeout',
      '8',
      '-v',
    ], '无法搜索 Epson 打印机');
    final devices = <String>{};
    for (final row in const LineSplitter().convert(output)) {
      final device = row.split(' ').last;
      final uri = Uri.tryParse(device);
      if (uri == null || !['dnssd', 'usb'].contains(uri.scheme)) continue;
      final label = Uri.decodeComponent(uri.authority).toLowerCase();
      final model = '$label ${uri.path.toLowerCase()}';
      if (RegExp(r'\bepson\b.*\bl8050\b').hasMatch(model)) {
        devices.add(device);
      }
    }
    return devices.toList();
  }

  Future<void> addQueue(String device) async {
    if (!await driverInstalled()) throw StateError('L8050 专用驱动未登记。');
    final existing = await Process.run('/usr/bin/lpstat', ['-p', _queue]);
    if (existing.exitCode == 0) {
      throw StateError('同名打印队列已存在，请刷新列表后检查队列使用的驱动。');
    }
    await _command('/usr/sbin/lpadmin', [
      '-p',
      _queue,
      '-E',
      '-v',
      device,
      '-D',
      _model,
      '-m',
      _modelFile,
      '-o',
      'printer-is-shared=false',
    ], '无法配置 Epson 队列，请在系统的「打印机与扫描仪」添加打印机');
  }

  Future<String> _command(
    String executable,
    List<String> arguments,
    String error,
  ) async {
    final result = await Process.run(
      executable,
      arguments,
      environment: {'LC_ALL': 'C'},
    );
    if (result.exitCode != 0) {
      throw StateError('$error：${result.stderr}'.trim());
    }
    return result.stdout as String;
  }
}
