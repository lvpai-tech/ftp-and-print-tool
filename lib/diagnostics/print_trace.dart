import 'dart:io';

import 'package:path/path.dart' as p;

/// Local only. Never accept job IDs, printer names, paths or error text.
class PrintTrace {
  PrintTrace(Directory directory)
    : file = File(p.join(directory.path, 'print.log'));

  final File file;
  int _sequence = 0;

  int nextRun() => ++_sequence;

  void record(
    String stage, {
    int? run,
    int? sheet,
    int? total,
    int? active,
    int? queues,
  }) {
    try {
      if (file.existsSync() && file.lengthSync() >= 512 * 1024) {
        file.renameSync('${file.path}.previous');
      }
      final line = [
        DateTime.now().toUtc().toIso8601String(),
        'pid=$pid',
        stage,
        if (run != null) 'run=$run',
        if (sheet != null) 'sheet=$sheet',
        if (total != null) 'total=$total',
        if (active != null) 'active=$active',
        if (queues != null) 'queues=$queues',
      ].join(' ');
      // Close each append before entering native code. A crash cannot drain a Dart buffer.
      file.writeAsStringSync('$line\n', mode: FileMode.append);
    } on FileSystemException {
      // Diagnostic storage must never change the outcome of a print submission.
    }
  }
}
