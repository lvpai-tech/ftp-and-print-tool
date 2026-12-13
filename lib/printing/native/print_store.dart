import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'print_api.dart';
import 'print_lock_file.dart';

Future<void> savePrintJson(File file, PrintJson value) async {
  final temporary = File('${file.path}.tmp');
  await temporary.writeAsString(jsonEncode(value), flush: true);
  await temporary.rename(file.path);
}

String printUuid() {
  final rng = Random.secure();
  final bytes = List.generate(16, (_) => rng.nextInt(256));
  bytes[6] = (bytes[6] & 15) | 64;
  bytes[8] = (bytes[8] & 63) | 128;
  final hex = bytes
      .map((value) => value.toRadixString(16).padLeft(2, '0'))
      .join();
  return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
}

class PrintLockOccupied extends StateError {
  PrintLockOccupied() : super('已有打印服务在运行，请从系统托盘打开原工作台');
}

class NativePrintLock {
  NativePrintLock(this.directory);
  final Directory directory;
  File? _lock;
  PrintLockFile? _lease;

  Future<void> acquire() async {
    if (_lease != null) throw PrintLockOccupied();
    await directory.create(recursive: true);
    final lease = PrintLockFile.tryOpen(
      p.join(directory.path, 'dart-print.lease'),
    );
    if (lease == null) throw PrintLockOccupied();
    _lease = lease;
    final file = File(p.join(directory.path, 'print-desktop.lock'));
    final guard = File(p.join(directory.path, 'print-desktop.takeover'));
    final marker = File(
      p.join(directory.path, 'dart-print-${printUuid()}.tmp'),
    );
    try {
      await marker.writeAsString(
        '$pid\n${DateTime.now().toUtc().toIso8601String()}\nDart\n',
        flush: true,
      );
      if (PrintLockFile.publish(marker.path, file.path) == LockLink.exists) {
        // Also honor the takeover protocol used by previous installations.
        if (PrintLockFile.publish(marker.path, guard.path) == LockLink.exists) {
          final lines = await guard.readAsLines();
          // No other Dart owner can hold this guard while we hold the lease.
          if (lines.elementAtOrNull(2) != 'Dart') throw PrintLockOccupied();
          await guard.delete();
          if (PrintLockFile.publish(marker.path, guard.path) !=
              LockLink.created) {
            throw PrintLockOccupied();
          }
        }
        try {
          if (await file.exists()) {
            final lines = await file.readAsLines();
            final owner = int.tryParse(lines.firstOrNull ?? '');
            final sameHostAfterRestart =
                owner == pid && lines.elementAtOrNull(2) == 'Dart';
            if (owner == null ||
                owner < 1 ||
                (!sameHostAfterRestart && PrintLockFile.ownerIsAlive(owner))) {
              throw PrintLockOccupied();
            }
            await file.delete();
          }
          if (PrintLockFile.publish(marker.path, file.path) !=
              LockLink.created) {
            throw PrintLockOccupied();
          }
          _lock = file;
        } finally {
          await guard.delete();
        }
      } else {
        _lock = file;
      }
    } catch (_) {
      await release();
      rethrow;
    } finally {
      if (await marker.exists()) await marker.delete();
    }
  }

  Future<void> release() async {
    final file = _lock;
    try {
      if (file != null) await file.delete();
    } finally {
      _lock = null;
      _lease?.close();
      _lease = null;
    }
  }
}

class NativePrintStore {
  NativePrintStore(Directory runtime, String base, String profile)
    : directory = Directory(
        p.join(
          runtime.path,
          'print-recovery',
          sha256.convert(utf8.encode(jsonEncode([base, profile]))).toString(),
        ),
      );

  final Directory directory;
  final records = <String, PrintJson>{};
  String? error;

  File _file(String id) => File(p.join(directory.path, '${printId(id)}.json'));
  File _locations(String id) =>
      File(p.join(directory.path, 'pickup-locations', '${printId(id)}.json'));

  Future<void> load() async {
    try {
      await directory.create(recursive: true);
      await for (final file in directory.list(followLinks: false)) {
        final name = p.basename(file.path);
        if (file is! File || !RegExp(r'^[1-9][0-9]*\.json$').hasMatch(name)) {
          continue;
        }
        final record = printObject(
          jsonDecode(await file.readAsString()),
          '本机打印恢复记录无效',
        );
        final sheets = record['sheets'];
        final result = record['result'];
        if (record['version'] != 1 ||
            '${record['id']}.json' != name ||
            record['id'] is! String ||
            record['attempt'] is! int ||
            record['attempt'] < 1 ||
            sheets is! List ||
            sheets.isEmpty ||
            sheets.any(
              (sheet) =>
                  sheet is! PrintJson ||
                  sheet['fileUrl'] is! String ||
                  sheet['kind'] is! String ||
                  !const [
                    'READY',
                    'UNCERTAIN',
                    'DONE',
                  ].contains(sheet['state']),
            ) ||
            (result != null &&
                (result is! PrintJson ||
                    result['attempt'] != record['attempt'] ||
                    !const ['PRINTED', 'FAILED'].contains(result['status'])))) {
          throw const FormatException('本机打印恢复记录无效');
        }
        records[record['id'] as String] = record;
      }
    } catch (_) {
      error = '无法读取本机打印恢复记录，请检查本机存储后重启工作台';
    }
  }

  Future<void> save(PrintJson record) async {
    if (error case final message?) throw StateError(message);
    await savePrintJson(_file(record['id'] as String), record);
    records[record['id'] as String] = record;
  }

  Future<void> remove(String id) async {
    await _file(id).delete();
    records.remove(id);
  }

  // 人工核对后的冲突记录留在同一档案下。启动时只加载以工单号命名的待恢复记录。
  Future<void> archiveConflict(String id) async {
    final file = _file(id);
    await file.rename(
      p.join(directory.path, 'conflict-$id-${printUuid()}.json'),
    );
    records.remove(id);
  }

  Future<void> seal(PrintJson record, PrintJson result) async {
    if (result['status'] == 'PRINTED') {
      final groups = <(String, String), int>{};
      for (final sheet in (record['sheets'] as List).cast<PrintJson>()) {
        if (sheet['printer'] case final String printer) {
          final key = (printer, sheet['location'] as String? ?? '');
          groups.update(key, (count) => count + 1, ifAbsent: () => 1);
        }
      }
      final file = _locations(record['id'] as String);
      await file.parent.create(recursive: true);
      await savePrintJson(file, {
        'attempt': record['attempt'],
        'locations': [
          for (final entry in groups.entries)
            {
              'printer': entry.key.$1,
              'location': entry.key.$2,
              'sheets': entry.value,
            },
        ],
      });
    }
    await save({...record, 'result': result});
  }

  Future<List?> locations(String id, Object? attempt) async {
    final file = _locations(id);
    if (!await file.exists()) return null;
    final entry = printObject(
      jsonDecode(await file.readAsString()),
      '本机取片位置记录无效',
    );
    return entry['attempt'] == attempt ? entry['locations'] as List : null;
  }
}
