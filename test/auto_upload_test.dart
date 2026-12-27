import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lvpai_ftp_client/auto_upload/journal.dart';
import 'package:path/path.dart' as p;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('跨块回放中文长行，检查目录只读，恢复时只截掉不完整的尾行', () async {
    final temp = await Directory.systemTemp.createTemp('queue-replay-');
    addTearDown(() => temp.delete(recursive: true));
    final file = File(p.join(temp.path, 'queue.jsonl'));
    final longPath = '照片' * 12000;
    final complete = utf8.encode(
      '${jsonEncode({'path': longPath})}\n{"id":2}\n',
    );
    final partial = utf8.encode('{"path":"${'图' * 24000}').toList()
      ..removeLast();
    await file.writeAsBytes([...complete, ...partial]);
    final journal = QueueJournal(file);
    await expectLater(
      journal.openAndReplay((_) {}, readOnly: true),
      throwsStateError,
    );
    expect(await file.length(), complete.length + partial.length);
    final seen = <Object>[];
    expect(
      await journal.openAndReplay((row) => seen.add(row['path'] ?? row['id'])),
      isTrue,
    );
    expect(seen, [longPath, 2]);
    await journal.append({'id': 3});
    await journal.close();
    expect(await file.readAsBytes(), [
      ...complete,
      ...utf8.encode('{"id":3}\n'),
    ]);
  });

  test('回放失败保留原日志并释放锁，空队列不产生记录', () async {
    final temp = await Directory.systemTemp.createTemp('queue-failure-');
    addTearDown(() => temp.delete(recursive: true));
    final file = File(p.join(temp.path, 'queue.jsonl'));
    final journal = QueueJournal(file);
    expect(await journal.openAndReplay((_) => fail('空队列')), isFalse);
    await journal.close();
    const text = '{"id":1}\n{"id":2}\n{"id":';
    await file.writeAsString(text);
    await expectLater(
      journal.openAndReplay((row) {
        if (row['id'] == 2) throw StateError('不支持的记录');
      }),
      throwsStateError,
    );
    expect(await file.readAsString(), text);
    expect(await journal.openAndReplay((_) {}), isTrue);
    await journal.close();
  });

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
