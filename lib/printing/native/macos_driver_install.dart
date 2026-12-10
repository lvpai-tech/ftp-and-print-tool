import 'dart:convert';
import 'dart:io';

Future<void> openVerifiedMacInstaller(String path, String signer) async {
  final assessment = await Process.run(
    '/usr/sbin/spctl',
    ['--assess', '--type', 'install', '--verbose=4', path],
    environment: {'LC_ALL': 'C'},
  );
  final signature = await Process.run(
    '/usr/sbin/pkgutil',
    ['--check-signature', path],
    environment: {'LC_ALL': 'C'},
  );
  final leaf = const LineSplitter()
      .convert(signature.stdout as String)
      .map((line) => line.trim())
      .firstWhere((line) => line.startsWith('1. '), orElse: () => '');
  if (assessment.exitCode != 0 ||
      signature.exitCode != 0 ||
      leaf != '1. $signer') {
    throw StateError('macOS 未接受安装包签名，或签名发布者不匹配');
  }
  final result = await Process.run('/usr/bin/open', [
    '-n',
    '-W',
    '-b',
    'com.apple.installer',
    path,
  ]);
  if (result.exitCode != 0) throw StateError('无法打开 macOS 系统安装器');
}
