import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:lvpai_ftp_client/printing/native/print_store.dart';

Future<void> main(List<String> args, [SendPort? ready]) async {
  if (args.length == 2 && args.first == 'hold') {
    final lock = NativePrintLock(Directory(args.last));
    await lock.acquire();
    final keepAlive = ReceivePort();
    if (ready == null) {
      stdout.writeln(pid);
    } else {
      ready.send(pid);
    }
    try {
      await keepAlive.first;
    } finally {
      await lock.release();
    }
    return;
  }

  final source = Platform.script;
  final packageConfig = Platform.packageConfig;
  final root = await Directory.systemTemp.createTemp('zhenji-print-lease-');
  final started = ReceivePort();
  final exited = ReceivePort();
  Isolate? isolate;
  Process? process;
  try {
    isolate = await Isolate.spawnUri(
      source,
      ['hold', root.path],
      started.sendPort,
      packageConfig: packageConfig == null ? null : Uri.parse(packageConfig),
      onExit: exited.sendPort,
    );
    if (await started.first.timeout(const Duration(seconds: 15)) != pid) {
      throw StateError('Expected the lease holder in the same process');
    }
    final lock = NativePrintLock(root);
    try {
      await lock.acquire();
      await lock.release();
      throw StateError('The active lease allowed another printing owner');
    } on PrintLockOccupied {
      stdout.writeln('Active isolate blocks another owner');
    }
    isolate.kill(priority: Isolate.immediate);
    await exited.first.timeout(const Duration(seconds: 15));
    for (var attempt = 0; ; attempt++) {
      try {
        await lock.acquire();
        break;
      } on PrintLockOccupied {
        if (attempt == 49) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }
    await lock.release();
    stdout.writeln('New isolate group in the same process reacquired lease');

    final sdk = File(Platform.resolvedExecutable).parent;
    final vm = File.fromUri(
      sdk.uri.resolve(Platform.isWindows ? 'dartvm.exe' : 'dartvm'),
    );
    process = await Process.start(
      await vm.exists() ? vm.path : Platform.resolvedExecutable,
      [
        if (packageConfig != null) '--packages=$packageConfig',
        source.toFilePath(),
        'hold',
        root.path,
      ],
    );
    process.stderr.listen(stderr.add);
    final owner = await process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .first
        .timeout(const Duration(seconds: 15));
    if (int.tryParse(owner) != process.pid) {
      throw StateError('Expected the lease holder in the child process');
    }
    process.kill(ProcessSignal.sigkill);
    await process.exitCode.timeout(const Duration(seconds: 10));
    await lock.acquire();
    await lock.release();
    stdout.writeln('New owner reacquired lease after forced process exit');
  } finally {
    isolate?.kill(priority: Isolate.immediate);
    if (process != null) {
      process.kill();
      await process.exitCode;
    }
    started.close();
    exited.close();
    await root.delete(recursive: true);
  }
}
