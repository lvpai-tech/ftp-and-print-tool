import 'dart:ffi';
import 'dart:io' show InternetAddress;

import 'package:ffi/ffi.dart';
import 'package:win32/win32.dart' as win;

import 'print_api.dart';

// winspool.h constants and the status strings consumed by PrintDevices.
const _printerOffline = 0x80;
const _workOffline = 0x400;
const _printerFlags = {
  0x10: 'PaperOut',
  0x08: 'PaperJam',
  0x40: 'PaperProblem',
  0x20: 'ManualFeed',
  _printerOffline: 'Offline',
  0x02: 'Error',
  0x01: 'Paused',
  0x400000: 'DoorOpen',
  0x40000: 'NoToner',
  0x800: 'OutputBinFull',
  0x1000: 'NotAvailable',
  0x100000: 'UserIntervention',
  0x200000: 'OutOfMemory',
  0x800000: 'ServerUnknown',
  0x04: 'NotAvailable',
  0x400: 'Printing',
  0x200: 'Busy',
  0x4000: 'Processing',
  0x100: 'IOActive',
  0x10000: 'WarmingUp',
  0x8000: 'Initializing',
  0x2000: 'Waiting',
};

const _printed = 0x80;
const _transferred = 0x1000;
const _deleting = 0x04;
const _deleted = 0x100;
const _jobFlags = {
  _printed: 'Printed',
  _transferred: 'Transferred',
  0x08: 'Spooling',
  0x10: 'Printing',
  0x01: 'Paused',
  0x02: 'Error',
  0x20: 'Offline',
  0x40: 'PaperOut',
  0x200: 'Blocked',
  0x400: 'UserIntervention',
  _deleting: 'Deleting',
  _deleted: 'Deleted',
};
const _maxDword = 0xffffffff;
const _deleteJob = 5;

final _winspool = DynamicLibrary.open('winspool.drv');
final _enumPrinterDrivers = _winspool
    .lookupFunction<
      Int32 Function(
        Pointer<Utf16>,
        Pointer<Utf16>,
        Uint32,
        Pointer<Uint8>,
        Uint32,
        Pointer<Uint32>,
        Pointer<Uint32>,
      ),
      int Function(
        Pointer<Utf16>,
        Pointer<Utf16>,
        int,
        Pointer<Uint8>,
        int,
        Pointer<Uint32>,
        Pointer<Uint32>,
      )
    >('EnumPrinterDriversW');

List<PrintJson> listWindowsQueues() => using((arena) {
  final count = arena<Uint32>();
  return _readSpooler(
    'EnumPrintersW',
    (buffer, size, needed) => win.EnumPrinters(
      win.PRINTER_ENUM_LOCAL | win.PRINTER_ENUM_CONNECTIONS,
      null,
      2,
      buffer,
      size,
      needed,
      count,
    ),
    (buffer, size) {
      _checkSize(size, count.value, sizeOf<win.PRINTER_INFO_2>());
      final entries = buffer.cast<win.PRINTER_INFO_2>();
      return [
        for (var index = 0; index < count.value; index++)
          {
            'Name': _text(entries[index].pPrinterName),
            'DriverName': _text(entries[index].pDriverName),
          },
      ];
    },
  );
});

List<String> listWindowsDrivers() => using((arena) {
  final count = arena<Uint32>();
  final enumerate = _enumPrinterDrivers;
  win.GetLastError(); // Resolve before the first call that can set it.
  return _readSpooler(
    'EnumPrinterDriversW',
    (buffer, size, needed) {
      final ok = enumerate(nullptr, nullptr, 1, buffer, size, needed, count);
      return win.Win32Result(value: ok != 0, error: win.GetLastError());
    },
    (buffer, size) {
      // DRIVER_INFO_1W consists of a single LPWSTR.
      _checkSize(size, count.value, sizeOf<Pointer<Utf16>>());
      final names = buffer.cast<Pointer<Utf16>>();
      return [
        for (var index = 0; index < count.value; index++) _text(names[index]),
      ];
    },
  );
});

// Only expose the transport category, never the actual port or address.
PrintJson windowsQueueFields(int status, int attributes, String port) {
  final workOffline = attributes & _workOffline != 0;
  final flags = status | (workOffline ? _printerOffline : 0);
  final name = port.toUpperCase();
  return {
    'portType': switch (name) {
      _ when name.startsWith('WSD-') => 'WSD',
      _ when name.startsWith('USB') => 'USB',
      _ when RegExp(r'^EP(?:[0-9A-F]{6}|EF[0-9]+):').hasMatch(name) =>
        'EpsonNet',
      _ when name.startsWith('IP_') || InternetAddress.tryParse(port) != null =>
        'TCP/IP',
      _ => '',
    },
    'windowsStatus': status,
    'workOffline': workOffline,
    'printerStatus': _flagNames(flags, _printerFlags, empty: 'Normal'),
  };
}

T _queueInfo<T>(
  win.PRINTER_HANDLE handle,
  T Function(win.PRINTER_INFO_2) read,
) => _readSpooler(
  'GetPrinterW',
  (buffer, size, needed) => win.GetPrinter(handle, 2, buffer, size, needed),
  (buffer, size) {
    _checkSize(size, 1, sizeOf<win.PRINTER_INFO_2>());
    return read(buffer.cast<win.PRINTER_INFO_2>().ref);
  },
);

// Only resolve the local port when the operator requests a resume. Never
// include its address or MAC in queue snapshots, diagnostics or receipts.
({String ip, String mac}) epsonNetTarget(String printer) => _withQueue(
  printer,
  (handle) => _queueInfo(handle, (info) {
    final port = _text(info.pPortName);
    if (_text(info.pDriverName).toUpperCase() != 'EPSON L8050 SERIES' ||
        port.contains(RegExp(r'[\\/,]')) ||
        !port.toUpperCase().startsWith('EP')) {
      throw StateError('打印端口已变更');
    }
    const root =
        r'SYSTEM\CurrentControlSet\Control\Print\Monitors\EpsonNet Print Port\Ports';
    String read(String key) => using((arena) {
      final data = arena<Uint16>(64);
      final size = arena<Uint32>()..value = 128;
      final result = win.RegGetValue(
        win.HKEY_LOCAL_MACHINE,
        win.PCWSTR('$root\\$port'.toNativeUtf16(allocator: arena)),
        win.PCWSTR(key.toNativeUtf16(allocator: arena)),
        win.RRF_RT_REG_SZ,
        null,
        data.cast(),
        size,
      );
      if (result != win.ERROR_SUCCESS) throw StateError('无法读取打印端口');
      return _text(data.cast<Utf16>());
    });
    return (ip: read('IpAddress'), mac: read('MacAddress'));
  }),
);

PrintJson readWindowsQueue(String printer) => _withQueue(printer, (handle) {
  final status = _queueInfo(handle, (info) {
    return <String, dynamic>{
      'printer': _text(info.pPrinterName),
      'driver': _text(info.pDriverName),
      ...windowsQueueFields(
        info.Status,
        info.Attributes,
        _text(info.pPortName),
      ),
    };
  });
  return {...status, 'jobs': _readJobs(handle)};
});

List<PrintJson> _readJobs(win.PRINTER_HANDLE handle) => using((arena) {
  final count = arena<Uint32>();
  return _readSpooler(
    'EnumJobsW',
    (buffer, size, needed) =>
        win.EnumJobs(handle, 0, _maxDword, 1, buffer, size, needed, count),
    (buffer, size) {
      _checkSize(size, count.value, sizeOf<win.JOB_INFO_1>());
      final entries = buffer.cast<win.JOB_INFO_1>();
      return [
        for (var index = 0; index < count.value; index++) _job(entries[index]),
      ];
    },
  );
});

PrintJson _job(win.JOB_INFO_1 job) {
  final time = job.Submitted;
  return {
    'id': job.JobId,
    'pagesPrinted': job.PagesPrinted,
    'totalPages': job.TotalPages,
    'documentName': _text(job.pDocument),
    'status': _flagNames(job.Status, _jobFlags),
    'submittedAt': time.wYear == 0
        ? null
        : DateTime.utc(
            time.wYear,
            time.wMonth,
            time.wDay,
            time.wHour,
            time.wMinute,
            time.wSecond,
          ).toIso8601String().replaceFirst('.000Z', 'Z'),
  };
}

PrintJson cancelWindowsJob(String printer, int id, String document) {
  if (id < 1 || id > _maxDword) throw ArgumentError.value(id, 'id');
  return _withQueue(printer, (handle) {
    final matches = _readSpooler(
      'GetJobW',
      (buffer, size, needed) {
        final ok = win.GetJob(handle, id, 1, buffer, size, needed);
        return win.Win32Result(value: ok, error: win.GetLastError());
      },
      (buffer, size) {
        _checkSize(size, 1, sizeOf<win.JOB_INFO_1>());
        final job = buffer.cast<win.JOB_INFO_1>().ref;
        const terminal = _printed | _transferred | _deleting | _deleted;
        return job.JobId == id &&
            job.pDocument != nullptr &&
            _text(job.pDocument) == document &&
            job.Status & terminal == 0;
      },
    );
    if (!matches) return {'cancelled': 0};
    if (!win.SetJob(handle, id, 0, _deleteJob)) {
      _throwWin32('SetJobW', win.GetLastError());
    }
    return {'cancelled': 1};
  });
}

T _withQueue<T>(String name, T Function(win.PRINTER_HANDLE) action) =>
    using((arena) {
      final handle = arena<Pointer>();
      final printer = win.PCWSTR(name.toNativeUtf16(allocator: arena));
      final opened = win.OpenPrinter(printer, handle, null);
      if (!opened.value) _throwWin32('OpenPrinterW', opened.error);
      final queue = win.PRINTER_HANDLE(handle.value);
      try {
        return action(queue);
      } finally {
        win.ClosePrinter(queue);
      }
    });

T _readSpooler<T>(
  String operation,
  win.Win32Result<bool> Function(Pointer<Uint8>, int, Pointer<Uint32>) read,
  T Function(Pointer<Uint8>, int) decode,
) => using((arena) {
  final needed = arena<Uint32>();
  var size = 0;
  // The required size can change between calls while jobs enter the queue.
  for (var attempt = 0; attempt < 4; attempt++) {
    needed.value = 0;
    final buffer = size == 0 ? nullptr.cast<Uint8>() : arena<Uint8>(size);
    final result = read(buffer, size, needed);
    if (result.value) return decode(buffer, size);
    if (result.error != win.ERROR_INSUFFICIENT_BUFFER || needed.value <= size) {
      _throwWin32(operation, result.error);
    }
    size = needed.value;
  }
  throw StateError('$operation：读取时系统打印队列持续变化');
});

void _checkSize(int bytes, int entries, int entrySize) {
  if (entries * entrySize > bytes) throw StateError('Windows 返回的打印队列数据不完整');
}

Never _throwWin32(String operation, win.WIN32_ERROR error) {
  // The FFI transition can lose the thread-local error even when the call failed.
  if (error == win.ERROR_SUCCESS) {
    throw StateError('$operation failed (Win32 error unavailable)');
  }
  throw StateError('$operation (Win32 ${error.code})');
}

String _text(Pointer<Utf16> value) =>
    value == nullptr ? '' : value.toDartString();

String _flagNames(int value, Map<int, String> flags, {String empty = ''}) {
  final found = [
    for (final flag in flags.entries)
      if (value & flag.key != 0) flag.value,
  ];
  return found.isEmpty ? empty : found.join(', ');
}
