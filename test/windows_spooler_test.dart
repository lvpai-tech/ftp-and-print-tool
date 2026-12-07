import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lvpai_ftp_client/printing/native/windows_printing.dart';

void main() {
  test('Windows 队列和驱动可直接从系统读取', () async {
    final results = await Future.wait([
      windowsPrint(WindowsPrintOperation.list),
      windowsPrint(WindowsPrintOperation.list),
    ]);
    expect(results.first, results.last);
    final queues = results.first as List;
    final drivers = await windowsPrint(WindowsPrintOperation.drivers) as List;
    expect(drivers, everyElement(isA<String>()));
    if (queues.isEmpty) return;
    final queue = queues.first as Map<String, dynamic>;
    final status = await windowsPrint(WindowsPrintOperation.status, [
      queue['Name'] as String,
    ]) as Map<String, dynamic>;
    expect(status['printer'], queue['Name']);
    expect(status['driver'], queue['DriverName']);
    expect(status['printerStatus'], isNotEmpty);
    expect(status['jobs'], isA<List>());
  }, skip: !Platform.isWindows);

  test('不存在的 Windows 队列明确报系统错误', () async {
    final absent = 'Lvpai-Nonexistent-${DateTime.now().microsecondsSinceEpoch}';
    await expectLater(
      windowsPrint(WindowsPrintOperation.status, [absent]),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          anyOf(
            'OpenPrinterW (Win32 1801)',
            'OpenPrinterW failed (Win32 error unavailable)',
          ),
        ),
      ),
    );
  }, skip: !Platform.isWindows);

  test('无效作业编号在访问 Windows 队列前被拒绝', () async {
    for (final id in ['0', '4294967296']) {
      await expectLater(
        windowsPrint(WindowsPrintOperation.cancel, ['unused', id, 'unused']),
        throwsArgumentError,
      );
    }
  });
}
