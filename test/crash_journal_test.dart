import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lvpai_ftp_client/diagnostics/crash_journal.dart';
import 'package:lvpai_ftp_client/diagnostics/print_trace.dart';

void main() {
  test('打印阶段日志限量轮换，目录不可写时不阻断业务', () async {
    final directory = await Directory.systemTemp.createTemp('print-trace-');
    addTearDown(() => directory.delete(recursive: true));
    final trace = PrintTrace(directory);
    for (final marker in ['a', 'b']) {
      trace.file.writeAsStringSync(marker * (512 * 1024));
      trace.record('submitted', run: trace.nextRun(), sheet: 1);
      expect(trace.file.readAsStringSync(), contains('submitted'));
      expect(File('${trace.file.path}.previous').readAsStringSync()[0], marker);
    }
    expect(directory.listSync(), hasLength(2));
    PrintTrace(Directory(trace.file.path)).record('submitting');
  });

  test(
    'next launch retries a bounded log after the previous run is interrupted',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'workstation-crash-',
      );
      addTearDown(() => directory.delete(recursive: true));

      final interrupted = CrashJournal(
        directory,
        version: '0.4.5+9',
        compatibility: true,
      );
      for (var i = 0; i < 70; i++) {
        interrupted.record(CrashEvent.windowRestored);
      }
      interrupted.record(CrashEvent.printStarted);
      final next = CrashJournal(
        directory,
        version: '0.4.5+9',
        compatibility: false,
      );
      Object? reportId;
      await next.sendPending((report) async {
        reportId = report['reportId'];
        expect(report['renderer'], 'COMPATIBILITY');
        expect(report['events'], hasLength(64));
        expect((report['events'] as List).last['code'], 'PRINT_STARTED');
        return false;
      });
      expect(reportId, isNotNull);
      expect(directory.listSync(), hasLength(2));

      await next.sendPending((report) async {
        expect(report['reportId'], reportId);
        return true;
      });
      expect(directory.listSync(), hasLength(1));
      next.close();
      expect(directory.listSync(), isEmpty);
    },
  );
}
