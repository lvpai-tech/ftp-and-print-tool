import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;

/// 追加日志每次flush；完整行损坏则拒绝启动，掉电留下的末尾半行截断后恢复。
/// 独占锁防止两个客户端同时处理同一个来源/目标队列。
class QueueJournal {
  // Apple/POSIX 文件锁以进程为单位，同一 isolate 另加登记，避免重复打开释放原锁。
  static final Set<String> _openFiles = {};
  final File file;
  String? _leasePath;
  RandomAccessFile? _lock;
  RandomAccessFile? _writer;
  Future<void> _tail = Future.value();
  QueueJournal(this.file);

  Future<List<Map<String, dynamic>>> open({bool readOnly = false}) async {
    final records = <Map<String, dynamic>>[];
    await openAndReplay(records.add, readOnly: readOnly);
    return records;
  }

  // 尾行可能截断在 UTF-8 字符中间，先按字节找到最后一个完整换行。
  Future<int> _completeLength(int length) async {
    if (length == 0) return 0;
    final input = await file.open();
    try {
      while (length > 0) {
        final start = max(0, length - 64 * 1024);
        await input.setPosition(start);
        final bytes = await input.read(length - start);
        if (bytes.length != length - start) {
          throw FileSystemException('读取队列日志不完整', file.path);
        }
        final last = bytes.lastIndexOf(10);
        if (last >= 0) return start + last + 1;
        length = start;
      }
      return 0;
    } finally {
      await input.close();
    }
  }

  /// 按写入顺序回放，返回是否有记录。回放成功后才允许修复尾行。
  Future<bool> openAndReplay(
    void Function(Map<String, dynamic>) apply, {
    bool readOnly = false,
  }) async {
    if (_leasePath != null) throw StateError('队列日志已经打开');
    await file.parent.create(recursive: true);
    final canonical = p.join(
      await file.parent.resolveSymbolicLinks(),
      p.basename(file.path),
    );
    if (!_openFiles.add(canonical)) {
      throw FileSystemException('同一队列已由当前应用打开', file.path);
    }
    _leasePath = canonical;
    try {
      _lock = await File('${file.path}.lock').open(mode: FileMode.append);
      await _lock!.lock(FileLock.exclusive);
      final length = await file.exists() ? await file.length() : 0;
      final validLength = await _completeLength(length);
      if (readOnly && validLength != length) {
        throw StateError('队列日志末尾不完整，请先恢复原目录监听');
      }
      var hasRecords = false;
      if (validLength > 0) {
        final lines = file
            .openRead(0, validLength)
            .transform(utf8.decoder)
            .transform(const LineSplitter());
        await for (final line in lines) {
          if (line.isEmpty) continue;
          apply(jsonDecode(line) as Map<String, dynamic>);
          hasRecords = true;
        }
      }
      if (!readOnly) {
        _writer = await file.open(mode: FileMode.append);
        if (validLength != length) {
          await _writer!.truncate(validLength);
          // macOS 截断文件后仍保留旧的写入位置，续写前需移回完整行末尾。
          await _writer!.setPosition(validLength);
        }
      }
      return hasRecords;
    } catch (_) {
      await close();
      rethrow;
    }
  }

  Future<void> append(Map<String, dynamic> event) {
    final data = utf8.encode('${jsonEncode(event)}\n');
    _tail = _tail.then((_) async {
      await _writer!.writeFrom(data);
      await _writer!.flush();
    });
    return _tail;
  }

  Future<void> close() async {
    try {
      await _tail;
    } finally {
      try {
        await _writer?.close();
      } finally {
        _writer = null;
        try {
          await _lock?.close();
        } finally {
          _lock = null;
          if (_leasePath != null) _openFiles.remove(_leasePath);
          _leasePath = null;
        }
      }
    }
  }
}
