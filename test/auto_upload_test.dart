import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lvpai_ftp_client/auto_upload/journal.dart';
import 'package:path/path.dart' as p;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('日志恢复末尾半行，完整行损坏明确失败，独占锁拒绝第二实例', () async {
    final temp = await Directory.systemTemp.createTemp('queue-journal-');
    final file = File(p.join(temp.path, 'queue.jsonl'));
    final first = QueueJournal(file);
    await first.open();
    await first.append({'type': 'initialized'});
    final second = QueueJournal(file);
    await expectLater(second.open(), throwsA(isA<FileSystemException>()));
    await first.close();
    await file.writeAsString('{"type":', mode: FileMode.append, flush: true);
    final restored = QueueJournal(file);
    expect(await restored.open(), [
      {'type': 'initialized'},
    ]);
    await restored.append({
      'type': 'ignore',
      'source': '照片.png',
      'signature': '1:2',
    });
    await restored.close();
    expect(await file.readAsLines(), hasLength(2));
    await file.writeAsString('BROKEN\n', mode: FileMode.append, flush: true);
    await expectLater(QueueJournal(file).open(), throwsFormatException);
    await temp.delete(recursive: true);
  });
}
