import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

import 'windows_spooler.dart';

final class WindowsPrintFailure extends StateError {
  WindowsPrintFailure(super.message, {required this.submissionAttempted});
  final bool submissionAttempted;
}

enum WindowsPrintOperation {
  list('list', readOnly: true),
  drivers('drivers', readOnly: true),
  status('status', readOnly: true),
  capabilities('capabilities', readOnly: true),
  photoResolution('photo-resolution', readOnly: true),
  photoSettings('photo-settings', readOnly: true),
  photoValidate('photo-validate', readOnly: true),
  pickupCheck('pickup-check', readOnly: true),
  preferences('preferences'),
  print('print'),
  cancel('cancel'),
  pickupRegister('pickup-register'),
  pickupPrint('pickup-print');

  const WindowsPrintOperation(this.nameOnWire, {this.readOnly = false});
  final String nameOnWire;
  final bool readOnly;
}

final _pendingReads = <String, Future<dynamic>>{};

Future<dynamic> windowsPrint(
  WindowsPrintOperation operation, [
  List<String> arguments = const [],
]) {
  if (!operation.readOnly) return _runDriver(operation, arguments);

  final key = jsonEncode([operation.nameOnWire, ...arguments]);
  final pending = _pendingReads.putIfAbsent(
    key,
    () => _runDriver(operation, arguments).whenComplete(() {
      _pendingReads.remove(key);
    }),
  );
  // A timeout only ends the wait on a read. Keep sharing the driver's original
  // call so repeated monitoring cannot create an unlimited number of isolates.
  return pending.timeout(
    const Duration(seconds: 20),
    onTimeout: () {
      throw StateError('Windows 打印机读取超时，请检查系统队列后重试');
    },
  );
}

Future<dynamic> _runDriver(
  WindowsPrintOperation operation,
  List<String> arguments,
) => Isolate.run(
  () => switch (operation) {
    WindowsPrintOperation.list => listWindowsQueues(),
    WindowsPrintOperation.drivers => listWindowsDrivers(),
    WindowsPrintOperation.status => readWindowsQueue(arguments.single),
    WindowsPrintOperation.cancel => cancelWindowsJob(
      arguments[0],
      int.parse(arguments[1]),
      arguments[2],
    ),
    _ => _invokeWindowsPrint([operation.nameOnWire, ...arguments]),
  },
);

dynamic _invokeWindowsPrint(List<String> arguments) {
  final library = DynamicLibrary.open(
    p.join(p.dirname(Platform.resolvedExecutable), 'lvpai_print_win32.dll'),
  );
  final invoke = library
      .lookupFunction<
        Pointer<Utf8> Function(Int32, Pointer<Pointer<Utf16>>, Pointer<Int32>),
        Pointer<Utf8> Function(int, Pointer<Pointer<Utf16>>, Pointer<Int32>)
      >('LvpaiPrint');
  final release = library
      .lookupFunction<
        Void Function(Pointer<Utf8>),
        void Function(Pointer<Utf8>)
      >('LvpaiFreePrintResult');
  return using((arena) {
    final argv = arena<Pointer<Utf16>>(arguments.length);
    final status = arena<Int32>();
    for (var i = 0; i < arguments.length; i++) {
      argv[i] = arguments[i].toNativeUtf16(allocator: arena);
    }
    final result = invoke(arguments.length, argv, status);
    try {
      final data = result == nullptr ? '' : result.toDartString();
      if (status.value != 0 || result == nullptr) {
        throw WindowsPrintFailure(
          data.isEmpty ? 'Windows 打印接口未返回结果' : data,
          submissionAttempted: status.value == 3,
        );
      }
      return jsonDecode(data);
    } finally {
      release(result);
    }
  });
}

Future<bool> findWindowsWorkstation(bool activate) => Isolate.run(() {
  try {
    final find = DynamicLibrary.executable()
        .lookupFunction<Int32 Function(Int32), int Function(int)>(
          'LvpaiOtherWorkstation',
        );
    return find(activate ? 1 : 0) != 0;
  } on ArgumentError {
    return false;
  }
});
