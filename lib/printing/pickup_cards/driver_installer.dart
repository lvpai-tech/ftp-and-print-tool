import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../release/update_service.dart';

enum PickupDriverStage { downloading, installing }

class PickupDriverPackage {
  PickupDriverPackage._(
    this.platform,
    this.url,
    this.size,
    this.hash,
    this.signer,
  );

  final String platform, hash, signer;
  final Uri url;
  final int size;

  static String directory(String platform, String channel) {
    ReleaseManifest.validateChannel(channel);
    if (!['windows-x64', 'macos-arm64', 'macos-x64'].contains(platform)) {
      throw StateError('当前系统架构没有取片卡驱动通道');
    }
    return '$releaseOrigin/ftp-client/printer-drivers/$channel/zenpert/4t530/$platform';
  }

  factory PickupDriverPackage.parse(
    Map<String, dynamic> data,
    String platform,
    String channel,
  ) {
    final base = directory(platform, channel);
    final version = data['version'];
    final size = data['sizeBytes'];
    final hash = data['sha256'];
    final signer = data['signer'];
    final windows = platform == 'windows-x64';
    final validSigner = windows
        ? RegExp(r'^[0-9A-F]{40}$')
        : RegExp(r'^Developer ID Installer: [^\x00-\x1F]+ \([A-Z0-9]{10}\)$');
    if (data['model'] != 'Zenpert 4T530' ||
        data['platform'] != platform ||
        data['channel'] != channel ||
        version is! String ||
        !RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]{0,31}$').hasMatch(version) ||
        size is! int ||
        size < 1 ||
        size > maxReleaseBytes ||
        hash is! String ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(hash) ||
        signer is! String ||
        signer.length > 180 ||
        !validSigner.hasMatch(signer)) {
      throw StateError('取片卡驱动清单与当前系统不匹配，或校验信息无效');
    }
    final extension = windows ? 'exe' : 'pkg';
    final url = Uri.parse('$base/$version/zenpert-4t530.$extension');
    return PickupDriverPackage._(platform, url, size, hash, signer);
  }
}

class PickupDriverInstaller {
  PickupDriverInstaller({http.Client? client, String? platform})
    : _client = client ?? http.Client(),
      _platform = platform ?? UpdateService.currentPlatform();

  final http.Client _client;
  final String _platform;

  Future<PickupDriverPackage?> find() async {
    final directory = PickupDriverPackage.directory(_platform, updateChannel);
    final response = await requestReleaseAsset(
      _client,
      Uri.parse('$directory/latest.json'),
    );
    if (response.statusCode == HttpStatus.notFound) return null;
    if (response.statusCode != HttpStatus.ok) {
      throw StateError('无法读取 COS 驱动清单（HTTP ${response.statusCode}）');
    }
    return PickupDriverPackage.parse(
      await readReleaseManifest(response),
      _platform,
      updateChannel,
    );
  }

  Future<void> install(
    PickupDriverPackage package,
    void Function(PickupDriverStage, [double?]) report,
  ) async {
    if (package.platform != UpdateService.currentPlatform()) {
      throw StateError('驱动包与当前系统架构不匹配');
    }
    report(PickupDriverStage.downloading, 0);
    final file = await downloadVerifiedReleaseFile(
      client: _client,
      url: package.url,
      size: package.size,
      sha256Hex: package.hash,
      cache: await getTemporaryDirectory(),
      progress: (value) => report(PickupDriverStage.downloading, value),
      directoryPrefix: 'pickup-driver-',
    );
    try {
      report(PickupDriverStage.installing);
      if (Platform.isWindows) {
        await _installWindows(file, package);
      } else {
        await _openMacInstaller(file, package);
      }
    } finally {
      await file.parent.delete(recursive: true);
    }
  }

  Future<void> _installWindows(File file, PickupDriverPackage package) async {
    final systemRoot = Platform.environment['SystemRoot'];
    if (systemRoot == null || !p.isAbsolute(systemRoot)) {
      throw StateError('无法定位 Windows 系统安装工具');
    }
    final powershell = p.join(
      systemRoot,
      'System32',
      'WindowsPowerShell',
      'v1.0',
      'powershell.exe',
    );
    final script = await rootBundle.loadString(
      'windows/installer/pickup_driver.ps1',
    );
    final encoded = ByteData(script.length * 2);
    for (var index = 0; index < script.length; index++) {
      encoded.setUint16(index * 2, script.codeUnitAt(index), Endian.little);
    }
    final result = await Process.run(
      powershell,
      [
        '-NoLogo',
        '-NoProfile',
        '-NonInteractive',
        '-EncodedCommand',
        base64Encode(encoded.buffer.asUint8List()),
      ],
      environment: {
        'LVPAI_PICKUP_DRIVER_PACKAGE': file.path,
        'LVPAI_PICKUP_DRIVER_SHA256': package.hash,
        'LVPAI_PICKUP_DRIVER_SIGNER': package.signer,
      },
    );
    switch (result.exitCode) {
      case 0:
        return;
      case 11:
        throw StateError('Windows 驱动安装包签名或 SHA-256 校验失败');
      case 12:
        throw StateError('驱动包解压失败或缺少 Zenpert 打印驱动文件');
      case 13:
        throw StateError('Windows 管理员授权已取消或未通过');
      case 15:
        throw StateError('驱动需要重启 Windows 后完成登记。请重启后重新检测。');
      case 16:
        throw StateError('驱动已安装，未能自动添加队列。请在系统打印设置中添加。');
      default:
        throw StateError('Windows 未能登记 Zenpert 4T530 驱动（${result.exitCode}）');
    }
  }

  Future<void> _openMacInstaller(File file, PickupDriverPackage package) async {
    final assessment = await Process.run(
      '/usr/sbin/spctl',
      ['--assess', '--type', 'install', '--verbose=4', file.path],
      environment: {'LC_ALL': 'C'},
    );
    final signature = '${assessment.stdout}\n${assessment.stderr}';
    if (assessment.exitCode != 0 ||
        !const LineSplitter()
            .convert(signature)
            .contains('origin=${package.signer}')) {
      throw StateError('macOS 未接受安装包签名，或签名发布者与清单不一致');
    }
    final result = await Process.run('/usr/bin/open', [
      '-n',
      '-W',
      '-b',
      'com.apple.installer',
      file.path,
    ]);
    if (result.exitCode != 0) throw StateError('无法打开 macOS 系统安装器');
  }

  void close() => _client.close();
}
